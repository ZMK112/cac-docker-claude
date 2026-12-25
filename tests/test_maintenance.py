import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("benchmark", ROOT / "scripts/benchmark.py")
bench = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bench)


def shell(script, stdin=""):
    return subprocess.run(["bash", "-euo", "pipefail", "-c", """
        source src/cmd_docker.sh
        _info() { :; }
        _warn() { :; }
        _err() { :; }
        _dk_init_readonly() { :; }
        _dk_host_docker() { echo "$*"; }
    """ + script], cwd=ROOT, text=True, input=stdin, capture_output=True, timeout=8)


class MaintenanceTests(unittest.TestCase):
    def test_exit_ip_output(self):
        for status in ("ok", "PASS", "\033[32mok\033[0m"):
            output = shell("_dk_check_exit_ipv4", f"[EXIT ] {status}  192.0.2.5 (35ms)\r\n")
            self.assertEqual(output.stdout, "192.0.2.5\n", output.stderr)
        for line in ("[EXIT ] failed 10.1.2.3", "[EXIT ] ok 256.0.0.1", "[DNS  ] ok 10.1.1.1",
                     "[EXIT ] ok 1.2.3", "[EXIT ] ok 1.2.3.4junk"):
            self.assertEqual(shell("_dk_check_exit_ipv4", line).stdout, "")

    def test_stats_no_fallback_to_unrelated_containers(self):
        self.assertEqual(shell('_dk_compose() { :; }; _dk_cmd_stats').stdout, "")
        for flag, expected in (("", "stats --no-stream a b"), ("--watch", "stats a b")):
            result = shell('_dk_compose() { echo a; echo b; }; _dk_cmd_stats ' + flag)
            self.assertEqual(result.stdout.strip(), expected, result.stderr)

    def test_cleanup_keeps_two_newest_and_protected(self):
        fixture = r"""
        _dk_image=main _dk_net_image=net
        _dk_host_docker() {
          case "$1 $2" in
            "image inspect") echo current ;;
            "ps -aq") echo container ;;
            "inspect -f") echo running ;;
            "image ls")
              printf '%s\t%s\t%s\t1GB\told\n' old repo v1.0.9 current repo v1.0.11 \
                last repo v1.0.10 running repo v1.0.8 custom repo test other side v0.1.1 ;;
            *) echo "$*" ;;
          esac
        }
        """
        result = shell(fixture + "_dk_cmd_clean --dry-run")
        self.assertEqual(result.stdout, "repo:v1.0.9\t1GB\told\n", result.stderr)
        result = shell(fixture + "_dk_cmd_clean --apply")
        self.assertEqual(result.stdout, "image rm repo:v1.0.9\n", result.stderr)

    def test_cache_requires_explicit_apply(self):
        self.assertEqual(shell("_dk_cmd_clean --cache").stdout, "system df\n")
        for args in ("--apply --dry-run", "--apply --unknown"):
            result = shell("_dk_cmd_clean --cache " + args)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
        self.assertEqual(shell("_dk_cmd_clean --cache --apply").stdout,
                         "builder prune --filter until=336h --force\n")

    def test_benchmark_formats_and_limits(self):
        self.assertEqual(bench.median_ms({"median": 0.01}), 10)
        self.assertEqual(bench.median_ms({"measurements": [
            {"time_wall_clock": {"unit": "second", "value": t}} for t in (.005, .01, .02)
        ]}), 10)
        base = {"host": "Linux", "median_ms": {"help": 10},
                "image": {"repo": "test", "platform": "arm64", "bytes": 100}}
        self.assertFalse(bench.regressions(base, base))
        bad = dict(base, median_ms={"help": 30}, image=dict(base["image"], bytes=110))
        self.assertEqual(len(bench.regressions(base, bad)), 2)
        with self.assertRaises(ValueError):
            bench.regressions(base, dict(base, host="Darwin"))

        sc_base = {
            "host": "Linux",
            "scenarios": {
                "status_dind_on": {"warmed_median_ms": 100.0, "docker_calls_total": 4},
            },
        }
        self.assertFalse(bench.regressions(sc_base, sc_base))
        sc_slow = {
            "host": "Linux",
            "scenarios": {
                "status_dind_on": {"warmed_median_ms": 130.0, "docker_calls_total": 4},
            },
        }
        self.assertEqual(len(bench.regressions(sc_base, sc_slow)), 1)
        sc_more_calls = {
            "host": "Linux",
            "scenarios": {
                "status_dind_on": {"warmed_median_ms": 100.0, "docker_calls_total": 5},
            },
        }
        self.assertEqual(len(bench.regressions(sc_base, sc_more_calls)), 1)

    def test_benchmark_cache_suite_and_call_log_parser(self):
        cache_res = bench.run_cache_suite()
        cases = cache_res["cases"]
        for prefix in ("env", "clip"):
            self.assertTrue(cases[f"{prefix}:consecutive_30"]["ok"])
            self.assertEqual(cases[f"{prefix}:consecutive_30"]["python_parses"], 1)
            for name in ("same_length_overwrite", "atomic_replace", "symlink_switch"):
                self.assertTrue(cases[f"{prefix}:{name}"]["ok"], f"{prefix}:{name}")
                self.assertGreaterEqual(cases[f"{prefix}:{name}"]["python_parses"], 1)
        with tempfile.TemporaryDirectory() as tmp:
            log_path = Path(tmp) / "calls.log"
            log_path.write_text("compose ps\ninspect\ncompose ps\nimage inspect\n", encoding="utf-8")
            total, comp, by_cmd = bench.parse_docker_call_log(log_path)
            self.assertEqual((total, comp), (4, 2))
            self.assertEqual(by_cmd, {"compose ps": 2, "image inspect": 1, "inspect": 1})

    def test_release_preview(self):
        for args, expected in [(["v99.0.0"], 0), (["v99.0.0", "--deploy"], 2),
                               (["invalid", "--publish"], 2), (["v0.0.1"], 1)]:
            result = subprocess.run(["bash", "scripts/release.sh", *args], cwd=ROOT,
                                    capture_output=True, timeout=5)
            self.assertEqual(result.returncode, expected, result.stderr)

    def test_resource_alerts(self):
        script = """
        _dk_dind_enabled() { return 1; }
        _dk_compose() { echo main; }
        _dk_host_docker() {
          case "$1" in
            inspect) echo '/main running 0 healthy cac'; echo '/gw running 0 healthy net' ;;
            stats) echo 'main 0.5% 89% 32' ;;
          esac
        }
        _dk_cmd_stats --alerts
        """
        result = shell(script)
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("WARN main", result.stdout)
        self.assertEqual(shell(script.replace("89%", "40%")).returncode, 0)

        normal = script.replace("89%", "40%")
        for change, expected in [
            (normal.replace("healthy cac", "healthy other"), "missing workstation"),
            (normal.replace("healthy net", "healthy other"), "missing gateway"),
            (normal.replace("return 1", "return 0"), "missing dind"),
        ]:
            result = shell(change)
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn(expected, result.stdout)

    def test_resume_rejects_modified_assets(self):
        spec = importlib.util.spec_from_file_location("publisher", ROOT / "scripts/publish-assets.py")
        publisher = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(publisher)
        local = {"first": "sha256:1", "second": "sha256:2"}
        uploaded = [{"name": "first", "digest": "sha256:1"}]
        self.assertEqual(publisher.missing(local, uploaded), ["second"])
        with self.assertRaises(ValueError):
            publisher.missing(local, uploaded * 2)
        with self.assertRaises(ValueError):
            publisher.missing(local, [{"name": "first", "digest": "sha256:wrong"}])
