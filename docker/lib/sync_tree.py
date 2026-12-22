#!/usr/bin/env python3
"""Safe directory tree synchronization with exclusions and read-only tolerance.

Used as a portable fallback (or direct engine) by install.sh, src/cmd_self.sh,
and scripts/package-source.sh. Fixes read-only dir/file PermissionErrors and
protects excluded paths even when they are broken symlinks.
"""

from __future__ import annotations

import argparse
import fnmatch
import os
import shutil
import stat
import sys
import tempfile


def _make_writable(path: str, *, allow_file_chmod: bool = False) -> None:
    try:
        st = os.lstat(path)
        if stat.S_ISLNK(st.st_mode):
            return
        if stat.S_ISDIR(st.st_mode):
            os.chmod(path, stat.S_IMODE(st.st_mode) | stat.S_IRUSR | stat.S_IWUSR | stat.S_IXUSR)
        elif allow_file_chmod and st.st_nlink <= 1:
            # Never chmod a multi-hardlink file (st_nlink > 1), which would mutate external hardlink permissions.
            os.chmod(path, stat.S_IMODE(st.st_mode) | stat.S_IWUSR)
    except OSError:
        pass


def _make_tree_removable(root: str) -> None:
    _make_writable(root)
    try:
        st = os.lstat(root)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            return
    except OSError:
        return
    stack = [root]
    while stack:
        cur = stack.pop()
        _make_writable(cur)
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            _make_writable(entry.path)
                            stack.append(entry.path)
                    except OSError:
                        pass
        except OSError:
            pass


def _rmtree_onerror(func, path, exc_info, _retried: set[str] | None = None) -> None:
    # Non-fd shutil.rmtree (e.g. macOS) still calls os.rmdir(path) after an earlier
    # os.scandir error handler already removed `path` recursively; ignore ENOENT.
    if isinstance(exc_info[1], FileNotFoundError):
        return
    if _retried is not None:
        if path in _retried:
            raise exc_info[1]
        _retried.add(path)
    parent = os.path.dirname(path)
    if parent:
        _make_writable(parent)
    _make_writable(path)
    if func in (os.open, os.scandir, os.listdir, os.lstat, os.stat):
        if os.path.isdir(path) and not os.path.islink(path):
            _make_tree_removable(path)
            if os.path.lexists(path):
                if _retried is not None:
                    shutil.rmtree(path, onerror=lambda f, p, e: _rmtree_onerror(f, p, e, _retried))
                else:
                    shutil.rmtree(path)
            return
        if os.path.lexists(path):
            try:
                os.unlink(path)
                return
            except FileNotFoundError:
                return
        raise exc_info[1]
    try:
        func(path)
    except FileNotFoundError:
        pass


def _safe_rmtree(path: str) -> None:
    retried: set[str] = set()
    # Avoid an upfront recursive os.walk + chmod pass on ordinary writable trees;
    # _rmtree_onerror repairs permissions lazily only when a PermissionError occurs.
    shutil.rmtree(path, onerror=lambda f, p, e: _rmtree_onerror(f, p, e, retried))


def _files_equal(src: str, dst: str) -> bool:
    buf_size = 65536
    try:
        with open(src, "rb") as f1, open(dst, "rb") as f2:
            while True:
                b1 = f1.read(buf_size)
                b2 = f2.read(buf_size)
                if b1 != b2:
                    return False
                if not b1:
                    return True
    except OSError:
        return False


def _safe_unlink(path: str) -> None:
    parent = os.path.dirname(path)
    if parent:
        _make_writable(parent)
    try:
        os.unlink(path)
    except PermissionError:
        # Only fall back to chmod on single-link files; POSIX unlink only needs parent dir write perms.
        _make_writable(path, allow_file_chmod=True)
        os.unlink(path)


def _replace_symlink(link_target: str, dst: str) -> None:
    if os.path.isdir(dst) and not os.path.islink(dst):
        _safe_rmtree(dst)
    elif os.path.lexists(dst):
        _safe_unlink(dst)
    os.symlink(link_target, dst)


def _copy_file_safe(src: str, dst: str) -> None:
    if os.path.lexists(dst) and not os.path.islink(dst):
        try:
            src_st = os.lstat(src)
            dst_st = os.lstat(dst)
            if os.path.samestat(src_st, dst_st):
                return
            if (
                stat.S_ISREG(src_st.st_mode)
                and stat.S_ISREG(dst_st.st_mode)
                and dst_st.st_nlink == 1
                and src_st.st_size == dst_st.st_size
                and src_st.st_mtime_ns == dst_st.st_mtime_ns
                and stat.S_IMODE(src_st.st_mode) == stat.S_IMODE(dst_st.st_mode)
                and _files_equal(src, dst)
            ):
                return
        except OSError:
            pass
    if os.path.isdir(dst) and not os.path.islink(dst):
        _safe_rmtree(dst)
    parent = os.path.dirname(dst) or "."
    _make_writable(parent)
    # Copy to a fresh temp file in dst's directory and atomically os.replace() so existing
    # hardlinks, symlinks, or read-only files at dst are never modified in place.
    fd, tmp_path = tempfile.mkstemp(prefix=".cac-sync.", dir=parent)
    os.close(fd)
    try:
        shutil.copy2(src, tmp_path)
        os.replace(tmp_path, dst)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def _walk_onerror(err: OSError) -> None:
    raise err


def _is_case_insensitive_fs() -> bool:
    return sys.platform == "darwin"


def sync_tree(
    src_root: str,
    dst_root: str,
    *,
    exclude_paths: set[str],
    exclude_names: tuple[str, ...],
    delete: bool = False,
    case_insensitive: bool | None = None,
) -> None:
    src_root = os.path.abspath(src_root)
    dst_root = os.path.abspath(dst_root)

    if not os.path.exists(src_root):
        raise FileNotFoundError(f"source directory does not exist: {src_root}")
    if not os.path.isdir(src_root):
        raise NotADirectoryError(f"source path is not a directory: {src_root}")
    if os.path.exists(dst_root) and os.path.realpath(src_root) == os.path.realpath(dst_root):
        return

    ci = _is_case_insensitive_fs() if case_insensitive is None else case_insensitive

    def norm_rel(p: str) -> str:
        return p.lower() if ci else p

    exclude_paths_cmp = {norm_rel(ep) for ep in exclude_paths}
    exclude_names_cmp = tuple(norm_rel(pat) for pat in exclude_names)

    exclude_ancestors: set[str] = set()
    for ep in exclude_paths_cmp:
        parts = ep.split("/")
        for i in range(1, len(parts)):
            exclude_ancestors.add("/".join(parts[:i]))

    def is_excluded(rel: str) -> bool:
        rel_cmp = norm_rel(rel)
        parts = rel_cmp.split("/")
        for part in parts:
            if any(fnmatch.fnmatch(part, pat) for pat in exclude_names_cmp):
                return True
        if rel_cmp in exclude_paths_cmp:
            return True
        for ep in exclude_paths_cmp:
            if rel_cmp.startswith(ep + "/"):
                return True
        return False

    expected_dirs: set[str] = {""}
    expected_files: set[str] = set()
    dirs_to_sync: list[tuple[str, str]] = []
    links_to_sync: list[tuple[str, str, str]] = []
    files_to_sync: list[tuple[str, str, str]] = []

    # Phase 1: Scan the entire source tree before modifying dst_root so any unreadable
    # source directory aborts cleanly without mutating or deleting destination files.
    for root, dirs, files in os.walk(src_root, topdown=True, followlinks=False, onerror=_walk_onerror):
        rel_dir = os.path.relpath(root, src_root).replace(os.sep, "/")
        if rel_dir == ".":
            rel_dir = ""
        kept_dirs: list[str] = []
        for d in dirs:
            r = f"{rel_dir}/{d}" if rel_dir else d
            if is_excluded(r):
                continue
            src_d = os.path.join(root, d)
            dst_d = os.path.join(dst_root, r)
            if os.path.islink(src_d):
                expected_files.add(norm_rel(r))
                links_to_sync.append((os.readlink(src_d), dst_d, r))
            else:
                expected_dirs.add(norm_rel(r))
                dirs_to_sync.append((src_d, dst_d))
                kept_dirs.append(d)
        dirs[:] = kept_dirs

        for f in files:
            r = f"{rel_dir}/{f}" if rel_dir else f
            if is_excluded(r):
                continue
            expected_files.add(norm_rel(r))
            src_f = os.path.join(root, f)
            dst_f = os.path.join(dst_root, r)
            if os.path.islink(src_f):
                links_to_sync.append((os.readlink(src_f), dst_f, r))
            else:
                files_to_sync.append((src_f, dst_f, r))

    def _dir_contains_excluded(dst_dir: str, rel_base: str) -> bool:
        if norm_rel(rel_base) in exclude_ancestors:
            return True
        if not exclude_paths_cmp and not exclude_names_cmp:
            return False
        for wroot, wdirs, wfiles in os.walk(dst_dir, topdown=True, followlinks=False, onerror=_walk_onerror):
            sub_rel = os.path.relpath(wroot, dst_dir).replace(os.sep, "/")
            prefix = rel_base if sub_rel == "." else f"{rel_base}/{sub_rel}"
            for name in wdirs:
                if is_excluded(f"{prefix}/{name}"):
                    return True
            for name in wfiles:
                if is_excluded(f"{prefix}/{name}"):
                    return True
        return False

    # Pre-flight validation: refuse replacing an existing destination directory with a file
    # or symlink if that directory contains any preserved/excluded path or name.
    for _link_target, dst_l, rel_l in links_to_sync:
        if os.path.isdir(dst_l) and not os.path.islink(dst_l) and _dir_contains_excluded(dst_l, rel_l):
            raise ValueError(f"refusing to replace directory containing excluded paths with symlink: {rel_l}")
    for _src_f, dst_f, rel_f in files_to_sync:
        if os.path.isdir(dst_f) and not os.path.islink(dst_f) and _dir_contains_excluded(dst_f, rel_f):
            raise ValueError(f"refusing to replace directory containing excluded paths with file: {rel_f}")

    # Phase 2: Create directories, symlinks, and copy files. Any failure aborts before --delete.
    os.makedirs(dst_root, exist_ok=True)
    _make_writable(dst_root)
    for _src_d, dst_d in dirs_to_sync:
        if os.path.islink(dst_d) or (os.path.exists(dst_d) and not os.path.isdir(dst_d)):
            _safe_unlink(dst_d)
        os.makedirs(dst_d, exist_ok=True)
        _make_writable(dst_d)

    for link_target, dst_l, _rel_l in links_to_sync:
        os.makedirs(os.path.dirname(dst_l), exist_ok=True)
        _replace_symlink(link_target, dst_l)

    for src_f, dst_f, _rel_f in files_to_sync:
        os.makedirs(os.path.dirname(dst_f), exist_ok=True)
        _copy_file_safe(src_f, dst_f)

    # Phase 3: Delete stale entries only after source scan and copies all succeeded.
    if delete:
        for root, dirs, files in os.walk(dst_root, topdown=True, followlinks=False, onerror=_walk_onerror):
            rel_dir = os.path.relpath(root, dst_root).replace(os.sep, "/")
            if rel_dir == ".":
                rel_dir = ""
            kept_dirs = []
            for d in dirs:
                r = f"{rel_dir}/{d}" if rel_dir else d
                if is_excluded(r):
                    continue
                r_cmp = norm_rel(r)
                dst_d = os.path.join(root, d)
                if r_cmp in exclude_ancestors:
                    if not os.path.islink(dst_d):
                        kept_dirs.append(d)
                elif os.path.islink(dst_d):
                    if r_cmp not in expected_files:
                        _safe_unlink(dst_d)
                elif r_cmp not in expected_dirs:
                    _safe_rmtree(dst_d)
                else:
                    kept_dirs.append(d)
            dirs[:] = kept_dirs
            for f in files:
                r = f"{rel_dir}/{f}" if rel_dir else f
                if is_excluded(r):
                    continue
                if norm_rel(r) not in expected_files:
                    _safe_unlink(os.path.join(root, f))

    # Phase 4: Apply directory metadata bottom-up so read-only source dirs do not block child writes.
    for src_d, dst_d in reversed(dirs_to_sync):
        try:
            shutil.copystat(src_d, dst_d, follow_symlinks=False)
        except OSError:
            pass


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("src")
    parser.add_argument("dst")
    parser.add_argument("--delete", action="store_true")
    parser.add_argument("--exclude-path", action="append", default=[])
    parser.add_argument("--exclude-name", action="append", default=[])
    args = parser.parse_args()

    exclude_paths = {p.strip("/") for p in args.exclude_path if p.strip("/")}
    exclude_names = tuple(n for n in args.exclude_name if n)
    sync_tree(
        args.src,
        args.dst,
        exclude_paths=exclude_paths,
        exclude_names=exclude_names,
        delete=args.delete,
    )


if __name__ == "__main__":
    main()
