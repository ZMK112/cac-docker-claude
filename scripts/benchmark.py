#!/usr/bin/env python3
"""Measure local CLI startup and, optionally, Docker image size."""
import argparse
import json
import platform
import statistics
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
COMMANDS = ["./cac --version", "./cac docker help", "./cac docker check --help"]


def median_ms(result):
    if "median" in result:
        return result["median"] * 1000
    times = [m["time_wall_clock"] for m in result["measurements"]]
    if any(t["unit"] != "second" for t in times):
        raise ValueError("Unsupported Hyperfine time unit")
    return statistics.median(t["value"] for t in times) * 1000


def regressions(before, after):
    if before["host"] != after["host"] or before["median_ms"].keys() != after["median_ms"].keys():
        raise ValueError("Use the same host platform and commands for both runs")
    failures = []
    for cmd, old in before["median_ms"].items():
        new = after["median_ms"][cmd]
        if new > max(old * 1.25, old + 5):
            failures.append(f"{cmd} took {new:.2f} ms (was {old:.2f})")
    if "image" in before:
        old = before["image"]
        new = after.get("image", {})
        if new.get("platform") != old["platform"] or new.get("repo") != old["repo"]:
            raise ValueError("Supply an image of the same repository and platform")
        if new["bytes"] > old["bytes"] * 1.05:
            failures.append(f"Image grew from {old['bytes']} to {new['bytes']} bytes")
    return failures


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", help="Local image tag to measure (no pull)")
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--output", type=Path, default=ROOT / "dist/benchmark.json")
    args = parser.parse_args()
    if args.baseline and args.baseline.resolve() == args.output.resolve():
        parser.error("Choose separate output and baseline paths")
    before = json.loads(args.baseline.read_text()) if args.baseline else None
    report = {"host": platform.system() + "/" + platform.machine()}
    with tempfile.TemporaryDirectory() as temp:
        raw = Path(temp) / "times.json"
        subprocess.run(["hyperfine", "--warmup", "2", "--runs", "12", "--export-json",
                        str(raw), *COMMANDS], cwd=ROOT, check=True)
        results = json.loads(raw.read_text())["results"]
        report["median_ms"] = {r["command"]: median_ms(r) for r in results}
    if args.image:
        info = json.loads(subprocess.check_output(["docker", "image", "inspect", "--", args.image]))[0]
        name = args.image.split("@")[0]
        if ":" in name.rsplit("/", 1)[-1]:
            name = name.rsplit(":", 1)[0]
        report["image"] = {"repo": name, "platform": info["Os"] + "/" + info["Architecture"],
                           "id": info["Id"], "bytes": info["Size"]}
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n")
    print(f"Saved {args.output}")
    if before is not None:
        failures = regressions(before, report)
        if failures:
            raise SystemExit("\n".join(failures))
        print("No regressions above thresholds")


if __name__ == "__main__":
    main()
