#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
image=${1:?Usage: bash scripts/audit-image.sh local-image}
id=$(docker image inspect --format '{{.Id}}' -- "$image")
dir="dist/audit-${id#sha256:}"
mkdir -p "$dir"
SYFT_CHECK_FOR_APP_UPDATE=false syft scan "docker:$id" -q -o "cyclonedx-json=$dir/sbom.json"
trivy image --image-src docker --scanners vuln --severity HIGH,CRITICAL --quiet --format json --output "$dir/vulnerabilities.json" "$id"
python3 - "$dir" <<'PY'
import json, sys
from collections import Counter
from pathlib import Path
root = Path(sys.argv[1])
findings = [v for r in json.loads((root/'vulnerabilities.json').read_text())['Results'] for v in r.get('Vulnerabilities', [])]
print(root, Counter(v['Severity'] for v in findings), 'with fixes', sum(bool(v.get('FixedVersion')) for v in findings))
PY
