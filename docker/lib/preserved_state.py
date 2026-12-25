#!/usr/bin/env python3
"""Unified preserved-state planner and verifier for install, migration, upgrade, and rollback.

Ensures both the default docker/data directory and any custom CAC_DATA path configured in
docker/.env (relative, absolute inside the install tree, symlink inside the install tree,
or external path outside the install tree) are discovered consistently, checked against
managed source paths before any --delete sync, preserved across reinstall/upgrade/rollback,
and verified before temporary backups are deleted.
"""

from __future__ import annotations

import argparse
import json
import os
import stat
import sys
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dotenv  # noqa: E402


BASE_DOCKER_ITEMS: tuple[str, ...] = (
    ".env",
    ".secrets",
    "data",
    "mounts.json",
    "docker-compose.mounts.yml",
)

IGNORED_SOURCE_TOP_DIRS: frozenset[str] = frozenset(
    {
        ".git",
        ".github",
        ".cac",
        ".cac-dist",
        "tests",
        "dist",
        "release",
        "__pycache__",
    }
)

ALWAYS_MANAGED_SOURCE_PATHS: frozenset[str] = frozenset(
    {
        "cac",
        "install.sh",
        "src",
        "scripts",
        "docker/lib",
        "docker/Dockerfile",
        "docker/Dockerfile.net",
        "docker/Dockerfile.dind",
        "docker/docker-compose.yml",
        "docker/docker-compose.build.yml",
        "docker/docker-compose.no-ssh.yml",
        "docker/docker-compose.no-ipv6-sysctls.yml",
        "docker/docker-compose.net-tuning.yml",
        "docker/docker-compose.net-tuning-bbr.yml",
        "docker/docker-compose.seed-cache.yml",
        "docker/docker-compose.cpp.yml",
        "docker/docker-compose.cpp.build.yml",
        "docker/docker-compose.dind.yml",
        "docker/docker-compose.dind.no-ipv6-sysctls.yml",
        "docker/docker-compose.dind-privileged.yml",
        "docker/docker-compose.dind-rootless.yml",
        "docker/docker-compose.dind.build.yml",
        "docker/entrypoint.sh",
        "docker/entrypoint.d",
        "docker/net-entrypoint.sh",
        "docker/dind-entrypoint.sh",
        "docker/cac-check",
        "docker/cac-cpp-check",
        "cac-clip",
        "cac-ebpf",
        "docs",
    }
)

RESERVED_DOCKER_SUBPATHS: frozenset[str] = frozenset({".secrets", "lib"})


def _has_control_chars(value: str) -> bool:
    return any(ch in value for ch in ("\x00", "\n", "\r", "\t"))


def _resolve_existing_prefix(path: str) -> str:
    """Resolve symlinks on the longest existing ancestor without following the leaf itself."""
    norm = os.path.normpath(os.path.abspath(path))
    parts: list[str] = []
    cur = norm
    while True:
        parent = os.path.dirname(cur)
        if os.path.lexists(cur):
            # If the leaf itself exists, resolve only its parent so a leaf symlink stays unfollowed.
            if parent and parent != cur:
                base = os.path.join(os.path.realpath(parent), os.path.basename(cur))
            else:
                base = cur
            return os.path.normpath(os.path.join(base, *reversed(parts))) if parts else os.path.normpath(base)
        if parent == cur:
            return norm
        parts.append(os.path.basename(cur))
        cur = parent


def _is_case_insensitive_fs() -> bool:
    return sys.platform == "darwin"


def _norm_cmp(p: str) -> str:
    return p.lower() if _is_case_insensitive_fs() else p


def _canonicalize_on_disk_case(path: str) -> str:
    """Resolve existing path components to exact on-disk casing on case-insensitive filesystems.

    Does not follow leaf symlinks: matches directory entries via os.scandir() at each level.
    """
    norm = os.path.normpath(path)
    if not _is_case_insensitive_fs() or not os.path.isabs(norm):
        return norm
    parts = [p for p in norm.split(os.sep) if p]
    cur = os.sep
    for idx, part in enumerate(parts):
        try:
            with os.scandir(cur) as it:
                exact_match: str | None = None
                folded_match: str | None = None
                part_low = part.lower()
                for entry in it:
                    if entry.name == part:
                        exact_match = entry.name
                        break
                    if folded_match is None and entry.name.lower() == part_low:
                        folded_match = entry.name
            chosen = exact_match if exact_match is not None else folded_match
        except OSError:
            chosen = None
        if chosen is None:
            return os.path.normpath(os.path.join(cur, part, *parts[idx + 1 :]))
        cur = os.path.join(cur, chosen)
    return os.path.normpath(cur)


def _rel_if_within(path: str, root: str) -> str | None:
    """Return POSIX relative path if path is strictly within or equal to root, else None."""
    p = os.path.normpath(path)
    r = os.path.normpath(root)
    p_cmp = _norm_cmp(p)
    r_cmp = _norm_cmp(r)
    if p_cmp == r_cmp:
        return ""
    prefix = r.rstrip(os.sep) + os.sep
    prefix_cmp = _norm_cmp(prefix)
    if p_cmp.startswith(prefix_cmp):
        rel = p[len(prefix) :].replace(os.sep, "/")
        return rel.strip("/")
    return None


def _collect_managed_paths(incoming_src: str | None) -> set[str]:
    managed = set(ALWAYS_MANAGED_SOURCE_PATHS)
    if not incoming_src or not os.path.isdir(incoming_src):
        return managed
    src_root = os.path.abspath(incoming_src)
    for root, dirs, files in os.walk(src_root, topdown=True, followlinks=False):
        rel_dir = os.path.relpath(root, src_root).replace(os.sep, "/")
        if rel_dir == ".":
            rel_dir = ""
            dirs[:] = [d for d in dirs if d not in IGNORED_SOURCE_TOP_DIRS]
        elif rel_dir == "docker":
            dirs[:] = [d for d in dirs if d not in {"__pycache__", "data", ".secrets"}]
        else:
            dirs[:] = [d for d in dirs if d != "__pycache__"]
        for d in dirs:
            r = f"{rel_dir}/{d}" if rel_dir else d
            if r in {"docker", "docker/.secrets", "docker/data"}:
                continue
            managed.add(r)
        for f in files:
            if f in {".gitignore", ".DS_Store"} or f.endswith((".pyc", ".pyo")):
                continue
            r = f"{rel_dir}/{f}" if rel_dir else f
            if r in {"docker/.env", "docker/mounts.json", "docker/docker-compose.mounts.yml"}:
                continue
            managed.add(r)
    return managed


def _check_source_conflict(rel: str, managed_paths: set[str], raw_cac_data: str) -> None:
    rel_cmp = _norm_cmp(rel)
    if rel_cmp == "":
        raise ValueError(f"CAC_DATA ({raw_cac_data!r}) resolves to the install source root itself")
    if rel_cmp == "docker":
        raise ValueError(f"CAC_DATA ({raw_cac_data!r}) resolves to the docker config root itself")
    if rel_cmp == "docker/data":
        return
    if rel_cmp in {"docker/.env", "docker/mounts.json", "docker/docker-compose.mounts.yml"}:
        raise ValueError(f"CAC_DATA ({raw_cac_data!r}) conflicts with managed state file '{rel}'")
    for reserved in RESERVED_DOCKER_SUBPATHS:
        rpath = f"docker/{reserved}"
        rcmp = _norm_cmp(rpath)
        if rel_cmp == rcmp or rel_cmp.startswith(rcmp + "/"):
            raise ValueError(f"CAC_DATA ({raw_cac_data!r}) conflicts with reserved path '{rpath}'")
    for mp in managed_paths:
        mcmp = _norm_cmp(mp)
        if rel_cmp == mcmp or rel_cmp.startswith(mcmp + "/") or mcmp.startswith(rel_cmp + "/"):
            raise ValueError(f"CAC_DATA ({raw_cac_data!r}) conflicts with managed source path '{mp}'")


def _check_docker_item_conflict(rel_in_docker: str, managed_paths: set[str], raw_cac_data: str) -> None:
    if rel_in_docker == "":
        raise ValueError(f"CAC_DATA ({raw_cac_data!r}) resolves to the docker config root itself")
    _check_source_conflict(f"docker/{rel_in_docker}", managed_paths, raw_cac_data)


_VOLATILE_DIR_NAMES = {".cache", "Cache", "Code Cache", "GPUCache", "tmp", ".tmp"}
_VOLATILE_FILE_SUFFIXES = (".tmp", ".lock", ".wal", ".shm", ".pid", ".log", "-journal")


def _sample_dir_files(dir_path: str, limit: int = 20) -> list[dict[str, object]]:
    def collect(skip_volatile: bool) -> list[dict[str, object]]:
        samples: list[dict[str, object]] = []
        for root, dirs, files in os.walk(dir_path, topdown=True, followlinks=False):
            if skip_volatile:
                dirs[:] = [d for d in dirs if d not in _VOLATILE_DIR_NAMES]
            dirs.sort()
            files.sort()
            rel_dir = os.path.relpath(root, dir_path).replace(os.sep, "/")
            if rel_dir == ".":
                rel_dir = ""
            for f in files:
                if skip_volatile and f.endswith(_VOLATILE_FILE_SUFFIXES):
                    continue
                full = os.path.join(root, f)
                rel = f"{rel_dir}/{f}" if rel_dir else f
                try:
                    st = os.lstat(full)
                except OSError:
                    continue
                if stat.S_ISLNK(st.st_mode):
                    samples.append({"rel": rel, "kind": "symlink", "target": os.readlink(full)})
                elif stat.S_ISREG(st.st_mode):
                    samples.append({"rel": rel, "kind": "file", "size": st.st_size})
                if len(samples) >= limit:
                    return samples
        return samples

    stable = collect(skip_volatile=True)
    return stable if stable else collect(skip_volatile=False)


def _snapshot_entry(kind: str, rel: str, abs_path: str) -> dict[str, object] | None:
    if not os.path.lexists(abs_path):
        return None
    st = os.lstat(abs_path)
    is_link = stat.S_ISLNK(st.st_mode)
    entry: dict[str, object] = {
        "kind": kind,
        "rel": rel,
        "abs_path": abs_path,
        "is_link": is_link,
        "dev": st.st_dev,
        "ino": st.st_ino,
    }
    if is_link:
        target = os.readlink(abs_path)
        entry["link_target"] = target
        target_exists = os.path.exists(abs_path)
        entry["target_exists"] = target_exists
        if target_exists:
            tst = os.stat(abs_path)
            entry["target_dev"] = tst.st_dev
            entry["target_ino"] = tst.st_ino
            entry["target_is_dir"] = stat.S_ISDIR(tst.st_mode)
    elif stat.S_ISDIR(st.st_mode):
        entry["is_dir"] = True
        try:
            children = os.listdir(abs_path)
            entry["non_empty"] = len(children) > 0
            entry["sample_files"] = _sample_dir_files(abs_path)
        except OSError as exc:
            raise ValueError(f"preserved directory is not readable: {abs_path}: {exc}") from exc
    elif stat.S_ISREG(st.st_mode):
        entry["is_dir"] = False
        entry["size"] = st.st_size
    else:
        entry["is_dir"] = False
    return entry


def _read_cac_data_from_env(env_path: str) -> tuple[bool, str]:
    """Return (has_env, raw_cac_data). Raises ValueError on unreadable/corrupt .env."""
    if not os.path.lexists(env_path):
        return False, ""
    if not os.path.isfile(env_path):
        raise ValueError(f"existing .env is not a regular readable file: {env_path}")
    try:
        values = dotenv.read_dotenv(env_path)
    except Exception as exc:
        raise ValueError(f"failed to parse {env_path}: {exc}") from exc
    raw = values.get("CAC_DATA", "")
    if _has_control_chars(raw):
        raise ValueError(f"CAC_DATA in {env_path} contains invalid control characters")
    return True, raw.strip()


def _escape_rsync_glob(path_str: str) -> str:
    """Escape rsync pattern metacharacters so literal paths with [, ], *, ? are never treated as globs."""
    out: list[str] = []
    for ch in path_str:
        if ch in {"\\", "*", "?", "[", "]"}:
            out.append("\\" + ch)
        else:
            out.append(ch)
    return "".join(out)


def _rsync_args_for_excludes(source_excludes: list[str]) -> list[str]:
    """Build exact root-anchored rsync exclude/protect arguments for preserved paths."""
    args: list[str] = []
    protected_ancestors: set[str] = set()
    for rel in source_excludes:
        clean = rel.strip("/")
        if not clean:
            continue
        # Root-anchored without trailing slash protects directories, files, and symlinks alike.
        args.append(f"--exclude=/{_escape_rsync_glob(clean)}")
        parts = clean.split("/")
        # For nested preserved paths (e.g. docker/custom/state), protect intermediate non-root dirs
        # on the receiver side so rsync --delete will not attempt to remove ancestor directories.
        for i in range(1, len(parts)):
            anc = "/".join(parts[:i])
            if anc != "docker" and anc not in protected_ancestors:
                protected_ancestors.add(anc)
                args.append(f"--filter=P /{_escape_rsync_glob(anc)}")
    return args


def compute_plan(
    *,
    source_dir: str,
    docker_dir: str,
    extra_docker_dirs: list[str],
    incoming_src: str | None,
) -> dict[str, object]:
    source_abs = _canonicalize_on_disk_case(os.path.normpath(os.path.abspath(source_dir)))
    source_real = _canonicalize_on_disk_case(
        os.path.realpath(source_abs) if os.path.exists(source_abs) else _resolve_existing_prefix(source_abs)
    )
    docker_abs = _canonicalize_on_disk_case(os.path.normpath(os.path.abspath(docker_dir)))
    docker_real = _canonicalize_on_disk_case(
        os.path.realpath(docker_abs) if os.path.exists(docker_abs) else _resolve_existing_prefix(docker_abs)
    )

    managed_paths = _collect_managed_paths(incoming_src)

    docker_items: set[str] = set(BASE_DOCKER_ITEMS)
    source_excludes: set[str] = {f"docker/{item}" for item in BASE_DOCKER_ITEMS}
    extra_source_paths: set[str] = set()
    external_paths: set[str] = set()

    candidate_docker_dirs: list[str] = []
    seen_dd: set[str] = set()
    for d in [docker_dir, *extra_docker_dirs]:
        if not d:
            continue
        key = _norm_cmp(_canonicalize_on_disk_case(os.path.normpath(os.path.abspath(d))))
        if key not in seen_dd:
            seen_dd.add(key)
            candidate_docker_dirs.append(d)

    resolved_data_dirs: list[str] = []

    for cand_dd in candidate_docker_dirs:
        cand_dd_abs = _canonicalize_on_disk_case(os.path.normpath(os.path.abspath(cand_dd)))
        cand_dd_real = _canonicalize_on_disk_case(
            os.path.realpath(cand_dd_abs) if os.path.exists(cand_dd_abs) else _resolve_existing_prefix(cand_dd_abs)
        )

        # On case-insensitive filesystems (macOS APFS), record actual on-disk casing for any
        # existing base preserved items (e.g. docker/Data or docker/.Env) so case-sensitive
        # rsync --delete excludes never delete them.
        if _is_case_insensitive_fs() and os.path.isdir(cand_dd_real):
            base_low = {item.lower() for item in BASE_DOCKER_ITEMS}
            try:
                with os.scandir(cand_dd_real) as it:
                    for entry in it:
                        if entry.name.lower() in base_low and entry.name not in docker_items:
                            docker_items.add(entry.name)
                            source_excludes.add(f"docker/{entry.name}")
            except OSError:
                pass

        # Even if .env is absent or overrides CAC_DATA, always protect an existing docker/data
        # symlink target so rsync --delete cannot delete an in-tree target behind docker/data.
        default_data_link = _canonicalize_on_disk_case(os.path.join(cand_dd_real, "data"))
        if os.path.islink(default_data_link):
            default_real_target = _canonicalize_on_disk_case(os.path.realpath(default_data_link))
            for root_cand in (source_abs, source_real, cand_dd_abs, cand_dd_real):
                if _rel_if_within(root_cand, default_real_target) is not None:
                    raise ValueError(
                        f"docker/data symlink ({default_data_link}) resolves to or is an ancestor of install path ({root_cand})"
                    )
            default_target_in_tree = False
            for root_cand in (source_abs, source_real):
                trel = _rel_if_within(default_real_target, root_cand)
                if trel is not None:
                    _check_source_conflict(trel, managed_paths, "./data")
                    source_excludes.add(trel)
                    if _norm_cmp(trel).startswith("docker/"):
                        docker_items.add(trel[len("docker/") :])
                    else:
                        extra_source_paths.add(trel)
                    default_target_in_tree = True
                    break
            if not default_target_in_tree:
                trel_dd = _rel_if_within(default_real_target, cand_dd_real)
                if trel_dd is not None:
                    _check_docker_item_conflict(trel_dd, managed_paths, "./data")
                    docker_items.add(trel_dd)
                    source_excludes.add(f"docker/{trel_dd}")
                    default_target_in_tree = True
            if not default_target_in_tree:
                external_paths.add(default_real_target)

        env_path = _canonicalize_on_disk_case(os.path.join(cand_dd, ".env"))
        has_env, raw_cac_data = _read_cac_data_from_env(env_path)
        if not has_env:
            continue
        eff_raw = raw_cac_data if raw_cac_data else "./data"

        # Compute logical path preserving a leaf symlink, plus canonical realpath.
        if os.path.isabs(eff_raw):
            logical_abs = _canonicalize_on_disk_case(os.path.normpath(eff_raw))
            logical_real_parent = _canonicalize_on_disk_case(_resolve_existing_prefix(logical_abs))
        else:
            logical_abs = _canonicalize_on_disk_case(os.path.normpath(os.path.join(cand_dd_abs, eff_raw)))
            logical_real_parent = _canonicalize_on_disk_case(_resolve_existing_prefix(os.path.join(cand_dd_real, eff_raw)))

        real_target = _canonicalize_on_disk_case(os.path.realpath(logical_real_parent))

        # Reject CAC_DATA when it equals or is an ancestor directory of source_dir / docker_dir.
        for cand_data in (logical_abs, logical_real_parent, real_target):
            for root_cand in (source_abs, source_real, cand_dd_abs, cand_dd_real):
                if _rel_if_within(root_cand, cand_data) is not None:
                    raise ValueError(
                        f"CAC_DATA ({eff_raw!r}) resolves to or is an ancestor of install path ({root_cand})"
                    )

        resolved_data_dirs.append(logical_real_parent)

        # Check relationship against source_dir (install tree) and cand_dd (old/current docker dir).
        in_source_handled = False
        for candidate_path in (logical_abs, logical_real_parent):
            for root_cand in (source_abs, source_real):
                rel = _rel_if_within(candidate_path, root_cand)
                if rel is not None:
                    _check_source_conflict(rel, managed_paths, eff_raw)
                    source_excludes.add(rel)
                    if _norm_cmp(rel).startswith("docker/"):
                        docker_items.add(rel[len("docker/") :])
                    else:
                        extra_source_paths.add(rel)
                    in_source_handled = True
                    break
            if in_source_handled:
                break

        # If cand_dd is outside source_dir (legacy layout ~/.cac/docker != ~/.cac/source/docker),
        # preserve custom subdirectories located under cand_dd so migration copies them too.
        in_cand_docker_rel = _rel_if_within(logical_abs, cand_dd_abs)
        if in_cand_docker_rel is None:
            in_cand_docker_rel = _rel_if_within(logical_real_parent, cand_dd_real)
        if in_cand_docker_rel is not None:
            _check_docker_item_conflict(in_cand_docker_rel, managed_paths, eff_raw)
            docker_items.add(in_cand_docker_rel)
            source_excludes.add(f"docker/{in_cand_docker_rel}")
            in_source_handled = True

        # If logical path is a symlink whose target ALSO lies inside source_dir or cand_dd,
        # protect the target too; if target is external, record it for external verification.
        if os.path.islink(logical_real_parent):
            target_in_tree = False
            for root_cand in (source_abs, source_real):
                trel = _rel_if_within(real_target, root_cand)
                if trel is not None:
                    _check_source_conflict(trel, managed_paths, eff_raw)
                    source_excludes.add(trel)
                    if _norm_cmp(trel).startswith("docker/"):
                        docker_items.add(trel[len("docker/") :])
                    else:
                        extra_source_paths.add(trel)
                    target_in_tree = True
                    break
            if not target_in_tree:
                trel_dd = _rel_if_within(real_target, cand_dd_real)
                if trel_dd is not None:
                    _check_docker_item_conflict(trel_dd, managed_paths, eff_raw)
                    docker_items.add(trel_dd)
                    source_excludes.add(f"docker/{trel_dd}")
                    target_in_tree = True
            if not target_in_tree:
                external_paths.add(real_target)
        else:
            # Also check real_target against source_dir (catches symlinked parent pointing into source_dir).
            for root_cand in (source_abs, source_real):
                trel = _rel_if_within(real_target, root_cand)
                if trel is not None:
                    _check_source_conflict(trel, managed_paths, eff_raw)
                    source_excludes.add(trel)
                    if _norm_cmp(trel).startswith("docker/"):
                        docker_items.add(trel[len("docker/") :])
                    else:
                        extra_source_paths.add(trel)
                    in_source_handled = True
                    break
            if not in_source_handled:
                external_paths.add(logical_real_parent)

    sorted_docker_items = sorted(docker_items)
    sorted_source_excludes = sorted(source_excludes)
    sorted_extra_source_paths = sorted(extra_source_paths)
    sorted_external_paths = sorted(external_paths)

    verify_entries: list[dict[str, object]] = []
    # Snapshot items from the active docker_dir first, falling back to extra_docker_dirs
    # when an item lives in a legacy/secondary docker directory during migration.
    snap_docker_dir = docker_real if os.path.exists(docker_abs) else os.path.join(source_real, "docker")
    snapshot_docker_dirs: list[str] = []
    seen_snap_dirs: set[str] = set()
    for raw_dd in [snap_docker_dir, *candidate_docker_dirs]:
        if not raw_dd:
            continue
        dd_abs = os.path.normpath(os.path.abspath(raw_dd))
        dd_real = os.path.realpath(dd_abs) if os.path.exists(dd_abs) else _resolve_existing_prefix(dd_abs)
        dd_key = _norm_cmp(dd_real)
        if dd_key not in seen_snap_dirs:
            seen_snap_dirs.add(dd_key)
            snapshot_docker_dirs.append(dd_real)
    for item in sorted_docker_items:
        snap = None
        for dd_cand in snapshot_docker_dirs:
            snap = _snapshot_entry("docker_item", item, os.path.join(dd_cand, item))
            if snap is not None:
                break
        if snap is not None:
            verify_entries.append(snap)
    for rel in sorted_extra_source_paths:
        snap = _snapshot_entry("source_path", rel, os.path.join(source_real, rel))
        if snap is not None:
            verify_entries.append(snap)
    for ext in sorted_external_paths:
        snap = _snapshot_entry("external", "", ext)
        if snap is not None:
            verify_entries.append(snap)

    return {
        "source_dir": source_real,
        "docker_dir": snap_docker_dir,
        "docker_items": sorted_docker_items,
        "source_excludes": sorted_source_excludes,
        "rsync_args": _rsync_args_for_excludes(sorted_source_excludes),
        "resolved_data_dirs": resolved_data_dirs,
        "verify_entries": verify_entries,
    }


def verify_manifest(
    *,
    manifest_path: str,
    source_dir: str,
    docker_dir: str,
    mode: str,
) -> list[str]:
    with open(manifest_path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
    entries = data.get("verify_entries") or []
    source_real = os.path.realpath(source_dir)
    docker_real = os.path.realpath(docker_dir)

    errors: list[str] = []
    for entry in entries:
        kind = str(entry.get("kind", ""))
        rel = str(entry.get("rel", ""))
        if kind == "docker_item":
            expected = os.path.join(docker_real, rel)
        elif kind == "source_path":
            expected = os.path.join(source_real, rel)
        elif kind == "external":
            expected = str(entry.get("abs_path", ""))
        else:
            errors.append(f"unknown manifest entry kind: {kind!r}")
            continue

        if not os.path.lexists(expected):
            errors.append(f"preserved path missing after upgrade/migration: {expected}")
            continue

        try:
            st = os.lstat(expected)
        except OSError as exc:
            errors.append(f"cannot stat preserved path {expected}: {exc}")
            continue

        was_link = bool(entry.get("is_link"))
        is_link = stat.S_ISLNK(st.st_mode)
        if was_link != is_link:
            errors.append(f"preserved path type changed (symlink={was_link} -> {is_link}): {expected}")
            continue

        if was_link:
            actual_target = os.readlink(expected)
            if actual_target != entry.get("link_target"):
                errors.append(
                    f"preserved symlink target changed ({entry.get('link_target')!r} -> {actual_target!r}): {expected}"
                )
            if entry.get("target_exists") and not os.path.exists(expected):
                errors.append(f"preserved symlink target is no longer accessible: {expected} -> {actual_target}")
            if mode == "in-place" or kind == "external":
                if (st.st_dev, st.st_ino) != (entry.get("dev"), entry.get("ino")):
                    errors.append(f"in-place symlink identity changed: {expected}")
            continue

        if mode == "in-place" or kind == "external":
            if (st.st_dev, st.st_ino) != (entry.get("dev"), entry.get("ino")):
                errors.append(
                    f"in-place path identity changed (dev/ino mismatch): {expected}"
                )

        if entry.get("is_dir"):
            if not stat.S_ISDIR(st.st_mode):
                errors.append(f"preserved directory is no longer a directory: {expected}")
                continue
            try:
                children = os.listdir(expected)
            except OSError as exc:
                errors.append(f"preserved directory is not readable: {expected}: {exc}")
                continue
            if entry.get("non_empty") and len(children) == 0:
                errors.append(f"preserved directory became empty: {expected}")
            samples = entry.get("sample_files") or []
            surviving_samples = 0
            for sample in samples:
                srel = str(sample.get("rel", ""))
                spath = os.path.join(expected, srel)
                if not os.path.lexists(spath):
                    if mode != "in-place":
                        errors.append(f"preserved file missing inside {expected}: {srel}")
                    continue
                try:
                    sst = os.lstat(spath)
                except OSError as exc:
                    if mode != "in-place":
                        errors.append(f"cannot stat preserved file {spath}: {exc}")
                    continue
                surviving_samples += 1
                if sample.get("kind") == "symlink":
                    if not stat.S_ISLNK(sst.st_mode) or (
                        mode != "in-place" and os.readlink(spath) != sample.get("target")
                    ):
                        errors.append(f"preserved symlink mismatch inside {expected}: {srel}")
                elif sample.get("kind") == "file":
                    expected_size = sample.get("size")
                    size_bad = False if mode == "in-place" else (sst.st_size != expected_size)
                    if not stat.S_ISREG(sst.st_mode) or size_bad:
                        errors.append(f"preserved file size/type mismatch inside {expected}: {srel}")
            if mode == "in-place" and len(samples) >= 2 and surviving_samples == 0:
                errors.append(f"all sampled preserved files vanished inside {expected}")
        else:
            if stat.S_ISDIR(st.st_mode):
                errors.append(f"preserved file became a directory: {expected}")
                continue
            if not os.access(expected, os.R_OK):
                errors.append(f"preserved file is not readable: {expected}")

    return errors


def _write_lines(path: str, lines: list[str]) -> None:
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        for line in lines:
            fh.write(f"{line}\n")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_plan = sub.add_parser("plan", help="Compute preserved state paths and optional verification manifest")
    p_plan.add_argument("--source-dir", required=True)
    p_plan.add_argument("--docker-dir", required=True)
    p_plan.add_argument("--extra-docker-dir", action="append", default=[])
    p_plan.add_argument("--incoming-src", default="")
    p_plan.add_argument("--manifest-out", default="")
    p_plan.add_argument("--excludes-out", default="")
    p_plan.add_argument("--docker-items-out", default="")
    p_plan.add_argument("--rsync-args-out", default="")
    p_plan.add_argument("--emit", choices=("json", "excludes", "docker-items", "rsync-args"), default="json")

    p_verify = sub.add_parser("verify", help="Verify preserved paths against a pre-upgrade/migration manifest")
    p_verify.add_argument("--manifest", required=True)
    p_verify.add_argument("--source-dir", required=True)
    p_verify.add_argument("--docker-dir", required=True)
    p_verify.add_argument("--mode", choices=("in-place", "migrated"), required=True)

    args = parser.parse_args()

    if args.cmd == "plan":
        try:
            plan = compute_plan(
                source_dir=args.source_dir,
                docker_dir=args.docker_dir,
                extra_docker_dirs=args.extra_docker_dir,
                incoming_src=args.incoming_src or None,
            )
        except ValueError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 1

        if args.manifest_out:
            Path(args.manifest_out).parent.mkdir(parents=True, exist_ok=True)
            with open(args.manifest_out, "w", encoding="utf-8") as fh:
                json.dump(plan, fh, indent=2, sort_keys=True)
                fh.write("\n")
        if args.excludes_out:
            _write_lines(args.excludes_out, list(plan["source_excludes"]))  # type: ignore[arg-type]
        if args.docker_items_out:
            _write_lines(args.docker_items_out, list(plan["docker_items"]))  # type: ignore[arg-type]
        if args.rsync_args_out:
            _write_lines(args.rsync_args_out, list(plan["rsync_args"]))  # type: ignore[arg-type]

        if args.emit == "json":
            print(json.dumps(plan, indent=2, sort_keys=True))
        elif args.emit == "excludes":
            for item in plan["source_excludes"]:  # type: ignore[union-attr]
                print(item)
        elif args.emit == "docker-items":
            for item in plan["docker_items"]:  # type: ignore[union-attr]
                print(item)
        elif args.emit == "rsync-args":
            for item in plan["rsync_args"]:  # type: ignore[union-attr]
                print(item)
        return 0

    if args.cmd == "verify":
        try:
            errs = verify_manifest(
                manifest_path=args.manifest,
                source_dir=args.source_dir,
                docker_dir=args.docker_dir,
                mode=args.mode,
            )
        except Exception as exc:
            print(f"error: failed to verify preserved state manifest: {exc}", file=sys.stderr)
            return 1
        if errs:
            for e in errs:
                print(f"error: {e}", file=sys.stderr)
            return 1
        return 0

    return 1


if __name__ == "__main__":
    raise SystemExit(main())
