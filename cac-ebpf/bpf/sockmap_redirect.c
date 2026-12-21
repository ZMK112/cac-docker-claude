// SPDX-License-Identifier: MIT
// Stable Linux UAPI-only eBPF sockmap stream verdict program for cac-ebpf.
//
// Design constraints (docs/design/SOCKS5_GATEWAY_PERFORMANCE.md §2.4):
//   1. Uses ONLY stable Linux UAPI headers/types (no BTF / vmlinux.h / CO-RE).
//   2. Keys sockets by kernel-assigned 64-bit SO_COOKIE (never reuses across
//      FD recycling and avoids 4-tuple NAT/TPROXY ambiguity).
//   3. NEVER returns SK_DROP on backpressure or redirect failure: on redirect
//      error, atomically deletes the peer mapping so the failing skb and all
//      subsequent skbs return SK_PASS in strict stream order for userspace
//      handling/teardown.
//   4. Tracks per-socket last-redirect timestamp (ns) so userspace half-close
//      logic can observe psock quiescence before issuing shutdown(SHUT_WR).

#include <linux/bpf.h>
#include <linux/types.h>
#include <bpf/bpf_helpers.h>

char __license[] SEC("license") = "Dual MIT/GPL";

enum stat_key {
	STAT_REDIRECT_OK = 0,
	STAT_NO_PEER = 1,
	STAT_REDIRECT_ERR = 2,
	STAT_BYTES_REDIRECTED = 3,
	STAT_MAX = 4,
};

// Socket map keyed by 64-bit kernel SO_COOKIE.
struct {
	__uint(type, BPF_MAP_TYPE_SOCKHASH);
	__uint(max_entries, 4096);
	__type(key, __u64);
	__type(value, __u32);
} sock_hash SEC(".maps");

// Peer lookup table: src_cookie -> dst_cookie.
struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 4096);
	__type(key, __u64);
	__type(value, __u64);
} peer_map SEC(".maps");

// Per-socket metadata updated on redirect (for half-close quiescence & error signaling).
struct sock_meta {
	__u64 last_redirect_ns;
	__u64 redirected_bytes;
	__u32 redirect_errors;
	__u32 sk_pass_count;
};

struct {
	__uint(type, BPF_MAP_TYPE_HASH);
	__uint(max_entries, 4096);
	__type(key, __u64);
	__type(value, struct sock_meta);
} meta_map SEC(".maps");

// Global per-CPU counters (lock-free, aggregated by userspace).
struct {
	__uint(type, BPF_MAP_TYPE_PERCPU_ARRAY);
	__uint(max_entries, STAT_MAX);
	__type(key, __u32);
	__type(value, __u64);
} stats_map SEC(".maps");

static __always_inline void inc_stat(__u32 key, __u64 delta) {
	__u64 *val = bpf_map_lookup_elem(&stats_map, &key);
	if (val) {
		*val += delta;
	}
}

SEC("sk_skb/stream_verdict")
int cac_sockmap_verdict(struct __sk_buff *skb) {
	// Drop 0-byte control/FIN skbs instead of redirecting OR returning SK_PASS:
	// tcp_fin() has already set RCV_SHUTDOWN/TCP_CLOSE_WAIT before verdict runs,
	// so EPOLLRDHUP is still delivered cleanly to userspace. Returning SK_PASS
	// when the same socket's psock->ingress_skb backlog is non-empty (under
	// simultaneous bidirectional load on Linux 6.6+) queues the 0-byte skb onto
	// sk_psock_backlog, where ret==0 triggers sk_psock_report_error(EPIPE) and
	// clears SK_PSOCK_TX_ENABLED, silently truncating in-flight egress bytes.
	if (skb->len == 0) {
		return SK_DROP;
	}

	__u64 src_cookie = bpf_get_socket_cookie(skb);
	if (src_cookie == 0) {
		inc_stat(STAT_NO_PEER, 1);
		return SK_PASS;
	}

	struct sock_meta *meta = bpf_map_lookup_elem(&meta_map, &src_cookie);
	if (meta && (meta->sk_pass_count > 0 || meta->redirect_errors > 0)) {
		// Sticky SK_PASS latch: once an earlier segment on this socket took SK_PASS
		// into psock->ingress_msg (e.g., arriving between sock_hash insert and peer_map
		// population, or after a redirect error), never redirect subsequent segments
		// directly into the peer TX queue or the TCP stream would be reordered ([P2, P1]).
		__sync_fetch_and_add(&meta->sk_pass_count, 1);
		inc_stat(STAT_NO_PEER, 1);
		return SK_PASS;
	}

	__u64 *dst_cookie = bpf_map_lookup_elem(&peer_map, &src_cookie);
	if (!dst_cookie) {
		if (meta) {
			__sync_fetch_and_add(&meta->sk_pass_count, 1);
		}
		inc_stat(STAT_NO_PEER, 1);
		return SK_PASS;
	}

	__u64 target = *dst_cookie;
	long ret = bpf_sk_redirect_hash(skb, &sock_hash, &target, 0);
	if (ret != SK_PASS) {
		// Unrecoverable redirect error (e.g., peer already gone from sock_hash).
		// Delete peer mapping so all subsequent packets also take SK_PASS in order,
		// and NEVER return SK_DROP (would drop TCP-ACKed bytes).
		bpf_map_delete_elem(&peer_map, &src_cookie);

		if (meta) {
			__sync_fetch_and_add(&meta->redirect_errors, 1);
			__sync_fetch_and_add(&meta->sk_pass_count, 1);
		}
		inc_stat(STAT_REDIRECT_ERR, 1);
		return SK_PASS;
	}

	__u64 len = (__u64)skb->len;
	if (meta) {
		meta->last_redirect_ns = bpf_ktime_get_ns();
		__sync_fetch_and_add(&meta->redirected_bytes, len);
	}

	inc_stat(STAT_REDIRECT_OK, 1);
	inc_stat(STAT_BYTES_REDIRECTED, len);
	return SK_PASS;
}
