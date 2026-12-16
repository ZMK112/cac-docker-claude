//go:build linux

package relay

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
	"time"
	"unsafe"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/metrics"
	"github.com/cilium/ebpf"
	"github.com/cilium/ebpf/link"
	"github.com/cilium/ebpf/rlimit"
	"golang.org/x/sys/unix"
)

const (
	maxPreDrainBytes  = 64 * 1024
	psockQuiesceMin   = 2 * time.Millisecond
	psockQuiesceMax   = 15 * time.Millisecond
	psockDrainStall   = 10 * time.Second
	epollRedirectPoll = 25 // ms; detects BPF SK_PASS / redirect errors without watching EPOLLIN
)

// KernelSupportResult reports live kernel BPF sockmap capability probes.
type KernelSupportResult struct {
	Supported bool   `json:"supported"`
	Kernel    string `json:"kernel"`
	Detail    string `json:"detail"`
}

// ProbeKernelSockmap attempts to load and attach the embedded SOCKHASH + SK_SKB
// verdict program and immediately tears it down, verifying real kernel/capability support.
func ProbeKernelSockmap() KernelSupportResult {
	var uts unix.Utsname
	kernel := "unknown"
	if err := unix.Uname(&uts); err == nil {
		kernel = unix.ByteSliceToString(uts.Release[:])
	}
	eng, err := NewSockmapEngine(nil)
	if err != nil {
		return KernelSupportResult{
			Supported: false,
			Kernel:    kernel,
			Detail:    err.Error(),
		}
	}
	_ = eng.Close()
	return KernelSupportResult{
		Supported: true,
		Kernel:    kernel,
		Detail:    "BPF_MAP_TYPE_SOCKHASH + BPF_SK_SKB_STREAM_VERDICT loaded and attached successfully",
	}
}

// SockmapEngine implements Mode D: cilium/ebpf SOCKHASH + SK_SKB stream_verdict
// with deterministic pre-arrival safety, half-close psock quiescence, and zero-drop fallback.
type SockmapEngine struct {
	objs      bpfObjects
	collector *metrics.Collector
	fallback  *SpliceEngine
}

// NewSockmapEngine loads the embedded UAPI-only BPF objects and attaches the
// SK_SKB stream verdict program to sock_hash.
func NewSockmapEngine(collector *metrics.Collector) (*SockmapEngine, error) {
	// Best-effort memlock lift for pre-5.11 kernels; ignored on Linux 5.11+ cgroup-accounted BPF.
	_ = rlimit.RemoveMemlock()

	var objs bpfObjects
	if err := loadBpfObjects(&objs, nil); err != nil {
		return nil, fmt.Errorf("load sockmap BPF objects (requires Linux >=5.13, CAP_BPF+CAP_NET_ADMIN, and seccomp allowing bpf): %w", err)
	}

	if err := link.RawAttachProgram(link.RawAttachProgramOptions{
		Target:  objs.SockHash.FD(),
		Program: objs.CacSockmapVerdict,
		Attach:  ebpf.AttachSkSKBStreamVerdict,
	}); err != nil {
		_ = objs.Close()
		return nil, fmt.Errorf("attach SK_SKB stream_verdict to sock_hash: %w", err)
	}

	return &SockmapEngine{
		objs:      objs,
		collector: collector,
		fallback:  NewSpliceEngine(collector),
	}, nil
}

func (e *SockmapEngine) Mode() Mode { return ModeSockmap }

func (e *SockmapEngine) Close() error {
	_ = link.RawDetachProgram(link.RawDetachProgramOptions{
		Target:  e.objs.SockHash.FD(),
		Program: e.objs.CacSockmapVerdict,
		Attach:  ebpf.AttachSkSKBStreamVerdict,
	})
	return e.objs.Close()
}

func (e *SockmapEngine) Relay(ctx context.Context, client, upstream *net.TCPConn, trailingFromUpstream []byte) error {
	if err := ctx.Err(); err != nil {
		return err
	}

	// Ensure Steps 1-2 respect ctx cancellation promptly without leaving deadlines set.
	stopPreCancel := context.AfterFunc(ctx, func() {
		past := time.Now().Add(-time.Second)
		_ = client.SetDeadline(past)
		_ = upstream.SetDeadline(past)
	})
	preStopped := false
	stopPre := func() {
		if !preStopped {
			preStopped = true
			stopPreCancel()
		}
	}
	defer stopPre()

	// Step 1: Flush any coalesced server bytes read during SOCKS5 handshake BEFORE
	// touching BPF maps (guarantees zero concurrent userspace/kernel writes).
	if len(trailingFromUpstream) > 0 {
		n, err := writeAllTCP(client, trailingFromUpstream)
		if e.collector != nil && n > 0 {
			e.collector.BytesSplice.Add(uint64(n))
		}
		if err != nil {
			return err
		}
	}

	// Step 2: Bounded pre-attach drain for early client bytes (e.g. TLS ClientHello
	// arriving while SOCKS5 handshake was in flight) and any already-buffered server bytes.
	cEOF, err := e.preDrainOneWay(client, upstream)
	if err != nil {
		return err
	}
	if cEOF {
		stopPre()
		_ = upstream.CloseWrite()
		return spliceOneWayOnly(ctx, client, upstream, e.collector)
	}
	uEOF, err := e.preDrainOneWay(upstream, client)
	if err != nil {
		return err
	}
	if uEOF {
		stopPre()
		_ = client.CloseWrite()
		return spliceOneWayOnly(ctx, upstream, client, e.collector)
	}
	stopPre()
	if err := ctx.Err(); err != nil {
		return err
	}

	// Step 3: Verify both sk_receive_queue buffers are empty before attaching.
	// If continuous bulk traffic is still flooding either queue, fall back cleanly to C1 splice.
	cQueued, err := tcpFionread(client)
	if err != nil {
		return e.fallbackWithErr(ctx, client, upstream)
	}
	uQueued, err := tcpFionread(upstream)
	if err != nil {
		return e.fallbackWithErr(ctx, client, upstream)
	}
	if cQueued > 0 || uQueued > 0 {
		if e.collector != nil {
			e.collector.SockmapFallbackPreQ.Add(1)
		}
		return e.fallback.Relay(ctx, client, upstream, nil)
	}

	// Step 4: Obtain kernel-unique 64-bit SO_COOKIE for both sockets via SyscallConn().Control().
	cCookie, err := tcpSocketCookie(client)
	if err != nil || cCookie == 0 {
		return e.fallbackWithErr(ctx, client, upstream)
	}
	uCookie, err := tcpSocketCookie(upstream)
	if err != nil || uCookie == 0 {
		return e.fallbackWithErr(ctx, client, upstream)
	}

	// Snapshot cumulative sent-byte baselines (TCP_INFO.Bytes_acked + TIOCOUTQ) atomically
	// via a seqlock-style check BEFORE sock_hash/peer_map attach so concurrent ACKs for
	// Steps 1-2 pre-attach writes can never under-count cBaseTarget/uBaseTarget.
	cBaseTarget, err := snapshotTCPOutBaseline(client)
	if err != nil {
		return e.fallbackWithErr(ctx, client, upstream)
	}
	uBaseTarget, err := snapshotTCPOutBaseline(upstream)
	if err != nil {
		return e.fallbackWithErr(ctx, client, upstream)
	}

	// Step 5: Populate meta_map, insert BOTH sockets into sock_hash, then link peer_map.
	// Ordering ensures no packet can hit a half-populated redirect target; any packet
	// arriving between sock_hash insert and peer_map insert cleanly gets SK_PASS into
	// sk_receive_queue and is caught by Step 6's post-attach FIONREAD verification.
	zeroMeta := bpfSockMeta{}
	if err := e.objs.MetaMap.Update(&cCookie, &zeroMeta, ebpf.UpdateAny); err != nil {
		return e.fallbackWithErr(ctx, client, upstream)
	}
	if err := e.objs.MetaMap.Update(&uCookie, &zeroMeta, ebpf.UpdateAny); err != nil {
		_ = e.objs.MetaMap.Delete(&cCookie)
		return e.fallbackWithErr(ctx, client, upstream)
	}

	if err := e.insertSockHash(client, cCookie); err != nil {
		e.detachPair(cCookie, uCookie)
		return e.fallbackWithErr(ctx, client, upstream)
	}
	// Once client is inserted into sock_hash, packets may enter psock->ingress_msg via SK_PASS.
	// Never detachPair+splice on partial attach failures; hand off while attached so
	// tcp_bpf_recvmsg_parser drains ingress_msg + sk_receive_queue with zero byte loss.
	if err := e.insertSockHash(upstream, uCookie); err != nil {
		return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, false, false)
	}
	if err := e.objs.PeerMap.Update(&cCookie, &uCookie, ebpf.UpdateAny); err != nil {
		return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, false, false)
	}
	if err := e.objs.PeerMap.Update(&uCookie, &cCookie, ebpf.UpdateAny); err != nil {
		return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, false, false)
	}

	// Step 6: Post-attach TOCTOU check. If bytes slipped into sk_receive_queue OR
	// psock->ingress_msg (via SK_PASS before peer_map was populated), keep both sockets
	// attached in sock_hash while handing off to user-space CopyEngine so
	// tcp_bpf_recvmsg_parser drains psock->ingress_msg + sk_receive_queue in strict
	// TCP order with zero sk_psock_zap_ingress data loss.
	cHasPost, err1 := tcpHasReadableData(client)
	uHasPost, err2 := tcpHasReadableData(upstream)
	if err1 != nil || err2 != nil || cHasPost || uHasPost || e.hasSKPassOrRedirectErr(cCookie, uCookie, true, true) {
		if e.collector != nil {
			e.collector.SockmapFallbackRace.Add(1)
		}
		return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, false, false)
	}

	if e.collector != nil {
		e.collector.SockmapAttached.Add(1)
	}

	// Step 7: Epoll monitor for EOF (EPOLLRDHUP), error/RST (EPOLLERR/EPOLLHUP),
	// and bounded redirect-error fallback detection.
	return e.waitEpollAndFinish(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget)
}

func (e *SockmapEngine) fallbackWithErr(ctx context.Context, client, upstream *net.TCPConn) error {
	if e.collector != nil {
		e.collector.SockmapFallbackErr.Add(1)
	}
	return e.fallback.Relay(ctx, client, upstream, nil)
}

func (e *SockmapEngine) preDrainOneWay(src, dst *net.TCPConn) (eof bool, err error) {
	n, err := tcpFionread(src)
	if err != nil || n <= 0 {
		return false, nil
	}
	if n > maxPreDrainBytes {
		// Leave large pre-queued floods to C1 splice fallback.
		return false, nil
	}
	buf := make([]byte, n)
	_ = src.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
	nr, rErr := src.Read(buf)
	_ = src.SetReadDeadline(time.Time{})
	if nr > 0 {
		nw, wErr := writeAllTCP(dst, buf[:nr])
		if e.collector != nil && nw > 0 {
			e.collector.BytesSplice.Add(uint64(nw))
		}
		if wErr != nil {
			return false, wErr
		}
	}
	if rErr != nil {
		if errors.Is(rErr, io.EOF) {
			return true, nil
		}
		var ne net.Error
		if errors.As(rErr, &ne) && ne.Timeout() {
			return false, nil
		}
		return false, rErr
	}
	return false, nil
}

func (e *SockmapEngine) insertSockHash(conn *net.TCPConn, cookie uint64) error {
	raw, err := conn.SyscallConn()
	if err != nil {
		return err
	}
	var opErr error
	if err := raw.Control(func(fd uintptr) {
		fdVal := uint32(fd)
		opErr = e.objs.SockHash.Update(&cookie, &fdVal, ebpf.UpdateAny)
	}); err != nil {
		return err
	}
	return opErr
}

func (e *SockmapEngine) collectAndDetach(cCookie, uCookie uint64) {
	for _, cookie := range []uint64{cCookie, uCookie} {
		var meta bpfSockMeta
		if err := e.objs.MetaMap.Lookup(&cookie, &meta); err == nil {
			if e.collector != nil && meta.RedirectedBytes > 0 {
				e.collector.BytesSockmap.Add(meta.RedirectedBytes)
			}
			if meta.RedirectErrors > 0 && e.collector != nil {
				e.collector.SockmapRedirectErr.Add(uint64(meta.RedirectErrors))
			}
		}
	}
	e.detachPair(cCookie, uCookie)
}

func (e *SockmapEngine) hasSKPassOrRedirectErr(cCookie, uCookie uint64, checkClient, checkUpstream bool) bool {
	if checkClient {
		var meta bpfSockMeta
		if err := e.objs.MetaMap.Lookup(&cCookie, &meta); err == nil && (meta.RedirectErrors > 0 || meta.SkPassCount > 0) {
			return true
		}
	}
	if checkUpstream {
		var meta bpfSockMeta
		if err := e.objs.MetaMap.Lookup(&uCookie, &meta); err == nil && (meta.RedirectErrors > 0 || meta.SkPassCount > 0) {
			return true
		}
	}
	return false
}

// snapshotTCPOutBaseline atomically samples TCP_INFO.Bytes_acked + TIOCOUTQ using
// a bounded seqlock-style loop. Because user-space is not writing during Step 4 and
// Bytes_acked is monotonically non-decreasing, acked1 == acked2 guarantees no peer
// ACK arrived between reading Bytes_acked and TIOCOUTQ.
func snapshotTCPOutBaseline(conn *net.TCPConn) (uint64, error) {
	return snapshotTCPOutBaselineWith(
		func() (uint64, error) { return tcpBytesAcked(conn) },
		func() (uint64, error) { return tcpTiocoutq(conn) },
	)
}

var errTCPBaselineUnstable = errors.New("tcp baseline unstable across concurrent ACKs")

func snapshotTCPOutBaselineWith(
	readAcked func() (uint64, error),
	readOutq func() (uint64, error),
) (uint64, error) {
	for attempt := 0; attempt < 8; attempt++ {
		acked1, err := readAcked()
		if err != nil {
			return 0, err
		}
		outq, err := readOutq()
		if err != nil {
			return 0, err
		}
		acked2, err := readAcked()
		if err != nil {
			return 0, err
		}
		if acked1 == acked2 {
			return acked1 + outq, nil
		}
		time.Sleep(50 * time.Microsecond)
	}
	return 0, errTCPBaselineUnstable
}

// handoffToCopyWhileAttached stops new BPF redirects (PeerMap.Delete), and then
// drains each active direction CONCURRENTLY (waiting for already-redirected BPF
// egress skbs to enqueue into dst's TCP write queue via Bytes_acked+TIOCOUTQ before
// running CopyEngine one-way copy) WHILE keeping both sockets in SockHash until
// teardown. Running both directions concurrently prevents bidirectional full-window
// deadlocks where one peer is blocked writing back into a full receive window.
func (e *SockmapEngine) handoffToCopyWhileAttached(
	ctx context.Context,
	client, upstream *net.TCPConn,
	cCookie, uCookie uint64,
	cBaseTarget, uBaseTarget uint64,
	clientEOF, upstreamEOF bool,
) error {
	defer e.collectAndDetach(cCookie, uCookie)

	_ = e.objs.PeerMap.Delete(&cCookie)
	_ = e.objs.PeerMap.Delete(&uCookie)

	if clientEOF && upstreamEOF {
		return nil
	}

	handoffCtx, cancelHandoff := context.WithCancel(ctx)
	defer cancelHandoff()

	stopCancel := context.AfterFunc(handoffCtx, func() {
		past := time.Now().Add(-time.Second)
		_ = client.SetDeadline(past)
		_ = upstream.SetDeadline(past)
	})
	defer func() {
		stopCancel()
		_ = client.SetDeadline(time.Time{})
		_ = upstream.SetDeadline(time.Time{})
	}()

	// Always quiesce and drain any in-flight kernel redirects before switching a direction
	// to userspace copy so an in-flight bpf_sk_redirect_hash that has not yet incremented
	// MetaMap.RedirectedBytes cannot race and reorder bytes behind userspace Write().
	runDir := func(src, dst *net.TCPConn, srcCookie uint64, dstBaseTarget uint64) error {
		if err := e.waitDirectionDrain(handoffCtx, src, dst, srcCookie, dstBaseTarget); err != nil {
			return err
		}
		return copyOneWayOnly(dst, src, e.collector)
	}

	if clientEOF {
		return runDir(upstream, client, uCookie, cBaseTarget)
	}
	if upstreamEOF {
		return runDir(client, upstream, cCookie, uBaseTarget)
	}

	return runBidirectionalHandoff(
		ctx,
		cancelHandoff,
		func() error { return runDir(client, upstream, cCookie, uBaseTarget) },
		func() error { return runDir(upstream, client, uCookie, cBaseTarget) },
	)
}

func runBidirectionalHandoff(
	ctx context.Context,
	cancelHandoff context.CancelFunc,
	dir1, dir2 func() error,
) error {
	errCh := make(chan error, 2)
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		err := dir1()
		if err != nil {
			cancelHandoff()
		}
		errCh <- err
	}()
	go func() {
		defer wg.Done()
		err := dir2()
		if err != nil {
			cancelHandoff()
		}
		errCh <- err
	}()
	wg.Wait()
	close(errCh)

	var firstErr error
	for err := range errCh {
		if err != nil && firstErr == nil {
			firstErr = err
		}
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	return firstErr
}

func (e *SockmapEngine) detachPair(cCookie, uCookie uint64) {
	// Delete peer_map first so no new redirects start, then remove sockets from sock_hash.
	_ = e.objs.PeerMap.Delete(&cCookie)
	_ = e.objs.PeerMap.Delete(&uCookie)
	_ = e.objs.SockHash.Delete(&cCookie)
	_ = e.objs.SockHash.Delete(&uCookie)
	_ = e.objs.MetaMap.Delete(&cCookie)
	_ = e.objs.MetaMap.Delete(&uCookie)
}

func (e *SockmapEngine) waitEpollAndFinish(
	ctx context.Context,
	client, upstream *net.TCPConn,
	cCookie, uCookie uint64,
	cBaseTarget, uBaseTarget uint64,
) error {
	detached := false
	defer func() {
		if !detached {
			e.collectAndDetach(cCookie, uCookie)
		}
	}()

	epfd, err := unix.EpollCreate1(unix.EPOLL_CLOEXEC)
	if err != nil {
		detached = true
		if e.collector != nil {
			e.collector.SockmapFallbackErr.Add(1)
		}
		return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, false, false)
	}
	defer unix.Close(epfd)

	evfd, err := unix.Eventfd(0, unix.EFD_NONBLOCK|unix.EFD_CLOEXEC)
	if err != nil {
		detached = true
		if e.collector != nil {
			e.collector.SockmapFallbackErr.Add(1)
		}
		return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, false, false)
	}
	defer unix.Close(evfd)

	const (
		tagCancel   uint64 = 1
		tagClient   uint64 = 2
		tagUpstream uint64 = 3
	)

	if err := unix.EpollCtl(epfd, unix.EPOLL_CTL_ADD, evfd, &unix.EpollEvent{
		Events: unix.EPOLLIN,
		Fd:     int32(tagCancel),
	}); err != nil {
		detached = true
		if e.collector != nil {
			e.collector.SockmapFallbackErr.Add(1)
		}
		return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, false, false)
	}

	// Do NOT watch EPOLLIN: on Linux 6.x/7.x, tcp_poll can transiently report EPOLLIN
	// while an incoming skb sits in sk_receive_queue before sk_psock_verdict_data_ready
	// redirects it. Watching EPOLLRDHUP|EPOLLHUP|EPOLLERR gives zero spurious wakeups
	// during full-speed kernel sockmap redirection, while a bounded EpollWait timeout
	// catches BPF SK_PASS redirect errors cleanly without deadlock.
	watchEvents := uint32(unix.EPOLLRDHUP | unix.EPOLLHUP | unix.EPOLLERR)
	if err := epollAddTCP(epfd, client, int32(tagClient), watchEvents); err != nil {
		detached = true
		if e.collector != nil {
			e.collector.SockmapFallbackErr.Add(1)
		}
		return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, false, false)
	}
	if err := epollAddTCP(epfd, upstream, int32(tagUpstream), watchEvents); err != nil {
		detached = true
		if e.collector != nil {
			e.collector.SockmapFallbackErr.Add(1)
		}
		return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, false, false)
	}

	// Wait for any in-flight AfterFunc callback before defer unix.Close(evfd) runs
	// (LIFO defer order guarantees this runs before unix.Close(evfd), eliminating FD reuse races).
	cancelDone := make(chan struct{})
	stopCancel := context.AfterFunc(ctx, func() {
		defer close(cancelDone)
		var one [8]byte
		binary.NativeEndian.PutUint64(one[:], 1)
		_, _ = unix.Write(evfd, one[:])
	})
	defer func() {
		if !stopCancel() {
			<-cancelDone
		}
	}()

	var (
		clientEOF   bool
		upstreamEOF bool
	)

	events := make([]unix.EpollEvent, 4)
	for !clientEOF || !upstreamEOF {
		n, err := unix.EpollWait(epfd, events, epollRedirectPoll)
		if err != nil {
			if errors.Is(err, unix.EINTR) {
				continue
			}
			return err
		}
		if n == 0 {
			if e.hasSKPassOrRedirectErr(cCookie, uCookie, !clientEOF, !upstreamEOF) {
				detached = true
				if e.collector != nil {
					e.collector.SockmapFallbackErr.Add(1)
				}
				return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, clientEOF, upstreamEOF)
			}
			continue
		}

		for i := 0; i < n; i++ {
			ev := events[i]
			switch uint64(ev.Fd) {
			case tagCancel:
				return ctx.Err()

			case tagClient:
				if clientEOF {
					continue
				}
				done, rErr := e.handleSideEvent(ctx, epfd, ev.Events, client, upstream, cCookie, uCookie, uBaseTarget, &clientEOF, &detached)
				if done {
					return rErr
				}

			case tagUpstream:
				if upstreamEOF {
					continue
				}
				done, rErr := e.handleSideEvent(ctx, epfd, ev.Events, upstream, client, uCookie, cCookie, cBaseTarget, &upstreamEOF, &detached)
				if done {
					return rErr
				}
			}
		}
	}

	// Both directions have cleanly received FIN, drained all BPF-redirected bytes
	// (verified via TCP_INFO.Bytes_acked), and propagated CloseWrite().
	e.collectAndDetach(cCookie, uCookie)
	detached = true
	return nil
}

// handleSideEvent processes a single epoll wakeup on src while keeping the
// opposite direction (dst -> src) running in kernel sockmap until dst also EOFs.
// This eliminates sk_psock_zap_ingress data loss on active reverse streams during half-close.
func (e *SockmapEngine) handleSideEvent(
	ctx context.Context,
	epfd int,
	evMask uint32,
	src, dst *net.TCPConn,
	srcCookie, dstCookie uint64,
	dstBaseTarget uint64,
	srcEOF *bool,
	detached *bool,
) (sessionDone bool, err error) {
	// 1. Hard error (TCP RST always sets EPOLLERR even when EPOLLRDHUP is also set)
	// or abrupt full hangup without FIN. Note that a clean second-direction FIN after
	// we already called src.CloseWrite() sets EPOLLHUP|EPOLLRDHUP with EPOLLERR==0,
	// so it falls through to branch 2 to finish draining final bytes cleanly.
	if evMask&unix.EPOLLERR != 0 || (evMask&unix.EPOLLHUP != 0 && evMask&unix.EPOLLRDHUP == 0) {
		e.collectAndDetach(srcCookie, dstCookie)
		*detached = true
		return true, nil
	}

	// 2. Clean half-close (TCP FIN received on src):
	//    - Stop watching src in epoll so level-triggered EPOLLRDHUP won't re-fire.
	//    - Wait until src->dst psock egress has completely flushed & been ACKed
	//      (TCP_INFO.Bytes_acked on dst >= dstBaseTarget + meta[srcCookie].RedirectedBytes).
	//    - Delete ONLY peer_map[srcCookie] (src will never receive more data) while
	//      keeping BOTH sockets in sock_hash and peer_map[dstCookie] intact so
	//      dst->src continues at full kernel speed with zero psock zap!
	//    - If any SK_PASS bytes remained unread on src before FIN, flush them to dst
	//      before propagating FIN via dst.CloseWrite().
	if evMask&unix.EPOLLRDHUP != 0 {
		_ = epollDelTCP(epfd, src)
		// Delete peer_map[srcCookie] BEFORE draining so no new skbs can be redirected
		// after Phase A snapshots RedirectedBytes; dst->src remains intact in peer_map[dstCookie].
		_ = e.objs.PeerMap.Delete(&srcCookie)
		if err := e.waitDirectionDrain(ctx, src, dst, srcCookie, dstBaseTarget); err != nil {
			e.collectAndDetach(srcCookie, dstCookie)
			*detached = true
			return true, err
		}
		if hasData, _ := tcpHasReadableData(src); hasData {
			if err := e.drainPostFinSKPass(ctx, dst, src); err != nil {
				e.collectAndDetach(srcCookie, dstCookie)
				*detached = true
				return true, err
			}
		} else {
			_ = dst.CloseWrite()
		}
		*srcEOF = true
		return false, nil
	}

	// 3. Fallback: detach cleanly and hand off intact sockets to C1 splice(2).
	e.collectAndDetach(srcCookie, dstCookie)
	*detached = true
	return true, e.fallbackWithErr(ctx, src, dst)
}

func (e *SockmapEngine) drainPostFinSKPass(ctx context.Context, dst, src *net.TCPConn) error {
	stopCancel := context.AfterFunc(ctx, func() {
		past := time.Now().Add(-time.Second)
		_ = src.SetReadDeadline(past)
		_ = dst.SetWriteDeadline(past)
	})
	defer stopCancel()

	err := copyOneWayOnly(dst, src, e.collector)
	_ = src.SetReadDeadline(time.Time{})
	_ = dst.SetWriteDeadline(time.Time{})
	return err
}

func (e *SockmapEngine) waitDirectionDrain(
	ctx context.Context,
	src, dst *net.TCPConn,
	srcCookie uint64,
	dstBaseTarget uint64,
) error {
	// Phase A: Let any final segments in src's sk_receive_queue and any in-flight
	// BPF verdict invocations complete before snapshotting RedirectedBytes.
	if err := waitPhaseAQuiesceWith(
		ctx,
		psockQuiesceMin,
		psockQuiesceMax,
		func() (int, error) { return tcpFionread(src) },
		func() (uint64, bool) {
			var meta bpfSockMeta
			if err := e.objs.MetaMap.Lookup(&srcCookie, &meta); err != nil {
				return 0, false
			}
			return meta.LastRedirectNs, true
		},
		monotonicTimeNs,
	); err != nil {
		return err
	}

	var srcMeta bpfSockMeta
	_ = e.objs.MetaMap.Lookup(&srcCookie, &srcMeta)
	wantDstEnqueued := dstBaseTarget + srcMeta.RedirectedBytes

	// Phase B: Wait until dst's total kernel-enqueued byte count (TCP_INFO.Bytes_acked + TIOCOUTQ)
	// reaches dstBaseTarget + RedirectedBytes. Once sk_psock has pushed all redirected skbs into
	// dst's TCP sk_write_queue, subsequent userspace Write() or CloseWrite() (SHUT_WR) is strictly
	// FIFO-ordered behind them without waiting for remote peer ACKs (avoiding slow-reader 10s aborts
	// and bidirectional full-window deadlocks).
	return waitDirectionDrainWith(
		ctx,
		wantDstEnqueued,
		psockDrainStall,
		func() (uint64, bool, error) {
			enq, err := snapshotTCPOutBaseline(dst)
			if err != nil {
				// Unstable baseline across concurrent ACKs means TCP send progress is actively advancing.
				if errors.Is(err, errTCPBaselineUnstable) {
					return 0, true, nil
				}
				return 0, false, err
			}
			return enq, false, nil
		},
		func() (int, error) {
			return tcpSoErrorPeek(dst)
		},
	)
}

func waitPhaseAQuiesceWith(
	ctx context.Context,
	quiesceMin, quiesceMax time.Duration,
	readFionread func() (int, error),
	readLastRedirectNs func() (uint64, bool),
	nowNsFn func() uint64,
) error {
	phaseAStart := time.Now()
	srcDeadline := phaseAStart.Add(quiesceMax)
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		queued, _ := readFionread()
		lastNs, ok := readLastRedirectNs()
		if queued == 0 && time.Since(phaseAStart) >= quiesceMin {
			if !ok || lastNs == 0 {
				return nil
			}
			nowNs := nowNsFn()
			if nowNs >= lastNs && time.Duration(nowNs-lastNs) >= quiesceMin {
				return nil
			}
		}
		if time.Now().After(srcDeadline) {
			return nil
		}
		time.Sleep(250 * time.Microsecond)
	}
}

func waitDirectionDrainWith(
	ctx context.Context,
	wantDstEnqueued uint64,
	stallLimit time.Duration,
	readEnqueued func() (enqueued uint64, transientProgress bool, err error),
	readSoErr func() (int, error),
) error {
	if stallLimit <= 0 {
		stallLimit = psockDrainStall
	}
	var lastEnqueued uint64
	lastProgress := time.Now()
	sleepDur := 1 * time.Millisecond
	timer := time.NewTimer(sleepDur)
	defer timer.Stop()

	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		dstEnqueued, transientProgress, err := readEnqueued()
		if err != nil {
			return err
		}
		if !transientProgress && dstEnqueued >= wantDstEnqueued {
			return nil
		}
		if revents, _ := readSoErr(); revents != 0 {
			// Re-check once in case final skb enqueue completed concurrently with POLLHUP.
			if finalEnq, tProg, ferr := readEnqueued(); ferr == nil && !tProg && finalEnq >= wantDstEnqueued {
				return nil
			}
			return fmt.Errorf("sockmap dst error before drain completed (enqueued=%d want=%d revents=0x%x)", dstEnqueued, wantDstEnqueued, revents)
		}
		if transientProgress || dstEnqueued > lastEnqueued {
			if !transientProgress {
				lastEnqueued = dstEnqueued
			}
			lastProgress = time.Now()
			sleepDur = 1 * time.Millisecond
		} else if time.Since(lastProgress) >= stallLimit {
			return fmt.Errorf("sockmap dst drain stalled (enqueued=%d want=%d)", dstEnqueued, wantDstEnqueued)
		} else if sleepDur < 10*time.Millisecond {
			sleepDur *= 2
			if sleepDur > 10*time.Millisecond {
				sleepDur = 10 * time.Millisecond
			}
		}
		if !timer.Stop() {
			select {
			case <-timer.C:
			default:
			}
		}
		timer.Reset(sleepDur)
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-timer.C:
		}
	}
}

func epollDelTCP(epfd int, conn *net.TCPConn) error {
	raw, err := conn.SyscallConn()
	if err != nil {
		return err
	}
	var opErr error
	if err := raw.Control(func(fd uintptr) {
		opErr = unix.EpollCtl(epfd, unix.EPOLL_CTL_DEL, int(fd), nil)
	}); err != nil {
		return err
	}
	return opErr
}

func tcpBytesAcked(conn *net.TCPConn) (uint64, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, err
	}
	var (
		acked uint64
		opErr error
	)
	if err := raw.Control(func(fd uintptr) {
		info, gerr := unix.GetsockoptTCPInfo(int(fd), unix.IPPROTO_TCP, unix.TCP_INFO)
		if gerr != nil {
			opErr = gerr
			return
		}
		acked = info.Bytes_acked
	}); err != nil {
		return 0, err
	}
	return acked, opErr
}

func tcpSoErrorPeek(conn *net.TCPConn) (int, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, err
	}
	var (
		val   int
		opErr error
	)
	if err := raw.Control(func(fd uintptr) {
		var pfd = []unix.PollFd{{Fd: int32(fd), Events: unix.POLLERR | unix.POLLHUP}}
		n, perr := unix.Poll(pfd, 0)
		if perr != nil {
			opErr = perr
			return
		}
		if n > 0 && pfd[0].Revents&(unix.POLLERR|unix.POLLHUP) != 0 {
			val = int(pfd[0].Revents)
		}
	}); err != nil {
		return 0, err
	}
	return val, opErr
}

func epollAddTCP(epfd int, conn *net.TCPConn, tag int32, events uint32) error {
	raw, err := conn.SyscallConn()
	if err != nil {
		return err
	}
	var opErr error
	if err := raw.Control(func(fd uintptr) {
		opErr = unix.EpollCtl(epfd, unix.EPOLL_CTL_ADD, int(fd), &unix.EpollEvent{
			Events: events,
			Fd:     tag,
		})
	}); err != nil {
		return err
	}
	return opErr
}

func tcpHasReadableData(conn *net.TCPConn) (bool, error) {
	if n, err := tcpFionread(conn); err == nil && n > 0 {
		return true, nil
	}
	raw, err := conn.SyscallConn()
	if err != nil {
		return false, err
	}
	var (
		hasData bool
		opErr   error
	)
	if err := raw.Control(func(fd uintptr) {
		var b [1]byte
		n, _, errno := unix.Syscall6(
			unix.SYS_RECVFROM,
			fd,
			uintptr(unsafe.Pointer(&b[0])),
			1,
			uintptr(unix.MSG_PEEK|unix.MSG_DONTWAIT),
			0,
			0,
		)
		if errno == 0 {
			hasData = n > 0
			return
		}
		if errno == unix.EAGAIN || errno == unix.EWOULDBLOCK {
			return
		}
		opErr = errno
	}); err != nil {
		return false, err
	}
	return hasData, opErr
}

func tcpFionread(conn *net.TCPConn) (int, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, err
	}
	var (
		n     int
		opErr error
	)
	if err := raw.Control(func(fd uintptr) {
		n, opErr = unix.IoctlGetInt(int(fd), unix.TIOCINQ)
	}); err != nil {
		return 0, err
	}
	return n, opErr
}

func tcpTiocoutq(conn *net.TCPConn) (uint64, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, err
	}
	var (
		n     int
		opErr error
	)
	if err := raw.Control(func(fd uintptr) {
		n, opErr = unix.IoctlGetInt(int(fd), unix.TIOCOUTQ)
	}); err != nil {
		return 0, err
	}
	if opErr != nil || n < 0 {
		return 0, opErr
	}
	return uint64(n), nil
}

func tcpSocketCookie(conn *net.TCPConn) (uint64, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, err
	}
	var (
		cookie uint64
		opErr  error
	)
	if err := raw.Control(func(fd uintptr) {
		size := uint32(unsafe.Sizeof(cookie))
		_, _, errno := unix.Syscall6(
			unix.SYS_GETSOCKOPT,
			fd,
			uintptr(unix.SOL_SOCKET),
			uintptr(unix.SO_COOKIE),
			uintptr(unsafe.Pointer(&cookie)),
			uintptr(unsafe.Pointer(&size)),
			0,
		)
		if errno != 0 {
			opErr = fmt.Errorf("getsockopt(SO_COOKIE): %w", errno)
		}
	}); err != nil {
		return 0, err
	}
	return cookie, opErr
}

func monotonicTimeNs() uint64 {
	var ts unix.Timespec
	if err := unix.ClockGettime(unix.CLOCK_MONOTONIC, &ts); err != nil {
		return 0
	}
	return uint64(ts.Sec)*1e9 + uint64(ts.Nsec)
}
