"""Reject local identifiers in release inputs without printing the matched values."""
import os
from pathlib import Path
import re
import socket
import sys
from urllib.parse import urlsplit
import zipfile


def private_values(home):
    values = {str(home), socket.gethostname()}
    lan = home / ".cac/lan-ssh-repo"
    urls = [os.getenv("CAC_LAN_SSH_REPO", ""), os.getenv("CAC_LAN_HTTPS_URL", "")]
    if lan.is_file():
        urls.extend(lan.read_text().splitlines())
    for url in urls:
        parsed = urlsplit(url)
        if parsed.hostname and not parsed.hostname.endswith(".example.org"):
            values.add(parsed.hostname)
            values.add(parsed.path.removesuffix(".git"))
    extra = home / ".cac/release-private-values"
    if extra.is_file():
        values.update(extra.read_text().splitlines())
    return {x.strip().lower().encode() for x in values if len(x.strip()) >= 5}


def check(name, data, values, counter):
    if set(Path(name).parts) & {".env", ".secrets", ".ssh", ".aws", ".git", "lan-ssh-repo", "release-private-values"}:
        raise SystemExit("Private file in release inputs")
    content = name.encode().lower() + b"\n" + data.lower()
    if any(value in content for value in values):
        raise SystemExit(f"Local identifier in release input #{counter}")
    if re.search(rb"ssh://git@(?:192\.168\.|10\.|172\.(?:1[6-9]|2[0-9]|3[01])\.)", content):
        raise SystemExit(f"Private SSH target in release input #{counter}")


if __name__ == "__main__":
    root = Path(sys.argv[1])
    deny = private_values(Path.home())
    for counter, path in enumerate(sorted(root.rglob("*")), 1):
        if path.is_symlink():
            raise SystemExit("Unexpected symlink in release inputs")
        if not path.is_file():
            continue
        name = str(path.relative_to(root))
        check(name, path.read_bytes(), deny, counter)
        if path.suffix == ".zip":
            with zipfile.ZipFile(path) as archive:
                for member in archive.infolist():
                    check(member.filename, archive.read(member), deny, counter)
    print("Release privacy check passed")
