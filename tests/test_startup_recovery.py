"""Exercise startup failure paths without touching a running Docker stack."""
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ENTRY = (ROOT / "docker/entrypoint.sh").read_text()
DESKTOP_MOD = (ROOT / "docker/entrypoint.d/30_desktop_supervise.sh").read_text()


def run_shell(script, *args):
    return subprocess.run(["bash", "-eu", "-c", script, "test", *args],
                          cwd=ROOT, text=True, capture_output=True, timeout=8)


class StartupRecovery(unittest.TestCase):
    def test_private_summary_precedes_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = run_shell(r"""
                source src/cmd_docker_runtime.sh
                CAC_DIR=$1
                _warn() { :; }
                _info() { :; }
                _dk_compose() {
                    case "$1" in
                        ps) echo fake ;;
                        down) grep -q openbox "$CAC_DIR"/startup-failure.* && touch "$CAC_DIR/down" ;;
                    esac
                }
                _dk_host_docker() {
                    case "$1" in
                        inspect) echo 'main exit=1 health=unhealthy' ;;
                        logs) printf '%s\r\n' 'CAC_ENABLE_DESKTOP=1 but openbox is not installed' \
                            '[entrypoint] failed at line 41: password=SECRET' \
                            'Starting virtual desktop SECRET' 'token=SECRET' ;;
                    esac
                }
                _dk_abort_startup
            """, tmp)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue((Path(tmp) / "down").exists())
            report, = Path(tmp).glob("startup-failure.*")
            self.assertEqual(report.stat().st_mode & 0o077, 0)
            self.assertIn("exit=1", report.read_text())
            self.assertIn("failed at line 41", report.read_text())
            self.assertNotIn("SECRET", report.read_text() + result.stderr + result.stdout)

    def test_cleanup_without_docker_diagnostics(self):
        result = run_shell("""
            source src/cmd_docker_runtime.sh
            _warn() { :; }
            _dk_compose() {
                if [[ "$1" == down ]]; then exit 42; fi
                return 1
            }
            _dk_abort_startup
        """)
        self.assertEqual(result.returncode, 42)

    def test_supervisor_retries_before_blocking(self):
        recover = DESKTOP_MOD[DESKTOP_MOD.index("recover_desktop() {"):DESKTOP_MOD.index("start_desktop_session() {")]
        loop = ENTRY[ENTRY.index("_desktop_delay=1\n"): ]
        result = run_shell(recover + r"""
            CURRENT_RUNTIME_UID=1001 CURRENT_RUNTIME_GID=1001
            CAC_ENABLE_SSH=0 CAC_ENABLE_DESKTOP=1
            _SSHD_PID='' _OPENBOX_PID='' _DBUS_PID='' _XVFB_PID=''
            tries=0
            start_desktop_xvfb() { echo xvfb; _XVFB_PID=$$; }
            start_desktop_dbus() { echo bus; _DBUS_PID=$$; }
            start_desktop_openbox() {
                tries=$((tries+1))
                [[ "$tries" -ge 3 ]] || return 1
                _OPENBOX_PID=$$
            }
            sleep() { echo "delay=$1"; }
            wait() {
                if [[ "$1" == -n ]]; then echo "ready=$tries"; exit 0; fi
                builtin wait "$1"
            }
        """ + loop)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines()[1:],
                         ["xvfb", "bus", "delay=1", "delay=2", "ready=3"])

    def test_health_requires_all_desktop_services_when_enabled(self):
        compose = (ROOT / "docker/docker-compose.yml").read_text()
        line = next(line for line in compose.splitlines() if "runtime-ready" in line)
        command = json.loads(line.split("test: ", 1)[1])[-1].replace("$$", "$")
        desktop = command[command.index('{ [ "${CAC_ENABLE_DESKTOP'):]
        for enabled, missing, expected in [
                ("1", "", 0), ("1", "openbox", 1), ("1", "Xvfb", 1),
                ("1", "dbus-daemon", 1), ("1", "socket", 1), ("0", "Xvfb", 0)]:
            result = run_shell("""
                CAC_FAKE_USER=example
                missing=$1
                pgrep() { [[ "$2" != "$missing" ]]; }
                id() { echo 1001; }
                test() { [[ "$missing" != socket && "$2" == /run/user/1001/bus ]]; }
            """ + desktop.replace('${CAC_ENABLE_DESKTOP:-1}', enabled), missing)
            self.assertEqual(result.returncode, expected, (missing, result.stderr))
