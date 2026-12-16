#!/usr/bin/env bash
set -euo pipefail

# Configure Antigravity CLI (agy) execution mode and routine permission rules
# by safely backing up and merging into ~/.gemini/antigravity-cli/settings.json.

DEFAULT_CONFIG="${HOME}/.gemini/antigravity-cli/settings.json"

CONFIG_PATH="$DEFAULT_CONFIG"
REQUESTED_MODE="detect"
TOOL_PERMISSION=""
ALWAYS_PROCEED=0
ALLOW_ALL_URLS=0
ALLOW_NON_WORKSPACE=0
ARTIFACT_AUTO=1
DROP_WILDCARD_ASK=0
DRY_RUN=0
DO_BACKUP=1

usage() {
  cat <<'EOF'
Usage: scripts/setup-agy-permissions.sh [options]

Safely merges routine allow/ask/deny permission rules and execution mode into
Antigravity CLI's settings.json while preserving existing settings.

Options:
  --mode <mode>             Execution mode: detect (default), auto, accept-edits,
                            default, or plan.
                            In 'detect' mode, selects 'auto' when the OS terminal
                            sandbox can mount /proc (or on macOS), and falls back
                            to 'accept-edits' otherwise (e.g. Docker containers
                            without security_opt: systempaths=unconfined).
  --always-proceed          Set toolPermission="always-proceed" (auto-approve
                            commands, URLs, and MCP tools except ask/deny rules).
                            Useful inside isolated containers when auto mode is
                            unavailable.
  --tool-permission <val>   Explicitly set toolPermission:
                            request-review | proceed-in-sandbox | always-proceed | strict
  --allow-all-urls          Add read_url(*) to allowlist (instead of only curated
                            developer/package domains).
  --allow-non-workspace     Set allowNonWorkspaceAccess=true (off by default).
  --no-artifact-auto        Do not set artifactReviewPolicy="always-proceed".
  --drop-wildcard-ask       Remove "command(*)" from permissions.ask if present
                            (ask rules override allow rules and auto mode).
  --config <path>           Target settings.json path
                            (default: ~/.gemini/antigravity-cli/settings.json).
  --dry-run                 Print the merged JSON without modifying any files.
  --no-backup               Skip creating a timestamped backup before writing.
  -h, --help                Show this help message.

Examples:
  # Auto-detect mode + merge routine permissions
  bash scripts/setup-agy-permissions.sh

  # Preview changes first
  bash scripts/setup-agy-permissions.sh --dry-run

  # Isolated container: maximize autonomy while keeping ask/deny guardrails
  bash scripts/setup-agy-permissions.sh --always-proceed --allow-all-urls --drop-wildcard-ask
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      shift
      [[ $# -gt 0 ]] || { printf 'error: --mode requires a value\n' >&2; exit 1; }
      REQUESTED_MODE="$1"
      shift
      ;;
    --mode=*)
      REQUESTED_MODE="${1#--mode=}"
      shift
      ;;
    --always-proceed)
      ALWAYS_PROCEED=1
      shift
      ;;
    --tool-permission)
      shift
      [[ $# -gt 0 ]] || { printf 'error: --tool-permission requires a value\n' >&2; exit 1; }
      TOOL_PERMISSION="$1"
      shift
      ;;
    --tool-permission=*)
      TOOL_PERMISSION="${1#--tool-permission=}"
      shift
      ;;
    --allow-all-urls)
      ALLOW_ALL_URLS=1
      shift
      ;;
    --allow-non-workspace)
      ALLOW_NON_WORKSPACE=1
      shift
      ;;
    --no-artifact-auto)
      ARTIFACT_AUTO=0
      shift
      ;;
    --drop-wildcard-ask)
      DROP_WILDCARD_ASK=1
      shift
      ;;
    --config)
      shift
      [[ $# -gt 0 ]] || { printf 'error: --config requires a value\n' >&2; exit 1; }
      CONFIG_PATH="$1"
      shift
      ;;
    --config=*)
      CONFIG_PATH="${1#--config=}"
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --no-backup)
      DO_BACKUP=0
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'error: unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

case "$REQUESTED_MODE" in
  detect|auto|accept-edits|default|plan) ;;
  *)
    printf 'error: invalid --mode "%s" (expected: detect|auto|accept-edits|default|plan)\n' "$REQUESTED_MODE" >&2
    exit 1
    ;;
esac

if [[ "$ALWAYS_PROCEED" == "1" ]]; then
  if [[ -n "$TOOL_PERMISSION" && "$TOOL_PERMISSION" != "always-proceed" ]]; then
    printf 'error: --always-proceed conflicts with --tool-permission=%s\n' "$TOOL_PERMISSION" >&2
    exit 1
  fi
  TOOL_PERMISSION="always-proceed"
fi

if [[ -n "$TOOL_PERMISSION" ]]; then
  case "$TOOL_PERMISSION" in
    request-review|proceed-in-sandbox|always-proceed|strict) ;;
    *)
      printf 'error: invalid --tool-permission "%s" (expected: request-review|proceed-in-sandbox|always-proceed|strict)\n' "$TOOL_PERMISSION" >&2
      exit 1
      ;;
  esac
fi

command -v python3 >/dev/null 2>&1 || {
  printf 'error: python3 is required to safely parse and merge JSON\n' >&2
  exit 1
}

detect_sandbox_support() {
  local os_name
  os_name="$(uname -s 2>/dev/null || printf 'unknown')"
  case "$os_name" in
    Darwin)
      return 0
      ;;
    Linux)
      if command -v unshare >/dev/null 2>&1 &&
         unshare --user --map-root-user --pid --fork --mount-proc true >/dev/null 2>&1; then
        return 0
      fi
      return 1
      ;;
    *)
      return 1
      ;;
  esac
}

SANDBOX_AVAILABLE=0
if detect_sandbox_support; then
  SANDBOX_AVAILABLE=1
fi

RESOLVED_MODE="$REQUESTED_MODE"
if [[ "$REQUESTED_MODE" == "detect" ]]; then
  if [[ "$SANDBOX_AVAILABLE" == "1" ]]; then
    RESOLVED_MODE="auto"
  else
    RESOLVED_MODE="accept-edits"
  fi
fi

# In settings.json, "default" mode is represented by empty string "".
AGENT_MODE_JSON="$RESOLVED_MODE"
if [[ "$RESOLVED_MODE" == "default" ]]; then
  AGENT_MODE_JSON=""
fi

if [[ "$REQUESTED_MODE" == "detect" && "$SANDBOX_AVAILABLE" == "0" ]]; then
  printf '[INFO] Linux terminal sandbox unavailable (mount /proc blocked in current environment).\n' >&2
  printf '[INFO] Falling back to agentMode="accept-edits" + routine permissions allowlist.\n' >&2
  printf '[INFO] Tip: add "systempaths=unconfined" to docker-compose.yml for true auto mode, or re-run with --always-proceed.\n' >&2
elif [[ "$REQUESTED_MODE" == "auto" && "$SANDBOX_AVAILABLE" == "0" ]]; then
  printf '[WARN] --mode=auto was requested, but mount /proc failed in this environment; agy may fall back to default mode until sandbox works.\n' >&2
fi

export AGY_CFG_PATH="$CONFIG_PATH"
export AGY_AGENT_MODE="$AGENT_MODE_JSON"
export AGY_TOOL_PERMISSION="$TOOL_PERMISSION"
export AGY_ALLOW_ALL_URLS="$ALLOW_ALL_URLS"
export AGY_ALLOW_NON_WORKSPACE="$ALLOW_NON_WORKSPACE"
export AGY_ARTIFACT_AUTO="$ARTIFACT_AUTO"
export AGY_DROP_WILDCARD_ASK="$DROP_WILDCARD_ASK"
export AGY_DRY_RUN="$DRY_RUN"
export AGY_DO_BACKUP="$DO_BACKUP"

python3 - <<'PY'
import json
import os
import re
import shutil
import sys
import time

cfg_path = os.path.expanduser(os.environ["AGY_CFG_PATH"])
agent_mode = os.environ["AGY_AGENT_MODE"]
tool_permission = os.environ["AGY_TOOL_PERMISSION"]
allow_all_urls = os.environ["AGY_ALLOW_ALL_URLS"] == "1"
allow_non_workspace = os.environ["AGY_ALLOW_NON_WORKSPACE"] == "1"
artifact_auto = os.environ["AGY_ARTIFACT_AUTO"] == "1"
drop_wildcard_ask = os.environ["AGY_DROP_WILDCARD_ASK"] == "1"
dry_run = os.environ["AGY_DRY_RUN"] == "1"
do_backup = os.environ["AGY_DO_BACKUP"] == "1"

home_dir = os.path.expanduser("~")
rule_pattern = re.compile(r"^(command|read_file|write_file|read_url|execute_url|mcp|unsandboxed)\(.*\)$")

if os.path.exists(cfg_path):
    try:
        with open(cfg_path, "r", encoding="utf-8") as f:
            raw = f.read().strip()
        cfg = json.loads(raw) if raw else {}
    except Exception as exc:
        sys.stderr.write(f"error: failed to parse existing JSON at {cfg_path}: {exc}\n")
        sys.exit(1)
    if not isinstance(cfg, dict):
        sys.stderr.write(f"error: top-level JSON in {cfg_path} must be an object\n")
        sys.exit(1)
else:
    cfg = {}

cfg["agentMode"] = agent_mode

if tool_permission:
    cfg["toolPermission"] = tool_permission
elif cfg.get("toolPermission") == "strict":
    sys.stderr.write('[INFO] Changing toolPermission from "strict" to "request-review" so allowlist/mode can take effect.\n')
    cfg["toolPermission"] = "request-review"

if artifact_auto:
    cfg["artifactReviewPolicy"] = "always-proceed"

if allow_non_workspace:
    cfg["allowNonWorkspaceAccess"] = True

allow_rules = [
    # Filesystem inspection & routine text/file utilities
    "command(ls)",
    "command(pwd)",
    "command(cat)",
    "command(head)",
    "command(tail)",
    "command(wc)",
    "command(find)",
    "command(fd)",
    "command(rg)",
    "command(grep)",
    "command(awk)",
    "command(sed)",
    "command(cut)",
    "command(tr)",
    "command(sort)",
    "command(uniq)",
    "command(diff)",
    "command(comm)",
    "command(tree)",
    "command(file)",
    "command(stat)",
    "command(readlink)",
    "command(realpath)",
    "command(dirname)",
    "command(basename)",
    "command(du)",
    "command(df)",
    "command(which)",
    "command(id)",
    "command(whoami)",
    "command(uname)",
    "command(date)",
    "command(env)",
    "command(printenv)",
    "command(echo)",
    "command(printf)",
    "command(ps)",
    "command(pgrep)",
    "command(ss)",
    "command(ip)",
    "command(lsof)",
    "command(mkdir)",
    "command(cp)",
    "command(mv)",
    "command(touch)",
    "command(ln)",
    "command(chmod)",
    "command(tar)",
    "command(gzip)",
    "command(gunzip)",
    "command(unzip)",
    "command(zip)",
    "command(sha256sum)",
    "command(md5sum)",
    "command(base64)",
    "command(jq)",
    "command(yq)",
    "command(bash -n)",
    "command(sh -n)",
    "command(shellcheck)",
    "command(shfmt)",
    # Version control & forge CLIs (destructive subcommands guarded in ask)
    "command(git)",
    "command(gh)",
    # Language toolchains, package managers, builders & test runners
    "command(go)",
    "command(gofmt)",
    "command(golangci-lint)",
    "command(python)",
    "command(python3)",
    "command(pytest)",
    "command(pip)",
    "command(pip3)",
    "command(uv)",
    "command(ruff)",
    "command(mypy)",
    "command(node)",
    "command(npm)",
    "command(npx)",
    "command(pnpm)",
    "command(yarn)",
    "command(bun)",
    "command(tsc)",
    "command(eslint)",
    "command(prettier)",
    "command(cargo)",
    "command(rustc)",
    "command(rustfmt)",
    "command(make)",
    "command(cmake)",
    "command(ninja)",
    "command(gcc)",
    "command(g++)",
    "command(clang)",
    "command(ccache)",
    "command(playwright)",
    # HTTP diagnostics
    "command(curl)",
    # Routine Docker inspection & build commands (destructive subcommands in ask)
    "command(docker ps)",
    "command(docker logs)",
    "command(docker images)",
    "command(docker inspect)",
    "command(docker info)",
    "command(docker version)",
    "command(docker stats)",
    "command(docker top)",
    "command(docker build)",
    "command(docker compose)",
    "command(docker network ls)",
    "command(docker network inspect)",
    "command(docker volume ls)",
    # Temp directory writes & MCP tools
    "write_file(/tmp)",
    "mcp(*)",
]

if allow_all_urls:
    allow_rules.append("read_url(*)")
else:
    allow_rules.extend([
        "read_url(github.com)",
        "read_url(githubusercontent.com)",
        "read_url(npmjs.org)",
        "read_url(pypi.org)",
        "read_url(files.pythonhosted.org)",
        "read_url(proxy.golang.org)",
        "read_url(pkg.go.dev)",
        "read_url(crates.io)",
        "read_url(docs.rs)",
        "read_url(antigravity.google)",
        "read_url(developer.mozilla.org)",
        "read_url(stackoverflow.com)",
        "read_url(docs.docker.com)",
        "read_url(deb.debian.org)",
    ])

ask_rules = [
    "command(rm -rf)",
    "command(git push)",
    "command(git reset --hard)",
    "command(git clean)",
    "command(gh repo delete)",
    "command(gh pr merge)",
    "command(docker rm)",
    "command(docker rmi)",
    "command(docker volume rm)",
    "command(docker system prune)",
    "command(docker push)",
]

deny_rules = [
    "command(rm -rf /)",
    "command(rm -rf /*)",
    "command(sudo)",
    "command(su)",
    "command(mkfs)",
    "command(dd)",
    f"write_file({os.path.join(home_dir, '.ssh')})",
    f"read_file({os.path.join(home_dir, '.aws')})",
    f"read_file({os.path.join(home_dir, '.gnupg')})",
]

for group_name, rules in (("allow", allow_rules), ("ask", ask_rules), ("deny", deny_rules)):
    for r in rules:
        if not rule_pattern.match(r):
            sys.stderr.write(f"internal error: invalid {group_name} rule format: {r}\n")
            sys.exit(1)

perms = cfg.get("permissions")
if perms is None:
    perms = {}
    cfg["permissions"] = perms
elif not isinstance(perms, dict):
    sys.stderr.write(f"error: 'permissions' in {cfg_path} is not a JSON object\n")
    sys.exit(1)

def merge_list(key, additions):
    existing = perms.get(key, [])
    if not isinstance(existing, list):
        sys.stderr.write(f"error: 'permissions.{key}' in {cfg_path} is not a JSON array\n")
        sys.exit(1)
    added = 0
    seen = set(existing)
    for item in additions:
        if item not in seen:
            existing.append(item)
            seen.add(item)
            added += 1
    perms[key] = existing
    return added

if drop_wildcard_ask and isinstance(perms.get("ask"), list) and "command(*)" in perms["ask"]:
    perms["ask"] = [x for x in perms["ask"] if x != "command(*)"]
    sys.stderr.write('[INFO] Removed "command(*)" from permissions.ask.\n')

added_allow = merge_list("allow", allow_rules)
added_ask = merge_list("ask", ask_rules)
added_deny = merge_list("deny", deny_rules)

if "command(*)" in perms.get("ask", []):
    sys.stderr.write(
        '[WARN] permissions.ask currently contains "command(*)", which overrides all command allow rules (Deny > Ask > Allow).\n'
        '[WARN] Re-run with --drop-wildcard-ask or remove it via /permissions in agy.\n'
    )

rendered = json.dumps(cfg, indent=2, ensure_ascii=False) + "\n"

if dry_run:
    sys.stdout.write(rendered)
    sys.stderr.write(
        f"[DRY-RUN] Would update {cfg_path}: agentMode={agent_mode or 'default'}, "
        f"toolPermission={cfg.get('toolPermission', 'request-review (default)')}, "
        f"+{added_allow} allow, +{added_ask} ask, +{added_deny} deny\n"
    )
    sys.exit(0)

target_path = os.path.realpath(cfg_path) if os.path.islink(cfg_path) else cfg_path
os.makedirs(os.path.dirname(os.path.abspath(target_path)), exist_ok=True)
backup_path = None
if do_backup and os.path.exists(target_path):
    backup_path = f"{target_path}.bak-{time.strftime('%Y%m%d-%H%M%S')}"
    shutil.copy2(target_path, backup_path)
    os.chmod(backup_path, 0o600)

tmp_path = f"{target_path}.tmp.{os.getpid()}"
try:
    with open(tmp_path, "w", encoding="utf-8") as f:
        f.write(rendered)
    os.chmod(tmp_path, 0o600)
    os.replace(tmp_path, target_path)
finally:
    if os.path.exists(tmp_path):
        os.unlink(tmp_path)

print(f"[OK] Updated: {cfg_path}")
if backup_path:
    print(f"[OK] Backup:  {backup_path}")
print(
    f"[OK] Mode:    agentMode={agent_mode or 'default'}, "
    f"toolPermission={cfg.get('toolPermission', 'request-review (default)')}, "
    f"artifactReviewPolicy={cfg.get('artifactReviewPolicy', 'asks-for-review (default)')}"
)
print(
    f"[OK] Rules:   +{added_allow} allow (total {len(perms['allow'])}), "
    f"+{added_ask} ask (total {len(perms['ask'])}), "
    f"+{added_deny} deny (total {len(perms['deny'])})"
)
print("[INFO] Restart agy (or open /config and /permissions) to apply and verify the new settings.")
PY
