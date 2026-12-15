#!/usr/bin/env python3
"""Whole-program ShellCheck SC2154 (referenced-but-unassigned variable) verifier.

Individual `src/*.sh` modules carry `# shellcheck disable=SC2154` because they share
globals defined in sibling modules loaded by `./cac`. That file-level suppression can
hide genuine typos (e.g. referencing `$yes_all` instead of `$assume_yes`).

This script stitches all `src/*.sh` modules in the exact load order declared by `./cac`,
strips SC2154 disables, and runs `shellcheck -i SC2154` so cross-module globals stay
valid while real undefined variable typos fail loudly. It also checks standalone scripts.
"""

from __future__ import annotations

import argparse
import re
import shlex
import shutil
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]

STANDALONE_BASH = (
    "docker/entrypoint.sh",
    "docker/net-entrypoint.sh",
    "docker/cac-check",
    "docker/cac-cpp-check",
    "install.sh",
    "scripts/install-stable.sh",
    "scripts/install-lan.sh",
)
STANDALONE_SH = ("docker/dind-entrypoint.sh",)


def parse_cac_module_order(cac_path: Path) -> list[str]:
    text = cac_path.read_text(encoding="utf-8")
    m = re.search(r"for _cac_mod in(.*?)\ndo\b", text, re.DOTALL)
    if not m:
        raise RuntimeError(f"could not locate _cac_mod loop in {cac_path}")
    raw = m.group(1).replace("\\\n", " ")
    mods = [tok.strip() for tok in raw.split() if tok.strip().endswith(".sh")]
    if not mods:
        raise RuntimeError(f"no .sh modules parsed from {cac_path}")
    return [f"src/{mod}" for mod in mods]


def check_stitched_src(sc_cmd: list[str], root: Path) -> list[str]:
    order = parse_cac_module_order(root / "cac")
    chunks = ["#!/usr/bin/env bash\n", "set -euo pipefail\n"]
    line_map: list[tuple[str, int, str]] = []
    for rel in order:
        p = root / rel
        if not p.is_file():
            raise RuntimeError(f"missing sourced module: {rel}")
        for orig_ln, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1):
            stripped = "# (stripped SC2154 disable)" if "shellcheck disable=SC2154" in line else line
            chunks.append(stripped + "\n")
            line_map.append((rel, orig_ln, line))

    proc = subprocess.run(
        [*sc_cmd, "-s", "bash", "-e", "SC1090,SC1091,SC2034", "-i", "SC2154", "-f", "gcc", "-"],
        input="".join(chunks),
        text=True,
        capture_output=True,
    )
    findings: list[str] = []
    for out_line in proc.stdout.splitlines():
        parts = out_line.split(":", 3)
        if len(parts) >= 4 and parts[1].isdigit():
            ln = int(parts[1])
            idx = ln - 3
            if 0 <= idx < len(line_map):
                rel, orig_ln, src_line = line_map[idx]
                findings.append(f"{rel}:{orig_ln}: {parts[3].strip()}  |  {src_line.strip()}")
                continue
        if out_line.strip():
            findings.append(out_line)
    if proc.returncode not in (0, 1):
        raise RuntimeError(f"shellcheck failed (rc={proc.returncode}): {proc.stderr.strip()}")
    return findings


def check_standalone(sc_cmd: list[str], root: Path, shell: str, rels: tuple[str, ...]) -> list[str]:
    paths = [str(root / r) for r in rels]
    proc = subprocess.run(
        [*sc_cmd, "-s", shell, "-i", "SC2154", "-f", "gcc", *paths],
        text=True,
        capture_output=True,
    )
    findings = [line for line in proc.stdout.splitlines() if line.strip()]
    if proc.returncode not in (0, 1):
        raise RuntimeError(f"shellcheck failed on {shell} scripts (rc={proc.returncode}): {proc.stderr.strip()}")
    return findings


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--optional",
        action="store_true",
        help="Skip cleanly (exit 0) if shellcheck is not installed locally.",
    )
    parser.add_argument(
        "--shellcheck-cmd",
        default="",
        help="Override shellcheck command (e.g. 'shellcheck').",
    )
    args = parser.parse_args(argv)

    if args.shellcheck_cmd:
        sc_cmd = shlex.split(args.shellcheck_cmd)
    else:
        sc_bin = shutil.which("shellcheck")
        if not sc_bin:
            if args.optional:
                print("[SKIP] shell-vars-sc2154 (shellcheck not installed locally)")
                return 0
            print("error: shellcheck is required for SC2154 whole-program check", file=sys.stderr)
            return 2
        sc_cmd = [sc_bin]

    findings: list[str] = []
    findings.extend(check_stitched_src(sc_cmd, ROOT))
    findings.extend(check_standalone(sc_cmd, ROOT, "bash", STANDALONE_BASH))
    findings.extend(check_standalone(sc_cmd, ROOT, "sh", STANDALONE_SH))

    if findings:
        print("ShellCheck SC2154 unassigned variable(s) detected:", file=sys.stderr)
        for item in findings:
            print(f"  {item}", file=sys.stderr)
        return 1

    print("[PASS] shell-vars-sc2154")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
