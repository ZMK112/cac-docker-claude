#!/usr/bin/env python3
"""Read and update the project's Docker Compose environment file safely."""

from __future__ import annotations

import argparse
import os
import re
import stat
import tempfile
from pathlib import Path


KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")


def _parse_value(raw: str) -> str:
    value = raw.lstrip()
    if not value:
        return ""
    if value[0] in {"'", '"'}:
        quote = value[0]
        escapes = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", '"': '"'}
        result: list[str] = []
        index = 1
        while index < len(value):
            char = value[index]
            if char == quote:
                return "".join(result)
            if char == "\\" and index + 1 < len(value):
                next_char = value[index + 1]
                if quote == "'" and next_char not in {"'", "\\"}:
                    result.append("\\")
                    index += 1
                    continue
                result.append(next_char if quote == "'" else escapes.get(next_char, next_char))
                index += 2
                continue
            result.append(char)
            index += 1
        raise ValueError("unterminated quoted value")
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


def _replace(path: Path, updates: dict[str, str], deletes: set[str]) -> None:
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
    parser = argparse.ArgumentParser()
    parser.add_argument("path", type=Path)
    subparsers = parser.add_subparsers(dest="command", required=True)
    get_parser = subparsers.add_parser("get")
    get_parser.add_argument("key")
    has_parser = subparsers.add_parser("has")
    has_parser.add_argument("key")
    subparsers.add_parser("export0")
    set_parser = subparsers.add_parser("set")
    set_parser.add_argument("key")
    set_parser.add_argument("value")
    delete_parser = subparsers.add_parser("delete")
    delete_parser.add_argument("keys", nargs="+")
    args = parser.parse_args()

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
        os.write(1, output)
    elif args.command == "set":
        if not KEY_RE.fullmatch(args.key):
            raise SystemExit(f"invalid key: {args.key}")
        _replace(args.path, {args.key: args.value}, set())
    elif args.command == "delete":
        invalid = [key for key in args.keys if not KEY_RE.fullmatch(key)]
        if invalid:
            raise SystemExit(f"invalid key: {invalid[0]}")
        _replace(args.path, {}, set(args.keys))


if __name__ == "__main__":
    main()
