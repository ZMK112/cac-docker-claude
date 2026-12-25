#!/usr/bin/env python3
"""Measure local CLI startup, dotenv cache behavior, Docker CLI call paths, and image size."""
from __future__ import annotations

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
COMMANDS = ["./cac --version", "./cac docker help", "./cac docker check --help"]


def median_ms(result):
    if "median" in result:
        return result["median"] * 1000
    times = [m["time_wall_clock"] for m in result["measurements"]]
    if any(t["unit"] != "second" for t in times):
        raise ValueError("Unsupported Hyperfine time unit")
    return statistics.median(t["value"] for t in times) * 1000


def regressions(before, after):
    if before["host"] != after["host"]:
        raise ValueError("Use the same host platform and commands for both runs")
    if "median_ms" in before or "median_ms" in after:
        if before.get("median_ms", {}).keys() != after.get("median_ms", {}).keys():
            raise ValueError("Use the same host platform and commands for both runs")
    failures = []
    for cmd, old in before.get("median_ms", {}).items():
        new = after["median_ms"][cmd]
        if new > max(old * 1.25, old + 5):
            failures.append(f"{cmd} took {new:.2f} ms (was {old:.2f})")
    if "image" in before:
        old = before["image"]
        new = after.get("image", {})
        if new.get("platform") != old["platform"] or new.get("repo") != old["repo"]:
            raise ValueError("Supply an image of the same repository and platform")
        if new["bytes"] > old["bytes"] * 1.05:
            failures.append(f"Image grew from {old['bytes']} to {new['bytes']} bytes")
    if "scenarios" in before and "scenarios" in after:
        for name, old_sc in before["scenarios"].items():
            if name not in after["scenarios"]:
                raise ValueError(f"Missing scenario in candidate run: {name}")
            new_sc = after["scenarios"][name]
            old_ms = old_sc.get("warmed_median_ms")
            new_ms = new_sc.get("warmed_median_ms")
            if old_ms is not None and new_ms is not None and new_ms > max(old_ms * 1.25, old_ms + 5):
                failures.append(f"scenario {name} took {new_ms:.2f} ms (was {old_ms:.2f})")
            old_calls = old_sc.get("docker_calls_total")
            new_calls = new_sc.get("docker_calls_total")
            if old_calls is not None and new_calls is not None and new_calls > old_calls:
                failures.append(f"scenario {name} made {new_calls} Docker calls (was {old_calls})")
    return failures


def _cmd_version(cmd: list[str]) -> str:
    try:
        out = subprocess.check_output(cmd, text=True, stderr=subprocess.DEVNULL, timeout=5)
        return out.splitlines()[0].strip() if out.strip() else ""
    except Exception:
        return ""


def collect_environment() -> dict[str, str]:
    return {
        "host": platform.system() + "/" + platform.machine(),
        "bash": _cmd_version(["bash", "--version"]),
        "docker": _cmd_version(["docker", "version", "--format", "{{.Client.Version}}/{{.Server.Version}}"]),
        "compose": _cmd_version(["docker", "compose", "version", "--short"]),
    }


def run_cli_suite() -> dict[str, float]:
    with tempfile.TemporaryDirectory() as temp:
        raw = Path(temp) / "times.json"
        subprocess.run(
            ["hyperfine", "--warmup", "2", "--runs", "12", "--export-json", str(raw), *COMMANDS],
            cwd=ROOT,
            check=True,
        )
        results = json.loads(raw.read_text())["results"]
        return {r["command"]: median_ms(r) for r in results}


def run_cache_suite() -> dict[str, object]:
    """Measure dotenv & clip config cache hits and invalidation within one Bash process."""
    with tempfile.TemporaryDirectory(prefix="cac-bench-cache.") as temp:
        tmp = Path(temp)
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        real_py = shutil.which("python3")
        if not real_py:
            raise RuntimeError("python3 not found")
        log_file = tmp / "dotenv-parses.log"
        py_wrap = bin_dir / "python3"
        py_wrap.write_text(
            f"""#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    *dotenv.py) printf '1\\n' >> "{log_file}"; break ;;
  esac
done
exec "{real_py}" "$@"
""",
            encoding="utf-8",
        )
        py_wrap.chmod(0o755)

        script = r"""
set -euo pipefail
repo_root="$1"
work_dir="$2"
log_file="$3"

export CAC_ROOT="$repo_root"
export CAC_DIR="$work_dir/cac-home"
mkdir -p "$CAC_DIR" "$work_dir/docker/lib"
cp "$repo_root/docker/lib/dotenv.py" "$work_dir/docker/lib/dotenv.py"

source "$repo_root/src/utils.sh"
source "$repo_root/src/cmd_docker_common.sh"
source "$repo_root/src/cmd_docker_env.sh"
source "$repo_root/src/cmd_docker_clip.sh"

_dk_env_file="$work_dir/docker/.env"
clip_file="$CAC_DIR/clip.env"

count_parses() {
  if [[ -f "$log_file" ]]; then
    wc -l < "$log_file" | tr -d '[:space:]'
  else
    printf '0\n'
  fi
}

now_ns() {
  python3 -c 'import time; print(time.perf_counter_ns())'
}

run_cases_for() {
  local label="$1" target="$2" read_fn="$3"
  local out_file="$work_dir/${label}.out"
  : > "$log_file"
  printf 'KEY_ONE=alpha001\nKEY_TWO=beta0001\n' > "$target"

  # 1) 30 consecutive reads in the same shell process (avoid $(...) subshell discarding cache)
  local p0 p1 t0 t1 i val ok
  p0="$(count_parses)"
  t0="$(now_ns)"
  ok=1
  for ((i = 0; i < 30; i++)); do
    "$read_fn" KEY_ONE > "$out_file"
    IFS= read -r val < "$out_file" || val=""
    [[ "$val" == "alpha001" ]] || ok=0
  done
  t1="$(now_ns)"
  p1="$(count_parses)"
  printf '%s|consecutive_30|%s|%s|%s|%s\n' "$label" "$ok" "$((p1 - p0))" "$((t1 - t0))" "$val"

  # 2) Same-length overwrite (in-place)
  p0="$(count_parses)"
  t0="$(now_ns)"
  python3 - "$target" <<'PY'
import sys, time
time.sleep(0.01)
with open(sys.argv[1], "r+b") as fh:
    fh.seek(0)
    fh.write(b"KEY_ONE=omega002\nKEY_TWO=beta0001\n")
    fh.flush()
PY
  "$read_fn" KEY_ONE > "$out_file"
  IFS= read -r val < "$out_file" || val=""
  t1="$(now_ns)"
  p1="$(count_parses)"
  ok=0; [[ "$val" == "omega002" ]] && ok=1
  printf '%s|same_length_overwrite|%s|%s|%s|%s\n' "$label" "$ok" "$((p1 - p0))" "$((t1 - t0))" "$val"

  # 3) Atomic replace (same length, new inode)
  p0="$(count_parses)"
  t0="$(now_ns)"
  printf 'KEY_ONE=gamma003\nKEY_TWO=beta0001\n' > "${target}.tmp"
  mv -f "${target}.tmp" "$target"
  "$read_fn" KEY_ONE > "$out_file"
  IFS= read -r val < "$out_file" || val=""
  t1="$(now_ns)"
  p1="$(count_parses)"
  ok=0; [[ "$val" == "gamma003" ]] && ok=1
  printf '%s|atomic_replace|%s|%s|%s|%s\n' "$label" "$ok" "$((p1 - p0))" "$((t1 - t0))" "$val"

  # 4) Symlink switch
  printf 'KEY_ONE=sym_a004\n' > "${target}.a"
  printf 'KEY_ONE=sym_b005\n' > "${target}.b"
  ln -sfn "${target}.a" "$target"
  "$read_fn" KEY_ONE > "$out_file"
  p0="$(count_parses)"
  t0="$(now_ns)"
  ln -sfn "${target}.b" "$target"
  "$read_fn" KEY_ONE > "$out_file"
  IFS= read -r val < "$out_file" || val=""
  t1="$(now_ns)"
  p1="$(count_parses)"
  ok=0; [[ "$val" == "sym_b005" ]] && ok=1
  printf '%s|symlink_switch|%s|%s|%s|%s\n' "$label" "$ok" "$((p1 - p0))" "$((t1 - t0))" "$val"
}

run_cases_for env "$_dk_env_file" _dk_read_env
run_cases_for clip "$clip_file" _dk_clip_conf_get
"""
        env = os.environ.copy()
        env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
        out = subprocess.check_output(
            ["bash", "-c", script, "_", str(ROOT), str(tmp), str(log_file)],
            env=env,
            text=True,
            timeout=30,
        )
        cases: dict[str, dict[str, object]] = {}
        total_ms = 0.0
        for line in out.strip().splitlines():
            label, case_name, ok_str, parses_str, ns_str, val = line.split("|", 5)
            ms = round(int(ns_str) / 1_000_000.0, 3)
            total_ms += ms
            cases[f"{label}:{case_name}"] = {
                "ok": ok_str == "1",
                "python_parses": int(parses_str),
                "elapsed_ms": ms,
                "value": val,
            }
        return {"total_ms": round(total_ms, 3), "cases": cases}


def parse_docker_call_log(log_path: Path) -> tuple[int, int, dict[str, int]]:
    """Summarize logged Docker / Docker Compose subcommands from wrapper log."""
    counts: Counter[str] = Counter()
    docker_total = 0
    compose_total = 0
    if not log_path.is_file():
        return 0, 0, {}
    for raw in log_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line:
            continue
        if "|" in line:
            _, _, line = line.partition("|")
            if "|" in line:
                line, _, _ = line.partition("|")
        docker_total += 1
        if line.startswith("compose "):
            compose_total += 1
        counts[line] += 1
    return docker_total, compose_total, dict(sorted(counts.items()))


def parse_cold_start_phases(log_path: Path, start_ms: float, end_ms: float) -> dict[str, float]:
    """Compute prepare / compose-up / wait-ready phase durations from timestamped call log."""
    up_start: float | None = None
    up_end: float | None = None
    if log_path.is_file():
        for raw in log_path.read_text(encoding="utf-8").splitlines():
            parts = raw.strip().split("|")
            if len(parts) == 3 and parts[1] == "compose up":
                try:
                    up_start = float(parts[0])
                    up_end = float(parts[2])
                    break
                except ValueError:
                    pass
    total_ms = max(0.0, round(end_ms - start_ms, 2))
    if up_start is None or up_end is None:
        return {"prepare_ms": total_ms, "compose_up_ms": 0.0, "wait_ready_ms": 0.0, "total_ms": total_ms}
    prepare_ms = max(0.0, round(up_start - start_ms, 2))
    compose_up_ms = max(0.0, round(up_end - up_start, 2))
    wait_ready_ms = max(0.0, round(end_ms - up_end, 2))
    return {
        "prepare_ms": prepare_ms,
        "compose_up_ms": compose_up_ms,
        "wait_ready_ms": wait_ready_ms,
        "total_ms": total_ms,
    }


def _write_docker_wrapper(bin_dir: Path, real_docker: str) -> Path:
    wrapper = bin_dir / "docker"
    wrapper.write_text(
        f"""#!/usr/bin/env bash
_bench_label=""
_bench_t0=""
if [[ -n "${{CAC_BENCH_CALL_LOG:-}}" ]]; then
  _bench_t0="$(date +%s%3N 2>/dev/null || printf '0')"
  _sub=""
  _i=1
  _args=("$@")
  _n=${{#_args[@]}}
  while (( _i <= _n )); do
    _tok="${{_args[_i-1]}}"
    case "$_tok" in
      -H|--host|--context|--config|-l|--log-level) _i=$((_i + 2)); continue ;;
      -*) _i=$((_i + 1)); continue ;;
      *) _sub="$_tok"; break ;;
    esac
  done
  if [[ "$_sub" == "compose" ]]; then
    _csub=""
    _j=$((_i + 1))
    while (( _j <= _n )); do
      _tok="${{_args[_j-1]}}"
      case "$_tok" in
        -f|--file|-p|--project-name|--env-file|--project-directory|--profile) _j=$((_j + 2)); continue ;;
        -*) _j=$((_j + 1)); continue ;;
        *) _csub="$_tok"; break ;;
      esac
    done
    _bench_label="compose ${{_csub:-unknown}}"
  elif [[ "$_sub" == "image" || "$_sub" == "volume" || "$_sub" == "network" || "$_sub" == "builder" || "$_sub" == "system" ]]; then
    _sub2=""
    _j=$((_i + 1))
    while (( _j <= _n )); do
      _tok="${{_args[_j-1]}}"
      case "$_tok" in
        -*) _j=$((_j + 1)); continue ;;
        *) _sub2="$_tok"; break ;;
      esac
    done
    _bench_label="${{_sub}} ${{_sub2:-unknown}}"
  else
    _bench_label="${{_sub:-unknown}}"
  fi
fi
if [[ -n "${{CAC_BENCH_DOCKER_HOST:-}}" ]]; then
  export DOCKER_HOST="$CAC_BENCH_DOCKER_HOST"
fi
if [[ -n "$_bench_label" ]]; then
  _rc=0
  "{real_docker}" "$@" || _rc=$?
  _bench_t1="$(date +%s%3N 2>/dev/null || printf '0')"
  printf '%s|%s|%s\\n' "$_bench_t0" "$_bench_label" "$_bench_t1" >> "$CAC_BENCH_CALL_LOG"
  exit "$_rc"
fi
exec "{real_docker}" "$@"
""",
        encoding="utf-8",
    )
    wrapper.chmod(0o755)
    return wrapper


def _setup_isolated_docker_fixture(base: Path, image: str, proj: str) -> tuple[Path, Path, str]:
    """Create a minimal isolated Docker Compose project using a local image (no pull)."""
    docker_dir = base / "docker"
    ws_dir = base / "workspace"
    data_dir = base / "data"
    secrets_dir = docker_dir / ".secrets"
    (docker_dir / "lib").mkdir(parents=True)
    ws_dir.mkdir(parents=True)
    (data_dir / "home").mkdir(parents=True)
    (data_dir / "root").mkdir(parents=True)
    secrets_dir.mkdir(parents=True)
    shutil.copy2(ROOT / "docker/lib/dotenv.py", docker_dir / "lib/dotenv.py")

    plat = subprocess.check_output(
        ["docker", "image", "inspect", "-f", "{{.Os}}/{{.Architecture}}", "--", image],
        text=True,
    ).strip()

    main_name = f"{proj}-main"
    net_name = f"{proj}-net"
    dind_name = f"{proj}-dind"

    # Minimal compose files that mimic cac's net + cac + dind services with real healthchecks
    # and /run/cac/runtime-ready markers without requiring heavy workstation images or root.
    (docker_dir / "docker-compose.yml").write_text(
        f"""services:
  net:
    image: ${{CAC_NET_IMAGE}}
    container_name: ${{CAC_NET_CONTAINER_NAME}}
    stop_grace_period: 1s
    command:
      - sh
      - -c
      - |
        trap 'exit 0' TERM INT
        mkdir -p /run/cac-net
        inst=$$(awk '{{print $$22}}' /proc/1/stat)
        printf '%s\\n' "$$inst" > /run/cac-net/ready
        printf '{{"backend":"sing-box","effective_mode":"sing-box","ready":true,"tun_dev":"tun0"}}\\n' > /run/cac-net/status.json
        while true; do sleep 1 & wait $$!; done
    healthcheck:
      test: ["CMD-SHELL", "test -f /run/cac-net/ready"]
      interval: 1s
      timeout: 2s
      retries: 10
  cac:
    image: ${{CAC_DOCKER_IMAGE}}
    container_name: ${{CAC_CONTAINER_NAME}}
    stop_grace_period: 1s
    depends_on:
      net:
        condition: service_healthy
    volumes:
      - ${{CAC_WORKSPACE_HOST}}:/workspace
    command:
      - sh
      - -c
      - |
        trap 'exit 0' TERM INT
        id -u cherny >/dev/null 2>&1 || adduser -D -u 1001 cherny
        mkdir -p /run/cac /home/cherny/.cac/shim-bin
        touch /home/cherny/.cac-env
        chown -R 1001:1001 /home/cherny
        awk '{{print $$22}}' /proc/1/stat > /run/cac/runtime-ready
        while true; do sleep 1 & wait $$!; done
    healthcheck:
      test: ["CMD-SHELL", "test -f /run/cac/runtime-ready"]
      interval: 1s
      timeout: 2s
      retries: 10
""",
        encoding="utf-8",
    )
    (docker_dir / "docker-compose.dind.yml").write_text(
        """services:
  dind:
    image: ${CAC_DIND_IMAGE}
    container_name: ${CAC_DIND_CONTAINER_NAME}
    stop_grace_period: 1s
    command: ["sh", "-c", "trap 'exit 0' TERM INT; touch /tmp/dind-ready; while true; do sleep 1 & wait $$!; done"]
    healthcheck:
      test: ["CMD-SHELL", "test -f /tmp/dind-ready"]
      interval: 1s
      timeout: 2s
      retries: 10
""",
        encoding="utf-8",
    )
    (docker_dir / "docker-compose.no-ssh.yml").write_text("services: {}\n", encoding="utf-8")
    (docker_dir / "docker-compose.no-ipv6-sysctls.yml").write_text("services: {}\n", encoding="utf-8")
    (docker_dir / "docker-compose.dind.no-ipv6-sysctls.yml").write_text("services: {}\n", encoding="utf-8")

    (docker_dir / ".env").write_text(
        f"""PROXY_URI=socks5h://127.0.0.1:17890
CAC_PROXY_CONFIG_KIND=uri
CAC_DOCKER_PLATFORM={plat}
CAC_DOCKER_IMAGE={image}
CAC_NET_IMAGE={image}
CAC_DIND_IMAGE={image}
CAC_DIND_ROOTLESS_IMAGE={image}
CAC_CONTAINER_NAME={main_name}
CAC_NET_CONTAINER_NAME={net_name}
CAC_DIND_CONTAINER_NAME={dind_name}
CAC_ENABLE_SSH=0
CAC_ENABLE_CPP=0
CAC_ENABLE_DIND=1
CAC_DIND_MODE=rootless
CAC_DIND_ALLOW_LINUX_PRIVILEGED=1
CAC_DOCKER_BUILD_LOCAL=0
CAC_NET_TUNING=0
CAC_DATA={data_dir}
CAC_FAKE_USER=cherny
CAC_FAKE_HOME=/home/cherny
CAC_CLIP_AUTOSTART=0
COMPOSE_PROJECT_NAME={proj}
""",
        encoding="utf-8",
    )
    (docker_dir / ".env").chmod(0o600)
    return docker_dir, ws_dir, plat


def _measure_command_runs(
    cmd: list[str],
    *,
    cwd: Path,
    env: dict[str, str],
    runs: int,
    log_path: Path,
) -> dict[str, object]:
    times_ms: list[float] = []
    anomalies: list[dict[str, object]] = []
    sample_calls: tuple[int, int, dict[str, int]] = (0, 0, {})

    for idx in range(runs):
        if log_path.exists():
            log_path.unlink()
        run_env = dict(env)
        run_env["CAC_BENCH_CALL_LOG"] = str(log_path)
        t0 = time.perf_counter()
        proc = subprocess.run(cmd, cwd=cwd, env=run_env, text=True, capture_output=True)
        dt_ms = round((time.perf_counter() - t0) * 1000.0, 2)
        if proc.returncode != 0:
            anomalies.append(
                {
                    "run": idx + 1,
                    "returncode": proc.returncode,
                    "elapsed_ms": dt_ms,
                    "stderr": proc.stderr.strip()[:300],
                }
            )
            continue
        times_ms.append(dt_ms)
        calls = parse_docker_call_log(log_path)
        if idx == 0 or sample_calls[0] == 0:
            sample_calls = calls

    first_ms = times_ms[0] if times_ms else None
    warmed = times_ms[1:] if len(times_ms) > 1 else times_ms
    warmed_med = round(statistics.median(warmed), 2) if warmed else None
    return {
        "first_run_ms": first_ms,
        "warmed_median_ms": warmed_med,
        "runs_ms": times_ms,
        "docker_calls_total": sample_calls[0],
        "compose_calls_total": sample_calls[1],
        "calls_by_subcommand": sample_calls[2],
        "anomalies": anomalies,
    }


def run_docker_scenarios(
    *,
    runs: int = 5,
    include_cold_start: bool = False,
    fixture_image: str = "alpine:3.21",
) -> dict[str, dict[str, object]]:
    real_docker = shutil.which("docker")
    if not real_docker:
        raise RuntimeError("docker CLI not found")
    proj = f"cacbench{os.getpid()}"
    with tempfile.TemporaryDirectory(prefix="cac-bench-docker.") as temp:
        tmp = Path(temp)
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        _write_docker_wrapper(bin_dir, real_docker)
        docker_dir, ws_dir, plat = _setup_isolated_docker_fixture(tmp, fixture_image, proj)
        fake_ipv6 = tmp / "fake-proc-ipv6"
        fake_ipv6.mkdir()

        env = {
            k: v
            for k, v in os.environ.items()
            if not k.startswith("CAC_") and k not in {"PROXY_URI", "SINGBOX_ENABLE", "DOCKER_CONTEXT", "BASH_ENV"}
        }
        env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
        if os.environ.get("DOCKER_HOST"):
            env["CAC_BENCH_DOCKER_HOST"] = os.environ["DOCKER_HOST"]
        env["CAC_DOCKER_DIR"] = str(docker_dir)
        env["CAC_DOCKER_PLATFORM"] = plat
        env["CAC_WORKSPACE_HOST"] = str(ws_dir)
        env["CAC_HOST_IPV6_PROC_DIR"] = str(fake_ipv6)
        env["CAC_SKIP_USERNS_PREFLIGHT"] = "1"
        env["CAC_ENABLE_CPP"] = "0"
        env["CAC_CLIP_AUTOSTART"] = "0"
        env["CAC_DIR"] = str(tmp / "cac-home")
        (tmp / "cac-home").mkdir()

        call_log = tmp / "calls.log"
        scenarios: dict[str, dict[str, object]] = {}

        def compose_down() -> None:
            subprocess.run(
                [
                    real_docker,
                    "compose",
                    "-p",
                    proj,
                    "-f",
                    str(docker_dir / "docker-compose.yml"),
                    "-f",
                    str(docker_dir / "docker-compose.dind.yml"),
                    "down",
                    "--remove-orphans",
                    "-v",
                ],
                cwd=ws_dir,
                env=os.environ.copy(),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

        try:
            # Start healthy stack once for steady-state scenarios.
            start_env = dict(env, CAC_ENABLE_DIND="1")
            subprocess.run(
                [str(ROOT / "cac"), "docker", "start"],
                cwd=ws_dir,
                env=start_env,
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                text=True,
            )
            # Wait briefly so Docker healthcheck status stabilizes to "healthy".
            for _ in range(30):
                st = subprocess.check_output(
                    [real_docker, "inspect", "-f", "{{.State.Health.Status}}", f"{proj}-main", f"{proj}-net", f"{proj}-dind"],
                    text=True,
                ).splitlines()
                if all(s.strip() == "healthy" for s in st):
                    break
                time.sleep(0.2)

            scenarios["status_dind_on"] = _measure_command_runs(
                [str(ROOT / "cac"), "docker", "status"],
                cwd=ws_dir,
                env=dict(env, CAC_ENABLE_DIND="1"),
                runs=runs,
                log_path=call_log,
            )
            scenarios["status_dind_off"] = _measure_command_runs(
                [str(ROOT / "cac"), "docker", "status"],
                cwd=ws_dir,
                env=dict(env, CAC_ENABLE_DIND="0"),
                runs=runs,
                log_path=call_log,
            )
            scenarios["net_status"] = _measure_command_runs(
                [str(ROOT / "cac"), "docker", "net", "status"],
                cwd=ws_dir,
                env=dict(env, CAC_ENABLE_DIND="1"),
                runs=runs,
                log_path=call_log,
            )
            scenarios["start_running_dind_on"] = _measure_command_runs(
                [str(ROOT / "cac"), "docker", "start"],
                cwd=ws_dir,
                env=dict(env, CAC_ENABLE_DIND="1"),
                runs=runs,
                log_path=call_log,
            )
            scenarios["start_running_dind_off"] = _measure_command_runs(
                [str(ROOT / "cac"), "docker", "start"],
                cwd=ws_dir,
                env=dict(env, CAC_ENABLE_DIND="0"),
                runs=runs,
                log_path=call_log,
            )

            if include_cold_start:
                cold_runs: list[dict[str, object]] = []
                anomalies: list[dict[str, object]] = []
                sample_calls = (0, 0, {})
                for idx in range(runs):
                    compose_down()
                    if call_log.exists():
                        call_log.unlink()
                    run_env = dict(env, CAC_ENABLE_DIND="1", CAC_BENCH_CALL_LOG=str(call_log))
                    t0_wall = time.time() * 1000.0
                    t0 = time.perf_counter()
                    proc = subprocess.run(
                        [str(ROOT / "cac"), "docker", "start"],
                        cwd=ws_dir,
                        env=run_env,
                        text=True,
                        capture_output=True,
                    )
                    total_ms = round((time.perf_counter() - t0) * 1000.0, 2)
                    t1_wall = time.time() * 1000.0
                    if proc.returncode != 0:
                        anomalies.append(
                            {
                                "run": idx + 1,
                                "returncode": proc.returncode,
                                "elapsed_ms": total_ms,
                                "stderr": proc.stderr.strip()[:300],
                            }
                        )
                        continue
                    phases = parse_cold_start_phases(call_log, t0_wall, t1_wall)
                    phases["total_ms"] = total_ms
                    cold_runs.append({"run": idx + 1, **phases})
                    if idx == 0 or sample_calls[0] == 0:
                        sample_calls = parse_docker_call_log(call_log)

                totals = [float(r["total_ms"]) for r in cold_runs]
                warmed = totals[1:] if len(totals) > 1 else totals
                warmed_rows = cold_runs[1:] if len(cold_runs) > 1 else cold_runs
                scenarios["cold_start_dind_on"] = {
                    "first_run_ms": totals[0] if totals else None,
                    "warmed_median_ms": round(statistics.median(warmed), 2) if warmed else None,
                    "runs_ms": totals,
                    "phases_median_ms": {
                        "prepare_ms": round(statistics.median(float(r["prepare_ms"]) for r in warmed_rows), 2) if warmed_rows else None,
                        "compose_up_ms": round(statistics.median(float(r["compose_up_ms"]) for r in warmed_rows), 2) if warmed_rows else None,
                        "wait_ready_ms": round(statistics.median(float(r["wait_ready_ms"]) for r in warmed_rows), 2) if warmed_rows else None,
                    },
                    "docker_calls_total": sample_calls[0],
                    "compose_calls_total": sample_calls[1],
                    "calls_by_subcommand": sample_calls[2],
                    "anomalies": anomalies,
                }
        finally:
            compose_down()

    return scenarios


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--suite",
        choices=("cli", "cache", "docker", "cold-start", "all"),
        default="cli",
        help="Benchmark suite to run (default: cli)",
    )
    parser.add_argument("--runs", type=int, default=5, help="Number of runs per Docker scenario (default: 5)")
    parser.add_argument("--fixture-image", default="alpine:3.21", help="Local image for isolated Docker scenarios")
    parser.add_argument("--image", help="Local image tag to measure (no pull)")
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--output", type=Path, default=ROOT / "dist/benchmark.json")
    args = parser.parse_args()
    if args.baseline and args.baseline.resolve() == args.output.resolve():
        parser.error("Choose separate output and baseline paths")
    before = json.loads(args.baseline.read_text()) if args.baseline else None
    report: dict[str, object] = {"host": platform.system() + "/" + platform.machine()}

    if args.suite in ("cli", "all"):
        report["median_ms"] = run_cli_suite()
    if args.suite in ("cache", "all"):
        report["cache"] = run_cache_suite()
    if args.suite in ("docker", "cold-start", "all"):
        report["environment"] = collect_environment()
        report["scenarios"] = run_docker_scenarios(
            runs=max(1, args.runs),
            include_cold_start=(args.suite in ("cold-start", "all")),
            fixture_image=args.fixture_image,
        )
    if args.image:
        info = json.loads(subprocess.check_output(["docker", "image", "inspect", "--", args.image]))[0]
        name = args.image.split("@")[0]
        if ":" in name.rsplit("/", 1)[-1]:
            name = name.rsplit(":", 1)[0]
        report["image"] = {
            "repo": name,
            "platform": info["Os"] + "/" + info["Architecture"],
            "id": info["Id"],
            "bytes": info["Size"],
        }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
    print(f"Saved {args.output}")
    if before is not None:
        failures = regressions(before, report)
        if failures:
            raise SystemExit("\n".join(failures))
        print("No regressions above thresholds")


if __name__ == "__main__":
    main()
