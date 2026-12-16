#!/usr/bin/env python3
"""Single source of truth for validating and rendering docker-compose.mounts.yml from mounts.json."""

from __future__ import annotations

import argparse
import json
import os
import posixpath
import sys
import tempfile
from pathlib import Path

RESERVED_TARGETS = (
    "/",
    "/root",
    "/home",
    "/workspace",
    "/proc",
    "/sys",
    "/dev",
    "/run",
    "/etc",
    "/usr",
    "/var",
    "/bin",
    "/sbin",
    "/lib",
    "/lib64",
    "/boot",
    "/opt",
    "/tmp",
    "/ms-playwright",
)

SENSITIVE_HOME_SUBS = (".ssh", ".aws", ".gnupg", ".kube", ".docker", ".cac")

BLOCKED_SYSTEM_DIRS = (
    ("/", "host filesystem root '/'"),
    ("/Users", "host /Users directory"),
    ("/home", "host /home directory"),
    ("/root", "host /root directory"),
    ("/etc", "host /etc"),
    ("/proc", "host /proc"),
    ("/sys", "host /sys"),
    ("/dev", "host /dev"),
    ("/run", "host /run"),
    ("/var", "host /var"),
    ("/var/run", "host /var/run"),
    ("/var/lib/docker", "host /var/lib/docker"),
)


def is_reserved_target(dst: str) -> bool:
    norm = "/" + dst.lstrip("/") if dst.startswith("/") else dst
    for base in RESERVED_TARGETS:
        if base == "/":
            if norm == "/":
                return True
        elif norm == base or norm.startswith(base + "/"):
            return True
    return False


def _norm_host_cmp(path_str: str) -> str:
    return path_str.lower() if sys.platform == "darwin" else path_str


def _validate_host(raw_src: str, *, home_env: str, allow_unsafe: bool) -> str:
    target = os.path.realpath(raw_src)
    if allow_unsafe:
        return target
    target_cmp = _norm_host_cmp(target)
    effective_home = home_env or os.environ.get("HOME", "")
    home = os.path.realpath(effective_home) if effective_home else ""
    blocked_hosts: dict[str, str] = {}
    for base, desc in BLOCKED_SYSTEM_DIRS:
        blocked_hosts[_norm_host_cmp(base)] = desc
        blocked_hosts[_norm_host_cmp(os.path.realpath(base))] = desc
    if home:
        blocked_hosts[_norm_host_cmp(home)] = f"host home directory ({home})"
        for sub in SENSITIVE_HOME_SUBS:
            sub_abs = os.path.realpath(os.path.join(home, sub))
            blocked_hosts[_norm_host_cmp(sub_abs)] = f"host sensitive directory (~/{sub})"

    if target_cmp in blocked_hosts:
        raise ValueError(f"Refusing to mount {blocked_hosts[target_cmp]} as persisted extra mount: {raw_src}")
    for sys_dir in ("/root", "/etc", "/proc", "/sys", "/dev", "/run", "/var/run", "/var/lib/docker"):
        for prefix in {sys_dir, os.path.realpath(sys_dir)}:
            if target_cmp.startswith(_norm_host_cmp(prefix).rstrip("/") + "/"):
                raise ValueError(f"Refusing to mount path under {sys_dir} as persisted extra mount: {raw_src}")
    if home:
        for sub in SENSITIVE_HOME_SUBS:
            sub_abs = os.path.realpath(os.path.join(home, sub))
            if target_cmp.startswith(_norm_host_cmp(sub_abs).rstrip("/") + "/"):
                raise ValueError(
                    f"Refusing to mount path inside sensitive directory (~/{sub}): {raw_src}"
                )
    return target


def render_mounts_compose(
    state_path: str | os.PathLike[str],
    *,
    home_env: str = "",
    allow_unsafe: bool = False,
) -> str | None:
    """Parse and validate mounts.json and return expected YAML content, or None if no override file is needed."""
    path = Path(state_path)
    if not path.exists():
        return None
    try:
        with path.open("r", encoding="utf-8") as fh:
            items = json.load(fh)
    except (OSError, json.JSONDecodeError) as exc:
        raise ValueError(f"Failed to parse {path}: {exc}") from exc

    if not isinstance(items, list):
        raise ValueError("mounts.json must contain a list")
    if not items:
        return None

    seen_targets: set[str] = set()
    validated: list[dict[str, str]] = []
    for item in items:
        if not isinstance(item, dict):
            raise ValueError("mounts.json entries must be objects")
        raw_src = str(item.get("host_path") or "")
        raw_dst = str(item.get("container_path") or "")
        if any(ch in raw_src or ch in raw_dst for ch in ("\x00", "\n", "\r", "\t")):
            raise ValueError("mounts.json paths cannot contain control characters")
        raw_src = raw_src.strip()
        raw_dst = raw_dst.strip()
        if not raw_src.startswith("/") or not raw_dst.startswith("/"):
            raise ValueError("mounts.json paths must be absolute")
        resolved_src = _validate_host(raw_src, home_env=home_env, allow_unsafe=allow_unsafe)
        dst = posixpath.normpath(raw_dst)
        if raw_dst.startswith("//") or dst != raw_dst or is_reserved_target(dst):
            raise ValueError(f"Refusing reserved or non-canonical persisted mount target in {path}: {raw_dst}")
        if dst in seen_targets:
            raise ValueError(f"duplicate mount target in mounts.json: {dst}")
        seen_targets.add(dst)
        validated.append({"host_path": resolved_src, "container_path": dst})

    lines = [
        "# Generated by `cac docker mount`; do not edit by hand.\n",
        "services:\n",
        "  cac:\n",
        "    volumes:\n",
    ]
    for item in sorted(validated, key=lambda x: x["container_path"]):
        src_escaped = item["host_path"].replace("$", "$$")
        dst_escaped = item["container_path"].replace("$", "$$")
        lines.append("      - type: bind\n")
        lines.append(f"        source: {json.dumps(src_escaped)}\n")
        lines.append(f"        target: {json.dumps(dst_escaped)}\n")
        lines.append("        read_only: false\n")
    return "".join(lines)


def check_mounts_compose(
    state_path: str | os.PathLike[str],
    compose_path: str | os.PathLike[str],
    *,
    home_env: str = "",
    allow_unsafe: bool = False,
) -> bool:
    """Return True if compose_path needs to be created, updated, or removed to match state_path."""
    expected = render_mounts_compose(state_path, home_env=home_env, allow_unsafe=allow_unsafe)
    compose = Path(compose_path)
    if expected is None:
        return os.path.lexists(compose)
    if not (compose.is_file() and not compose.is_symlink()):
        return True
    try:
        actual = compose.read_text(encoding="utf-8")
    except OSError:
        return True
    return actual != expected


def sync_mounts_compose(
    state_path: str | os.PathLike[str],
    compose_path: str | os.PathLike[str],
    *,
    home_env: str = "",
    allow_unsafe: bool = False,
) -> bool:
    """Synchronize compose_path to match state_path. Returns True if a file mutation occurred."""
    expected = render_mounts_compose(state_path, home_env=home_env, allow_unsafe=allow_unsafe)
    compose = Path(compose_path)
    if expected is None:
        if os.path.lexists(compose):
            os.unlink(compose)
            return True
        return False

    if compose.is_file() and not compose.is_symlink():
        try:
            if compose.read_text(encoding="utf-8") == expected:
                return False
        except OSError:
            pass

    parent = os.path.dirname(os.path.abspath(compose))
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".mounts.yml.", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(expected)
        os.replace(tmp_path, compose)
    finally:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
    return True


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    for cmd in ("check", "sync"):
        sp = subparsers.add_parser(cmd)
        sp.add_argument("state_path")
        sp.add_argument("compose_path")
        sp.add_argument("--home", default="")
        sp.add_argument("--allow-unsafe", action="store_true")
    args = parser.parse_args()

    try:
        if args.command == "check":
            needs_refresh = check_mounts_compose(
                args.state_path,
                args.compose_path,
                home_env=args.home,
                allow_unsafe=args.allow_unsafe,
            )
            return 0 if needs_refresh else 1
        sync_mounts_compose(
            args.state_path,
            args.compose_path,
            home_env=args.home,
            allow_unsafe=args.allow_unsafe,
        )
        return 0
    except (ValueError, OSError) as exc:
        print(str(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
