from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "docker" / "lib"))

import mounts  # noqa: E402


class MountsRenderTests(unittest.TestCase):
    def test_table_driven_sync_and_idempotent_check(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            home = base / "home"
            home.mkdir()
            d1 = base / "proj_a"
            d2 = base / "proj_$b"
            d1.mkdir()
            d2.mkdir()

            cases = [
                ("missing_state_no_compose", None, False),
                ("empty_list", [], False),
                ("single_item", [{"host_path": str(d1), "container_path": "/mnt/a", "mode": "rw"}], True),
                (
                    "multi_unsorted_and_dollar",
                    [
                        {"host_path": str(d2), "container_path": "/mnt/z$dir", "mode": "rw"},
                        {"host_path": str(d1), "container_path": "/mnt/a", "mode": "rw"},
                    ],
                    True,
                ),
            ]

            for name, payload, expect_compose in cases:
                with self.subTest(case=name):
                    case_dir = base / name
                    case_dir.mkdir()
                    state_path = case_dir / "mounts.json"
                    compose_path = case_dir / "docker-compose.mounts.yml"
                    if payload is not None:
                        state_path.write_text(json.dumps(payload), encoding="utf-8")

                    if expect_compose:
                        self.assertTrue(mounts.check_mounts_compose(state_path, compose_path, home_env=str(home)))
                    else:
                        self.assertFalse(mounts.check_mounts_compose(state_path, compose_path, home_env=str(home)))

                    mounts.sync_mounts_compose(state_path, compose_path, home_env=str(home))
                    self.assertEqual(compose_path.exists(), expect_compose)
                    # Second preview after applying once MUST always report no changes!
                    self.assertFalse(mounts.check_mounts_compose(state_path, compose_path, home_env=str(home)))
                    # Even if stale compose existed alongside empty list, sync removes it and next check is clean.
                    if not expect_compose:
                        compose_path.write_text("stale: true\n", encoding="utf-8")
                        self.assertTrue(mounts.check_mounts_compose(state_path, compose_path, home_env=str(home)))
                        mounts.sync_mounts_compose(state_path, compose_path, home_env=str(home))
                        self.assertFalse(compose_path.exists())
                        self.assertFalse(mounts.check_mounts_compose(state_path, compose_path, home_env=str(home)))

            # Verify sorting and $ -> $$ escaping in multi_unsorted_and_dollar output.
            multi_yaml = (base / "multi_unsorted_and_dollar" / "docker-compose.mounts.yml").read_text(encoding="utf-8")
            self.assertLess(multi_yaml.index('"/mnt/a"'), multi_yaml.index('"/mnt/z$$dir"'))
            self.assertIn("proj_$$b", multi_yaml)

    def test_invalid_json_reports_error_and_preserves_existing_compose(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            state_path = base / "mounts.json"
            compose_path = base / "docker-compose.mounts.yml"
            state_path.write_text("{not valid json", encoding="utf-8")
            compose_path.write_text("# original compose\n", encoding="utf-8")

            script = ROOT / "docker" / "lib" / "mounts.py"
            check_proc = subprocess.run(
                [sys.executable, str(script), "check", str(state_path), str(compose_path)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(check_proc.returncode, 2)
            self.assertTrue(check_proc.stderr.strip())

            sync_proc = subprocess.run(
                [sys.executable, str(script), "sync", str(state_path), str(compose_path)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(sync_proc.returncode, 2)
            self.assertEqual(compose_path.read_text(encoding="utf-8"), "# original compose\n")

    def test_reserved_target_and_unsafe_host_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            home = base / "home"
            (home / ".ssh").mkdir(parents=True)
            state_path = base / "mounts.json"
            compose_path = base / "docker-compose.mounts.yml"

            state_path.write_text(
                json.dumps([{"host_path": str(home / ".ssh"), "container_path": "/mnt/ssh"}]),
                encoding="utf-8",
            )
            with self.assertRaises(ValueError):
                mounts.render_mounts_compose(state_path, home_env=str(home), allow_unsafe=False)
            # allow_unsafe=True permits host path but still rejects reserved container target.
            self.assertIsNotNone(mounts.render_mounts_compose(state_path, home_env=str(home), allow_unsafe=True))

            state_path.write_text(
                json.dumps([{"host_path": str(base), "container_path": "/etc/custom"}]),
                encoding="utf-8",
            )
            with self.assertRaises(ValueError):
                mounts.render_mounts_compose(state_path, home_env=str(home), allow_unsafe=True)

            # /root, /var, and /var/lib/docker must be blocked by default.
            for unsafe_host in ("/root", "/root/.ssh", "/var", "/var/lib/docker", "/var/lib/docker/volumes"):
                state_path.write_text(
                    json.dumps([{"host_path": unsafe_host, "container_path": "/mnt/data"}]),
                    encoding="utf-8",
                )
                with self.assertRaises(ValueError, msg=f"expected block for {unsafe_host}"):
                    mounts.render_mounts_compose(state_path, home_env=str(home), allow_unsafe=False)

            # Symlink host path is emitted as resolved realpath (prevents TOCTOU symlink swap).
            real_proj = base / "real-project"
            real_proj.mkdir()
            link_proj = base / "link-project"
            link_proj.symlink_to(real_proj)
            state_path.write_text(
                json.dumps([{"host_path": str(link_proj), "container_path": "/mnt/proj"}]),
                encoding="utf-8",
            )
            rendered = mounts.render_mounts_compose(state_path, home_env=str(home), allow_unsafe=False)
            self.assertIsNotNone(rendered)
            self.assertIn(str(real_proj.resolve()), rendered)

    def test_rejects_leading_double_slash_reserved_targets(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            host_dir = Path(tmp) / "ok"
            host_dir.mkdir()
            state = Path(tmp) / "mounts.json"
            for bad_target in ("//etc", "//root", "//workspace", "//home/cherny", "//usr/bin", "//"):
                state.write_text(
                    json.dumps([{"host_path": str(host_dir), "container_path": bad_target}]),
                    encoding="utf-8",
                )
                with self.assertRaises(ValueError, msg=f"expected {bad_target} to be rejected"):
                    mounts.render_mounts_compose(state, home_env=tmp)

    def test_darwin_case_insensitive_sensitive_host_blocking(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            home = base / "Users" / "Alice"
            (home / ".SSH").mkdir(parents=True)
            (home / ".CAC" / "sub").mkdir(parents=True)
            state = base / "mounts.json"

            with mock.patch.object(sys, "platform", "darwin"):
                for unsafe_host in (
                    str(home / ".SSH"),
                    str(home / ".CAC"),
                    str(home / ".CAC" / "sub"),
                    "/ETC",
                    "/ETC/passwd",
                    "/ROOT",
                ):
                    state.write_text(
                        json.dumps([{"host_path": unsafe_host, "container_path": "/mnt/data"}]),
                        encoding="utf-8",
                    )
                    with self.assertRaises(ValueError, msg=f"expected darwin case-insensitive block for {unsafe_host}"):
                        mounts.render_mounts_compose(state, home_env=str(home), allow_unsafe=False)


if __name__ == "__main__":
    unittest.main()
