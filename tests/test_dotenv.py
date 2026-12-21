from __future__ import annotations

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from docker.lib import dotenv


def _find_docker_compose() -> list[str] | None:
    standalone = shutil.which("docker-compose")
    if standalone:
        return [standalone]
    for candidate in (
        "/Applications/OrbStack.app/Contents/MacOS/xbin/docker-compose",
        "/Applications/Docker.app/Contents/Resources/cli-plugins/docker-compose",
        "/usr/local/lib/docker/cli-plugins/docker-compose",
        "/usr/libexec/docker/cli-plugins/docker-compose",
        "/opt/homebrew/lib/docker/cli-plugins/docker-compose",
    ):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return [candidate]
    return None


class DotenvTests(unittest.TestCase):
    def test_parse_compose_style_values_without_shell_expansion(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / ".env"
            path.write_text(
                "PLAIN=hello world\n"
                "QUOTED='literal $HOME; $(touch /tmp/never)'\n"
                "BACKSLASH='C:\\projects\\cac'\n"
                'DOUBLE="line\\nvalue"\n'
                'LEGACY_DOUBLE="literal $UNESCAPED and \\$ESCAPED"\n'
                "URL=https://example.test/path#fragment # comment\n",
                encoding="utf-8",
            )
            self.assertEqual(
                dict(dotenv.parse(path)),
                {
                    "PLAIN": "hello world",
                    "QUOTED": "literal $HOME; $(touch /tmp/never)",
                    "BACKSLASH": "C:\\projects\\cac",
                    "DOUBLE": "line\nvalue",
                    "LEGACY_DOUBLE": "literal $UNESCAPED and $ESCAPED",
                    "URL": "https://example.test/path#fragment",
                },
            )

    def test_atomic_update_round_trips_special_characters(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / ".env"
            value = "folder with spaces/$HOME/'quoted'/back\\slash/${BRACE}/$(cmd)"
            dotenv._replace(path, {"CAC_DATA": value}, set())
            self.assertEqual(dict(dotenv.parse(path))["CAC_DATA"], value)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            dotenv._replace(path, {}, {"CAC_DATA"})
            self.assertNotIn("CAC_DATA", dict(dotenv.parse(path)))

    def test_multiline_and_backslash_values_round_trip(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / ".env"
            dotenv._replace(
                path,
                {
                    "WIN_PATH": r"C:\projects\cac",
                    "MULTILINE": "line1\nline2",
                    "EMPTY_KEY": "",
                },
                set(),
            )
            parsed = dict(dotenv.parse(path))
            self.assertEqual(parsed["WIN_PATH"], r"C:\projects\cac")
            self.assertEqual(parsed["MULTILINE"], "line1\nline2")
            self.assertEqual(parsed["EMPTY_KEY"], "")
            self.assertIn("WIN_PATH='C:\\projects\\cac'", path.read_text(encoding="utf-8"))

    def test_compose_cli_round_trip_preserves_literal_dollars_and_quotes(self) -> None:
        cases = {
            "SINGLE_AND_VAR": "p'ass$FOO",
            "SINGLE_AND_BRACE": "p'ass${FOO:-fallback}",
            "SINGLE_AND_CMD": "p'ass$(echo unsafe)",
            "SINGLE_AND_DOUBLED": "p'ass$$FOO$",
            "MULTILINE_VAR": "line1\n$FOO\r\"quote\"\t\\trail\\",
            "PLAIN_DOLLAR": "plain$FOO${FOO}",
        }
        with tempfile.TemporaryDirectory() as directory:
            base = Path(directory)
            env_path = base / ".env"
            dotenv._replace(env_path, cases, set())

            parsed = dict(dotenv.parse(env_path))
            self.assertEqual(parsed, cases)
            self.assertEqual(dotenv.read_dotenv(str(env_path)), cases)

            raw_env = env_path.read_text(encoding="utf-8")
            self.assertIn(r"\$FOO", raw_env)

            compose_cmd = _find_docker_compose()
            if compose_cmd is None:
                return

            compose_path = base / "docker-compose.yml"
            env_mapping = "".join(f"      {k}: ${{{k}}}\n" for k in cases)
            compose_path.write_text(
                "services:\n  probe:\n    image: alpine:3.20\n    environment:\n" + env_mapping,
                encoding="utf-8",
            )
            proc_env = dict(os.environ, DOCKER_CONFIG=directory, HOME=directory, FOO="EXPANDED_UNEXPECTED")
            proc = subprocess.run(
                [*compose_cmd, "-f", str(compose_path), "--env-file", str(env_path), "config", "--format", "json"],
                capture_output=True,
                text=True,
                env=proc_env,
                check=True,
            )
            rendered = json.loads(proc.stdout)["services"]["probe"]["environment"]
            for key, expected in cases.items():
                # `docker compose config` escapes literal `$` as `$$` in rendered compose output.
                actual = rendered[key].replace("$$", "$")
                self.assertEqual(actual, expected, f"mismatch for {key}")

    def test_value_stdin_set_batch_and_force_mode(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            env_path = Path(directory) / ".env"
            env_path.write_text("OLD=1\nKEEP=yes\n", encoding="utf-8")
            env_path.chmod(0o644)
            script = Path(__file__).resolve().parents[1] / "docker/lib/dotenv.py"
            subprocess.run(
                [sys.executable, str(script), str(env_path), "set", "--value-stdin", "--mode", "0600", "SECRET"],
                input="s'ecret\\$val\nline2",
                text=True,
                check=True,
            )
            self.assertEqual(stat.S_IMODE(env_path.stat().st_mode), 0o600)
            self.assertEqual(dict(dotenv.parse(env_path))["SECRET"], "s'ecret\\$val\nline2")
            subprocess.run(
                [sys.executable, str(script), str(env_path), "set-batch", "--mode", "0600"],
                input=json.dumps({"OLD": None, "NEW_KEY": "val123"}),
                text=True,
                check=True,
            )
            parsed = dict(dotenv.parse(env_path))
            self.assertNotIn("OLD", parsed)
            self.assertEqual(parsed["KEEP"], "yes")
            self.assertEqual(parsed["NEW_KEY"], "val123")

    def test_set_batch_nul_preserves_comments_empty_large_values_and_mode(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            env_path = Path(directory) / ".env"
            env_path.write_text("# user comment\nKEEP=yes\nREMOVE_ME=old\n", encoding="utf-8")
            env_path.chmod(0o644)
            script = Path(__file__).resolve().parents[1] / "docker/lib/dotenv.py"
            big_val = "A" * 160_000
            payload = (
                b"S\0EMPTY_VAL\0\0"
                b"S\0SPECIAL\0p'ass$FOO\nline2\\end\0"
                b"S\0CAC_SINGBOX_CONFIG_B64\0" + big_val.encode("ascii") + b"\0"
                b"D\0REMOVE_ME\0"
            )
            subprocess.run(
                [sys.executable, str(script), str(env_path), "set-batch", "--mode", "0600", "--nul"],
                input=payload,
                check=True,
            )
            self.assertEqual(stat.S_IMODE(env_path.stat().st_mode), 0o600)
            raw_text = env_path.read_text(encoding="utf-8")
            self.assertIn("# user comment\n", raw_text)
            parsed = dict(dotenv.parse(env_path))
            self.assertNotIn("REMOVE_ME", parsed)
            self.assertEqual(parsed["KEEP"], "yes")
            self.assertEqual(parsed["EMPTY_VAL"], "")
            self.assertEqual(parsed["SPECIAL"], "p'ass$FOO\nline2\\end")
            self.assertEqual(parsed["CAC_SINGBOX_CONFIG_B64"], big_val)

            # export0 handles >150 KB payloads cleanly without truncation.
            proc = subprocess.run(
                [sys.executable, str(script), str(env_path), "export0"],
                capture_output=True,
                check=True,
            )
            tokens = proc.stdout.split(b"\0")
            if tokens and tokens[-1] == b"":
                tokens.pop()
            exported = {tokens[i].decode("utf-8"): tokens[i + 1].decode("utf-8") for i in range(0, len(tokens), 2)}
            self.assertEqual(exported["CAC_SINGBOX_CONFIG_B64"], big_val)

    def test_empty_assignment_with_inline_comment_parses_empty(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            env_path = Path(directory) / ".env"
            env_path.write_text(
                "CAC_FAKE_UID=   # auto UID\n"
                "CAC_DIND_MODE=\t# auto mode\n"
                "LITERAL_HASH=#ff0000\n",
                encoding="utf-8",
            )
            parsed = dict(dotenv.parse(env_path))
            self.assertEqual(parsed["CAC_FAKE_UID"], "")
            self.assertEqual(parsed["CAC_DIND_MODE"], "")
            self.assertEqual(parsed["LITERAL_HASH"], "#ff0000")

    def test_concurrent_updates_are_locked_and_reads_create_no_lockfile(self) -> None:
        script = Path(__file__).resolve().parents[1] / "docker/lib/dotenv.py"
        with tempfile.TemporaryDirectory() as directory:
            env_path = Path(directory) / ".env"
            env_path.write_text("BASE=1\n", encoding="utf-8")
            # Read-only commands must never create a lock file.
            subprocess.run([sys.executable, str(script), str(env_path), "get", "BASE"], check=True, capture_output=True)
            subprocess.run([sys.executable, str(script), str(env_path), "has", "BASE"], check=True, capture_output=True)
            subprocess.run([sys.executable, str(script), str(env_path), "export0"], check=True, capture_output=True)
            self.assertEqual(sorted(os.listdir(directory)), [".env"])

            # Spawn parallel subprocesses updating distinct keys concurrently; none may be lost.
            procs = [
                subprocess.Popen(
                    [sys.executable, str(script), str(env_path), "set", "--mode", "0600", f"KEY_{i}", f"VAL_{i}"]
                )
                for i in range(16)
            ]
            for proc in procs:
                self.assertEqual(proc.wait(), 0)
            parsed = dict(dotenv.parse(env_path))
            self.assertEqual(parsed["BASE"], "1")
            for i in range(16):
                self.assertEqual(parsed.get(f"KEY_{i}"), f"VAL_{i}")

            # run-locked executes nested dotenv writes (including multi-file A -> B -> A) without deadlocking.
            env_b = Path(directory) / ".env-b"
            subprocess.run(
                [
                    sys.executable,
                    str(script),
                    str(env_path),
                    "run-locked",
                    "--",
                    sys.executable,
                    str(script),
                    str(env_b),
                    "run-locked",
                    "--",
                    sys.executable,
                    str(script),
                    str(env_path),
                    "set",
                    "--mode",
                    "0600",
                    "LOCKED_NESTED",
                    "ok",
                ],
                check=True,
                timeout=15,
            )
            self.assertEqual(dict(dotenv.parse(env_path))["LOCKED_NESTED"], "ok")

            # In-process multithreaded _replace() calls must be serialized without losing updates.
            import threading

            errors: list[BaseException] = []

            def worker(idx: int) -> None:
                try:
                    dotenv._replace(env_path, {f"THREAD_{idx}": f"TVAL_{idx}"}, set())
                except BaseException as exc:  # pragma: no cover
                    errors.append(exc)

            threads = [threading.Thread(target=worker, args=(i,)) for i in range(12)]
            for t in threads:
                t.start()
            for t in threads:
                t.join()
            self.assertEqual(errors, [])
            parsed_mt = dict(dotenv.parse(env_path))
            for i in range(12):
                self.assertEqual(parsed_mt.get(f"THREAD_{i}"), f"TVAL_{i}")

            # Signal-killed child exit code maps to 128 + signum, and missing command exits 127 cleanly.
            sig_proc = subprocess.run(
                [
                    sys.executable,
                    str(script),
                    str(env_path),
                    "run-locked",
                    "--",
                    sys.executable,
                    "-c",
                    "import os, signal; os.kill(os.getpid(), signal.SIGKILL)",
                ],
                capture_output=True,
            )
            self.assertEqual(sig_proc.returncode, 137)
            missing_proc = subprocess.run(
                [
                    sys.executable,
                    str(script),
                    str(env_path),
                    "run-locked",
                    "--",
                    "/nonexistent/cac-missing-cmd",
                ],
                capture_output=True,
            )
            self.assertEqual(missing_proc.returncode, 127)

            # Symlink at .env.lock is refused via O_NOFOLLOW.
            sym_dir = Path(directory) / "symtest"
            sym_dir.mkdir()
            target_file = sym_dir / "victim"
            target_file.write_text("keep", encoding="utf-8")
            (sym_dir / ".env.lock").symlink_to(target_file)
            with self.assertRaises(OSError):
                dotenv._replace(sym_dir / ".env", {"A": "1"}, set())


if __name__ == "__main__":
    unittest.main()
