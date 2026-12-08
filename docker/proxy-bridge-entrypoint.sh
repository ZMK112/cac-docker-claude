#!/bin/sh
set -eu

mkdir -p /etc/sing-box
if [ -n "${CAC_PROXY_BRIDGE_CONFIG_B64:-}" ]; then
  python3 - <<'PY' > /etc/sing-box/config.json
import base64
import json
import os
import sys

raw = os.environ.get("CAC_PROXY_BRIDGE_CONFIG_B64", "")
try:
    cfg = json.loads(base64.b64decode(raw).decode("utf-8"))
except Exception as exc:
    print(f"Failed to decode CAC_PROXY_BRIDGE_CONFIG_B64: {exc}", file=sys.stderr)
    raise SystemExit(1)

port_raw = os.environ.get("CAC_CHILD_PROXY_BRIDGE_PORT", "").strip()
listen = os.environ.get("CAC_CHILD_PROXY_BRIDGE_LISTEN", "").strip()
user = os.environ.get("CAC_CHILD_PROXY_BRIDGE_USER", "").strip()
password = os.environ.get("CAC_CHILD_PROXY_BRIDGE_PASSWORD", "").strip()
for inbound in cfg.get("inbounds") or []:
    if isinstance(inbound, dict) and inbound.get("type") == "mixed":
        if listen:
            inbound["listen"] = listen
        if port_raw.isdigit():
            inbound["listen_port"] = int(port_raw)
        if user or password:
            inbound["users"] = [{"username": user, "password": password}]

json.dump(cfg, sys.stdout, ensure_ascii=False, indent=2)
sys.stdout.write("\n")
PY
else
  python3 -m ccimage.bridge > /etc/sing-box/config.json
fi

exec /usr/local/bin/sing-box run -c /etc/sing-box/config.json
