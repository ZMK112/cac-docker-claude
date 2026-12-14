package relay

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"fmt"
	"io"
	"net"
	"sync"
	"testing"
	"time"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/metrics"
)

// tcpPair creates two connected local *net.TCPConn pairs:
// clientApp <-> proxyClient and proxyUpstream <-> serverApp.
func tcpPair(t *testing.T) (clientApp, proxyClient, proxyUpstream, serverApp *net.TCPConn) {
	t.Helper()
	makePair := func() (*net.TCPConn, *net.TCPConn) {
		ln, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			t.Fatalf("ListenTCP: %v", err)
		}
		defer ln.Close()

		var (
			srv *net.TCPConn
			errA error
			wg  sync.WaitGroup
		)
		wg.Add(1)
		go func() {
			defer wg.Done()
			srv, errA = ln.AcceptTCP()
		}()

		cli, err := net.DialTCP("tcp4", nil, ln.Addr().(*net.TCPAddr))
		if err != nil {
			t.Fatalf("DialTCP: %v", err)
		}
		wg.Wait()
		if errA != nil {
			_ = cli.Close()
			t.Fatalf("AcceptTCP: %v", errA)
		}
		_ = cli.SetNoDelay(true)
		_ = srv.SetNoDelay(true)
		return cli, srv
	}
	cApp, pCli := makePair()
	pUp, sApp := makePair()
	t.Cleanup(func() {
		_ = cApp.Close()
		_ = pCli.Close()
		_ = pUp.Close()
		_ = sApp.Close()
	})
	return cApp, pCli, pUp, sApp
}

func availableEngines(t *testing.T) []struct {
	name string
	make func(c *metrics.Collector) (Engine, bool)
} {
	return []struct {
		name string
		make func(c *metrics.Collector) (Engine, bool)
	}{
		{
			name: "copy",
			make: func(c *metrics.Collector) (Engine, bool) {
				return NewCopyEngine(c), true
			},
		},
		{
			name: "splice",
			make: func(c *metrics.Collector) (Engine, bool) {
				return NewSpliceEngine(c), true
			},
		},
		{
			name: "sockmap",
			make: func(c *metrics.Collector) (Engine, bool) {
				eng, err := NewSockmapEngine(c)
				if err != nil {
					t.Logf("skipping real-kernel sockmap subtest (requires Linux >=5.13 + CAP_BPF): %v", err)
					return nil, false
				}
				return eng, true
			},
		},
	}
}

func randomPayload(t *testing.T, size int) []byte {
	t.Helper()
	b := make([]byte, size)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return b
}

func TestRelaySimultaneousBidirectionalBulk(t *testing.T) {
	c2s := randomPayload(t, 1<<20) // 1 MiB
	s2c := randomPayload(t, 1<<20) // 1 MiB
	wantC2S := sha256.Sum256(c2s)
	wantS2C := sha256.Sum256(s2c)

	for _, tc := range availableEngines(t) {
		t.Run(tc.name, func(t *testing.T) {
			col := metrics.NewCollector(tc.name, tc.name, "", 64)
			eng, ok := tc.make(col)
			if !ok {
				t.Skip("sockmap unavailable in current environment")
			}
			defer eng.Close()

			cApp, pCli, pUp, sApp := tcpPair(t)
			ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
			defer cancel()

			relayDone := make(chan error, 1)
			go func() {
				relayDone <- eng.Relay(ctx, pCli, pUp, nil)
			}()

			// Wait briefly so sockmap finishes attaching before streaming bulk data,
			// proving kernel redirect handles simultaneous bidirectional load.
			time.Sleep(10 * time.Millisecond)

			var wg sync.WaitGroup
			var gotC2S, gotS2C [32]byte
			var nC2S, nS2C int64
			var errC, errS error

			wg.Add(4)
			go func() {
				defer wg.Done()
				_, _ = io.Copy(cApp, bytes.NewReader(c2s))
				_ = cApp.CloseWrite()
			}()
			go func() {
				defer wg.Done()
				_, _ = io.Copy(sApp, bytes.NewReader(s2c))
				_ = sApp.CloseWrite()
			}()
			go func() {
				defer wg.Done()
				h := sha256.New()
				nC2S, errS = io.Copy(h, sApp)
				copy(gotC2S[:], h.Sum(nil))
			}()
			go func() {
				defer wg.Done()
				h := sha256.New()
				nS2C, errC = io.Copy(h, cApp)
				copy(gotS2C[:], h.Sum(nil))
			}()

			wgDone := make(chan struct{})
			go func() {
				wg.Wait()
				close(wgDone)
			}()

			var relayErr error
			select {
			case relayErr = <-relayDone:
				if relayErr != nil {
					_ = pCli.Close()
					_ = pUp.Close()
					<-wgDone
					t.Fatalf("Relay returned error: %v", relayErr)
				}
				select {
				case <-wgDone:
				case <-ctx.Done():
					_ = pCli.Close()
					_ = pUp.Close()
					<-wgDone
					t.Fatalf("endpoints hung after Relay returned nil (c2s=%d/%d s2c=%d/%d snap=%+v)", nC2S, len(c2s), nS2C, len(s2c), col.Snapshot())
				}
			case <-wgDone:
				if err := <-relayDone; err != nil {
					t.Fatalf("Relay returned error: %v", err)
				}
			}
			if errS != nil || errC != nil {
				t.Fatalf("endpoint read error: server=%v client=%v", errS, errC)
			}
			if gotC2S != wantC2S {
				t.Fatalf("client->server SHA-256 mismatch (got %d bytes, want %d; snap=%+v)", nC2S, len(c2s), col.Snapshot())
			}
			if gotS2C != wantS2C {
				t.Fatalf("server->client SHA-256 mismatch (got %d bytes, want %d; snap=%+v)", nS2C, len(s2c), col.Snapshot())
			}

			if tc.name == "sockmap" {
				snap := col.Snapshot()
				if snap.SockmapAttached == 0 {
					t.Fatalf("expected sockmap to attach, got snapshot=%+v", snap)
				}
				if snap.BytesSockmap == 0 {
					t.Fatalf("expected kernel sockmap redirected bytes > 0, got snapshot=%+v", snap)
				}
				if snap.SockmapRedirectErr != 0 {
					t.Fatalf("unexpected sockmap redirect errors: %+v", snap)
				}
			}
		})
	}
}

func TestRelayEarlyClientPreArrivalAndCoalescedBanner(t *testing.T) {
	earlyClientHello := []byte("TLS-CLIENT-HELLO-PRE-ARRIVED-BEFORE-ATTACH")
	coalescedBanner := []byte("SERVER-WELCOME-COALESCED-WITH-SOCKS-REPLY\n")
	followUpReq := []byte("GET /v1/models HTTP/1.1\r\nHost: api.example\r\n\r\n")
	followUpResp := []byte("HTTP/1.1 401 Unauthorized\r\nContent-Length: 2\r\n\r\nOK")

	for _, tc := range availableEngines(t) {
		t.Run(tc.name, func(t *testing.T) {
			col := metrics.NewCollector(tc.name, tc.name, "", 64)
			eng, ok := tc.make(col)
			if !ok {
				t.Skip("sockmap unavailable in current environment")
			}
			defer eng.Close()

			cApp, pCli, pUp, sApp := tcpPair(t)

			// Client sends ClientHello BEFORE relay even starts (sits in pCli's sk_receive_queue!).
			if _, err := cApp.Write(earlyClientHello); err != nil {
				t.Fatal(err)
			}
			time.Sleep(15 * time.Millisecond)

			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()

			relayDone := make(chan error, 1)
			go func() {
				relayDone <- eng.Relay(ctx, pCli, pUp, coalescedBanner)
			}()

			// Server MUST receive earlyClientHello without deadlocking!
			gotHello := make([]byte, len(earlyClientHello))
			_ = sApp.SetReadDeadline(time.Now().Add(3 * time.Second))
			if _, err := io.ReadFull(sApp, gotHello); err != nil {
				t.Fatalf("server timed out reading pre-arrived ClientHello (deadlock!): %v", err)
			}
			if !bytes.Equal(gotHello, earlyClientHello) {
				t.Fatalf("got hello %q, want %q", gotHello, earlyClientHello)
			}

			// Client MUST receive coalescedBanner first, in exact order!
			gotBanner := make([]byte, len(coalescedBanner))
			_ = cApp.SetReadDeadline(time.Now().Add(3 * time.Second))
			if _, err := io.ReadFull(cApp, gotBanner); err != nil {
				t.Fatalf("client reading coalesced banner: %v", err)
			}
			if !bytes.Equal(gotBanner, coalescedBanner) {
				t.Fatalf("got banner %q, want %q", gotBanner, coalescedBanner)
			}

			// Subsequent exchange after attach
			if _, err := cApp.Write(followUpReq); err != nil {
				t.Fatal(err)
			}
			gotReq := make([]byte, len(followUpReq))
			if _, err := io.ReadFull(sApp, gotReq); err != nil {
				t.Fatalf("server reading follow-up request: %v", err)
			}
			if !bytes.Equal(gotReq, followUpReq) {
				t.Fatalf("got req %q, want %q", gotReq, followUpReq)
			}

			if _, err := sApp.Write(followUpResp); err != nil {
				t.Fatal(err)
			}
			_ = sApp.CloseWrite()
			_ = cApp.CloseWrite()

			gotResp, err := io.ReadAll(cApp)
			if err != nil {
				t.Fatalf("client reading response: %v", err)
			}
			if !bytes.Equal(gotResp, followUpResp) {
				t.Fatalf("got resp %q, want %q", gotResp, followUpResp)
			}

			if err := <-relayDone; err != nil {
				t.Fatalf("Relay error: %v", err)
			}
		})
	}
}

func TestRelayHalfCloseShutWRDelayedReplyIntegrity(t *testing.T) {
	reqPayload := randomPayload(t, 256*1024)
	respPayload := randomPayload(t, 256*1024)
	wantReqHash := sha256.Sum256(reqPayload)
	wantRespHash := sha256.Sum256(respPayload)

	for _, tc := range availableEngines(t) {
		t.Run(tc.name, func(t *testing.T) {
			col := metrics.NewCollector(tc.name, tc.name, "", 64)
			eng, ok := tc.make(col)
			if !ok {
				t.Skip("sockmap unavailable in current environment")
			}
			defer eng.Close()

			// Run 10 iterations to stress psock backlog flush timing before SHUT_WR.
			for iter := 0; iter < 10; iter++ {
				cApp, pCli, pUp, sApp := tcpPair(t)
				ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)

				relayDone := make(chan error, 1)
				go func() {
					relayDone <- eng.Relay(ctx, pCli, pUp, nil)
				}()

				// Ensure attached before sending half-close stream.
				time.Sleep(5 * time.Millisecond)

				serverErr := make(chan error, 1)
				go func() {
					defer sApp.CloseWrite()
					// Read all request bytes until client's TCP FIN propagates cleanly.
					got, err := io.ReadAll(sApp)
					if err != nil {
						serverErr <- err
						return
					}
					if sha256.Sum256(got) != wantReqHash {
						serverErr <- fmt.Errorf("request mismatch: got %d bytes, want %d", len(got), len(reqPayload))
						return
					}
					// Delay reply after observing FIN (tests true half-close survival!).
					time.Sleep(25 * time.Millisecond)
					if _, err := io.Copy(sApp, bytes.NewReader(respPayload)); err != nil {
						serverErr <- err
						return
					}
					serverErr <- nil
				}()

				if _, err := io.Copy(cApp, bytes.NewReader(reqPayload)); err != nil {
					cancel()
					t.Fatalf("iter %d client write: %v", iter, err)
				}
				// Immediately signal FIN on client write side.
				if err := cApp.CloseWrite(); err != nil {
					cancel()
					t.Fatalf("iter %d client CloseWrite: %v", iter, err)
				}

				_ = cApp.SetReadDeadline(time.Now().Add(2 * time.Second))
				gotResp, err := io.ReadAll(cApp)
				if err != nil {
					cancel()
					var sErr, rErr error
					select { case sErr = <-serverErr: default: }
					select { case rErr = <-relayDone: default: }
					t.Fatalf("iter %d client ReadAll (got %d bytes): %v | serverErr=%v | relayErr=%v | snap=%+v",
						iter, len(gotResp), err, sErr, rErr, col.Snapshot())
				}
				if sha256.Sum256(gotResp) != wantRespHash {
					cancel()
					t.Fatalf("iter %d response payload mismatch (got %d bytes, want %d)", iter, len(gotResp), len(respPayload))
				}
				if err := <-serverErr; err != nil {
					cancel()
					t.Fatalf("iter %d server error (possible tail-byte loss before FIN): %v", iter, err)
				}
				if err := <-relayDone; err != nil {
					cancel()
					t.Fatalf("iter %d relay error: %v", iter, err)
				}
				cancel()
			}
		})
	}
}

func TestRelaySlowReaderBackpressureZeroDrop(t *testing.T) {
	payload := randomPayload(t, 1<<20) // 1 MiB
	wantHash := sha256.Sum256(payload)

	for _, tc := range availableEngines(t) {
		t.Run(tc.name, func(t *testing.T) {
			col := metrics.NewCollector(tc.name, tc.name, "", 64)
			eng, ok := tc.make(col)
			if !ok {
				t.Skip("sockmap unavailable in current environment")
			}
			defer eng.Close()

			cApp, pCli, pUp, sApp := tcpPair(t)
			// Shrink socket buffers (at >=1 loopback MSS so Linux doesn't hit RFC 1122 SWS 200ms stalls)
			// to force real TCP backpressure across the 1 MiB transfer.
			_ = sApp.SetReadBuffer(64 * 1024)
			_ = pUp.SetWriteBuffer(64 * 1024)

			ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
			defer cancel()

			relayDone := make(chan error, 1)
			go func() {
				relayDone <- eng.Relay(ctx, pCli, pUp, nil)
			}()
			time.Sleep(10 * time.Millisecond)

			go func() {
				_, _ = io.Copy(cApp, bytes.NewReader(payload))
				_ = cApp.CloseWrite()
			}()

			// Deliberately slow consumer reading 8 KiB chunks with pauses.
			h := sha256.New()
			buf := make([]byte, 8192)
			var total int
			for {
				n, err := sApp.Read(buf)
				if n > 0 {
					h.Write(buf[:n])
					total += n
					if total%(64*1024) == 0 {
						time.Sleep(5 * time.Millisecond)
					}
				}
				if err == io.EOF {
					break
				}
				if err != nil {
					t.Fatalf("slow reader error: %v", err)
				}
			}
			_ = sApp.CloseWrite()

			if total != len(payload) {
				t.Fatalf("byte count mismatch under backpressure: got %d, want %d", total, len(payload))
			}
			var gotHash [32]byte
			copy(gotHash[:], h.Sum(nil))
			if gotHash != wantHash {
				t.Fatalf("SHA-256 mismatch under slow-reader backpressure")
			}
			if err := <-relayDone; err != nil {
				t.Fatalf("Relay error: %v", err)
			}
		})
	}
}

func TestRelayRSTAndRapidFDReuse(t *testing.T) {
	for _, tc := range availableEngines(t) {
		t.Run(tc.name, func(t *testing.T) {
			col := metrics.NewCollector(tc.name, tc.name, "", 64)
			eng, ok := tc.make(col)
			if !ok {
				t.Skip("sockmap unavailable in current environment")
			}
			defer eng.Close()

			// 1. Abrupt RST must tear down promptly without hanging.
			{
				cApp, pCli, pUp, sApp := tcpPair(t)
				ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
				relayDone := make(chan error, 1)
				go func() {
					relayDone <- eng.Relay(ctx, pCli, pUp, nil)
				}()
				time.Sleep(10 * time.Millisecond)
				_ = cApp.SetLinger(0)
				_ = cApp.Close()
				_ = sApp.SetLinger(0)
				_ = sApp.Close()

				select {
				case <-relayDone:
				case <-time.After(3 * time.Second):
					cancel()
					t.Fatal("Relay hung after peer RST")
				}
				cancel()
			}

			// 1b. One-sided RST while the opposite peer stays open and idle must still
			// tear down promptly without leaking goroutines or session slots.
			{
				cApp, pCli, pUp, sApp := tcpPair(t)
				ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
				relayDone := make(chan error, 1)
				go func() {
					relayDone <- eng.Relay(ctx, pCli, pUp, nil)
				}()
				time.Sleep(10 * time.Millisecond)
				// Trigger an abrupt RST on the client side ONLY; keep sApp open/idle.
				_, _ = cApp.Write([]byte("half-boom"))
				_ = cApp.SetLinger(0)
				_ = cApp.Close()

				select {
				case <-relayDone:
				case <-time.After(3 * time.Second):
					cancel()
					_ = sApp.Close()
					t.Fatal("Relay leaked/hung after one-sided client RST while upstream stayed open")
				}
				_ = sApp.Close()
				cancel()
			}

			// 2. Rapid sequential/concurrent FD reuse (50 short sessions).
			var wg sync.WaitGroup
			for i := 0; i < 50; i++ {
				wg.Add(1)
				go func(idx int) {
					defer wg.Done()
					cApp, pCli, pUp, sApp := tcpPair(t)
					ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
					defer cancel()

					done := make(chan error, 1)
					go func() { done <- eng.Relay(ctx, pCli, pUp, nil) }()

					msg := []byte("ping-reuse")
					_, _ = cApp.Write(msg)
					_ = cApp.CloseWrite()

					got, err := io.ReadAll(sApp)
					if err != nil || !bytes.Equal(got, msg) {
						t.Errorf("reuse %d c->s got %q err=%v", idx, got, err)
						return
					}
					_, _ = sApp.Write([]byte("pong-reuse"))
					_ = sApp.CloseWrite()

					got2, err := io.ReadAll(cApp)
					if err != nil || !bytes.Equal(got2, []byte("pong-reuse")) {
						t.Errorf("reuse %d s->c got %q err=%v", idx, got2, err)
						return
					}
					<-done
				}(i)
			}
			wg.Wait()
		})
	}
}

func benchmarkRelayEngine(b *testing.B, eng Engine) {
	const chunkBytes = 256 * 1024
	payload := make([]byte, chunkBytes)
	for i := range payload {
		payload[i] = byte(i)
	}
	b.SetBytes(chunkBytes * 2)
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		ln1, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			b.Fatal(err)
		}
		ln2, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
		if err != nil {
			_ = ln1.Close()
			b.Fatal(err)
		}
		var (
			pCli, pUp *net.TCPConn
			err1, err2 error
			wgAccept  sync.WaitGroup
		)
		wgAccept.Add(2)
		go func() { defer wgAccept.Done(); pCli, err1 = ln1.AcceptTCP() }()
		go func() { defer wgAccept.Done(); pUp, err2 = ln2.AcceptTCP() }()
		cApp, errC := net.DialTCP("tcp4", nil, ln1.Addr().(*net.TCPAddr))
		sApp, errS := net.DialTCP("tcp4", nil, ln2.Addr().(*net.TCPAddr))
		wgAccept.Wait()
		_ = ln1.Close()
		_ = ln2.Close()
		if errC != nil || errS != nil || err1 != nil || err2 != nil {
			b.Fatalf("pair setup failed: %v %v %v %v", errC, errS, err1, err2)
		}

		ctx := context.Background()
		relayDone := make(chan error, 1)
		go func() { relayDone <- eng.Relay(ctx, pCli, pUp, nil) }()

		var wg sync.WaitGroup
		wg.Add(4)
		go func() { defer wg.Done(); _, _ = io.Copy(cApp, bytes.NewReader(payload)); _ = cApp.CloseWrite() }()
		go func() { defer wg.Done(); _, _ = io.Copy(sApp, bytes.NewReader(payload)); _ = sApp.CloseWrite() }()
		go func() { defer wg.Done(); _, _ = io.Copy(io.Discard, sApp) }()
		go func() { defer wg.Done(); _, _ = io.Copy(io.Discard, cApp) }()
		wg.Wait()
		if rErr := <-relayDone; rErr != nil {
			b.Fatal(rErr)
		}
		_ = cApp.Close()
		_ = pCli.Close()
		_ = pUp.Close()
		_ = sApp.Close()
	}
}

func BenchmarkRelayCopy(b *testing.B) {
	col := metrics.NewCollector("copy", "copy", "", 64)
	eng := NewCopyEngine(col)
	defer eng.Close()
	benchmarkRelayEngine(b, eng)
}

func BenchmarkRelaySplice(b *testing.B) {
	col := metrics.NewCollector("splice", "splice", "", 64)
	eng := NewSpliceEngine(col)
	defer eng.Close()
	benchmarkRelayEngine(b, eng)
}
