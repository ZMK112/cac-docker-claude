from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "docker/lib/preserved_state.py"


class PreservedStateTests(unittest.TestCase):
    def _run(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(TOOL), *args],
            capture_output=True,
            text=True,
            check=False,
        )

    def _make_install_layout(self, root: Path, cac_data_val: str | None) -> tuple[Path, Path]:
        src_dir = root / ".cac/source"
        docker_dir = src_dir / "docker"
        (docker_dir / "lib").mkdir(parents=True, exist_ok=True)
        (docker_dir / "data/home").mkdir(parents=True, exist_ok=True)
        (docker_dir / "data/home/default.txt").write_text("default-ok\n", encoding="utf-8")
        if cac_data_val is not None:
            (docker_dir / ".env").write_text(f"CAC_DATA={cac_data_val}\n", encoding="utf-8")
        return src_dir, docker_dir

    def test_custom_relative_and_nested_data_dir_planned_and_verified(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_dir, docker_dir = self._make_install_layout(root, "./custom/state-local")
            custom_dir = docker_dir / "custom/state-local/home"
            custom_dir.mkdir(parents=True, exist_ok=True)
            (custom_dir / "secret.txt").write_text("keep-me\n", encoding="utf-8")

            manifest = root / "manifest.json"
            res = self._run(
                "plan",
                "--source-dir",
                str(src_dir),
                "--docker-dir",
                str(docker_dir),
                "--incoming-src",
                str(ROOT),
                "--manifest-out",
                str(manifest),
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            plan = json.loads(res.stdout)
            self.assertIn("docker/data", plan["source_excludes"])
            self.assertIn("docker/custom/state-local", plan["source_excludes"])
            self.assertIn("custom/state-local", plan["docker_items"])
            self.assertIn("--exclude=/docker/custom/state-local", plan["rsync_args"])
            self.assertIn("--filter=P /docker/custom", plan["rsync_args"])

            # In-place verification passes when untouched.
            ver_ok = self._run(
                "verify",
                "--manifest",
                str(manifest),
                "--source-dir",
                str(src_dir),
                "--docker-dir",
                str(docker_dir),
                "--mode",
                "in-place",
            )
            self.assertEqual(ver_ok.returncode, 0, ver_ok.stderr)

            # Replacing the custom directory changes its inode -> in-place verification must fail.
            backup_path = root / "moved-state"
            os.rename(docker_dir / "custom/state-local", backup_path)
            (docker_dir / "custom/state-local/home").mkdir(parents=True, exist_ok=True)
            (docker_dir / "custom/state-local/home/secret.txt").write_text("keep-me\n", encoding="utf-8")
            ver_bad = self._run(
                "verify",
                "--manifest",
                str(manifest),
                "--source-dir",
                str(src_dir),
                "--docker-dir",
                str(docker_dir),
                "--mode",
                "in-place",
            )
            self.assertNotEqual(ver_bad.returncode, 0)
            self.assertIn("identity changed", ver_bad.stderr)

            # Migrated mode accepts a fresh copy as long as files/sizes match.
            ver_mig = self._run(
                "verify",
                "--manifest",
                str(manifest),
                "--source-dir",
                str(src_dir),
                "--docker-dir",
                str(docker_dir),
                "--mode",
                "migrated",
            )
            self.assertEqual(ver_mig.returncode, 0, ver_mig.stderr)

    def test_absolute_in_tree_and_symlink_and_external_paths(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # Case A: absolute path inside install tree
            src_dir, docker_dir = self._make_install_layout(root / "a", None)
            abs_custom = docker_dir / "abs-state"
            (abs_custom / "home").mkdir(parents=True, exist_ok=True)
            (abs_custom / "home/m.txt").write_text("abs\n", encoding="utf-8")
            (docker_dir / ".env").write_text(f"CAC_DATA={abs_custom}\n", encoding="utf-8")
            res = self._run("plan", "--source-dir", str(src_dir), "--docker-dir", str(docker_dir), "--incoming-src", str(ROOT))
            self.assertEqual(res.returncode, 0, res.stderr)
            plan = json.loads(res.stdout)
            self.assertIn("docker/abs-state", plan["source_excludes"])
            self.assertIn("abs-state", plan["docker_items"])

            # Case B: in-tree symlink pointing to external directory preserves the symlink itself
            src_b, docker_b = self._make_install_layout(root / "b", "./link-state")
            ext_target = root / "external-target"
            (ext_target / "home").mkdir(parents=True, exist_ok=True)
            (ext_target / "home/x.txt").write_text("ext\n", encoding="utf-8")
            os.symlink(ext_target, docker_b / "link-state")
            manifest_b = root / "manifest-b.json"
            res_b = self._run(
                "plan",
                "--source-dir",
                str(src_b),
                "--docker-dir",
                str(docker_b),
                "--incoming-src",
                str(ROOT),
                "--manifest-out",
                str(manifest_b),
            )
            self.assertEqual(res_b.returncode, 0, res_b.stderr)
            plan_b = json.loads(res_b.stdout)
            self.assertIn("docker/link-state", plan_b["source_excludes"])
            self.assertIn("link-state", plan_b["docker_items"])
            self.assertIn("--exclude=/docker/link-state", plan_b["rsync_args"])
            ver_b = self._run(
                "verify",
                "--manifest",
                str(manifest_b),
                "--source-dir",
                str(src_b),
                "--docker-dir",
                str(docker_b),
                "--mode",
                "in-place",
            )
            self.assertEqual(ver_b.returncode, 0, ver_b.stderr)

            # Case C: external directory outside install tree is NOT added to source_excludes but IS verified
            ext_c = root / "external-c"
            (ext_c / "home").mkdir(parents=True, exist_ok=True)
            (ext_c / "home/e.txt").write_text("outside\n", encoding="utf-8")
            src_c, docker_c = self._make_install_layout(root / "c", str(ext_c))
            manifest_c = root / "manifest-c.json"
            res_c = self._run(
                "plan",
                "--source-dir",
                str(src_c),
                "--docker-dir",
                str(docker_c),
                "--incoming-src",
                str(ROOT),
                "--manifest-out",
                str(manifest_c),
            )
            self.assertEqual(res_c.returncode, 0, res_c.stderr)
            plan_c = json.loads(res_c.stdout)
            self.assertEqual(
                plan_c["source_excludes"],
                ["docker/.env", "docker/.secrets", "docker/data", "docker/docker-compose.mounts.yml", "docker/mounts.json"],
            )
            kinds = {e["kind"] for e in plan_c["verify_entries"]}
            self.assertIn("external", kinds)

    def test_rejects_conflicting_managed_source_paths_and_corrupt_env(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            for idx, bad_val in enumerate(("./", "..", "../src", "./lib", "./lib/sub", "./Dockerfile", "./.secrets/sub")):
                src_dir, docker_dir = self._make_install_layout(root / f"case{idx}", bad_val)
                res = self._run(
                    "plan",
                    "--source-dir",
                    str(src_dir),
                    "--docker-dir",
                    str(docker_dir),
                    "--incoming-src",
                    str(ROOT),
                )
                self.assertNotEqual(res.returncode, 0, f"expected conflict error for CAC_DATA={bad_val}")

            # Non-file .env (directory) must fail instead of silently falling back
            src_bad, docker_bad = self._make_install_layout(root / "badenv", None)
            (docker_bad / ".env").mkdir()
            res_bad = self._run("plan", "--source-dir", str(src_bad), "--docker-dir", str(docker_bad))
            self.assertNotEqual(res_bad.returncode, 0)

    def test_rsync_glob_escaping_sync_tree_symlink_ancestor_and_growing_file(self) -> None:
        from docker.lib import preserved_state, sync_tree

        # Glob metacharacters in CAC_DATA exclude paths must be escaped for rsync.
        rsync_args = preserved_state._rsync_args_for_excludes(["docker/data[1]/sub*dir"])
        self.assertIn("--exclude=/docker/data\\[1\\]/sub\\*dir", rsync_args)
        self.assertIn("--filter=P /docker/data\\[1\\]", rsync_args)
        self.assertNotIn("--filter=P /docker/data\\[1\\]/", rsync_args)

        # sync_tree --delete must preserve a symlink ancestor of an excluded path.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / "src"
            dst = root / "dst"
            ext = root / "ext-target"
            (src / "other").mkdir(parents=True)
            (src / "other/a.txt").write_text("ok\n", encoding="utf-8")
            (ext / "state").mkdir(parents=True)
            (ext / "state/keep.txt").write_text("keep\n", encoding="utf-8")
            dst.mkdir()
            os.symlink(ext, dst / "docker")
            sync_tree.sync_tree(str(src), str(dst), exclude_paths={"docker/state"}, exclude_names=(), delete=True)
            self.assertTrue((dst / "docker").is_symlink())
            self.assertTrue((ext / "state/keep.txt").is_file())

            # In-place verify_manifest allows live appending to a preserved file without false rollback.
            src_l, docker_l = self._make_install_layout(root / "live", "./data")
            live_file = docker_l / "data/home/log.txt"
            live_file.parent.mkdir(parents=True, exist_ok=True)
            live_file.write_text("initial\n", encoding="utf-8")
            manifest = root / "live-manifest.json"
            res = self._run(
                "plan",
                "--source-dir", str(src_l),
                "--docker-dir", str(docker_l),
                "--incoming-src", str(ROOT),
                "--manifest-out", str(manifest),
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            live_file.write_text("initial\nappended-while-running\n", encoding="utf-8")
            ver = self._run(
                "verify",
                "--manifest", str(manifest),
                "--source-dir", str(src_l),
                "--docker-dir", str(docker_l),
                "--mode", "in-place",
            )
            self.assertEqual(ver.returncode, 0, ver.stderr)


if __name__ == "__main__":
    unittest.main()
