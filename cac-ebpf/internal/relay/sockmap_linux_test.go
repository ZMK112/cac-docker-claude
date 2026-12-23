//go:build linux

package relay

import (
	"context"
	"errors"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cilium/ebpf/asm"
	"golang.org/x/sys/unix"
)

func TestSnapshotTCPOutBaselineRetriesConcurrentACK(t *testing.T) {
	// Simulate an ACK advancing Bytes_acked between readAcked #1 and #2 on attempt 0,
	// then stabilizing on attempt 1.
	ackedSeq := []uint64{1000, 1500, 1500, 1500}
	outqSeq := []uint64{0, 200}
	ai, oi := 0, 0

	got, err := snapshotTCPOutBaselineWith(
		func() (uint64, error) {
			v := ackedSeq[ai]
			ai++
			return v, nil
		},
		func() (uint64, error) {
			v := outqSeq[oi]
			oi++
			return v, nil
		},
	)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if got != 1700 {
		t.Fatalf("got baseline %d, want 1700 (not under-counted 1000)", got)
	}

	// Persistently unstable ACK stream must fail rather than return an under-counted baseline.
	var seq uint64
	if _, err := snapshotTCPOutBaselineWith(
		func() (uint64, error) { seq += 100; return seq, nil },
		func() (uint64, error) { return 0, nil },
	); err == nil {
		t.Fatalf("expected error for persistently unstable baseline")
	}
}

func TestWaitDirectionDrainWithAcceptsEnqueuedTIOCOUTQWithoutRemoteACK(t *testing.T) {
	// Simulate slow remote reader: Bytes_acked stays 0, but TIOCOUTQ reaches 2 MiB
	// (enqueued = acked + outq = 2 MiB >= want = 2 MiB). Drain must finish immediately
	// without stalling for remote ACKs.
	want := uint64(2 * 1024 * 1024)
	err := waitDirectionDrainWith(
		context.Background(),
		want,
		100*time.Millisecond,
		func() (uint64, bool, error) { return want, false, nil },
		func() (int, error) { return 0, nil },
	)
	if err != nil {
		t.Fatalf("expected immediate drain completion when enqueued >= want, got: %v", err)
	}

	// Stalled enqueue progress below want must time out cleanly.
	err = waitDirectionDrainWith(
		context.Background(),
		want,
		30*time.Millisecond,
		func() (uint64, bool, error) { return want - 1, false, nil },
		func() (int, error) { return 0, nil },
	)
	if err == nil || !strings.Contains(err.Error(), "sockmap dst drain stalled") {
		t.Fatalf("expected stall error, got: %v", err)
	}
}

func TestRunBidirectionalHandoffCancelsPeerOnOneSidedError(t *testing.T) {
	ctx := context.Background()
	handoffCtx, cancelHandoff := context.WithCancel(ctx)
	defer cancelHandoff()

	peerCanceled := make(chan struct{})
	boom := errors.New("dir1 drain failed")

	done := make(chan error, 1)
	go func() {
		done <- runBidirectionalHandoff(
			ctx,
			cancelHandoff,
			func() error { return boom },
			func() error {
				<-handoffCtx.Done()
				close(peerCanceled)
				return handoffCtx.Err()
			},
		)
	}()

	select {
	case <-peerCanceled:
	case <-time.After(500 * time.Millisecond):
		t.Fatal("peer goroutine was NOT canceled when sibling direction errored (deadlock regression)")
	}
	select {
	case err := <-done:
		if !errors.Is(err, boom) {
			t.Fatalf("got error %v, want %v", err, boom)
		}
	case <-time.After(500 * time.Millisecond):
		t.Fatal("runBidirectionalHandoff did not return promptly after sibling cancellation")
	}
}

func TestWaitPhaseAQuiesceWaitsMinWhenMetaEmptyOrZero(t *testing.T) {
	quiesceMin := 12 * time.Millisecond
	quiesceMax := 200 * time.Millisecond

	// 1. Even when queued==0 and MetaMap has LastRedirectNs==0, Phase A must wait >= quiesceMin
	//    so in-flight BPF verdicts finish updating MetaMap.
	start := time.Now()
	err := waitPhaseAQuiesceWith(
		context.Background(),
		quiesceMin,
		quiesceMax,
		func() (int, error) { return 0, nil },
		func() (uint64, bool) { return 0, false },
		func() uint64 { return uint64(time.Now().UnixNano()) },
	)
	elapsed := time.Since(start)
	if err != nil {
		t.Fatalf("waitPhaseAQuiesceWith returned error: %v", err)
	}
	if elapsed < quiesceMin {
		t.Fatalf("Phase A exited prematurely in %v (< %v) when MetaMap was empty", elapsed, quiesceMin)
	}

	// 2. When a redirect timestamp appears mid-quiesce, Phase A waits quiesceMin past LastRedirectNs.
	var calls atomic.Int32
	var baseNs uint64 = 1_000_000_000
	var nowNs atomic.Uint64
	nowNs.Store(baseNs)
	err = waitPhaseAQuiesceWith(
		context.Background(),
		5*time.Millisecond,
		200*time.Millisecond,
		func() (int, error) { return 0, nil },
		func() (uint64, bool) {
			c := calls.Add(1)
			if c == 1 {
				return 0, true
			}
			// Advance simulated monotonic clock on each poll after recording redirect at baseNs.
			nowNs.Add(uint64(2 * time.Millisecond))
			return baseNs, true
		},
		func() uint64 { return nowNs.Load() },
	)
	if err != nil {
		t.Fatalf("waitPhaseAQuiesceWith redirect update error: %v", err)
	}
	if got := calls.Load(); got < 4 {
		t.Fatalf("expected >=4 polls until nowNs-lastNs >= quiesceMin, got %d", got)
	}

	// 3. Even when MetaMap already holds a stale lastNs >= quiesceMin old, Phase A must still wait
	//    at least quiesceMin from phaseAStart so an in-flight BPF verdict has time to update MetaMap.
	staleStart := time.Now()
	staleNow := uint64(5_000_000_000)
	staleLast := staleNow - uint64(50*time.Millisecond)
	err = waitPhaseAQuiesceWith(
		context.Background(),
		quiesceMin,
		quiesceMax,
		func() (int, error) { return 0, nil },
		func() (uint64, bool) { return staleLast, true },
		func() uint64 { return staleNow },
	)
	staleElapsed := time.Since(staleStart)
	if err != nil {
		t.Fatalf("waitPhaseAQuiesceWith stale lastNs error: %v", err)
	}
	if staleElapsed < quiesceMin {
		t.Fatalf("Phase A exited prematurely in %v (< %v) on stale lastNs > 0", staleElapsed, quiesceMin)
	}
}

func TestSockmapOrderingInvariants(t *testing.T) {
	data, err := os.ReadFile("sockmap_linux.go")
	if err != nil {
		t.Fatalf("read sockmap_linux.go: %v", err)
	}
	src := string(data)

	// Item 6: On EPOLLRDHUP, PeerMap.Delete(&srcCookie) must precede waitDirectionDrain.
	rdhupIdx := strings.Index(src, "if evMask&unix.EPOLLRDHUP != 0 {")
	if rdhupIdx < 0 {
		t.Fatal("missing EPOLLRDHUP branch in sockmap_linux.go")
	}
	rdhupSection := src[rdhupIdx : rdhupIdx+800]
	delIdx := strings.Index(rdhupSection, "e.objs.PeerMap.Delete(&srcCookie)")
	drainIdx := strings.Index(rdhupSection, "e.waitDirectionDrain(")
	if delIdx < 0 || drainIdx < 0 || delIdx >= drainIdx {
		t.Fatalf("PeerMap.Delete(&srcCookie) (idx=%d) must occur BEFORE waitDirectionDrain (idx=%d) on EPOLLRDHUP", delIdx, drainIdx)
	}

	// Item 19: Partial attach after insertSockHash(client, cCookie) must hand off via handoffToCopyWhileAttached, not detachPair.
	attachIdx := strings.Index(src, "if err := e.insertSockHash(upstream, uCookie); err != nil {")
	step6Idx := strings.Index(src, "// Step 6:")
	if attachIdx < 0 || step6Idx <= attachIdx {
		t.Fatalf("missing partial attach section between insertSockHash(upstream, uCookie) (%d) and Step 6 (%d)", attachIdx, step6Idx)
	}
	attachSection := src[attachIdx:step6Idx]
	if strings.Contains(attachSection, "e.detachPair(") {
		t.Fatalf("partial attach error path after insertSockHash(client) must NOT call detachPair; use handoffToCopyWhileAttached")
	}
	if strings.Count(attachSection, "e.handoffToCopyWhileAttached(") < 3 {
		t.Fatalf("expected all 3 partial attach error paths (upstream sockhash + 2 peer_map updates) to call handoffToCopyWhileAttached, got:\n%s", attachSection)
	}
}

func TestEmbeddedBPFBytecodeAtomicAndStickySKPassLatch(t *testing.T) {
	spec, err := loadBpf()
	if err != nil {
		t.Fatalf("loadBpf() failed: %v", err)
	}
	prog := spec.Programs["cac_sockmap_verdict"]
	if prog == nil {
		t.Fatal("missing cac_sockmap_verdict program in embedded bpf_bpfel.o")
	}

	redirectIdx := -1
	skPassCheckIdx := -1
	redirectErrCheckIdx := -1
	hasAtomicRedirectedBytes := false

	for i, ins := range prog.Instructions {
		if ins.OpCode.JumpOp() == asm.Call && ins.Constant == int64(asm.FnSkRedirectHash) {
			if redirectIdx < 0 {
				redirectIdx = i
			}
		}
		if ins.OpCode.Class() == asm.LdXClass && ins.OpCode.Size() == asm.Word {
			if ins.Offset == 20 && skPassCheckIdx < 0 {
				skPassCheckIdx = i
			}
			if ins.Offset == 16 && redirectErrCheckIdx < 0 {
				redirectErrCheckIdx = i
			}
		}
		// BPF_ATOMIC (0xc0) | BPF_DW (0x18) | BPF_STX (0x03) == 0xdb (64-bit atomic add)
		if ins.OpCode == asm.OpCode(0xdb) && ins.Offset == 8 {
			hasAtomicRedirectedBytes = true
		}
	}

	if redirectIdx < 0 {
		t.Fatal("bpf_sk_redirect_hash call not found in embedded bpf_bpfel.o")
	}
	if skPassCheckIdx < 0 || skPassCheckIdx >= redirectIdx {
		t.Fatalf("sticky meta->sk_pass_count (+20) check (idx=%d) must precede bpf_sk_redirect_hash (idx=%d)", skPassCheckIdx, redirectIdx)
	}
	if redirectErrCheckIdx < 0 || redirectErrCheckIdx >= redirectIdx {
		t.Fatalf("sticky meta->redirect_errors (+16) check (idx=%d) must precede bpf_sk_redirect_hash (idx=%d)", redirectErrCheckIdx, redirectIdx)
	}
	if !hasAtomicRedirectedBytes {
		t.Fatal("embedded bpf_bpfel.o is stale: missing 64-bit BPF_ATOMIC update on meta->redirected_bytes (+8)")
	}
}

func TestSharedSockmapReactorMultiSessionRDHUPAndShutdown(t *testing.T) {
	// Exercise the real shared epoll reactor across 16 concurrent loopback TCP pairs
	// without requiring CAP_BPF: verify EPOLLRDHUP + EPOLLONESHOT delivery and clean shutdown.
	reactor, err := newSockmapReactor(&SockmapEngine{})
	if err != nil {
		t.Fatalf("newSockmapReactor: %v", err)
	}
	defer reactor.close()

	const sessions = 16
	var wg sync.WaitGroup
	errCh := make(chan error, sessions)
	for i := 0; i < sessions; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			cApp, pCli, pUp, sApp := tcpPair(t)
			// Use cookie 0 so hasSKPassOrRedirectErr is never called on nil BPF maps unless swept;
			// set EOF flags before closing peers only after receiving RDHUP.
			sess, cID, uID, rerr := reactor.registerSession(pCli, pUp, 0, 0)
			if rerr != nil {
				errCh <- rerr
				return
			}
			// Mark both notifiedErr so periodic sweep does not touch nil objs.MetaMap in this unit test.
			sess.notifiedErr.Store(true)
			defer reactor.unregisterSession(sess, cID, uID, pCli, pUp)

			_ = cApp.CloseWrite()
			_ = sApp.CloseWrite()

			gotClient, gotUpstream := false, false
			deadline := time.After(2 * time.Second)
			for !gotClient || !gotUpstream {
				select {
				case ev := <-sess.ch:
					if ev.events&unix.EPOLLRDHUP == 0 {
						errCh <- errors.New("expected EPOLLRDHUP on peer CloseWrite")
						return
					}
					if ev.side == reactorSideClient {
						gotClient = true
					} else if ev.side == reactorSideUpstream {
						gotUpstream = true
					}
				case <-deadline:
					errCh <- errors.New("timed out waiting for shared reactor EPOLLRDHUP")
					return
				}
			}
		}(i)
	}
	wg.Wait()
	close(errCh)
	for e := range errCh {
		t.Fatalf("shared reactor test failed: %v", e)
	}
}

func TestV0241CodexReviewFixes_RLimitModeBudgetAndReactorClosedReject(t *testing.T) {
	// P1 #2: CheckRLimitNoFileForMode reserves 6 FDs/session for splice/sockmap vs 2 FDs/session for copy.
	effCopy, limit, err := CheckRLimitNoFileForMode(1<<20, ModeCopy)
	if err != nil {
		t.Fatalf("CheckRLimitNoFileForMode(copy): %v", err)
	}
	effSplice, _, err := CheckRLimitNoFileForMode(1<<20, ModeSplice)
	if err != nil {
		t.Fatalf("CheckRLimitNoFileForMode(splice): %v", err)
	}
	effSockmap, _, err := CheckRLimitNoFileForMode(1<<20, ModeSockmap)
	if err != nil {
		t.Fatalf("CheckRLimitNoFileForMode(sockmap): %v", err)
	}
	if limit > 128 && effCopy <= effSplice {
		t.Fatalf("expected copy budget (%d) > splice budget (%d) for RLIMIT_NOFILE=%d", effCopy, effSplice, limit)
	}
	if effSplice != effSockmap {
		t.Fatalf("expected sockmap budget (%d) to match splice fallback budget (%d)", effSockmap, effSplice)
	}

	// Perf #9: BPF map scaling helper scales above 4096 and caps at 65536.
	if got := sockmapMapEntriesForSessions(512); got != 4096 {
		t.Fatalf("sockmapMapEntriesForSessions(512) = %d, want 4096", got)
	}
	if got := sockmapMapEntriesForSessions(3000); got != 8192 {
		t.Fatalf("sockmapMapEntriesForSessions(3000) = %d, want 8192", got)
	}
	if got := sockmapMapEntriesForSessions(100000); got != 65536 {
		t.Fatalf("sockmapMapEntriesForSessions(100000) = %d, want 65536", got)
	}

	// P1 #3: Once reactor terminates, registerSession rejects new sessions immediately.
	reactor, err := newSockmapReactor(&SockmapEngine{})
	if err != nil {
		t.Fatalf("newSockmapReactor: %v", err)
	}
	reactor.close()
	_, pCli, pUp, _ := tcpPair(t)
	if _, _, _, rerr := reactor.registerSession(pCli, pUp, 1, 2); rerr == nil {
		t.Fatal("expected registerSession to fail on closed/terminated reactor")
	}
}

func TestSockmapReactorGlobalStatsGateSkipsSteadyStateScans(t *testing.T) {
	var globalStat atomic.Uint64
	var checkCalls atomic.Int64
	var triggerCookie atomic.Uint64

	epfd, err := unix.EpollCreate1(unix.EPOLL_CLOEXEC)
	if err != nil {
		t.Fatalf("epoll_create1: %v", err)
	}
	evfd, err := unix.Eventfd(0, unix.EFD_NONBLOCK|unix.EFD_CLOEXEC)
	if err != nil {
		_ = unix.Close(epfd)
		t.Fatalf("eventfd: %v", err)
	}
	if err := unix.EpollCtl(epfd, unix.EPOLL_CTL_ADD, evfd, &unix.EpollEvent{Events: unix.EPOLLIN, Fd: 0}); err != nil {
		_ = unix.Close(evfd)
		_ = unix.Close(epfd)
		t.Fatalf("epoll_ctl: %v", err)
	}

	reactor := &sockmapReactor{
		engine:   &SockmapEngine{},
		epfd:     epfd,
		evfd:     evfd,
		nextID:   1,
		entries:  make(map[int32]reactorFDEntry),
		sessions: make(map[*reactorSession]struct{}),
		done:     make(chan struct{}),
		readGlobalFallbackHook: func() (uint64, bool) {
			return globalStat.Load(), true
		},
		checkSessionHook: func(s *reactorSession) bool {
			checkCalls.Add(1)
			return triggerCookie.Load() != 0 && s.cCookie == triggerCookie.Load()
		},
	}
	go reactor.run()
	defer reactor.close()

	const nSessions = 8
	type reg struct {
		sess   *reactorSession
		cID    int32
		uID    int32
		pCli   *net.TCPConn
		pUp    *net.TCPConn
	}
	regs := make([]reg, 0, nSessions)
	for i := 0; i < nSessions; i++ {
		_, pCli, pUp, _ := tcpPair(t)
		sess, cID, uID, rerr := reactor.registerSession(pCli, pUp, uint64(100+i), uint64(200+i))
		if rerr != nil {
			t.Fatalf("registerSession(%d): %v", i, rerr)
		}
		regs = append(regs, reg{sess: sess, cID: cID, uID: uID, pCli: pCli, pUp: pUp})
	}
	defer func() {
		for _, r := range regs {
			reactor.unregisterSession(r.sess, r.cID, r.uID, r.pCli, r.pUp)
		}
	}()

	// Wait for the initial sweep to settle (~60ms = 2+ ticks), then verify subsequent
	// steady-state ticks make ZERO per-session checkSession calls when globalStat is unchanged.
	time.Sleep(70 * time.Millisecond)
	afterInitial := checkCalls.Load()
	if afterInitial == 0 {
		t.Fatalf("expected initial sweep to check registered sessions, got 0 calls")
	}
	time.Sleep(110 * time.Millisecond)
	afterIdle := checkCalls.Load()
	if afterIdle != afterInitial {
		t.Fatalf("expected 0 steady-state checkSession calls while global stat unchanged (initial=%d, afterIdle=%d)", afterInitial, afterIdle)
	}

	// Registering 1 new session must check ONLY that new session (not all nSessions+1).
	_, newCli, newUp, _ := tcpPair(t)
	newSess, newCID, newUID, rerr := reactor.registerSession(newCli, newUp, 999, 1000)
	if rerr != nil {
		t.Fatalf("registerSession(new): %v", rerr)
	}
	defer reactor.unregisterSession(newSess, newCID, newUID, newCli, newUp)
	time.Sleep(70 * time.Millisecond)
	afterNew := checkCalls.Load()
	if delta := afterNew - afterIdle; delta != 1 {
		t.Fatalf("expected exactly 1 checkSession call for newly registered session, got %d", delta)
	}

	// Bumping globalStat must immediately trigger a full scan and notify the affected session.
	target := regs[3].sess
	triggerCookie.Store(target.cCookie)
	globalStat.Add(1)
	select {
	case ev := <-target.ch:
		if ev.side != reactorSideRedirectErr {
			t.Fatalf("expected reactorSideRedirectErr, got side=%d", ev.side)
		}
	case <-time.After(500 * time.Millisecond):
		t.Fatal("timed out waiting for reactorSideRedirectErr after global stat bump")
	}
}
