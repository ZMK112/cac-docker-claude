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
	"sync/atomic"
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

var preDrainBufPool = sync.Pool{
	New: func() any {
		b := make([]byte, maxPreDrainBytes)
		return &b
	},
}

const (
	reactorSideClient      uint8 = 1
	reactorSideUpstream    uint8 = 2
	reactorSideRedirectErr uint8 = 3

	bpfStatNoPeer      uint32 = 1
	bpfStatRedirectErr uint32 = 2
)

type reactorEvent struct {
	side   uint8
	events uint32
}

type reactorSession struct {
	cCookie     uint64
	uCookie     uint64
	clientEOF   atomic.Bool
	upstreamEOF atomic.Bool
	notifiedErr atomic.Bool
	ch          chan reactorEvent
}

type reactorFDEntry struct {
	sess *reactorSession
	side uint8
}

// sockmapReactor multiplexes all active sockmap sessions onto a single Linux epoll
// instance + single eventfd + single OS thread, eliminating per-connection epfd/evfd
// pairs and per-connection 25ms blocking EpollWait threads.
type sockmapReactor struct {
	engine *SockmapEngine
	epfd   int
	evfd   int

	mu         sync.Mutex
	nextID     int32
	entries    map[int32]reactorFDEntry
	sessions   map[*reactorSession]struct{}
	pendingNew []*reactorSession
	fatalErr   error
	closed     atomic.Bool
	done       chan struct{}

	// Reusable per-CPU scratch buffer owned exclusively by the reactor goroutine.
	statsScratch []uint64

	// Optional unit-test hooks for deterministic O(1) sweep gating tests without CAP_BPF.
	readGlobalFallbackHook func() (uint64, bool)
	checkSessionHook       func(s *reactorSession) bool
}

func newSockmapReactor(engine *SockmapEngine) (*sockmapReactor, error) {
	epfd, err := unix.EpollCreate1(unix.EPOLL_CLOEXEC)
	if err != nil {
		return nil, fmt.Errorf("epoll_create1: %w", err)
	}
	evfd, err := unix.Eventfd(0, unix.EFD_NONBLOCK|unix.EFD_CLOEXEC)
	if err != nil {
		_ = unix.Close(epfd)
		return nil, fmt.Errorf("eventfd: %w", err)
	}
	if err := unix.EpollCtl(epfd, unix.EPOLL_CTL_ADD, evfd, &unix.EpollEvent{
		Events: unix.EPOLLIN,
		Fd:     0,
	}); err != nil {
		_ = unix.Close(evfd)
		_ = unix.Close(epfd)
		return nil, fmt.Errorf("epoll_ctl add eventfd: %w", err)
	}
	r := &sockmapReactor{
		engine:   engine,
		epfd:     epfd,
		evfd:     evfd,
		nextID:   1,
		entries:  make(map[int32]reactorFDEntry),
		sessions: make(map[*reactorSession]struct{}),
		done:     make(chan struct{}),
	}
	go r.run()
	return r, nil
}

func (r *sockmapReactor) wake() {
	var one [8]byte
	binary.NativeEndian.PutUint64(one[:], 1)
	_, _ = unix.Write(r.evfd, one[:])
}

func (r *sockmapReactor) close() {
	if !r.closed.CompareAndSwap(false, true) {
		return
	}
	r.wake()
	<-r.done
	_ = unix.Close(r.evfd)
	_ = unix.Close(r.epfd)
}

func (r *sockmapReactor) allocIDLocked() int32 {
	for {
		id := r.nextID
		r.nextID++
		if r.nextID <= 0 {
			r.nextID = 1
		}
		if id > 0 {
			if _, used := r.entries[id]; !used {
				return id
			}
		}
	}
}

func (r *sockmapReactor) registerSession(client, upstream *net.TCPConn, cCookie, uCookie uint64) (*reactorSession, int32, int32, error) {
	sess := &reactorSession{
		cCookie: cCookie,
		uCookie: uCookie,
		ch:      make(chan reactorEvent, 4),
	}
	watchEvents := uint32(unix.EPOLLRDHUP | unix.EPOLLHUP | unix.EPOLLERR | unix.EPOLLONESHOT)

	r.mu.Lock()
	if r.closed.Load() {
		ferr := r.fatalErr
		r.mu.Unlock()
		if ferr != nil {
			return nil, 0, 0, fmt.Errorf("sockmap reactor terminated: %w", ferr)
		}
		return nil, 0, 0, errors.New("sockmap reactor closed")
	}
	cID := r.allocIDLocked()
	r.entries[cID] = reactorFDEntry{sess: sess, side: reactorSideClient}
	uID := r.allocIDLocked()
	r.entries[uID] = reactorFDEntry{sess: sess, side: reactorSideUpstream}
	r.mu.Unlock()

	if err := epollAddTCP(r.epfd, client, cID, watchEvents); err != nil {
		r.unregisterSession(sess, cID, uID, nil, nil)
		return nil, 0, 0, err
	}
	if err := epollAddTCP(r.epfd, upstream, uID, watchEvents); err != nil {
		r.unregisterSession(sess, cID, uID, client, nil)
		return nil, 0, 0, err
	}

	// Publish into r.sessions only after both epoll registrations succeed so a failed
	// concurrent registration can never hide wasEmpty and swallow a required wakeup.
	r.mu.Lock()
	if r.closed.Load() {
		ferr := r.fatalErr
		delete(r.entries, cID)
		delete(r.entries, uID)
		r.mu.Unlock()
		_ = epollDelTCP(r.epfd, client)
		_ = epollDelTCP(r.epfd, upstream)
		if ferr != nil {
			return nil, 0, 0, fmt.Errorf("sockmap reactor terminated: %w", ferr)
		}
		return nil, 0, 0, errors.New("sockmap reactor closed")
	}
	wasEmpty := len(r.sessions) == 0
	r.sessions[sess] = struct{}{}
	r.pendingNew = append(r.pendingNew, sess)
	r.mu.Unlock()

	if wasEmpty {
		r.wake()
	}
	return sess, cID, uID, nil
}

func (r *sockmapReactor) unregisterSide(regID int32, conn *net.TCPConn) {
	if regID > 0 {
		r.mu.Lock()
		delete(r.entries, regID)
		r.mu.Unlock()
	}
	if conn != nil {
		_ = epollDelTCP(r.epfd, conn)
	}
}

func (r *sockmapReactor) unregisterSession(sess *reactorSession, cID, uID int32, client, upstream *net.TCPConn) {
	r.mu.Lock()
	if cID > 0 {
		delete(r.entries, cID)
	}
	if uID > 0 {
		delete(r.entries, uID)
	}
	delete(r.sessions, sess)
	r.mu.Unlock()
	if client != nil {
		_ = epollDelTCP(r.epfd, client)
	}
	if upstream != nil {
		_ = epollDelTCP(r.epfd, upstream)
	}
}

func (r *sockmapReactor) readGlobalFallback() (uint64, bool) {
	if r.readGlobalFallbackHook != nil {
		return r.readGlobalFallbackHook()
	}
	return r.engine.readGlobalFallbackStatSum(&r.statsScratch)
}

func (r *sockmapReactor) checkSession(s *reactorSession) bool {
	if r.checkSessionHook != nil {
		return r.checkSessionHook(s)
	}
	return r.engine.hasSKPassOrRedirectErr(s.cCookie, s.uCookie, !s.clientEOF.Load(), !s.upstreamEOF.Load())
}

func (r *sockmapReactor) run() {
	defer close(r.done)
	events := make([]unix.EpollEvent, 64)
	var drainBuf [8]byte
	var sessScratch []*reactorSession
	var lastFallbackSum uint64
	hasLastFallback := false
	lastSweep := time.Now()

	for {
		r.mu.Lock()
		hasSessions := len(r.sessions) > 0
		r.mu.Unlock()

		timeout := -1
		if hasSessions {
			timeout = epollRedirectPoll
		}
		n, err := unix.EpollWait(r.epfd, events, timeout)
		if err != nil {
			if errors.Is(err, unix.EINTR) {
				continue
			}
			// Mark reactor terminated before defer close(r.done) wakes every attached session
			// and prevents future registrations from attaching to a dead reactor.
			r.mu.Lock()
			r.fatalErr = err
			r.closed.Store(true)
			r.mu.Unlock()
			return
		}

		for i := 0; i < n; i++ {
			ev := events[i]
			if ev.Fd == 0 {
				_, _ = unix.Read(r.evfd, drainBuf[:])
				if r.closed.Load() {
					return
				}
				continue
			}
			r.mu.Lock()
			entry, ok := r.entries[ev.Fd]
			if ok {
				// Disarmed by EPOLLONESHOT; remove map entry immediately.
				delete(r.entries, ev.Fd)
			}
			r.mu.Unlock()
			if ok {
				select {
				case entry.sess.ch <- reactorEvent{side: entry.side, events: ev.Events}:
				default:
				}
			}
		}

		if r.closed.Load() {
			return
		}

		if hasSessions && (n == 0 || time.Since(lastSweep) >= epollRedirectPoll*time.Millisecond) {
			lastSweep = time.Now()

			// O(1) gate: every BPF SK_PASS or redirect error also increments global
			// stats_map[STAT_NO_PEER|STAT_REDIRECT_ERR] after updating meta_map.
			// When the global sum is unchanged, skip scanning existing sessions and
			// inspect only newly registered sessions (if any).
			curFallbackSum, statOK := r.readGlobalFallback()
			needFullScan := !statOK || !hasLastFallback || curFallbackSum != lastFallbackSum
			if statOK {
				lastFallbackSum = curFallbackSum
				hasLastFallback = true
			}

			r.mu.Lock()
			sessScratch = sessScratch[:0]
			if needFullScan {
				for s := range r.sessions {
					sessScratch = append(sessScratch, s)
				}
			} else if len(r.pendingNew) > 0 {
				for _, s := range r.pendingNew {
					if _, active := r.sessions[s]; active {
						sessScratch = append(sessScratch, s)
					}
				}
			}
			if len(r.pendingNew) > 0 {
				clear(r.pendingNew)
				if cap(r.pendingNew) > 256 {
					r.pendingNew = nil
				} else {
					r.pendingNew = r.pendingNew[:0]
				}
			}
			r.mu.Unlock()

			for _, s := range sessScratch {
				if s.notifiedErr.Load() {
					continue
				}
				if r.checkSession(s) {
					if s.notifiedErr.CompareAndSwap(false, true) {
						select {
						case s.ch <- reactorEvent{side: reactorSideRedirectErr}:
						default:
						}
					}
				}
			}
			// Release pointers to completed sessions so GC reclaims them after traffic bursts.
			clear(sessScratch)
			if cap(sessScratch) > 256 && len(sessScratch)*4 < cap(sessScratch) {
				sessScratch = nil
			}
		}
	}
}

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
	reactor   *sockmapReactor
}

// NewSockmapEngine loads the embedded UAPI-only BPF objects with default map
// capacities (4,096 entries = 2,048 simultaneous pairs) and attaches the
// SK_SKB stream verdict program to sock_hash.
func NewSockmapEngine(collector *metrics.Collector) (*SockmapEngine, error) {
	return NewSockmapEngineWithCapacity(collector, 0)
}

func sockmapMapEntriesForSessions(maxSessions int) uint32 {
	const (
		minEntries = 4096
		maxEntries = 65536
	)
	if maxSessions <= 0 {
		return minEntries
	}
	want := uint64(maxSessions) * 2
	if want <= minEntries {
		return minEntries
	}
	if want >= maxEntries {
		return maxEntries
	}
	// Round up to power of two for optimal hash-table load factor.
	p := uint32(minEntries)
	for uint64(p) < want && p < maxEntries {
		p <<= 1
	}
	return p
}

// NewSockmapEngineWithCapacity loads the embedded BPF objects, scaling SockHash,
// PeerMap, and MetaMap capacities to accommodate maxSessions (clamped to [4096, 65536]).
func NewSockmapEngineWithCapacity(collector *metrics.Collector, maxSessions int) (*SockmapEngine, error) {
	// Best-effort memlock lift for pre-5.11 kernels; ignored on Linux 5.11+ cgroup-accounted BPF.
	_ = rlimit.RemoveMemlock()

	spec, err := loadBpf()
	if err != nil {
		return nil, fmt.Errorf("load sockmap BPF spec: %w", err)
	}
	entries := sockmapMapEntriesForSessions(maxSessions)
	for _, mapName := range []string{"sock_hash", "peer_map", "meta_map"} {
		if m, ok := spec.Maps[mapName]; ok && m.MaxEntries < entries {
			m.MaxEntries = entries
		}
	}

	var objs bpfObjects
	if err := spec.LoadAndAssign(&objs, nil); err != nil {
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

	eng := &SockmapEngine{
		objs:      objs,
		collector: collector,
		fallback:  NewSpliceEngine(collector),
	}
	reactor, err := newSockmapReactor(eng)
	if err != nil {
		_ = link.RawDetachProgram(link.RawDetachProgramOptions{
			Target:  objs.SockHash.FD(),
			Program: objs.CacSockmapVerdict,
			Attach:  ebpf.AttachSkSKBStreamVerdict,
		})
		_ = objs.Close()
		return nil, fmt.Errorf("init shared sockmap epoll reactor: %w", err)
	}
	eng.reactor = reactor
	return eng, nil
}

func (e *SockmapEngine) Mode() Mode { return ModeSockmap }

func (e *SockmapEngine) Close() error {
	if e.reactor != nil {
		e.reactor.close()
	}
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
	wroteClient := false
	wroteUpstream := false
	if len(trailingFromUpstream) > 0 {
		n, err := writeAllTCP(client, trailingFromUpstream)
		if e.collector != nil && n > 0 {
			e.collector.BytesSplice.Add(uint64(n))
		}
		if err != nil {
			return err
		}
		if n > 0 {
			wroteClient = true
		}
	}

	// Step 2: Bounded pre-attach drain for early client bytes (e.g. TLS ClientHello
	// arriving while SOCKS5 handshake was in flight) and any already-buffered server bytes.
	cEOF, cDrained, err := e.preDrainOneWay(client, upstream)
	if err != nil {
		return err
	}
	if cDrained > 0 {
		wroteUpstream = true
	}
	if cEOF {
		stopPre()
		_ = upstream.CloseWrite()
		return spliceOneWayOnly(ctx, client, upstream, e.collector)
	}
	uEOF, uDrained, err := e.preDrainOneWay(upstream, client)
	if err != nil {
		return err
	}
	if uDrained > 0 {
		wroteClient = true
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

	// Steps 3-4 (batched): In ONE SyscallConn().Control() per socket, verify
	// sk_receive_queue is empty (TIOCINQ==0), fetch kernel-unique 64-bit SO_COOKIE,
	// snapshot TCP_INFO.Bytes_received (for instant half-close Phase A exit), and
	// capture the stable outbound baseline (TCP_INFO.Bytes_acked + TIOCOUTQ).
	cSnap, err := inspectAttachSocket(client, wroteClient)
	if err != nil {
		return e.fallbackWithErr(ctx, client, upstream)
	}
	if cSnap.queued > 0 {
		if e.collector != nil {
			e.collector.SockmapFallbackPreQ.Add(1)
		}
		return e.fallback.Relay(ctx, client, upstream, nil)
	}
	uSnap, err := inspectAttachSocket(upstream, wroteUpstream)
	if err != nil {
		return e.fallbackWithErr(ctx, client, upstream)
	}
	if uSnap.queued > 0 {
		if e.collector != nil {
			e.collector.SockmapFallbackPreQ.Add(1)
		}
		return e.fallback.Relay(ctx, client, upstream, nil)
	}
	cCookie, uCookie := cSnap.cookie, uSnap.cookie
	cBaseTarget, uBaseTarget := cSnap.outBaseline, uSnap.outBaseline
	cRecvBase, uRecvBase := cSnap.bytesReceived, uSnap.bytesReceived
	if cCookie == 0 || uCookie == 0 {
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

	// Step 7: Shared epoll reactor monitor for EOF (EPOLLRDHUP), error/RST (EPOLLERR/EPOLLHUP),
	// and bounded redirect-error fallback detection.
	return e.waitEpollAndFinish(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, cRecvBase, uRecvBase)
}

func (e *SockmapEngine) fallbackWithErr(ctx context.Context, client, upstream *net.TCPConn) error {
	if e.collector != nil {
		e.collector.SockmapFallbackErr.Add(1)
	}
	return e.fallback.Relay(ctx, client, upstream, nil)
}

func (e *SockmapEngine) preDrainOneWay(src, dst *net.TCPConn) (eof bool, drained int64, err error) {
	const maxDrainIters = 4
	deadline := time.Now().Add(50 * time.Millisecond)
	var bufPtr *[]byte
	defer func() {
		if bufPtr != nil {
			preDrainBufPool.Put(bufPtr)
		}
	}()

	for iter := 0; iter < maxDrainIters; iter++ {
		n, ferr := tcpFionread(src)
		if ferr != nil || n <= 0 {
			return false, drained, nil
		}
		remainingBudget := int64(maxPreDrainBytes) - drained
		if remainingBudget <= 0 || int64(n) > remainingBudget {
			// Leave large pre-queued floods to C1 splice fallback.
			return false, drained, nil
		}
		if bufPtr == nil {
			bufPtr = preDrainBufPool.Get().(*[]byte)
		}
		buf := (*bufPtr)[:n]

		rem := time.Until(deadline)
		if rem <= 0 {
			return false, drained, nil
		}
		_ = src.SetReadDeadline(time.Now().Add(rem))
		nr, rErr := src.Read(buf)
		_ = src.SetReadDeadline(time.Time{})
		if nr > 0 {
			nw, wErr := writeAllTCP(dst, buf[:nr])
			if e.collector != nil && nw > 0 {
				e.collector.BytesSplice.Add(uint64(nw))
			}
			drained += nw
			if wErr != nil {
				return false, drained, wErr
			}
		}
		if rErr != nil {
			if errors.Is(rErr, io.EOF) {
				return true, drained, nil
			}
			var ne net.Error
			if errors.As(rErr, &ne) && ne.Timeout() {
				return false, drained, nil
			}
			return false, drained, rErr
		}
		if nr == 0 {
			return false, drained, nil
		}
	}
	return false, drained, nil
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

func (e *SockmapEngine) readGlobalFallbackStatSum(scratch *[]uint64) (uint64, bool) {
	if e == nil || e.objs.StatsMap == nil {
		return 0, false
	}
	if len(*scratch) == 0 {
		nCPU, err := ebpf.PossibleCPU()
		if err != nil || nCPU <= 0 {
			return 0, false
		}
		*scratch = make([]uint64, nCPU)
	}
	var total uint64
	for _, key := range [2]uint32{bpfStatNoPeer, bpfStatRedirectErr} {
		k := key
		if err := e.objs.StatsMap.Lookup(&k, *scratch); err != nil {
			return 0, false
		}
		for _, v := range *scratch {
			total += v
		}
	}
	return total, true
}

func (e *SockmapEngine) hasSKPassOrRedirectErr(cCookie, uCookie uint64, checkClient, checkUpstream bool) bool {
	if e == nil || e.objs.MetaMap == nil {
		return false
	}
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
		if err := e.waitDirectionDrain(handoffCtx, src, dst, srcCookie, dstBaseTarget, 0, false); err != nil {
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
	errCh := make(chan error, 1)
	go func() {
		err := dir1()
		if err != nil {
			cancelHandoff()
		}
		errCh <- err
	}()
	err2 := dir2()
	if err2 != nil {
		cancelHandoff()
	}
	err1 := <-errCh
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if err1 != nil {
		return err1
	}
	return err2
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
	cRecvBase, uRecvBase uint64,
) error {
	detached := false
	defer func() {
		if !detached {
			e.collectAndDetach(cCookie, uCookie)
		}
	}()

	sess, cID, uID, err := e.reactor.registerSession(client, upstream, cCookie, uCookie)
	if err != nil {
		detached = true
		if e.collector != nil {
			e.collector.SockmapFallbackErr.Add(1)
		}
		return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, false, false)
	}
	defer func() {
		e.reactor.unregisterSession(sess, cID, uID, client, upstream)
	}()

	var (
		clientEOF   bool
		upstreamEOF bool
	)

	for !clientEOF || !upstreamEOF {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-e.reactor.done:
			// Shared reactor terminated (fatal epoll error or engine close): never strand
			// attached sockets; hand off cleanly while attached to drain any queued bytes.
			detached = true
			if e.collector != nil {
				e.collector.SockmapFallbackErr.Add(1)
			}
			return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, clientEOF, upstreamEOF)
		case ev := <-sess.ch:
			switch ev.side {
			case reactorSideRedirectErr:
				detached = true
				if e.collector != nil {
					e.collector.SockmapFallbackErr.Add(1)
				}
				return e.handoffToCopyWhileAttached(ctx, client, upstream, cCookie, uCookie, cBaseTarget, uBaseTarget, clientEOF, upstreamEOF)

			case reactorSideClient:
				if clientEOF {
					continue
				}
				done, rErr := e.handleSideEvent(ctx, ev.events, client, upstream, cCookie, uCookie, uBaseTarget, cRecvBase, &clientEOF, &detached)
				if clientEOF {
					sess.clientEOF.Store(true)
					e.reactor.unregisterSide(cID, client)
					cID = 0
				}
				if done {
					return rErr
				}

			case reactorSideUpstream:
				if upstreamEOF {
					continue
				}
				done, rErr := e.handleSideEvent(ctx, ev.events, upstream, client, uCookie, cCookie, cBaseTarget, uRecvBase, &upstreamEOF, &detached)
				if upstreamEOF {
					sess.upstreamEOF.Store(true)
					e.reactor.unregisterSide(uID, upstream)
					uID = 0
				}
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
	evMask uint32,
	src, dst *net.TCPConn,
	srcCookie, dstCookie uint64,
	dstBaseTarget uint64,
	srcRecvBase uint64,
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
	//    - EPOLLONESHOT already disarmed src in the shared epoll reactor.
	//    - Delete ONLY peer_map[srcCookie] (src will never receive more data) while
	//      keeping BOTH sockets in sock_hash and peer_map[dstCookie] intact so
	//      dst->src continues at full kernel speed with zero psock zap!
	//    - Wait until src->dst psock egress has completely flushed into dst's write queue
	//      (TCP_INFO.Bytes_acked + TIOCOUTQ >= dstBaseTarget + meta[srcCookie].RedirectedBytes).
	//    - If any SK_PASS bytes remained unread on src before FIN, flush them to dst
	//      before propagating FIN via dst.CloseWrite().
	if evMask&unix.EPOLLRDHUP != 0 {
		// Delete peer_map[srcCookie] BEFORE draining so no new skbs can be redirected
		// after Phase A snapshots RedirectedBytes; dst->src remains intact in peer_map[dstCookie].
		_ = e.objs.PeerMap.Delete(&srcCookie)
		if err := e.waitDirectionDrain(ctx, src, dst, srcCookie, dstBaseTarget, srcRecvBase, true); err != nil {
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
	srcRecvBase uint64,
	isHalfClose bool,
) error {
	// Phase A fast-exit on clean half-close (EPOLLRDHUP):
	// tcp_fin() has already processed every payload segment into TCP_INFO.Bytes_received
	// in strict TCP order. When FIONREAD==0 and MetaMap.RedirectedBytes already equals
	// (Bytes_received - srcRecvBase) with zero SK_PASS/redirect errors, every received
	// byte has completed cac_sockmap_verdict, avoiding the 2-15ms quiesce sleep entirely.
	var srcMeta bpfSockMeta
	needPhaseA := true
	if isHalfClose {
		if err := e.objs.MetaMap.Lookup(&srcCookie, &srcMeta); err == nil &&
			srcMeta.SkPassCount == 0 && srcMeta.RedirectErrors == 0 {
			if queued, recvNow, rerr := tcpFionreadAndBytesReceived(src); rerr == nil &&
				queued == 0 && recvNow >= srcRecvBase && srcMeta.RedirectedBytes == recvNow-srcRecvBase {
				needPhaseA = false
			}
		}
	}

	// Phase A fallback: Let any final segments in src's sk_receive_queue and any in-flight
	// BPF verdict invocations complete before snapshotting RedirectedBytes.
	if needPhaseA {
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
		_ = e.objs.MetaMap.Lookup(&srcCookie, &srcMeta)
	}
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
	var timer *time.Timer
	defer func() {
		if timer != nil {
			timer.Stop()
		}
	}()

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
		if timer == nil {
			timer = time.NewTimer(sleepDur)
		} else {
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
			timer.Reset(sleepDur)
		}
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

type attachSocketSnap struct {
	queued        int
	cookie        uint64
	outBaseline   uint64
	bytesReceived uint64
}

// inspectAttachSocket batches TIOCINQ, SO_COOKIE, TCP_INFO (Bytes_acked + Bytes_received),
// and TIOCOUTQ into a single SyscallConn().Control() acquisition per socket.
func inspectAttachSocket(conn *net.TCPConn, hasWritten bool) (attachSocketSnap, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return attachSocketSnap{}, err
	}
	var (
		snap  attachSocketSnap
		opErr error
	)
	if err := raw.Control(func(fd uintptr) {
		q, qerr := unix.IoctlGetInt(int(fd), unix.TIOCINQ)
		if qerr != nil {
			opErr = qerr
			return
		}
		snap.queued = q
		if q > 0 {
			return
		}

		var cookie uint64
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
			return
		}
		snap.cookie = cookie

		info1, gerr := unix.GetsockoptTCPInfo(int(fd), unix.IPPROTO_TCP, unix.TCP_INFO)
		if gerr != nil {
			opErr = gerr
			return
		}
		snap.bytesReceived = info1.Bytes_received

		outq, oerr := unix.IoctlGetInt(int(fd), unix.TIOCOUTQ)
		if oerr != nil {
			opErr = oerr
			return
		}
		if outq < 0 {
			outq = 0
		}

		// When nothing was written and TIOCOUTQ == 0, Bytes_acked cannot advance concurrently.
		if !hasWritten && outq == 0 {
			snap.outBaseline = info1.Bytes_acked
			return
		}

		// Seqlock verification when outbound data may be in-flight.
		acked1 := info1.Bytes_acked
		for attempt := 0; attempt < 8; attempt++ {
			info2, gerr2 := unix.GetsockoptTCPInfo(int(fd), unix.IPPROTO_TCP, unix.TCP_INFO)
			if gerr2 != nil {
				opErr = gerr2
				return
			}
			if acked1 == info2.Bytes_acked {
				snap.bytesReceived = info2.Bytes_received
				snap.outBaseline = acked1 + uint64(outq)
				return
			}
			time.Sleep(50 * time.Microsecond)
			acked1 = info2.Bytes_acked
			outq, oerr = unix.IoctlGetInt(int(fd), unix.TIOCOUTQ)
			if oerr != nil {
				opErr = oerr
				return
			}
			if outq < 0 {
				outq = 0
			}
		}
		opErr = errTCPBaselineUnstable
	}); err != nil {
		return attachSocketSnap{}, err
	}
	return snap, opErr
}

func tcpFionreadAndBytesReceived(conn *net.TCPConn) (queued int, bytesRecv uint64, err error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, 0, err
	}
	var opErr error
	if err := raw.Control(func(fd uintptr) {
		q, qerr := unix.IoctlGetInt(int(fd), unix.TIOCINQ)
		if qerr != nil {
			opErr = qerr
			return
		}
		info, gerr := unix.GetsockoptTCPInfo(int(fd), unix.IPPROTO_TCP, unix.TCP_INFO)
		if gerr != nil {
			opErr = gerr
			return
		}
		queued = q
		bytesRecv = info.Bytes_received
	}); err != nil {
		return 0, 0, err
	}
	return queued, bytesRecv, opErr
}

func tcpHasReadableData(conn *net.TCPConn) (bool, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return false, err
	}
	var (
		hasData bool
		opErr   error
	)
	if err := raw.Control(func(fd uintptr) {
		if n, ierr := unix.IoctlGetInt(int(fd), unix.TIOCINQ); ierr == nil && n > 0 {
			hasData = true
			return
		}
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
