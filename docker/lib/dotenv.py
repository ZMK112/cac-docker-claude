#!/usr/bin/env python3
"""Read and update the project's Docker Compose environment file safely."""

from __future__ import annotations

import argparse
from contextlib import contextmanager
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import threading
from pathlib import Path
from typing import Iterator

try:
    import fcntl
except ImportError:  # pragma: no cover - non-POSIX fallback
    fcntl = None  # type: ignore[assignment]


KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
_LOCK_OWNER_ENV = "_CAC_DOTENV_LOCK_OWNER_PATHS"
_PROCESS_LOCKS_GUARD = threading.Lock()
_PROCESS_LOCKS: dict[str, threading.RLock] = {}
_THREAD_STATE = threading.local()


def _lock_path_for(path: Path) -> Path:
    name = f"{path.name}.lock" if path.name.startswith(".") else f".{path.name}.lock"
    return path.parent / name


def _thread_held_locks() -> set[str]:
    held = getattr(_THREAD_STATE, "held_locks", None)
    if held is None:
        held = set()
        _THREAD_STATE.held_locks = held
    return held


def _process_rlock_for(resolved_lock: str) -> threading.RLock:
    with _PROCESS_LOCKS_GUARD:
        rlock = _PROCESS_LOCKS.get(resolved_lock)
        if rlock is None:
            rlock = threading.RLock()
            _PROCESS_LOCKS[resolved_lock] = rlock
        return rlock


def _inherited_owner_locks() -> set[str]:
    raw = os.environ.get(_LOCK_OWNER_ENV, "")
    if not raw:
        return set()
    try:
        parsed = json.loads(raw)
        if isinstance(parsed, list):
            return {str(item) for item in parsed if isinstance(item, str) and item}
    except ValueError:
        pass
    return {raw}


@contextmanager
def _env_write_lock(path: Path) -> Iterator[str]:
    """Serialize read-modify-write updates to *path* across concurrent threads & processes."""
    path.parent.mkdir(parents=True, exist_ok=True)
    lock_path = _lock_path_for(path)
    resolved_lock = os.path.realpath(str(lock_path))
    rlock = _process_rlock_for(resolved_lock)
    with rlock:
        held = _thread_held_locks()
        if resolved_lock in held:
            yield resolved_lock
            return
        if fcntl is None:
            held.add(resolved_lock)
            try:
                yield resolved_lock
            finally:
                held.discard(resolved_lock)
            return
        open_flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(str(lock_path), open_flags, 0o600)
        acquired_flock = False
        try:
            try:
                os.fchmod(fd, 0o600)
            except OSError:
                pass
            if resolved_lock in _inherited_owner_locks():
                # Verify an ancestor genuinely still holds the flock; if LOCK_NB succeeds,
                # the inherited env var was stale/leaked so we keep the real lock we just took.
                try:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    acquired_flock = True
                except BlockingIOError:
                    acquired_flock = False
            else:
                fcntl.flock(fd, fcntl.LOCK_EX)
                acquired_flock = True
            held.add(resolved_lock)
            try:
                yield resolved_lock
            finally:
                held.discard(resolved_lock)
                if acquired_flock:
                    try:
                        fcntl.flock(fd, fcntl.LOCK_UN)
                    except OSError:
                        pass
        finally:
            os.close(fd)


def _parse_value(raw: str) -> str:
    value = raw.lstrip()
    if not value:
        return ""
    if value[0] in {"'", '"'}:
        quote = value[0]
        if quote == "'":
            end = value.find("'", 1)
            if end == -1:
                raise ValueError("unterminated quoted value")
            return value[1:end]
        escapes = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"', "$": "$"}
        result: list[str] = []
        index = 1
        while index < len(value):
            char = value[index]
            if char == '"':
                return "".join(result)
            if char == "\\" and index + 1 < len(value):
                next_char = value[index + 1]
                result.append(escapes.get(next_char, next_char))
                index += 2
                continue
            result.append(char)
            index += 1
        raise ValueError("unterminated quoted value")
    if value.startswith("#") and raw[:1].isspace():
        return ""
    return re.split(r"\s+#", value.rstrip(), maxsplit=1)[0].rstrip()


def parse(path: Path) -> list[tuple[str, str]]:
    if not path.exists():
        return []
    records: list[tuple[str, str]] = []
    for line_number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        content = line.lstrip()
        if content.startswith("export "):
            content = content[7:].lstrip()
        if "=" not in content:
            raise ValueError(f"{path}:{line_number}: expected KEY=VALUE")
        key, raw_value = content.split("=", 1)
        key = key.strip()
        if not KEY_RE.fullmatch(key):
            raise ValueError(f"{path}:{line_number}: invalid key {key!r}")
        records.append((key, _parse_value(raw_value)))
    return records


def read_dotenv(path: str | os.PathLike[str]) -> dict[str, str]:
    return dict(parse(Path(path)))


def _encode(value: str) -> str:
    if (
        "'" not in value
        and "\n" not in value
        and "\r" not in value
        and "\t" not in value
        and "\\\\" not in value
        and not value.endswith("\\")
    ):
        return f"'{value}'"
    escaped = (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("$", "\\$")
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'


def _replace(path: Path, updates: dict[str, str], deletes: set[str], *, force_mode: int | None = None) -> None:
    with _env_write_lock(path):
        existing = path.read_text(encoding="utf-8").splitlines() if path.exists() else []
        output: list[str] = []
        written: set[str] = set()
        for line in existing:
            content = line.lstrip()
            if content.startswith("export "):
                content = content[7:].lstrip()
            key = content.split("=", 1)[0].strip() if "=" in content else ""
            if not KEY_RE.fullmatch(key):
                output.append(line)
                continue
            if key in deletes:
                continue
            if key in updates:
                if key not in written:
                    output.append(f"{key}={_encode(updates[key])}")
                    written.add(key)
                continue
            output.append(line)
        for key, value in updates.items():
            if key not in written:
                output.append(f"{key}={_encode(value)}")

        path.parent.mkdir(parents=True, exist_ok=True)
        if force_mode is not None:
            mode = force_mode
        else:
            mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o600
        fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write("\n".join(output))
                if output:
                    handle.write("\n")
            os.chmod(tmp_name, mode)
            os.replace(tmp_name, path)
        finally:
            if os.path.exists(tmp_name):
                os.unlink(tmp_name)


def main() -> None:
    import json
    import sys

    parser = argparse.ArgumentParser()
    parser.add_argument("path", type=Path)
    subparsers = parser.add_subparsers(dest="command", required=True)
    get_parser = subparsers.add_parser("get")
    get_parser.add_argument("key")
    has_parser = subparsers.add_parser("has")
    has_parser.add_argument("key")
    subparsers.add_parser("export0")
    set_parser = subparsers.add_parser("set")
    set_parser.add_argument("--value-stdin", action="store_true")
    set_parser.add_argument("--mode", default="")
    set_parser.add_argument("key")
    set_parser.add_argument("value", nargs="?")
    batch_parser = subparsers.add_parser("set-batch")
    batch_parser.add_argument("--mode", default="")
    batch_parser.add_argument("--nul", action="store_true")
    delete_parser = subparsers.add_parser("delete")
    delete_parser.add_argument("--mode", default="")
    delete_parser.add_argument("keys", nargs="+")
    lock_parser = subparsers.add_parser("run-locked")
    lock_parser.add_argument("cmd", nargs=argparse.REMAINDER)
    args = parser.parse_args()

    force_mode: int | None = None
    if getattr(args, "mode", ""):
        force_mode = int(args.mode, 8)

    if args.command == "get":
        values = dict(parse(args.path))
        print(values.get(args.key, ""))
    elif args.command == "has":
        values = dict(parse(args.path))
        raise SystemExit(0 if args.key in values else 1)
    elif args.command == "export0":
        output = bytearray()
        for key, value in parse(args.path):
            output.extend(key.encode("utf-8") + b"\0" + value.encode("utf-8") + b"\0")
        sys.stdout.buffer.write(output)
        sys.stdout.buffer.flush()
    elif args.command == "set":
        if not KEY_RE.fullmatch(args.key):
            raise SystemExit(f"invalid key: {args.key}")
        if args.value_stdin:
            val = sys.stdin.read()
        elif args.value is not None:
            val = args.value
        else:
            raise SystemExit("set requires a value or --value-stdin")
        _replace(args.path, {args.key: val}, set(), force_mode=force_mode)
    elif args.command == "set-batch":
        updates: dict[str, str] = {}
        deletes: set[str] = set()
        if args.nul:
            raw_bytes = sys.stdin.buffer.read()
            parts = raw_bytes.split(b"\0")
            if parts and parts[-1] == b"":
                parts.pop()
            idx = 0
            while idx < len(parts):
                op = parts[idx].decode("utf-8")
                idx += 1
                if op == "S":
                    if idx + 1 >= len(parts):
                        raise SystemExit("truncated set-batch --nul S record")
                    key = parts[idx].decode("utf-8")
                    val = parts[idx + 1].decode("utf-8")
                    idx += 2
                    if not KEY_RE.fullmatch(key):
                        raise SystemExit(f"invalid key: {key!r}")
                    deletes.discard(key)
                    updates[key] = val
                elif op == "D":
                    if idx >= len(parts):
                        raise SystemExit("truncated set-batch --nul D record")
                    key = parts[idx].decode("utf-8")
                    idx += 1
                    if not KEY_RE.fullmatch(key):
                        raise SystemExit(f"invalid key: {key!r}")
                    updates.pop(key, None)
                    deletes.add(key)
                else:
                    raise SystemExit(f"unknown set-batch --nul op: {op!r}")
        else:
            raw = json.load(sys.stdin)
            if not isinstance(raw, dict):
                raise SystemExit("set-batch expects a JSON object on stdin")
            for key, val in raw.items():
                if not isinstance(key, str) or not KEY_RE.fullmatch(key):
                    raise SystemExit(f"invalid key: {key!r}")
                if val is None:
                    deletes.add(key)
                else:
                    updates[key] = str(val)
        _replace(args.path, updates, deletes, force_mode=force_mode)
    elif args.command == "delete":
        invalid = [key for key in args.keys if not KEY_RE.fullmatch(key)]
        if invalid:
            raise SystemExit(f"invalid key: {invalid[0]}")
        _replace(args.path, {}, set(args.keys), force_mode=force_mode)
    elif args.command == "run-locked":
        cmd = list(args.cmd)
        if cmd and cmd[0] == "--":
            cmd = cmd[1:]
        if not cmd:
            raise SystemExit("run-locked requires a command after --")
        with _env_write_lock(args.path) as resolved_lock:
            child_env = os.environ.copy()
            owner_paths = _inherited_owner_locks() | _thread_held_locks() | {resolved_lock}
            child_env[_LOCK_OWNER_ENV] = json.dumps(sorted(owner_paths))
            try:
                proc = subprocess.run(cmd, env=child_env, check=False)
            except FileNotFoundError as exc:
                print(f"dotenv run-locked: command not found: {cmd[0]} ({exc})", file=sys.stderr)
                raise SystemExit(127)
            except PermissionError as exc:
                print(f"dotenv run-locked: permission denied: {cmd[0]} ({exc})", file=sys.stderr)
                raise SystemExit(126)
        if proc.returncode < 0:
            raise SystemExit(128 + (-proc.returncode))
        raise SystemExit(proc.returncode)


if __name__ == "__main__":
    main()
