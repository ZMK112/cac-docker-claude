from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "docker" / "lib"))

import sync_tree  # noqa: E402


class SyncTreeTests(unittest.TestCase):
    def test_missing_src_root_raises_without_creating_dst(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            missing_src = Path(tmp) / "does-not-exist"
            dst = Path(tmp) / "dst"
            with self.assertRaises(FileNotFoundError):
                sync_tree.sync_tree(
                    str(missing_src),
                    str(dst),
                    exclude_paths=set(),
                    exclude_names=(),
                    delete=True,
                )
            self.assertFalse(dst.exists())

    def test_src_file_instead_of_dir_raises(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src_file = Path(tmp) / "file.txt"
            src_file.write_text("hello\n", encoding="utf-8")
            dst = Path(tmp) / "dst"
            with self.assertRaises(NotADirectoryError):
                sync_tree.sync_tree(
                    str(src_file),
                    str(dst),
                    exclude_paths=set(),
                    exclude_names=(),
                    delete=True,
                )
            self.assertFalse(dst.exists())

    def test_unreadable_src_subdir_aborts_before_delete_via_scandir_mock(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "src"
            dst = Path(tmp) / "dst"
            (src / "part").mkdir(parents=True)
            (src / "part" / "keep.txt").write_text("src\n", encoding="utf-8")
            (src / "other.txt").write_text("new\n", encoding="utf-8")
            (dst / "part").mkdir(parents=True)
            (dst / "part" / "keep.txt").write_text("dst\n", encoding="utf-8")
            (dst / "stale.txt").write_text("stale\n", encoding="utf-8")

            blocked = os.path.abspath(str(src / "part"))
            real_scandir = os.scandir

            def flaky_scandir(path="."):
                if os.path.abspath(os.fspath(path)) == blocked:
                    raise PermissionError(13, "Permission denied", blocked)
                return real_scandir(path)

            with mock.patch("os.scandir", side_effect=flaky_scandir):
                with self.assertRaises(PermissionError):
                    sync_tree.sync_tree(
                        str(src),
                        str(dst),
                        exclude_paths=set(),
                        exclude_names=(),
                        delete=True,
                    )

            # Neither deletion nor partial copy should have touched dst.
            self.assertEqual((dst / "part" / "keep.txt").read_text(encoding="utf-8"), "dst\n")
            self.assertTrue((dst / "stale.txt").exists())
            self.assertFalse((dst / "other.txt").exists())

    def test_unreadable_src_subdir_real_permissions_when_non_root(self) -> None:
        if os.geteuid() == 0:
            self.skipTest("chmod 000 does not restrict root; covered by scandir mock test")
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "src"
            dst = Path(tmp) / "dst"
            (src / "part").mkdir(parents=True)
            (src / "part" / "file").write_text("orig\n", encoding="utf-8")
            (dst / "part").mkdir(parents=True)
            (dst / "part" / "file").write_text("dest\n", encoding="utf-8")
            os.chmod(src / "part", 0o000)
            try:
                with self.assertRaises(PermissionError):
                    sync_tree.sync_tree(
                        str(src),
                        str(dst),
                        exclude_paths=set(),
                        exclude_names=(),
                        delete=True,
                    )
            finally:
                os.chmod(src / "part", 0o755)
            self.assertEqual((dst / "part" / "file").read_text(encoding="utf-8"), "dest\n")

    def test_unreadable_dst_dir_reports_error_during_delete(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "src"
            dst = Path(tmp) / "dst"
            (src / "sub").mkdir(parents=True)
            (src / "sub" / "a.txt").write_text("a\n", encoding="utf-8")
            (dst / "sub").mkdir(parents=True)
            (dst / "sub" / "old.txt").write_text("old\n", encoding="utf-8")

            blocked = os.path.abspath(str(dst / "sub"))
            real_scandir = os.scandir

            def flaky_scandir(path="."):
                if os.path.abspath(os.fspath(path)) == blocked:
                    raise PermissionError(13, "Permission denied", blocked)
                return real_scandir(path)

            with mock.patch("os.scandir", side_effect=flaky_scandir):
                with self.assertRaises(PermissionError):
                    sync_tree.sync_tree(
                        str(src),
                        str(dst),
                        exclude_paths=set(),
                        exclude_names=(),
                        delete=True,
                    )

    def test_normal_sync_deletes_stale_and_preserves_excluded(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "src"
            dst = Path(tmp) / "dst"
            (src / "a").mkdir(parents=True)
            (src / "a" / "keep.txt").write_text("fresh\n", encoding="utf-8")
            (src / "docker").mkdir(parents=True)
            (src / "docker" / "compose.yml").write_text("v1\n", encoding="utf-8")

            (dst / "a").mkdir(parents=True)
            (dst / "a" / "keep.txt").write_text("old\n", encoding="utf-8")
            (dst / "a" / "stale.txt").write_text("remove-me\n", encoding="utf-8")
            (dst / "stale_dir").mkdir(parents=True)
            (dst / "stale_dir" / "x.txt").write_text("remove-me\n", encoding="utf-8")
            (dst / "docker" / "data").mkdir(parents=True)
            (dst / "docker" / "data" / "secret.txt").write_text("preserve\n", encoding="utf-8")

            sync_tree.sync_tree(
                str(src),
                str(dst),
                exclude_paths={"docker/data"},
                exclude_names=(".DS_Store",),
                delete=True,
            )

            self.assertEqual((dst / "a" / "keep.txt").read_text(encoding="utf-8"), "fresh\n")
            self.assertFalse((dst / "a" / "stale.txt").exists())
            self.assertFalse((dst / "stale_dir").exists())
            self.assertEqual((dst / "docker" / "data" / "secret.txt").read_text(encoding="utf-8"), "preserve\n")

    def test_sync_into_existing_readonly_dst_root(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / "src"
            dst = root / "dst"
            src.mkdir()
            (src / "new.txt").write_text("hello\n", encoding="utf-8")
            dst.mkdir()
            dst.chmod(0o555)
            try:
                sync_tree.sync_tree(str(src), str(dst), exclude_paths=set(), exclude_names=(), delete=False)
                self.assertEqual((dst / "new.txt").read_text(encoding="utf-8"), "hello\n")
            finally:
                dst.chmod(0o755)

    def test_safe_rmtree_removes_unreadable_0000_and_0300_stale_dirs(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stale = root / "stale"
            nested_zero = stale / "zero"
            nested_wo = stale / "wo"
            (nested_zero / "leaf").mkdir(parents=True)
            (nested_zero / "leaf/f.txt").write_text("x\n", encoding="utf-8")
            (nested_wo / "leaf").mkdir(parents=True)
            (nested_wo / "leaf/g.txt").write_text("y\n", encoding="utf-8")
            (nested_zero / "leaf/f.txt").chmod(0o000)
            nested_zero.chmod(0o000)
            nested_wo.chmod(0o300)
            try:
                sync_tree._safe_rmtree(str(stale))
                self.assertFalse(stale.exists())
            finally:
                for p in (nested_zero, nested_wo, stale):
                    if p.exists():
                        p.chmod(0o755)

    def test_safe_rmtree_raises_permission_error_not_recursion_error_when_chmod_fails(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            stale = root / "stale"
            nested = stale / "locked"
            (nested / "leaf").mkdir(parents=True)
            (nested / "leaf/f.txt").write_text("z\n", encoding="utf-8")
            nested.chmod(0o000)
            try:
                # Simulate an un-chmoddable directory (e.g. owned by another UID):
                # _safe_rmtree must raise PermissionError cleanly, NEVER RecursionError.
                with mock.patch("sync_tree.os.chmod", side_effect=PermissionError("operation not permitted")):
                    with self.assertRaises(PermissionError):
                        sync_tree._safe_rmtree(str(stale))
            finally:
                nested.chmod(0o755)

    def test_sync_tree_case_insensitive_delete_preserves_mismatched_case_excludes(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / "src"
            dst = root / "dst"
            (src / "docker").mkdir(parents=True)
            (src / "docker" / "Dockerfile").write_text("FROM scratch\n", encoding="utf-8")
            (dst / "docker" / "MyData").mkdir(parents=True)
            (dst / "docker" / "MyData" / "keep.txt").write_text("precious\n", encoding="utf-8")
            (dst / "docker" / "stale_dir").mkdir(parents=True)
            (dst / "docker" / "stale_dir" / "old.txt").write_text("bye\n", encoding="utf-8")

            sync_tree.sync_tree(
                str(src),
                str(dst),
                exclude_paths={"docker/mydata"},
                exclude_names=(".DS_Store",),
                delete=True,
                case_insensitive=True,
            )

            self.assertEqual((dst / "docker" / "MyData" / "keep.txt").read_text(encoding="utf-8"), "precious\n")
            self.assertFalse((dst / "docker" / "stale_dir").exists())
            self.assertEqual((dst / "docker" / "Dockerfile").read_text(encoding="utf-8"), "FROM scratch\n")

    def test_sync_tree_does_not_mutate_external_hardlinks_on_overwrite_or_delete(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / "src"
            dst = root / "dst"
            outside = root / "outside"
            src.mkdir()
            dst.mkdir()
            outside.mkdir()

            # 1) Writable hardlink at dst: overwriting via sync_tree must replace atomically without mutating outside file.
            ext_overwrite = outside / "shared-overwrite.txt"
            ext_overwrite.write_text("external-original\n", encoding="utf-8")
            os.link(ext_overwrite, dst / "app.txt")
            (src / "app.txt").write_text("new-release-content\n", encoding="utf-8")

            # 2) Read-only hardlink at dst marked stale for deletion: deleting must NOT chmod the shared inode.
            ext_ro = outside / "shared-readonly.txt"
            ext_ro.write_text("keep-readonly\n", encoding="utf-8")
            ext_ro.chmod(0o444)
            os.link(ext_ro, dst / "stale-link.txt")

            try:
                sync_tree.sync_tree(
                    str(src),
                    str(dst),
                    exclude_paths=set(),
                    exclude_names=(),
                    delete=True,
                )
                self.assertEqual((dst / "app.txt").read_text(encoding="utf-8"), "new-release-content\n")
                self.assertEqual(ext_overwrite.read_text(encoding="utf-8"), "external-original\n")
                self.assertNotEqual((dst / "app.txt").stat().st_ino, ext_overwrite.stat().st_ino)
                self.assertFalse((dst / "stale-link.txt").exists())
                self.assertEqual(ext_ro.stat().st_mode & 0o777, 0o444)
            finally:
                ext_ro.chmod(0o644)

    def test_v0241_refuses_replacing_dir_with_excluded_descendants_and_verifies_same_meta_content(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / "src"
            dst = root / "dst"
            src.mkdir()
            (dst / "docker" / "data").mkdir(parents=True)
            (dst / "docker" / "data" / "precious.db").write_text("keep-me\n", encoding="utf-8")

            # 1) Replacing directory containing exclude_paths descendant with file must raise BEFORE mutating dst.
            (src / "docker").write_text("not-a-dir\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                sync_tree.sync_tree(
                    str(src),
                    str(dst),
                    exclude_paths={"docker/data"},
                    exclude_names=(),
                    delete=True,
                )
            self.assertEqual((dst / "docker" / "data" / "precious.db").read_text(encoding="utf-8"), "keep-me\n")

            # 2) Same protection when replacing with symlink or when descendant matches exclude_names.
            (src / "docker").unlink()
            os.symlink("/tmp/other", src / "docker")
            with self.assertRaises(ValueError):
                sync_tree.sync_tree(
                    str(src),
                    str(dst),
                    exclude_paths=set(),
                    exclude_names=("precious.db",),
                    delete=True,
                )
            self.assertEqual((dst / "docker" / "data" / "precious.db").read_text(encoding="utf-8"), "keep-me\n")

            # 3) Same size + same mtime_ns + same mode but DIFFERENT content must still overwrite dst.
            src2 = root / "src2"
            dst2 = root / "dst2"
            src2.mkdir()
            dst2.mkdir()
            f_src = src2 / "cfg.txt"
            f_dst = dst2 / "cfg.txt"
            f_src.write_text("AAAA", encoding="utf-8")
            f_dst.write_text("BBBB", encoding="utf-8")
            os.chmod(f_src, 0o644)
            os.chmod(f_dst, 0o644)
            st = f_src.stat()
            os.utime(f_dst, ns=(st.st_atime_ns, st.st_mtime_ns))
            sync_tree.sync_tree(str(src2), str(dst2), exclude_paths=set(), exclude_names=(), delete=False)
            self.assertEqual(f_dst.read_text(encoding="utf-8"), "AAAA")


if __name__ == "__main__":
    unittest.main()
