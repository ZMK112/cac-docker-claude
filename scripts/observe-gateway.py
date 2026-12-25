#!/usr/bin/env python3
"""Long-term gateway resource observer, idle wakeup sampler, and drift analyzer.

Implements the gateway long-running observation methodology from
docs/design/PERFORMANCE_AND_MAINTAINABILITY.md (Section 4):
  - record: continuous interval telemetry (default 60s, e.g. 24h soak) recording
    per-interval CPU time deltas, current & peak memory, PIDs, open FD counts,
    block I/O read/write deltas, load phase tags, and restart/counter-reset
    segmentation.
  - idle-sample: short-interval wakeup and process-spawn sampling inside the
    gateway container, attributing activity to supervisor, healthcheck, backend
    (sing-box / cac-ebpf), and ssh_forwarder (socat).
  - analyze: segment-aware summary comparing pre-load vs post-load steady-state
    memory and open FDs to separate genuine leak drift from single peaks or
    cumulative I/O counters.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import statistics
import subprocess
import sys
import time
from collections import Counter
from pathlib import Path
from typing import Any


ROOT = Path(__file__).resolve().parents[1]


# Container-side snapshot script (POSIX /bin/sh + /proc + cgroup v2/v1, zero Python needed inside gateway).
_CONTAINER_SNAPSHOT_SH = r"""
pid1_start=""
if [ -r /proc/1/stat ]; then
  line="$(cat /proc/1/stat 2>/dev/null || true)"
  rest="${line##*) }"
  pid1_start="$(printf '%s\n' "$rest" | awk '{print $20}')"
fi

# CPU & Memory & Block I/O from cgroup v2 (fallback v1).
cpu_usec=""
cpu_user_usec=""
cpu_sys_usec=""
mem_cur=""
mem_peak=""
blk_r=0
blk_w=0

if [ -r /sys/fs/cgroup/cpu.stat ]; then
  while read -r k v _; do
    case "$k" in
      usage_usec)  cpu_usec="$v" ;;
      user_usec)   cpu_user_usec="$v" ;;
      system_usec) cpu_sys_usec="$v" ;;
    esac
  done < /sys/fs/cgroup/cpu.stat
elif [ -r /sys/fs/cgroup/cpuacct/cpuacct.usage ]; then
  ns="$(cat /sys/fs/cgroup/cpuacct/cpuacct.usage 2>/dev/null || echo 0)"
  cpu_usec="$((ns / 1000))"
  if [ -r /sys/fs/cgroup/cpuacct/cpuacct.stat ]; then
    clk="$(getconf CLK_TCK 2>/dev/null || echo 100)"
    while read -r k v _; do
      case "$k" in
        user)   cpu_user_usec="$((v * 1000000 / clk))" ;;
        system) cpu_sys_usec="$((v * 1000000 / clk))" ;;
      esac
    done < /sys/fs/cgroup/cpuacct/cpuacct.stat
  fi
fi

if [ -r /sys/fs/cgroup/memory.current ]; then
  mem_cur="$(cat /sys/fs/cgroup/memory.current 2>/dev/null || true)"
  [ -r /sys/fs/cgroup/memory.peak ] && mem_peak="$(cat /sys/fs/cgroup/memory.peak 2>/dev/null || true)"
elif [ -r /sys/fs/cgroup/memory/memory.usage_in_bytes ]; then
  mem_cur="$(cat /sys/fs/cgroup/memory/memory.usage_in_bytes 2>/dev/null || true)"
  [ -r /sys/fs/cgroup/memory/memory.max_usage_in_bytes ] && mem_peak="$(cat /sys/fs/cgroup/memory/memory.max_usage_in_bytes 2>/dev/null || true)"
fi

if [ -r /sys/fs/cgroup/io.stat ]; then
  while read -r _ rest; do
    for kv in $rest; do
      case "$kv" in
        rbytes=*) blk_r="$((blk_r + ${kv#rbytes=}))" ;;
        wbytes=*) blk_w="$((blk_w + ${kv#wbytes=}))" ;;
      esac
    done
  done < /sys/fs/cgroup/io.stat
elif [ -r /sys/fs/cgroup/blkio/blkio.throttle.io_service_bytes ]; then
  while read -r _ op val; do
    case "$op" in
      Read)  blk_r="$((blk_r + val))" ;;
      Write) blk_w="$((blk_w + val))" ;;
    esac
  done < /sys/fs/cgroup/blkio/blkio.throttle.io_service_bytes
fi

pids=0
fds_total=0
fds_sup=0
fds_hc=0
fds_backend=0
fds_ssh=0
fds_other=0

for pdir in /proc/[0-9]*; do
  [ -d "$pdir" ] || continue
  pid="${pdir#/proc/}"
  [ -r "$pdir/comm" ] || continue
  comm="$(cat "$pdir/comm" 2>/dev/null || true)"
  cmd="$(tr '\0' ' ' < "$pdir/cmdline" 2>/dev/null || true)"
  # Skip our own snapshot probe shell.
  case "$cmd" in *"__CAC_OBSERVER_PROBE__"*) continue ;; esac
  pids="$((pids + 1))"
  fd_cnt=0
  if [ -d "$pdir/fd" ]; then
    for _fd in "$pdir/fd"/*; do
      [ -e "$_fd" ] || [ -L "$_fd" ] || continue
      fd_cnt="$((fd_cnt + 1))"
    done
  fi
  fds_total="$((fds_total + fd_cnt))"
  case "$cmd" in
    *"--healthcheck"*) fds_hc="$((fds_hc + fd_cnt))" ;;
    *sing-box*|*cac-ebpf*) fds_backend="$((fds_backend + fd_cnt))" ;;
    *socat*) fds_ssh="$((fds_ssh + fd_cnt))" ;;
    *net-entrypoint.sh*) fds_sup="$((fds_sup + fd_cnt))" ;;
    *)
      case "$comm" in
        sing-box|cac-ebpf) fds_backend="$((fds_backend + fd_cnt))" ;;
        socat) fds_ssh="$((fds_ssh + fd_cnt))" ;;
        net-entrypoint*) fds_sup="$((fds_sup + fd_cnt))" ;;
        *)
          if [ "$pid" = "1" ]; then
            fds_sup="$((fds_sup + fd_cnt))"
          else
            fds_other="$((fds_other + fd_cnt))"
          fi
          ;;
      esac
      ;;
  esac
done

printf 'pid1_start=%s\ncpu_usec=%s\ncpu_user_usec=%s\ncpu_sys_usec=%s\nmem_cur=%s\nmem_peak=%s\nblk_r=%s\nblk_w=%s\npids=%s\nfds_total=%s\nfds_sup=%s\nfds_hc=%s\nfds_backend=%s\nfds_ssh=%s\nfds_other=%s\n' \
  "$pid1_start" "$cpu_usec" "$cpu_user_usec" "$cpu_sys_usec" "$mem_cur" "$mem_peak" "$blk_r" "$blk_w" \
  "$pids" "$fds_total" "$fds_sup" "$fds_hc" "$fds_backend" "$fds_ssh" "$fds_other"
"""

# Container-side short-interval wakeup & spawn sampler (runs inside gateway for N seconds).
_CONTAINER_IDLE_SAMPLER_SH = r"""
duration_ms="$1"
poll_ms="$2"
sleep_sec="$(awk -v ms="$poll_ms" 'BEGIN { printf "%.3f", ms / 1000.0 }')"

read_forks() {
  awk '/^processes / { print $2; exit }' /proc/stat 2>/dev/null || echo 0
}

now_ms() {
  awk '{ printf "%.0f\n", $1 * 1000 }' /proc/uptime 2>/dev/null || echo $(( $(date +%s) * 1000 ))
}

start_ms="$(now_ms)"
end_ms="$(( start_ms + duration_ms ))"
forks_start="$(read_forks)"
printf 'META start_ms=%s forks_start=%s\n' "$start_ms" "$forks_start"

sample_idx=0
while true; do
  t_ms="$(now_ms)"
  for pdir in /proc/[0-9]*; do
    [ -d "$pdir" ] || continue
    pid="${pdir#/proc/}"
    [ -r "$pdir/comm" ] && [ -r "$pdir/status" ] || continue
    comm="$(cat "$pdir/comm" 2>/dev/null || true)"
    cmd="$(tr '\0' ' ' < "$pdir/cmdline" 2>/dev/null | cut -c1-160 || true)"
    case "$cmd" in *"__CAC_IDLE_SAMPLER__"*) continue ;; esac
    ppid="$(awk '/^PPid:/ { print $2; exit }' "$pdir/status" 2>/dev/null || echo 0)"
    vol="$(awk '/^voluntary_ctxt_switches:/ { print $2; exit }' "$pdir/status" 2>/dev/null || echo 0)"
    nonvol="$(awk '/^nonvoluntary_ctxt_switches:/ { print $2; exit }' "$pdir/status" 2>/dev/null || echo 0)"
    printf 'PROC\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$sample_idx" "$pid" "$ppid" "$comm" "$vol" "$nonvol" "$cmd"
  done
  sample_idx="$((sample_idx + 1))"
  [ "$t_ms" -ge "$end_ms" ] && break
  sleep "$sleep_sec"
done

actual_end_ms="$(now_ms)"
forks_end="$(read_forks)"
printf 'META end_ms=%s forks_end=%s samples=%s\n' "$actual_end_ms" "$forks_end" "$sample_idx"
"""


def parse_kv_lines(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in text.splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def _as_int(val: Any) -> int | None:
    if val is None or val == "":
        return None
    try:
        return int(val)
    except (TypeError, ValueError):
        return None


def classify_process_role(pid: int, ppid: int, comm: str, cmdline: str, healthcheck_pids: set[int]) -> str:
    low_cmd = cmdline.lower()
    low_comm = comm.lower()
    if "--healthcheck" in low_cmd or pid in healthcheck_pids or ppid in healthcheck_pids:
        return "healthcheck"
    if "sing-box" in low_cmd or "cac-ebpf" in low_cmd or low_comm in ("sing-box", "cac-ebpf"):
        return "backend"
    if "socat" in low_cmd or low_comm == "socat":
        return "ssh_forwarder"
    if pid == 1 or "net-entrypoint.sh" in low_cmd or low_comm.startswith("net-entrypoint"):
        return "supervisor"
    if ppid == 1 and low_comm in ("nft", "awk", "sleep", "ip", "sh", "bash"):
        return "supervisor"
    return "other"


def parse_idle_sampler_output(output: str) -> dict[str, Any]:
    meta: dict[str, int] = {}
    seen_pids: dict[int, dict[str, Any]] = {}
    healthcheck_pids: set[int] = set()
    raw_rows: list[tuple[int, int, int, str, int, int, str]] = []

    for line in output.splitlines():
        if line.startswith("META "):
            for tok in line[5:].split():
                if "=" in tok:
                    k, v = tok.split("=", 1)
                    iv = _as_int(v)
                    if iv is not None:
                        meta[k] = iv
        elif line.startswith("PROC\t"):
            parts = line.split("\t", 7)
            if len(parts) < 8:
                continue
            sample_idx = _as_int(parts[1]) or 0
            pid = _as_int(parts[2]) or 0
            ppid = _as_int(parts[3]) or 0
            comm = parts[4]
            vol = _as_int(parts[5]) or 0
            nonvol = _as_int(parts[6]) or 0
            cmd = parts[7]
            if "--healthcheck" in cmd:
                healthcheck_pids.add(pid)
            raw_rows.append((sample_idx, pid, ppid, comm, vol, nonvol, cmd))

    for sample_idx, pid, ppid, comm, vol, nonvol, cmd in raw_rows:
        role = classify_process_role(pid, ppid, comm, cmd, healthcheck_pids)
        rec = seen_pids.get(pid)
        if rec is None:
            seen_pids[pid] = {
                "pid": pid,
                "ppid": ppid,
                "comm": comm,
                "cmd": cmd,
                "role": role,
                "first_sample": sample_idx,
                "last_sample": sample_idx,
                "first_vol": vol,
                "last_vol": vol,
                "first_nonvol": nonvol,
                "last_nonvol": nonvol,
            }
        else:
            rec["last_sample"] = sample_idx
            rec["last_vol"] = max(rec["last_vol"], vol)
            rec["last_nonvol"] = max(rec["last_nonvol"], nonvol)
            if rec["role"] == "other" and role != "other":
                rec["role"] = role

    elapsed_sec = max(0.001, (meta.get("end_ms", 0) - meta.get("start_ms", 0)) / 1000.0)
    forks_delta = max(0, meta.get("forks_end", 0) - meta.get("forks_start", 0))

    role_stats: dict[str, dict[str, Any]] = {
        role: {
            "unique_pids": 0,
            "transient_spawns": 0,
            "voluntary_ctxt_delta": 0,
            "nonvoluntary_ctxt_delta": 0,
            "voluntary_ctxt_per_min": 0.0,
            "nonvoluntary_ctxt_per_min": 0.0,
            "commands": Counter(),
        }
        for role in ("supervisor", "healthcheck", "backend", "ssh_forwarder", "other")
    }

    for rec in seen_pids.values():
        role = rec["role"]
        rs = role_stats[role]
        rs["unique_pids"] += 1
        if rec["first_sample"] > 0:
            rs["transient_spawns"] += 1
            rs["commands"][rec["comm"]] += 1
        d_vol = max(0, rec["last_vol"] - rec["first_vol"])
        d_nonvol = max(0, rec["last_nonvol"] - rec["first_nonvol"])
        # For newly spawned transient processes observed once, their observed context switches occurred during the window.
        if rec["first_sample"] > 0 and rec["first_sample"] == rec["last_sample"]:
            d_vol = rec["last_vol"]
            d_nonvol = rec["last_nonvol"]
        rs["voluntary_ctxt_delta"] += d_vol
        rs["nonvoluntary_ctxt_delta"] += d_nonvol

    scale_per_min = 60.0 / elapsed_sec
    roles_out: dict[str, dict[str, Any]] = {}
    for role, rs in role_stats.items():
        roles_out[role] = {
            "unique_pids": rs["unique_pids"],
            "transient_spawns": rs["transient_spawns"],
            "voluntary_ctxt_delta": rs["voluntary_ctxt_delta"],
            "nonvoluntary_ctxt_delta": rs["nonvoluntary_ctxt_delta"],
            "voluntary_ctxt_per_min": round(rs["voluntary_ctxt_delta"] * scale_per_min, 2),
            "nonvoluntary_ctxt_per_min": round(rs["nonvoluntary_ctxt_delta"] * scale_per_min, 2),
            "commands": dict(rs["commands"].most_common(10)),
        }

    total_container_spawns = sum(rs["transient_spawns"] for rs in roles_out.values())
    return {
        "elapsed_sec": round(elapsed_sec, 3),
        "samples": meta.get("samples", 0),
        "observed_container_spawns": total_container_spawns,
        "observed_container_spawns_per_min": round(total_container_spawns * scale_per_min, 2),
        "kernel_forks_delta": forks_delta,
        "kernel_forks_per_min": round(forks_delta * scale_per_min, 2),
        "roles": roles_out,
    }


def compute_sample_deltas(
    prev: dict[str, Any] | None,
    curr: dict[str, Any],
    segment_id: int,
    segment_mem_peak: int,
) -> tuple[dict[str, Any], int, int]:
    """Attach segment_id, reset reasons, and per-interval deltas without negative wrap-around."""
    reset_reason = ""
    if prev is None:
        reset_reason = "initial"
    else:
        for key in ("container_id", "started_at", "restart_count", "pid1_starttime"):
            if curr.get(key) and prev.get(key) and curr.get(key) != prev.get(key):
                reset_reason = f"{key}_changed"
                break
        if not reset_reason:
            for ckey in ("cpu_total_sec", "blk_read_bytes", "blk_write_bytes"):
                pv = prev.get(ckey)
                cv = curr.get(ckey)
                if pv is not None and cv is not None and cv + 1e-6 < pv:
                    reset_reason = f"{ckey}_counter_reset"
                    break

    if prev is not None and reset_reason:
        segment_id += 1
        segment_mem_peak = 0

    mem_cur = curr.get("mem_current_bytes") or 0
    cgroup_peak = curr.get("mem_peak_bytes") or 0
    segment_mem_peak = max(segment_mem_peak, mem_cur, cgroup_peak)

    record = dict(curr)
    record["segment_id"] = segment_id
    record["segment_reset_reason"] = reset_reason
    record["mem_peak_bytes"] = segment_mem_peak

    if prev is None or reset_reason:
        record["interval_sec"] = 0.0
        record["cpu_total_delta_sec"] = 0.0
        record["cpu_user_delta_sec"] = 0.0
        record["cpu_system_delta_sec"] = 0.0
        record["cpu_pct"] = 0.0
        record["blk_read_delta_bytes"] = 0
        record["blk_write_delta_bytes"] = 0
    else:
        dt_sec = max(0.001, float(curr["epoch"]) - float(prev["epoch"]))
        d_total = max(0.0, float(curr.get("cpu_total_sec") or 0.0) - float(prev.get("cpu_total_sec") or 0.0))
        d_user = max(0.0, float(curr.get("cpu_user_sec") or 0.0) - float(prev.get("cpu_user_sec") or 0.0))
        d_sys = max(0.0, float(curr.get("cpu_system_sec") or 0.0) - float(prev.get("cpu_system_sec") or 0.0))
        d_blkr = max(0, int(curr.get("blk_read_bytes") or 0) - int(prev.get("blk_read_bytes") or 0))
        d_blkw = max(0, int(curr.get("blk_write_bytes") or 0) - int(prev.get("blk_write_bytes") or 0))
        record["interval_sec"] = round(dt_sec, 3)
        record["cpu_total_delta_sec"] = round(d_total, 6)
        record["cpu_user_delta_sec"] = round(d_user, 6)
        record["cpu_system_delta_sec"] = round(d_sys, 6)
        record["cpu_pct"] = round((d_total / dt_sec) * 100.0, 3)
        record["blk_read_delta_bytes"] = d_blkr
        record["blk_write_delta_bytes"] = d_blkw

    return record, segment_id, segment_mem_peak


def analyze_records(records: list[dict[str, Any]]) -> dict[str, Any]:
    """Analyze recorded JSONL samples by segment, distinguishing leak drift from single peaks."""
    if not records:
        return {"total_samples": 0, "segments": []}

    segments_map: dict[int, list[dict[str, Any]]] = {}
    for rec in records:
        seg_id = int(rec.get("segment_id", 1))
        segments_map.setdefault(seg_id, []).append(rec)

    segments_out: list[dict[str, Any]] = []
    for seg_id in sorted(segments_map):
        seg = segments_map[seg_id]
        span_sec = max(0.0, float(seg[-1]["epoch"]) - float(seg[0]["epoch"]))
        intervals = [r for r in seg if float(r.get("interval_sec", 0.0)) > 0.0]
        total_int_sec = sum(float(r["interval_sec"]) for r in intervals)
        total_cpu_delta = sum(float(r.get("cpu_total_delta_sec", 0.0)) for r in intervals)
        total_blk_r = sum(int(r.get("blk_read_delta_bytes", 0)) for r in intervals)
        total_blk_w = sum(int(r.get("blk_write_delta_bytes", 0)) for r in intervals)

        mems = [int(r.get("mem_current_bytes", 0)) for r in seg]
        peaks = [int(r.get("mem_peak_bytes", 0)) for r in seg]
        fds = [int(r.get("fd_total", 0)) for r in seg]
        pids = [int(r.get("pids", 0)) for r in seg]

        # Build consecutive phase runs (e.g. idle -> sustained -> recovery -> burst -> recovery)
        phase_runs: list[dict[str, Any]] = []
        for rec in seg:
            ph = str(rec.get("phase") or "unknown")
            if not phase_runs or phase_runs[-1]["phase"] != ph:
                phase_runs.append({"phase": ph, "rows": [rec]})
            else:
                phase_runs[-1]["rows"].append(rec)

        phase_summaries: list[dict[str, Any]] = []
        for run in phase_runs:
            rows = run["rows"]
            r_mems = [int(r.get("mem_current_bytes", 0)) for r in rows]
            r_fds = [int(r.get("fd_total", 0)) for r in rows]
            r_ints = [r for r in rows if float(r.get("interval_sec", 0.0)) > 0.0]
            r_dt = sum(float(r["interval_sec"]) for r in r_ints)
            r_cpu = sum(float(r.get("cpu_total_delta_sec", 0.0)) for r in r_ints)
            r_blkw = sum(int(r.get("blk_write_delta_bytes", 0)) for r in r_ints)
            phase_summaries.append(
                {
                    "phase": run["phase"],
                    "samples": len(rows),
                    "mem_median_bytes": int(statistics.median(r_mems)),
                    "mem_max_bytes": max(r_mems),
                    "fd_median": int(statistics.median(r_fds)),
                    "fd_max": max(r_fds),
                    "cpu_ms_per_min": round((r_cpu / r_dt) * 60000.0, 2) if r_dt > 0 else 0.0,
                    "blk_write_kb_per_min": round((r_blkw / 1024.0) / (r_dt / 60.0), 2) if r_dt > 0 else 0.0,
                }
            )

        # Evaluate post-load recovery steady-state vs pre-load baseline.
        # Quiet phases are "idle" or "recovery"; load phases are anything else.
        load_seen = False
        pre_load_quiet: list[dict[str, Any]] = []
        post_load_quiet: list[dict[str, Any]] = []
        for ps in phase_summaries:
            if ps["phase"] in ("idle", "recovery"):
                if not load_seen:
                    pre_load_quiet.append(ps)
                else:
                    post_load_quiet.append(ps)
            else:
                load_seen = True

        assessment = "insufficient_phases"
        mem_drift_bytes = 0
        mem_drift_pct = 0.0
        fd_drift = 0
        if pre_load_quiet and post_load_quiet:
            base_mem = pre_load_quiet[0]["mem_median_bytes"]
            base_fd = pre_load_quiet[0]["fd_median"]
            last_mem = post_load_quiet[-1]["mem_median_bytes"]
            last_fd = post_load_quiet[-1]["fd_median"]
            mem_drift_bytes = last_mem - base_mem
            mem_drift_pct = round((mem_drift_bytes / max(1, base_mem)) * 100.0, 2)
            fd_drift = last_fd - base_fd

            # Require either significant drift after load (>15% AND >8 MiB memory, or >=16 FDs)
            # AND non-decreasing trend across multiple recovery windows when >1 recovery exists.
            mem_elevated = mem_drift_bytes > 8 * 1024 * 1024 and mem_drift_pct > 15.0
            fd_elevated = fd_drift >= 16
            if len(post_load_quiet) >= 2:
                m_seq = [p["mem_median_bytes"] for p in post_load_quiet]
                f_seq = [p["fd_median"] for p in post_load_quiet]
                monotonic_mem = all(m_seq[i] <= m_seq[i + 1] for i in range(len(m_seq) - 1)) and m_seq[-1] > m_seq[0]
                monotonic_fd = all(f_seq[i] <= f_seq[i + 1] for i in range(len(f_seq) - 1)) and f_seq[-1] > f_seq[0]
                if (mem_elevated and monotonic_mem) or (fd_elevated and monotonic_fd):
                    assessment = "drift_suspected"
                elif max(peaks) > max(base_mem, last_mem) * 1.25 and not (mem_elevated or fd_elevated):
                    assessment = "single_peak_recovered"
                else:
                    assessment = "stable"
            else:
                if mem_elevated or fd_elevated:
                    assessment = "elevated_single_recovery"
                elif max(peaks) > max(base_mem, last_mem) * 1.25:
                    assessment = "single_peak_recovered"
                else:
                    assessment = "stable"
        elif len(seg) >= 6:
            # Single-phase steady-state check (e.g. continuous idle soak): compare first third vs last third.
            k = max(2, len(seg) // 3)
            first_mem = int(statistics.median(mems[:k]))
            last_mem = int(statistics.median(mems[-k:]))
            first_fd = int(statistics.median(fds[:k]))
            last_fd = int(statistics.median(fds[-k:]))
            mem_drift_bytes = last_mem - first_mem
            mem_drift_pct = round((mem_drift_bytes / max(1, first_mem)) * 100.0, 2)
            fd_drift = last_fd - first_fd
            if (mem_drift_bytes > 8 * 1024 * 1024 and mem_drift_pct > 15.0) or fd_drift >= 16:
                assessment = "drift_suspected"
            else:
                assessment = "stable"

        segments_out.append(
            {
                "segment_id": seg_id,
                "reset_reason": seg[0].get("segment_reset_reason", ""),
                "container_id": seg[0].get("container_id", ""),
                "restart_count": seg[0].get("restart_count", 0),
                "samples": len(seg),
                "span_sec": round(span_sec, 1),
                "cpu_ms_per_min": round((total_cpu_delta / total_int_sec) * 60000.0, 2) if total_int_sec > 0 else 0.0,
                "cpu_avg_pct": round((total_cpu_delta / total_int_sec) * 100.0, 3) if total_int_sec > 0 else 0.0,
                "blk_read_kb_per_min": round((total_blk_r / 1024.0) / (total_int_sec / 60.0), 2) if total_int_sec > 0 else 0.0,
                "blk_write_kb_per_min": round((total_blk_w / 1024.0) / (total_int_sec / 60.0), 2) if total_int_sec > 0 else 0.0,
                "mem_median_bytes": int(statistics.median(mems)),
                "mem_peak_bytes": max(peaks),
                "pids_min": min(pids),
                "pids_max": max(pids),
                "fd_min": min(fds),
                "fd_median": int(statistics.median(fds)),
                "fd_max": max(fds),
                "mem_drift_bytes": mem_drift_bytes,
                "mem_drift_pct": mem_drift_pct,
                "fd_drift": fd_drift,
                "assessment": assessment,
                "phase_runs": phase_summaries,
            }
        )

    return {
        "total_samples": len(records),
        "segment_count": len(segments_out),
        "segments": segments_out,
    }


def detect_default_container() -> str:
    env_file = ROOT / "docker" / ".env"
    if env_file.is_file():
        for line in env_file.read_text(encoding="utf-8", errors="replace").splitlines():
            s = line.strip()
            if s.startswith("CAC_NET_CONTAINER_NAME="):
                val = s.split("=", 1)[1].strip().strip("'\"")
                if val:
                    return val
    return "boris-net"


def sample_gateway_once(container: str, phase: str) -> dict[str, Any]:
    now_epoch = time.time()
    ts = dt.datetime.fromtimestamp(now_epoch, tz=dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    insp = subprocess.run(
        ["docker", "inspect", container],
        text=True,
        capture_output=True,
    )
    if insp.returncode != 0:
        raise RuntimeError(f"docker inspect failed for {container}: {insp.stderr.strip()}")
    insp_list = json.loads(insp.stdout)
    if not isinstance(insp_list, list) or not insp_list:
        raise RuntimeError(f"docker inspect returned empty payload for {container}")
    info = insp_list[0]
    state = info.get("State") or {}
    health_obj = state.get("Health") or {}
    cid = str(info.get("Id") or "")
    restart_s = info.get("RestartCount", 0)
    started_at = str(state.get("StartedAt") or "")
    status = str(state.get("Status") or "")
    health = str(health_obj.get("Status") or "none")

    exec_proc = subprocess.run(
        ["docker", "exec", container, "/bin/sh", "-c", _CONTAINER_SNAPSHOT_SH, "__CAC_OBSERVER_PROBE__"],
        text=True,
        capture_output=True,
    )
    if exec_proc.returncode != 0:
        raise RuntimeError(f"docker exec snapshot failed for {container}: {exec_proc.stderr.strip()}")
    kv = parse_kv_lines(exec_proc.stdout)

    cpu_usec = _as_int(kv.get("cpu_usec")) or 0
    cpu_user_usec = _as_int(kv.get("cpu_user_usec")) or 0
    cpu_sys_usec = _as_int(kv.get("cpu_sys_usec")) or 0
    mem_cur = _as_int(kv.get("mem_cur")) or 0
    mem_peak = _as_int(kv.get("mem_peak")) or mem_cur

    return {
        "ts": ts,
        "epoch": round(now_epoch, 3),
        "container": container,
        "phase": phase,
        "container_id": cid[:12],
        "restart_count": _as_int(restart_s) or 0,
        "started_at": started_at,
        "status": status,
        "health": health,
        "pid1_starttime": kv.get("pid1_start", ""),
        "cpu_total_sec": round(cpu_usec / 1_000_000.0, 6),
        "cpu_user_sec": round(cpu_user_usec / 1_000_000.0, 6),
        "cpu_system_sec": round(cpu_sys_usec / 1_000_000.0, 6),
        "mem_current_bytes": mem_cur,
        "mem_peak_bytes": mem_peak,
        "blk_read_bytes": _as_int(kv.get("blk_r")) or 0,
        "blk_write_bytes": _as_int(kv.get("blk_w")) or 0,
        "pids": _as_int(kv.get("pids")) or 0,
        "fd_total": _as_int(kv.get("fds_total")) or 0,
        "fd_by_role": {
            "supervisor": _as_int(kv.get("fds_sup")) or 0,
            "healthcheck": _as_int(kv.get("fds_hc")) or 0,
            "backend": _as_int(kv.get("fds_backend")) or 0,
            "ssh_forwarder": _as_int(kv.get("fds_ssh")) or 0,
            "other": _as_int(kv.get("fds_other")) or 0,
        },
    }


def _read_phase(default_phase: str, phase_file: str | None) -> str:
    if not phase_file:
        return default_phase
    p = Path(phase_file)
    if p.is_file():
        val = p.read_text(encoding="utf-8", errors="replace").strip()
        if val:
            return val
    return default_phase


def cmd_record(args: argparse.Namespace) -> int:
    container = args.container or detect_default_container()
    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    start_mono = time.monotonic()
    prev: dict[str, Any] | None = None
    segment_id = 1
    segment_mem_peak = 0
    count = 0

    attempts = 0

    with out_path.open("a", encoding="utf-8") as fh:
        while True:
            attempts += 1
            phase = _read_phase(args.phase, args.phase_file)
            try:
                raw = sample_gateway_once(container, phase)
                rec, segment_id, segment_mem_peak = compute_sample_deltas(prev, raw, segment_id, segment_mem_peak)
                prev = rec
                fh.write(json.dumps(rec, sort_keys=True) + "\n")
                fh.flush()
                count += 1
                if not args.quiet:
                    print(
                        f"[{rec['ts']}] seg={rec['segment_id']} phase={rec['phase']} "
                        f"cpu_delta={rec['cpu_total_delta_sec']*1000:.1f}ms ({rec['cpu_pct']:.2f}%) "
                        f"mem={rec['mem_current_bytes']/1048576:.1f}MiB peak={rec['mem_peak_bytes']/1048576:.1f}MiB "
                        f"pids={rec['pids']} fds={rec['fd_total']} blk_w_delta={rec['blk_write_delta_bytes']}B",
                        flush=True,
                    )
            except Exception as exc:  # noqa: BLE001
                err_rec = {
                    "ts": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                    "epoch": round(time.time(), 3),
                    "container": container,
                    "phase": phase,
                    "error": str(exc),
                }
                fh.write(json.dumps(err_rec, sort_keys=True) + "\n")
                fh.flush()
                print(f"[WARN] sample failed: {exc}", file=sys.stderr, flush=True)

            if args.max_samples and attempts >= args.max_samples:
                break
            if args.duration > 0 and (time.monotonic() - start_mono) >= args.duration:
                break
            time.sleep(args.interval)

    return 0 if count > 0 else 1


def cmd_idle_sample(args: argparse.Namespace) -> int:
    container = args.container or detect_default_container()
    dur_ms = max(1000, int(args.duration * 1000))
    poll_ms = max(50, int(args.poll_ms))
    proc = subprocess.run(
        [
            "docker",
            "exec",
            container,
            "/bin/sh",
            "-c",
            _CONTAINER_IDLE_SAMPLER_SH,
            "__CAC_IDLE_SAMPLER__",
            str(dur_ms),
            str(poll_ms),
        ],
        text=True,
        capture_output=True,
    )
    if proc.returncode != 0:
        print(f"error: idle-sample failed on {container}: {proc.stderr.strip()}", file=sys.stderr)
        return 1
    result = parse_idle_sampler_output(proc.stdout)
    result["container"] = container
    payload = json.dumps(result, indent=2, sort_keys=True)
    if args.output:
        Path(args.output).parent.mkdir(parents=True, exist_ok=True)
        Path(args.output).write_text(payload + "\n", encoding="utf-8")
    print(payload)
    return 0


def cmd_analyze(args: argparse.Namespace) -> int:
    rows: list[dict[str, Any]] = []
    for line in Path(args.jsonl).read_text(encoding="utf-8").splitlines():
        s = line.strip()
        if not s:
            continue
        obj = json.loads(s)
        if "error" in obj:
            continue
        rows.append(obj)
    summary = analyze_records(rows)
    if args.json:
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0

    print(f"Gateway Observation Analysis: {summary['total_samples']} samples, {summary['segment_count']} segment(s)")
    for seg in summary["segments"]:
        print(
            f"\nSegment #{seg['segment_id']} (cid={seg['container_id']} restarts={seg['restart_count']} "
            f"reset={seg['reset_reason']} samples={seg['samples']} span={seg['span_sec']}s):"
        )
        print(
            f"  CPU: {seg['cpu_ms_per_min']:.1f} ms/min ({seg['cpu_avg_pct']:.2f}%) | "
            f"BlkIO: read={seg['blk_read_kb_per_min']:.1f} KB/min write={seg['blk_write_kb_per_min']:.1f} KB/min"
        )
        print(
            f"  Mem: median={seg['mem_median_bytes']/1048576:.1f} MiB peak={seg['mem_peak_bytes']/1048576:.1f} MiB | "
            f"PIDs={seg['pids_min']}..{seg['pids_max']} | FDs={seg['fd_min']}/{seg['fd_median']}/{seg['fd_max']}"
        )
        print(
            f"  Post-load drift: mem={seg['mem_drift_bytes']/1048576:+.2f} MiB ({seg['mem_drift_pct']:+.1f}%) "
            f"fds={seg['fd_drift']:+d} -> assessment={seg['assessment']}"
        )
        for pr in seg["phase_runs"]:
            print(
                f"    phase={pr['phase']:10s} n={pr['samples']:4d} "
                f"mem_med={pr['mem_median_bytes']/1048576:.1f}MiB mem_max={pr['mem_max_bytes']/1048576:.1f}MiB "
                f"fd_med={pr['fd_median']} cpu={pr['cpu_ms_per_min']:.1f}ms/min blk_w={pr['blk_write_kb_per_min']:.1f}KB/min"
            )
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="command", required=True)

    p_rec = sub.add_parser("record", help="Continuously record gateway container metrics to JSONL.")
    p_rec.add_argument("--container", default="", help="Gateway container name (defaults to CAC_NET_CONTAINER_NAME or boris-net).")
    p_rec.add_argument("--interval", type=float, default=60.0, help="Sampling interval in seconds (default: 60).")
    p_rec.add_argument("--duration", type=float, default=86400.0, help="Total observation duration in seconds (default: 86400 = 24h; 0 = unlimited).")
    p_rec.add_argument("--max-samples", type=int, default=0, help="Optional maximum sample count (0 = unlimited).")
    p_rec.add_argument("--phase", default="idle", help="Default phase tag (idle, sustained, burst, recovery).")
    p_rec.add_argument("--phase-file", default="", help="Optional file whose trimmed contents override --phase dynamically.")
    p_rec.add_argument("--output", required=True, help="Output JSONL file path.")
    p_rec.add_argument("--quiet", action="store_true", help="Suppress per-sample stdout logging.")

    p_idle = sub.add_parser("idle-sample", help="Short-interval wakeup & spawn sampler inside gateway container.")
    p_idle.add_argument("--container", default="", help="Gateway container name (defaults to CAC_NET_CONTAINER_NAME or boris-net).")
    p_idle.add_argument("--duration", type=float, default=30.0, help="Sampling window in seconds (default: 30).")
    p_idle.add_argument("--poll-ms", type=int, default=250, help="Polling cadence in milliseconds (default: 250).")
    p_idle.add_argument("--output", default="", help="Optional JSON output path.")

    p_an = sub.add_parser("analyze", help="Analyze a recorded gateway JSONL telemetry file.")
    p_an.add_argument("jsonl", help="Path to JSONL file produced by `record`.")
    p_an.add_argument("--json", action="store_true", help="Print structured JSON summary.")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.command == "record":
        return cmd_record(args)
    if args.command == "idle-sample":
        return cmd_idle_sample(args)
    if args.command == "analyze":
        return cmd_analyze(args)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
