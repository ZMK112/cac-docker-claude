package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/netip"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/config"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/metrics"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/policy"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/relay"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/socks5"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/tproxy"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/server"
)

// Version is injected at build time via -ldflags "-X main.Version=...".
var Version = "dev"

func main() {
	var (
		showVersion       = flag.Bool("version", false, "print version and exit")
		checkKernel       = flag.Bool("check-kernel", false, "probe Linux eBPF SOCKHASH + SK_SKB support and exit")
		preflightOnly     = flag.Bool("preflight-only", false, "run nftables/ip-rule conflict check and exit")
		listenAddr        = flag.String("listen", "0.0.0.0:12345", "IPv4 listen address")
		interceptMode     = flag.String("intercept", "tproxy", "intercept mode: tproxy, redirect, or direct")
		directTarget      = flag.String("direct-target", "", "fixed IPv4:port target (only with --intercept=direct)")
		modeFlag          = flag.String("mode", "splice", "relay mode: copy (C0), splice (C1), or sockmap (D)")
		fallbackToSplice  = flag.Bool("fallback-to-splice", true, "automatically fall back to splice(2) if sockmap init fails")
		secretsFile       = flag.String("secrets-file", "/run/cac-secrets/net.env", "0600 file containing PROXY_URI")
		secretsFD         = flag.Int("secrets-fd", -1, "optional inherited file descriptor containing PROXY_URI (overrides --secrets-file)")
		allowPrivateCIDRs = flag.String("allow-private-cidrs", "", "comma-separated private IPv4 CIDRs allowed through guard")
		upstreamDNS       = flag.String("dns-server", "", "explicit DNS server (host:port or bare IP defaulting to :53) for resolving upstream proxy hostname")
		outboundMarkFlag  = flag.String("outbound-mark", "0", "optional Linux SO_MARK (e.g. 0x2081) applied to outbound upstream/DNS sockets")
		outboundIface     = flag.String("outbound-interface", "", "optional Linux SO_BINDTODEVICE interface for outbound upstream/DNS sockets")
		maxSessions       = flag.Int("max-sessions", 512, "maximum concurrent active sessions (bounded by RLIMIT_NOFILE)")
		statusFile        = flag.String("status-file", "", "optional path to write JSON runtime status")
		allowCoexist      = flag.Bool("allow-coexist", false, "allow pre-existing table inet sing-box during preflight conflict check")
		fwmarkFlag        = flag.String("fwmark", "0x2080", "fwmark reserved for cac-ebpf conflict check")
		routeTableFlag    = flag.Int("route-table", 2080, "route table reserved for cac-ebpf conflict check")
		skipPreflight     = flag.Bool("skip-preflight", false, "skip nftables/ip-rule preflight check")
	)
	flag.Parse()

	if *showVersion {
		fmt.Printf("cac-ebpf %s\n", Version)
		return
	}

	if *checkKernel {
		res := relay.ProbeKernelSockmap()
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		_ = enc.Encode(res)
		if !res.Supported {
			os.Exit(1)
		}
		return
	}

	logger := log.New(os.Stderr, "[cac-ebpf] ", log.LstdFlags|log.LUTC)

	fwmark64, err := strconv.ParseUint(strings.TrimSpace(*fwmarkFlag), 0, 32)
	if err != nil {
		logger.Fatalf("invalid --fwmark %q: %v", *fwmarkFlag, err)
	}
	outboundMark64, err := strconv.ParseUint(strings.TrimSpace(*outboundMarkFlag), 0, 32)
	if err != nil {
		logger.Fatalf("invalid --outbound-mark %q: %v", *outboundMarkFlag, err)
	}
	normDNS, err := server.NormalizeDNSServer(*upstreamDNS)
	if err != nil {
		logger.Fatalf("%v", err)
	}
	conflictCfg := tproxy.ConflictCheckConfig{
		FWMark:       uint32(fwmark64),
		RouteTable:   *routeTableFlag,
		AllowCoexist: *allowCoexist,
	}

	if *preflightOnly {
		rep, preErr := tproxy.RunPreflightConflictCheck(conflictCfg)
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		_ = enc.Encode(rep)
		if preErr != nil || rep.HasConflicts() {
			os.Exit(1)
		}
		return
	}

	imode, err := tproxy.ParseInterceptMode(*interceptMode)
	if err != nil {
		logger.Fatalf("%v", err)
	}

	if !*skipPreflight && imode != tproxy.InterceptDirect {
		rep, preErr := tproxy.RunPreflightConflictCheck(conflictCfg)
		if preErr != nil {
			logger.Fatalf("preflight routing/nftables check failed (use --skip-preflight only in isolated tests): %v", preErr)
		}
		if rep.HasConflicts() {
			logger.Fatalf("preflight routing/nftables conflict detected: %s", strings.Join(rep.Details, "; "))
		}
	}

	// Load PROXY_URI strictly from controlled FD or 0600 secrets file (never CLI flags or env).
	var rawURI string
	if *secretsFD >= 0 {
		rawURI, err = config.LoadProxyURIFromFD(uintptr(*secretsFD))
	} else {
		rawURI, err = config.LoadProxyURIFromFile(*secretsFile)
	}
	if err != nil {
		logger.Fatalf("load upstream proxy secrets: %v", err)
	}

	upstream, err := config.ParseSOCKS5URI(rawURI)
	if err != nil {
		logger.Fatalf("parse upstream SOCKS5 URI: %v", err)
	}

	reqMode, err := relay.ParseMode(*modeFlag)
	if err != nil {
		logger.Fatalf("%v", err)
	}

	effMax, nofileLimit, err := relay.CheckRLimitNoFileForMode(*maxSessions, reqMode)
	if err != nil {
		logger.Fatalf("FD budget check failed: %v", err)
	}
	if effMax < *maxSessions {
		logger.Printf("capped max-sessions from %d to %d based on RLIMIT_NOFILE=%d (mode=%s)", *maxSessions, effMax, nofileLimit, reqMode)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	// Initialize relay engine once (with optional truthful fallback from sockmap -> splice).
	collector := metrics.NewCollector(string(reqMode), string(reqMode), "", effMax)
	eng, fallbackReason, err := relay.NewEngineWithCapacity(reqMode, collector, *fallbackToSplice, effMax)
	if err != nil {
		logger.Fatalf("init relay engine (%s): %v", reqMode, err)
	}
	defer eng.Close()
	collector.SetModeInfo(string(eng.Mode()), fallbackReason)

	if fallbackReason != "" {
		logger.Printf("mode=%s unavailable (%s); degraded cleanly to mode=%s", reqMode, fallbackReason, eng.Mode())
	}

	// Build mandatory TPROXY target deny-list and anti-loop guard.
	localIPs, err := policy.DiscoverLocalIPv4s()
	if err != nil {
		logger.Fatalf("discover local gateway IPv4 addresses: %v", err)
	}
	localBcasts, err := policy.DiscoverLocalIPv4Broadcasts()
	if err != nil {
		logger.Printf("warning: failed to discover local subnet broadcasts: %v", err)
	}
	upstreamAddrs, err := server.ResolveUpstreamEndpointsWithOutbound(ctx, upstream, normDNS, uint32(outboundMark64), strings.TrimSpace(*outboundIface))
	if err != nil {
		logger.Printf("warning: failed to pre-resolve upstream host %q (%v); anti-loop IP check limited to literal IP", upstream.Host, err)
	}
	allowCIDRs, err := policy.ParseCIDRList(*allowPrivateCIDRs)
	if err != nil {
		logger.Fatalf("invalid --allow-private-cidrs: %v", err)
	}

	var dTarget netip.AddrPort
	if imode == tproxy.InterceptDirect {
		if *directTarget == "" {
			logger.Fatalf("--direct-target is required when --intercept=direct")
		}
		dTarget, err = netip.ParseAddrPort(*directTarget)
		if err != nil {
			logger.Fatalf("invalid --direct-target %q: %v", *directTarget, err)
		}
	}

	ln, err := tproxy.Listen(ctx, tproxy.ListenConfig{
		Address: *listenAddr,
		Mode:    imode,
	})
	if err != nil {
		logger.Fatalf("listen %s (%s): %v", *listenAddr, imode, err)
	}
	defer ln.Close()

	guard := policy.NewGuard(policy.GuardConfig{
		GatewayIPs:        localIPs,
		LocalBroadcasts:   localBcasts,
		UpstreamAddrs:     upstreamAddrs,
		AllowPrivateCIDRs: allowCIDRs,
	})

	srv, err := server.New(server.Options{
		InterceptMode:     imode,
		DirectTarget:      dTarget,
		Upstream:          upstream,
		UpstreamDNS:       normDNS,
		OutboundMark:      uint32(outboundMark64),
		OutboundInterface: strings.TrimSpace(*outboundIface),
		DialTimeout:       5 * time.Second,
		HandshakeTimeout: socks5.HandshakeTimeouts{
			Stage: 3 * time.Second,
			Total: 8 * time.Second,
		},
		MaxSessions: effMax,
		Guard:       guard,
		Engine:      eng,
		Collector:   collector,
		StatusFile:  *statusFile,
		Logger:      logger,
	})
	if err != nil {
		logger.Fatalf("init server: %v", err)
	}

	logger.Printf("listening on %s (intercept=%s, configured_mode=%s, effective_mode=%s, upstream=%s, max_sessions=%d)",
		ln.Addr().String(), imode, reqMode, eng.Mode(), upstream.Redacted(), effMax)

	if err := srv.Serve(ctx, ln); err != nil {
		logger.Fatalf("serve error: %v", err)
	}
	logger.Printf("shutdown cleanly")
}
