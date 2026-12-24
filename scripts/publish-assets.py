"""Upload missing assets to a draft and verify all remote digests before publishing."""
import hashlib
import json
import subprocess
import sys
from pathlib import Path

REPO = "ZMK112/cac-docker-claude"


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True).strip()


def inventory(directory):
    entries = {}
    for f in directory.iterdir():
        if f.is_symlink() or not f.is_file():
            raise ValueError(f"Unexpected asset {f}")
        entries[f.name] = "sha256:" + hashlib.sha256(f.read_bytes()).hexdigest()
    if not entries:
        raise ValueError("No release assets")
    return entries


def missing(expected, assets):
    remote = {a["name"]: a["digest"] for a in assets}
    if len(remote) != len(assets) or any(expected.get(k) != v or k not in expected for k, v in remote.items()):
        raise ValueError("Unexpected or changed remote asset. Inspect the draft before retrying.")
    return sorted(expected.keys() - remote.keys())


def publish(tag, directory, head, check_only=False):
    root = Path(directory)
    manifest = root.parent / (tag + ".manifest.json")
    expected = inventory(root)
    record = {"commit": head, "assets": expected}
    if json.loads(manifest.read_text()) != record:
        raise ValueError("Local assets or commit changed since preparation")
    if check_only:
        return
    remote = gh("api", f"repos/{REPO}/git/ref/tags/{tag}", "--jq", ".object.sha")
    if remote != head:
        raise ValueError("Remote tag differs from prepared commit")
    args = ["--repo", REPO]
    releases = json.loads(gh("release", "list", *args, "--limit", "100", "--json", "tagName,isDraft"))
    if not any(r["tagName"] == tag for r in releases):
        print(gh("release", "create", tag, *args, "--verify-tag", "--draft", "--title", tag,
                 "--notes-file", "docs/release-notes.md"))
    view = json.loads(gh("release", "view", tag, *args, "--json", "databaseId,isDraft,tagName"))
    if view["tagName"] != tag:
        raise ValueError("Unexpected release")

    def pending():
        info = json.loads(gh("api", f"repos/{REPO}/releases/{view['databaseId']}"))
        return missing(expected, info["assets"])

    files = pending()
    if not view["isDraft"]:
        if files:
            raise ValueError("Published release is incomplete")
        print("Already published and verified")
        return
    for name in files:
        print("Uploading", name, flush=True)
        gh("release", "upload", tag, *args, str(root / name))
    if pending():
        raise ValueError("Incomplete upload. Retry with --resume.")
    gh("release", "edit", tag, *args, "--draft=false", "--latest")
    print(f"Verified {len(expected)} assets at https://github.com/{REPO}/releases/tag/{tag}")


if __name__ == "__main__":
    action, version, out, commit = sys.argv[1:]
    if action == "record":
        path = Path(out)
        with (path.parent / (version + ".manifest.json")).open("x") as f:
            json.dump({"commit": commit, "assets": inventory(path)}, f, indent=2)
    elif action in ("publish", "check"):
        publish(version, out, commit, check_only=action == "check")
    else:
        raise SystemExit("Unknown action")
