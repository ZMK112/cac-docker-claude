from __future__ import annotations

import http.server
import os
import re
import stat
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
CAC_CHECK = ROOT / "docker/cac-check"


def extract_function(script_text: str, name: str) -> str:
    match = re.search(rf"^{name}\(\) \{{.*?^\}}", script_text, re.MULTILINE | re.DOTALL)
    if not match:
        raise AssertionError(f"function {name} not found in {CAC_CHECK}")
    return match.group(0)


class ClaudeLoginTests(unittest.TestCase):
    def test_login_summary(self):
        fn = extract_function(CAC_CHECK.read_text(), "check_claude_login")
        with tempfile.TemporaryDirectory() as tmp:
            cli = Path(tmp) / "claude"
            cli.write_text("#!/bin/sh\necho private >&2\necho \"$REPLY_JSON\"\nexit \"$RC\"\n")
            cli.chmod(0o700)
            for reply, rc, expected in [
                ('{"loggedIn":true,"email":"private"}', 0, "Claude logged in"),
                ('{"loggedIn":false}', 1, "Claude not logged in"),
                ('{"loggedIn":"false"}', 0, ""),
                ("private", 1, ""),
            ]:
                with self.subTest(reply=reply):
                    result = subprocess.run(
                        ["bash", "-c", fn + "\ncheck_claude_login"],
                        env={**os.environ, "PATH": tmp + ":" + os.environ["PATH"],
                             "REPLY_JSON": reply, "RC": str(rc)},
                        capture_output=True, text=True, timeout=10)
                    self.assertEqual(result.returncode, 0 if expected else 1)
                    self.assertEqual(result.stdout.strip(), expected)
                    self.assertEqual(result.stderr, "")


class YouTubePremiumCheckTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.fn_src = extract_function(CAC_CHECK.read_text(encoding="utf-8"), "check_youtube_premium")
        cls.routes: dict[str, tuple[int, str]] = {
            "/ok-jp": (200, '<html><title>YouTube Premium</title><script>ytcfg.set({"INNERTUBE_CONTEXT_GL":"JP"});</script></html>'),
            "/unavailable": (
                200,
                '<html><title>YouTube</title><script>ytcfg.set({"INNERTUBE_CONTEXT_GL":"HK"});</script>'
                '<body>YouTube Premium is not available in your country</body></html>',
            ),
            "/region-cn": (
                200,
                '<html><title>YouTube Premium</title><script>ytcfg.set({"INNERTUBE_CONTEXT_GL":"CN"});</script></html>',
            ),
            "/rate-limit": (429, "Too Many Requests"),
            "/unexpected": (200, "<html><body>captive portal login</body></html>"),
        }

        routes = cls.routes

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                pass

            def do_GET(self) -> None:
                status, body = routes.get(self.path, (404, "not found"))
                data = body.encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        cls.server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        cls.port = cls.server.server_address[1]
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.shutdown()
        cls.server.server_close()

    def run_check(self, url: str) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env["CAC_CHECK_YOUTUBE_URL"] = url
        script = f"set -uo pipefail\n{self.fn_src}\ncheck_youtube_premium\n"
        return subprocess.run(["bash", "-c", script], env=env, text=True, capture_output=True)

    def test_available_with_region(self) -> None:
        res = self.run_check(f"http://127.0.0.1:{self.port}/ok-jp")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(res.stdout.strip(), "YouTube Premium available (region=JP)")

    def test_unavailable_message_fails(self) -> None:
        res = self.run_check(f"http://127.0.0.1:{self.port}/unavailable")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("YouTube Premium is not available in your country", res.stdout)
        self.assertIn("region=HK", res.stdout)

    def test_cn_region_fails(self) -> None:
        res = self.run_check(f"http://127.0.0.1:{self.port}/region-cn")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("Google region=CN", res.stdout)

    def test_rate_limit_fails(self) -> None:
        res = self.run_check(f"http://127.0.0.1:{self.port}/rate-limit")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("429", res.stdout)

    def test_unexpected_html_fails(self) -> None:
        res = self.run_check(f"http://127.0.0.1:{self.port}/unexpected")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("unexpected response", res.stdout)

    def test_unreachable_fails(self) -> None:
        res = self.run_check("http://127.0.0.1:1/premium")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("request failed", res.stdout)

    def test_cac_check_registers_ytp_check(self) -> None:
        text = CAC_CHECK.read_text(encoding="utf-8")
        self.assertIn('run_check "YTP"', text)
        self.assertIn("check_youtube_premium", text)

    def test_cac_check_hardening_details(self) -> None:
        text = CAC_CHECK.read_text(encoding="utf-8")
        sshd_fn = extract_function(text, "check_sshd")
        self.assertIn("bash --noprofile --norc -c", sshd_fn)
        self.assertNotIn("bash -lc", sshd_fn)

        exit_fn = extract_function(text, "check_exit_ip")
        self.assertIn("https://ifconfig.me", exit_fn)
        self.assertIn("https://api.ipify.org", exit_fn)

        dind_fn = extract_function(text, "check_dind")
        self.assertIn("boris-dind", dind_fn)

        sbox_fn = extract_function(text, "check_unpriv_sandbox")
        self.assertIn("unshare --user --map-root-user --pid --fork --mount-proc true", sbox_fn)
        self.assertIn("apparmor_restrict_unprivileged_userns", sbox_fn)
        self.assertIn('run_check "SBOX"', text)
        self.assertIn('run_info_check "IMG"', text)

        # Item 1: Root/secret isolation checks in check_sudo_access.
        sudo_fn = extract_function(text, "check_sudo_access")
        for protected in ("/root", "/root/.cac-auth.secret", "/run/cac-secrets", "/run/cac-secrets/cac.env", "/var/lib/cac-root", "/var/lib/cac-root/data"):
            self.assertIn(protected, sudo_fn)
        self.assertIn("cac docker migrate", sudo_fn)
        self.assertNotIn("migrate --apply", sudo_fn)

        # Items 2, 8, 9, 20: Raw kernel MAC, /proc/1/*, symlink+.. traversal, process.report, and /etc/issue.net checks.
        markers_fn = extract_function(text, "check_container_traces")
        self.assertIn("/bin/cat /sys/class/net/eth0/address", markers_fn)
        self.assertIn("/proc/1/cmdline", markers_fn)
        self.assertIn("/proc/1/comm", markers_fn)
        self.assertIn("/proc/self/root/../proc/self/mountinfo", markers_fn)
        self.assertIn("/proc/self/root/../sys/class/net/eth0/address", markers_fn)
        self.assertIn("process.report.getReport", markers_fn)

        distro_fn = extract_function(text, "check_distro_mask")
        self.assertIn("/etc/issue.net", distro_fn)

    def test_image_version_check(self) -> None:
        img_fn = extract_function(CAC_CHECK.read_text(encoding="utf-8"), "check_image_version")

        def run_img(version_file: Path, cpp_check: Path) -> subprocess.CompletedProcess[str]:
            env = os.environ.copy()
            env["CAC_IMAGE_VERSION_FILE"] = str(version_file)
            env["CAC_IMAGE_CPP_CHECK"] = str(cpp_check)
            script = f"set -uo pipefail\n{img_fn}\ncheck_image_version\n"
            return subprocess.run(["bash", "-c", script], env=env, text=True, capture_output=True)

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            ver_file = tmp_path / "image-version"
            fake_cpp_check = tmp_path / "cac-cpp-check"

            # Missing version file returns non-zero (info fallback in cac-check).
            res = run_img(ver_file, fake_cpp_check)
            self.assertNotEqual(res.returncode, 0)

            # Base workstation variant (no cac-cpp-check).
            ver_file.write_text("v0.2.27\n", encoding="utf-8")
            res = run_img(ver_file, fake_cpp_check)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual(res.stdout.strip(), "v0.2.27 (workstation)")

            # Optional C++ workstation variant (executable cac-cpp-check present).
            fake_cpp_check.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            fake_cpp_check.chmod(fake_cpp_check.stat().st_mode | stat.S_IXUSR)
            res = run_img(ver_file, fake_cpp_check)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual(res.stdout.strip(), "v0.2.27 (cpp)")

    def test_workspace_write_check(self) -> None:
        ws_fn = extract_function(CAC_CHECK.read_text(encoding="utf-8"), "check_workspace_write")

        def run_ws(ws_dir: Path) -> subprocess.CompletedProcess[str]:
            env = os.environ.copy()
            env["CAC_WORKSPACE_DIR"] = str(ws_dir)
            script = f"set -uo pipefail\n{ws_fn}\ncheck_workspace_write\n"
            return subprocess.run(["bash", "-c", script], env=env, text=True, capture_output=True)

        with tempfile.TemporaryDirectory() as tmp:
            ws = Path(tmp) / "ws"
            ws.mkdir()
            res = run_ws(ws)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual(res.stdout.strip(), f"{ws} writable")

            if os.geteuid() != 0:
                ws.chmod(0o555)
                try:
                    res_ro = run_ws(ws)
                finally:
                    ws.chmod(0o755)
                self.assertNotEqual(res_ro.returncode, 0)
                self.assertEqual(res_ro.stderr.strip(), "")
                self.assertIn(f"{ws} not writable by ", res_ro.stdout)
                self.assertIn("dir owner=", res_ro.stdout)
                self.assertIn("mode=555", res_ro.stdout)

    def test_cpp_toolchain_check(self) -> None:
        text = CAC_CHECK.read_text(encoding="utf-8")
        self.assertIn('run_check "CPP"', text)
        cpp_fn = extract_function(text, "check_cpp_toolchain")

        def run_cpp(cpp_check: Path) -> subprocess.CompletedProcess[str]:
            env = os.environ.copy()
            env["CAC_IMAGE_CPP_CHECK"] = str(cpp_check)
            script = f"set -uo pipefail\n{cpp_fn}\ncheck_cpp_toolchain\n"
            return subprocess.run(["bash", "-c", script], env=env, text=True, capture_output=True)

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            fake_cpp = tmp_path / "cac-cpp-check"

            # 1) Missing executable fails with actionable hint.
            res_missing = run_cpp(fake_cpp)
            self.assertNotEqual(res_missing.returncode, 0)
            self.assertIn("is missing", res_missing.stdout)

            # 2) Passing check reports verified count.
            fake_cpp.write_text(
                "#!/bin/sh\n"
                "echo '[OK  ] GCC           13.3.0   (gcc 13.3.0)'\n"
                "echo '[OK  ] CMake         4.3.5    (cmake 4.3.5)'\n"
                "exit 0\n",
                encoding="utf-8",
            )
            fake_cpp.chmod(fake_cpp.stat().st_mode | stat.S_IXUSR)
            res_ok = run_cpp(fake_cpp)
            self.assertEqual(res_ok.returncode, 0, res_ok.stdout + res_ok.stderr)
            self.assertIn("2 pinned C++ tools verified", res_ok.stdout)

            # 3) Failing check lists failing tool names.
            fake_cpp.write_text(
                "#!/bin/sh\n"
                "echo '[OK  ] GCC           13.3.0   (gcc 13.3.0)'\n"
                "echo '[FAIL] CMake         expected=4.3.5 actual=3.28.3'\n"
                "echo '[FAIL] nvim          expected=0.12.7 actual=0.9.5'\n"
                "exit 1\n",
                encoding="utf-8",
            )
            res_fail = run_cpp(fake_cpp)
            self.assertNotEqual(res_fail.returncode, 0)
            self.assertIn("CMake,nvim", res_fail.stdout)

    def test_v0241_parallel_worker_wait_and_distro_newline_fix(self) -> None:
        text = CAC_CHECK.read_text(encoding="utf-8")
        now_fn = extract_function(text, "_cac_now_ms_into")
        run_fn = extract_function(text, "run_check")
        start_fn = extract_function(text, "_cac_par_start")
        cleanup_fn = extract_function(text, "_cac_par_cleanup")
        distro_fn = extract_function(text, "check_distro_mask")
        node_probe_fn = extract_function(text, "_load_node_identity_probe")

        # 1) Parallel worker wait executes in the parent shell (never inside a subshell),
        # waits for a 250ms background worker, and reports real worker elapsed ms >= 200ms.
        par_script = f"""
set -uo pipefail
PASS=PASS
FAIL=FAIL
errors=0
_CAC_PAR_DIR="$(mktemp -d)"
_CAC_PAR_PIDS=()
{now_fn}
{run_fn}
{cleanup_fn}
trap _cac_par_cleanup EXIT
{start_fn}
slow_probe() {{ sleep 0.25; echo "probe-ok-198.51.100.77"; }}
_cac_par_start slow slow_probe
run_check "EXIT" "failed" _cac_par_read slow slow_probe
printf 'ERRORS=%d\\n' "$errors"
"""
        res = subprocess.run(["bash", "-c", par_script], text=True, capture_output=True)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("PASS  probe-ok-198.51.100.77", res.stdout)
        self.assertIn("ERRORS=0", res.stdout)
        m = re.search(r"\((\d+)ms\)", res.stdout)
        self.assertIsNotNone(m, res.stdout)
        self.assertGreaterEqual(int(m.group(1)), 200, res.stdout)

        # 2) _load_node_identity_probe trims trailing newline on /etc/os-release so
        # check_distro_mask matches $(cat /etc/os-release) without false failure.
        self.assertIn('.replace(/\\r?\\n+$/, "")', node_probe_fn)
        self.assertIn('node_release_text="${node_release_text%$\'\\n\'}"', distro_fn)

    def test_http_exit_and_verbose_rtt_timing_breakdown(self) -> None:
        text = CAC_CHECK.read_text(encoding="utf-8")
        fmt_fn = extract_function(text, "_cac_fmt_curl_timing")
        http_fn = extract_function(text, "check_http")
        valid_fn = extract_function(text, "_valid_exit_ipv4")
        exit_fn = extract_function(text, "check_exit_ip")
        rtt_fn = extract_function(text, "check_rtt_breakdown")

        class _TimingHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                pass

            def do_GET(self) -> None:
                if self.path == "/ip":
                    body = b"203.0.113.42\n"
                    self.send_response(200)
                elif self.path == "/204":
                    body = b""
                    self.send_response(204)
                elif self.path == "/fail":
                    body = b"err"
                    self.send_response(503)
                else:
                    body = b"ok"
                    self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        srv = http.server.HTTPServer(("127.0.0.1", 0), _TimingHandler)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            # 1) Pure formatting helper converts seconds to phase ms cleanly.
            res_fmt = subprocess.run(
                ["bash", "-c", f"set -uo pipefail\n{fmt_fn}\n_cac_fmt_curl_timing '0.003|0.015|0.105|0.155|0.160'\n"],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(res_fmt.stdout.strip(), "dns=3ms tcp=12ms tls=90ms ttfb=155ms total=160ms")

            # 2) check_http prints status code plus [dns=... tcp=... tls=... ttfb=... total=...].
            res_http = subprocess.run(
                ["bash", "-c", f"set -uo pipefail\n{fmt_fn}\n{http_fn}\ncheck_http\n"],
                env={**os.environ, "CAC_CHECK_HTTP_URL": f"http://127.0.0.1:{port}/ok"},
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertRegex(
                res_http.stdout.strip(),
                r"^http://127\.0\.0\.1:\d+/ok → 200 \[dns=\d+ms tcp=\d+ms tls=\d+ms ttfb=\d+ms total=\d+ms\]$",
            )

            # 3) check_exit_ip keeps bare IPv4 as first token AND remains parseable by _dk_check_exit_ipv4.
            res_exit = subprocess.run(
                ["bash", "-c", f"set -uo pipefail\n{fmt_fn}\n{valid_fn}\n{exit_fn}\ncheck_exit_ip\n"],
                env={**os.environ, "CAC_CHECK_EXIT_URLS": f"http://127.0.0.1:{port}/ip"},
                capture_output=True,
                text=True,
                check=True,
            )
            exit_line = res_exit.stdout.strip()
            self.assertRegex(
                exit_line,
                r"^203\.0\.113\.42 \[dns=\d+ms tcp=\d+ms tls=\d+ms ttfb=\d+ms total=\d+ms\]$",
            )
            parsed_ip = subprocess.run(
                [
                    "bash",
                    "-c",
                    f"source '{ROOT}/src/cmd_docker_diag.sh'\n_dk_check_exit_ipv4\n",
                ],
                input=f"[EXIT ] ok  {exit_line} (25ms)\n",
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(parsed_ip.stdout.strip(), "203.0.113.42")

            # 4) Default CAC_CHECK_RTT_URL uses an uncached host distinct from check_http (www.google.com)
            #    so [HTTP ] does not pre-warm [RTT ] cold-vs-cached DNS comparison; env override still works.
            self.assertIn(
                'CAC_CHECK_RTT_URL:-https://connectivitycheck.gstatic.com/generate_204',
                rtt_fn,
            )
            self.assertNotIn("www.google.com", rtt_fn)

            # 5) check_rtt_breakdown succeeds on 204 and fails on 503.
            res_rtt = subprocess.run(
                ["bash", "-c", f"set -uo pipefail\n{fmt_fn}\n{rtt_fn}\ncheck_rtt_breakdown\n"],
                env={**os.environ, "CAC_CHECK_RTT_URL": f"http://127.0.0.1:{port}/204"},
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("1st=[dns=", res_rtt.stdout)
            self.assertIn("2nd(cached-dns)=[dns=", res_rtt.stdout)

            res_rtt_fail = subprocess.run(
                ["bash", "-c", f"set -uo pipefail\n{fmt_fn}\n{rtt_fn}\ncheck_rtt_breakdown\n"],
                env={**os.environ, "CAC_CHECK_RTT_URL": f"http://127.0.0.1:{port}/fail"},
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_rtt_fail.returncode, 0)
        finally:
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    unittest.main()
