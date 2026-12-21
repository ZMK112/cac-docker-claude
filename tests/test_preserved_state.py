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

    def test_round2_rmtree_same_dir_live_shrink_symlink_data_and_ancestor_cac_data(self) -> None:
        from docker.lib import sync_tree

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)

            # Item 7: _rmtree_onerror handles non-fd shutil.rmtree sequence (os.scandir removes tree, then os.rmdir raises ENOENT)
            ro_root = root / "ro-tree"
            ro_sub = ro_root / "sub"
            ro_sub.mkdir(parents=True)
            ro_file = ro_sub / "a.txt"
            ro_file.write_text("x", encoding="utf-8")
            os.chmod(ro_file, 0o400)
            os.chmod(ro_sub, 0o500)
            os.chmod(ro_root, 0o500)
            retried: set[str] = set()
            sync_tree._rmtree_onerror(os.scandir, str(ro_sub), (PermissionError, PermissionError("denied"), None), retried)
            # Second callback for os.rmdir(ro_sub) raising FileNotFoundError must NOT raise!
            sync_tree._rmtree_onerror(os.rmdir, str(ro_sub), (FileNotFoundError, FileNotFoundError("gone"), None), retried)
            sync_tree._safe_rmtree(str(ro_root))
            self.assertFalse(ro_root.exists())

            # Item 23: sync_tree with same real directory (direct & symlink) preserves read-only files
            same_dir = root / "same-src"
            same_dir.mkdir()
            ro_keep = same_dir / "readonly.txt"
            ro_keep.write_text("keep-readonly\n", encoding="utf-8")
            os.chmod(ro_keep, 0o444)
            same_link = root / "same-link"
            os.symlink(same_dir, same_link)
            try:
                sync_tree.sync_tree(str(same_dir), str(same_link), exclude_paths=set(), exclude_names=(), delete=True)
                self.assertTrue(ro_keep.exists())
                self.assertEqual(ro_keep.read_text(encoding="utf-8"), "keep-readonly\n")
            finally:
                os.chmod(ro_keep, 0o644)

            # Item 22a: in-place verify tolerates live container deleting a volatile file or shrinking a regular file
            src_a, docker_a = self._make_install_layout(root / "live22", "./data")
            f1 = docker_a / "data/home/stable.txt"
            f2 = docker_a / "data/home/ephemeral.tmp"
            f1.write_text("longer initial content\n", encoding="utf-8")
            f2.write_text("temp\n", encoding="utf-8")
            manifest_a = root / "m22.json"
            res_a = self._run(
                "plan", "--source-dir", str(src_a), "--docker-dir", str(docker_a),
                "--incoming-src", str(ROOT), "--manifest-out", str(manifest_a),
            )
            self.assertEqual(res_a.returncode, 0, res_a.stderr)
            f1.write_text("tiny\n", encoding="utf-8")
            f2.unlink()
            ver_a = self._run(
                "verify", "--manifest", str(manifest_a),
                "--source-dir", str(src_a), "--docker-dir", str(docker_a), "--mode", "in-place",
            )
            self.assertEqual(ver_a.returncode, 0, ver_a.stderr)

            # Item 22b: symlink docker/data -> in-tree dir is protected even without .env
            src_b = root / "symdata/.cac/source"
            docker_b = src_b / "docker"
            docker_b.mkdir(parents=True)
            in_tree_target = src_b / "real-data-store"
            (in_tree_target / "home").mkdir(parents=True)
            (in_tree_target / "home/u.txt").write_text("ok\n", encoding="utf-8")
            os.symlink(in_tree_target, docker_b / "data")
            res_b = self._run(
                "plan", "--source-dir", str(src_b), "--docker-dir", str(docker_b), "--incoming-src", str(ROOT),
            )
            self.assertEqual(res_b.returncode, 0, res_b.stderr)
            plan_b = json.loads(res_b.stdout)
            self.assertIn("real-data-store", plan_b["source_excludes"])

            # Item 22c: CAC_DATA pointing to an ancestor of source_dir is rejected
            src_c, docker_c = self._make_install_layout(root / "anc", "../../..")
            res_c = self._run(
                "plan", "--source-dir", str(src_c), "--docker-dir", str(docker_c), "--incoming-src", str(ROOT),
            )
            self.assertNotEqual(res_c.returncode, 0)
            self.assertIn("ancestor", res_c.stderr.lower())

    def test_round3_prune_managed_darwin_case_symlink_ancestor_and_extra_docker_snapshot(self) -> None:
        from docker.lib import preserved_state

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)

            # Item 10: _collect_managed_paths prunes docker/data and docker/.secrets subtrees
            incoming = root / "incoming-src"
            (incoming / "docker/data/home").mkdir(parents=True)
            (incoming / "docker/data/home/file.txt").write_text("user\n", encoding="utf-8")
            (incoming / "docker/.secrets").mkdir(parents=True)
            (incoming / "docker/.secrets/cac.env").write_text("SECRET=1\n", encoding="utf-8")
            (incoming / "docker/lib").mkdir(parents=True)
            (incoming / "docker/lib/helper.py").write_text("pass\n", encoding="utf-8")
            managed = preserved_state._collect_managed_paths(str(incoming))
            self.assertIn("docker/lib/helper.py", managed)
            self.assertFalse(any(p.startswith("docker/data") for p in managed))
            self.assertFalse(any(p.startswith("docker/.secrets") for p in managed))

            # Item 11: _rel_if_within is case-insensitive on macOS (darwin)
            orig_platform = sys.platform
            try:
                sys.platform = "darwin"
                self.assertEqual(
                    preserved_state._rel_if_within("/users/alice/.cac/source/docker/Custom-Data", "/Users/Alice/.cac/source"),
                    "docker/Custom-Data",
                )
                self.assertEqual(
                    preserved_state._rel_if_within("/users/alice/.cac/source", "/Users/Alice/.cac/source"),
                    "",
                )
            finally:
                sys.platform = orig_platform

            # Item 31: docker/data symlink pointing to ancestor of source_dir rejected even without .env
            inst_anc = root / "inst-anc"
            dd_anc = inst_anc / "docker"
            dd_anc.mkdir(parents=True)
            os.symlink(root, dd_anc / "data")
            with self.assertRaises(ValueError):
                preserved_state.compute_plan(
                    source_dir=str(inst_anc),
                    docker_dir=str(dd_anc),
                    extra_docker_dirs=[],
                    incoming_src=None,
                )

            # Item 34: verify_entries snapshots custom docker_items discovered in extra_docker_dirs
            inst_mig = root / "inst-mig"
            dd_empty = inst_mig / "docker"
            dd_empty.mkdir(parents=True)
            legacy_dd = root / "legacy-docker"
            (legacy_dd / "custom-data").mkdir(parents=True)
            (legacy_dd / "custom-data/a.txt").write_text("hello\n", encoding="utf-8")
            (legacy_dd / ".env").write_text("CAC_DATA=./custom-data\n", encoding="utf-8")
            plan_mig = preserved_state.compute_plan(
                source_dir=str(inst_mig),
                docker_dir=str(dd_empty),
                extra_docker_dirs=[str(legacy_dd)],
                incoming_src=None,
            )
            self.assertIn("custom-data", plan_mig["docker_items"])
            snap_rels = {e["rel"] for e in plan_mig["verify_entries"] if e.get("kind") == "docker_item"}
            self.assertIn("custom-data", snap_rels)
            self.assertIn(".env", snap_rels)

            # Finding #8: macOS case-insensitive filesystem canonicalizes on-disk casing for
            # CAC_DATA, base items, and absolute Docker/ prefix paths so rsync/sync_tree --delete
            # never deletes mismatched-case user state directories.
            from unittest import mock

            inst_ci = root / "inst-ci"
            dd_ci = inst_ci / "docker"
            (dd_ci / "MyData").mkdir(parents=True)
            (dd_ci / "MyData" / "session.txt").write_text("keep\n", encoding="utf-8")
            (dd_ci / "Data").mkdir(parents=True)
            (dd_ci / "Data" / "legacy.txt").write_text("keep2\n", encoding="utf-8")
            (dd_ci / ".env").write_text("CAC_DATA=./mydata\n", encoding="utf-8")
            with mock.patch.object(preserved_state, "_is_case_insensitive_fs", return_value=True):
                plan_ci = preserved_state.compute_plan(
                    source_dir=str(inst_ci),
                    docker_dir=str(dd_ci),
                    extra_docker_dirs=[],
                    incoming_src=None,
                )
            self.assertIn("MyData", plan_ci["docker_items"])
            self.assertIn("Data", plan_ci["docker_items"])
            self.assertIn("docker/MyData", plan_ci["source_excludes"])
            self.assertIn("docker/Data", plan_ci["source_excludes"])
            self.assertIn("--exclude=/docker/MyData", plan_ci["rsync_args"])
            self.assertIn("--exclude=/docker/Data", plan_ci["rsync_args"])

            # Also verify absolute path with mismatched "Docker/" directory casing resolves to docker_items.
            (dd_ci / ".env").write_text(f"CAC_DATA={inst_ci}/Docker/SubState\n", encoding="utf-8")
            (dd_ci / "SubState").mkdir(parents=True)
            with mock.patch.object(preserved_state, "_is_case_insensitive_fs", return_value=True):
                plan_abs_ci = preserved_state.compute_plan(
                    source_dir=str(inst_ci),
                    docker_dir=str(dd_ci),
                    extra_docker_dirs=[],
                    incoming_src=None,
                )
            self.assertIn("SubState", plan_abs_ci["docker_items"])
            self.assertIn("docker/SubState", plan_abs_ci["source_excludes"])
            self.assertIn("--exclude=/docker/SubState", plan_abs_ci["rsync_args"])


if __name__ == "__main__":
    unittest.main()
