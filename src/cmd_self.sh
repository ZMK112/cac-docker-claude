# ── self-update / upgrade with atomic backup & rollback ────────────────

_SELF_STABLE_REPO="${CAC_STABLE_REPO:-${CAC_RELEASE_REPO:-ZMK112/cac-docker-claude}}"
_SELF_LAN_HTTPS_URL="${CAC_LAN_HTTPS_URL:-}"
_SELF_LAN_SSH_REPO="${CAC_LAN_SSH_REPO:-}"
if [[ -z "$_SELF_LAN_SSH_REPO" && -f "$HOME/.cac/lan-ssh-repo" ]]; then
  IFS= read -r _SELF_LAN_SSH_REPO < "$HOME/.cac/lan-ssh-repo" || true
fi

_self_safe_rm_path() {
  local path="$1"
  [[ -e "$path" || -L "$path" ]] || return 0
  [[ -L "$path" ]] || chmod -R u+rwX "$path" 2>/dev/null || true
  rm -rf "$path" 2>/dev/null
}

_self_normalize_copy_permissions() {
  local path="$1"
  [[ -e "$path" && ! -L "$path" ]] || return 0
  chmod -R u+rwX "$path" 2>/dev/null || true
}

_self_cleanup_state_dir() {
  local path="$1"
  [[ -n "$path" ]] || return 0
  if ! _self_safe_rm_path "$path"; then
    echo "$(_yellow "warning:") preserved backup: $path" >&2
    echo "$(_dim "cleanup skipped because some migrated files are not removable by the current user")" >&2
  fi
}

_self_copy_if_present() {
  local src="$1" dst="$2"
  [[ -e "$src" || -L "$src" ]] || return 0
  mkdir -p "$(dirname "$dst")" || return 1
  _self_safe_rm_path "$dst" || return 1
  cp -RPp "$src" "$dst" || return 1
  _self_normalize_copy_permissions "$dst" || return 1
}

_self_copy_if_present_with_progress() {
  local src="$1" dst="$2" label="$3"
  [[ -e "$src" || -L "$src" ]] || return 0
  mkdir -p "$(dirname "$dst")" || return 1
  _self_safe_rm_path "$dst" || return 1
  cp -RPp "$src" "$dst" &
  _wait_with_progress "$label" "$!" || return 1
  _self_normalize_copy_permissions "$dst" || return 1
}

_self_harden_docker_state_perms() {
  local dir="$1"
  [[ -f "${dir}/.env" && ! -L "${dir}/.env" ]] && chmod 0600 "${dir}/.env" 2>/dev/null || true
  if [[ -d "${dir}/.secrets" && ! -L "${dir}/.secrets" ]]; then
    chmod 0700 "${dir}/.secrets" 2>/dev/null || true
    chmod 0600 "${dir}/.secrets"/* 2>/dev/null || true
  fi
}

_self_validate_staged_source() {
  local stage_dir="$1" syntax_file=""
  [[ -d "$stage_dir" ]] || return 1
  [[ -f "${stage_dir}/install.sh" && -f "${stage_dir}/cac" && -f "${stage_dir}/src/main.sh" && -f "${stage_dir}/docker/docker-compose.yml" ]] || return 1
  for syntax_file in "${stage_dir}/install.sh" "${stage_dir}/cac" "${stage_dir}/src"/*.sh; do
    [[ -f "$syntax_file" ]] || continue
    bash -n "$syntax_file" >/dev/null 2>&1 || return 1
  done
  for syntax_file in \
    "${stage_dir}/docker/entrypoint.sh" \
    "${stage_dir}/docker/net-entrypoint.sh" \
    "${stage_dir}/docker/cac-check" \
    "${stage_dir}/docker/cac-cpp-check"; do
    [[ -f "$syntax_file" ]] || continue
    bash -n "$syntax_file" >/dev/null 2>&1 || return 1
  done
  if [[ -f "${stage_dir}/docker/dind-entrypoint.sh" ]]; then
    sh -n "${stage_dir}/docker/dind-entrypoint.sh" >/dev/null 2>&1 || return 1
  fi
  bash "${stage_dir}/cac" --help >/dev/null 2>&1 || return 1
}

_self_preserved_state_tool() {
  local extra_root="${1:-}" cand=""
  for cand in \
    "${extra_root:+${extra_root}/docker/lib/preserved_state.py}" \
    "${CAC_ROOT:+${CAC_ROOT}/docker/lib/preserved_state.py}" \
    "${HOME}/.cac/source/docker/lib/preserved_state.py" \
    "${HOME}/.cac/docker/lib/preserved_state.py"
  do
    if [[ -n "$cand" && -f "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

_self_sync_source_tree() {
  local src="$1" dst="$2" delete_mode="${3:-0}" excludes_file="${4:-}" rsync_args_file="${5:-}"
  local sync_script="" item="" tmp_plan_dir="" tool=""
  local -a rsync_preserved=() py_preserved=()

  if [[ -z "$excludes_file" || ! -f "$excludes_file" ]]; then
    if tool="$(_self_preserved_state_tool "$src" 2>/dev/null || true)" && [[ -n "$tool" ]]; then
      tmp_plan_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-self-sync-plan.XXXXXX")" || return 1
      local plan_docker_dir="${dst}/docker"
      [[ ! -e "$plan_docker_dir" && -e "${src}/docker" ]] && plan_docker_dir="${src}/docker"
      if ! python3 "$tool" plan \
        --source-dir "$dst" \
        --docker-dir "$plan_docker_dir" \
        --extra-docker-dir "${src}/docker" \
        --extra-docker-dir "${HOME}/.cac/docker" \
        --excludes-out "${tmp_plan_dir}/excludes.txt" \
        --rsync-args-out "${tmp_plan_dir}/rsync-args.txt" \
        >/dev/null; then
        _self_safe_rm_path "$tmp_plan_dir" || true
        return 1
      fi
      excludes_file="${tmp_plan_dir}/excludes.txt"
      rsync_args_file="${tmp_plan_dir}/rsync-args.txt"
    fi
  fi

  if [[ -n "$rsync_args_file" && -f "$rsync_args_file" ]]; then
    while IFS= read -r item; do
      [[ -n "$item" ]] && rsync_preserved+=("$item")
    done < "$rsync_args_file"
  elif [[ -n "$excludes_file" && -f "$excludes_file" ]]; then
    while IFS= read -r item; do
      [[ -n "$item" ]] && rsync_preserved+=("--exclude=/${item}")
    done < "$excludes_file"
  else
    rsync_preserved=(
      --exclude=/docker/data
      --exclude=/docker/.env
      --exclude=/docker/.secrets
      --exclude=/docker/mounts.json
      --exclude=/docker/docker-compose.mounts.yml
    )
  fi

  if [[ -n "$excludes_file" && -f "$excludes_file" ]]; then
    while IFS= read -r item; do
      [[ -n "$item" ]] && py_preserved+=(--exclude-path "$item")
    done < "$excludes_file"
  else
    py_preserved=(
      --exclude-path docker/data
      --exclude-path docker/.env
      --exclude-path docker/.secrets
      --exclude-path docker/mounts.json
      --exclude-path docker/docker-compose.mounts.yml
    )
  fi

  local rc=0
  if command -v rsync >/dev/null 2>&1; then
    local -a opts=(-a)
    [[ "$delete_mode" == "1" ]] && opts+=(--delete)
    rsync "${opts[@]}" \
      ${rsync_preserved[@]+"${rsync_preserved[@]}"} \
      "${src}/" "${dst}/" || rc=$?
    [[ -n "$tmp_plan_dir" ]] && { _self_safe_rm_path "$tmp_plan_dir" || true; }
    return "$rc"
  fi
  for sync_script in "${src}/docker/lib/sync_tree.py" "${dst}/docker/lib/sync_tree.py" "${CAC_ROOT:-}/docker/lib/sync_tree.py"; do
    [[ -n "$sync_script" && -f "$sync_script" ]] && break
    sync_script=""
  done
  if [[ -z "$sync_script" ]]; then
    [[ -n "$tmp_plan_dir" ]] && { _self_safe_rm_path "$tmp_plan_dir" || true; }
    return 1
  fi
  local -a py_args=()
  [[ "$delete_mode" == "1" ]] && py_args+=(--delete)
  python3 "$sync_script" ${py_args[@]+"${py_args[@]}"} \
    ${py_preserved[@]+"${py_preserved[@]}"} \
    "$src" "$dst" || rc=$?
  [[ -n "$tmp_plan_dir" ]] && { _self_safe_rm_path "$tmp_plan_dir" || true; }
  return "$rc"
}

_self_backup_current_install() {
  local backup_dir="$1" incoming_src="${2:-}"
  local bin_entry="$HOME/.cac/bin/cac"
  local clip_entry="$HOME/.cac/bin/cac-clip"
  local legacy_bin="$HOME/bin/cac"
  local legacy_dist_bin="$HOME/.cac-dist/cac"
  local docker_dir="$HOME/.cac/docker"
  local source_dir="$HOME/.cac/source"
  local source_docker_abs="" docker_abs="" in_place=0 item="" tool=""
  local -a docker_items=()

  [[ -n "${CAC_TEST_FAIL_BACKUP:-}" ]] && return 1

  mkdir -p "$backup_dir" || return 1

  tool="$(_self_preserved_state_tool "$incoming_src")" || {
    printf '%b\n' "$(_red "error:") docker/lib/preserved_state.py is required for safe upgrade backup" >&2
    return 1
  }
  local plan_docker_dir="$docker_dir"
  [[ ! -e "$plan_docker_dir" && ! -L "$plan_docker_dir" ]] && plan_docker_dir="${source_dir}/docker"
  local -a plan_args=(
    plan
    --source-dir "$source_dir"
    --docker-dir "$plan_docker_dir"
    --extra-docker-dir "${source_dir}/docker"
    --manifest-out "${backup_dir}/preserved-manifest.json"
    --excludes-out "${backup_dir}/source-excludes.txt"
    --docker-items-out "${backup_dir}/docker-items.txt"
    --rsync-args-out "${backup_dir}/rsync-args.txt"
  )
  [[ -n "$incoming_src" ]] && plan_args+=(--incoming-src "$incoming_src")
  if ! python3 "$tool" "${plan_args[@]}" >/dev/null; then
    printf '%b\n' "$(_red "error:") refusing upgrade because existing CAC_DATA could not be safely planned for preservation" >&2
    return 1
  fi
  while IFS= read -r item; do
    [[ -n "$item" ]] && docker_items+=("$item")
  done < "${backup_dir}/docker-items.txt"

  if [[ -e "$bin_entry" || -L "$bin_entry" ]]; then
    printf '1\n' > "${backup_dir}/has-cac-entry" || return 1
    _self_copy_if_present "$bin_entry" "${backup_dir}/cac-entry" || return 1
  else
    printf '1\n' > "${backup_dir}/no-cac-entry" || return 1
  fi

  if [[ -e "$clip_entry" || -L "$clip_entry" ]]; then
    printf '1\n' > "${backup_dir}/has-cac-clip" || return 1
    _self_copy_if_present "$clip_entry" "${backup_dir}/cac-clip" || return 1
  fi

  if [[ -L "$legacy_bin" ]]; then
    readlink "$legacy_bin" > "${backup_dir}/legacy-bin-target" || return 1
  fi
  if [[ -L "$legacy_dist_bin" ]]; then
    readlink "$legacy_dist_bin" > "${backup_dir}/legacy-dist-target" || return 1
  fi

  if [[ -d "${source_dir}/docker" ]]; then
    source_docker_abs="$(cd "${source_dir}/docker" && pwd -P)" || return 1
  fi
  if [[ -e "$docker_dir" ]]; then
    docker_abs="$(cd "$docker_dir" 2>/dev/null && pwd -P || true)"
  fi
  [[ -n "$source_docker_abs" && "$docker_abs" == "$source_docker_abs" ]] && in_place=1

  if [[ -d "$source_dir" ]]; then
    if [[ "$in_place" -eq 1 ]]; then
      mkdir -p "${backup_dir}/source" || return 1
      _self_sync_source_tree "$source_dir" "${backup_dir}/source" 0 "${backup_dir}/source-excludes.txt" "${backup_dir}/rsync-args.txt" &
      _wait_with_progress "Backing up source tree" "$!" || return 1
      printf '1\n' > "${backup_dir}/docker-in-place" || return 1
    else
      _self_copy_if_present_with_progress "$source_dir" "${backup_dir}/source" "Backing up source tree" || return 1
      printf '1\n' > "${backup_dir}/docker-non-in-place" || return 1
    fi
  elif [[ "$in_place" -ne 1 ]]; then
    printf '1\n' > "${backup_dir}/docker-non-in-place" || return 1
  fi

  if [[ -L "$docker_dir" ]]; then
    readlink "$docker_dir" > "${backup_dir}/docker-link-target" || return 1
    if [[ "$in_place" -ne 1 ]]; then
      mkdir -p "${backup_dir}/docker-state" || return 1
      for item in "${docker_items[@]+"${docker_items[@]}"}"; do
        _self_copy_if_present "${docker_dir}/${item}" "${backup_dir}/docker-state/${item}" || return 1
      done
    fi
  elif [[ -e "$docker_dir" && "$in_place" -ne 1 ]]; then
    _self_copy_if_present_with_progress "$docker_dir" "${backup_dir}/docker-dir" "Backing up Docker resources" || return 1
  fi

  # Record pre-upgrade state manifest for BOTH in-place and migrated upgrades so validation is never a no-op.
  : > "${backup_dir}/preserved-manifest" || return 1
  for item in "${docker_items[@]+"${docker_items[@]}"}"; do
    if [[ -e "${docker_dir}/${item}" || -L "${docker_dir}/${item}" ]]; then
      printf '%s\n' "$item" >> "${backup_dir}/preserved-manifest" || return 1
    fi
  done

  printf '1\n' > "${backup_dir}/backup-complete" || return 1
}

_self_restore_install_backup() {
  local backup_dir="$1"
  local bin_entry="$HOME/.cac/bin/cac"
  local clip_entry="$HOME/.cac/bin/cac-clip"
  local legacy_bin="$HOME/bin/cac"
  local legacy_dist_bin="$HOME/.cac-dist/cac"
  local docker_dir="$HOME/.cac/docker"
  local source_dir="$HOME/.cac/source"
  local item target rc=0 tmp_clip=""

  [[ -n "${CAC_TEST_FAIL_RESTORE:-}" ]] && return 1
  [[ -f "${backup_dir}/backup-complete" ]] || return 1

  if [[ -f "${backup_dir}/docker-in-place" && -d "${backup_dir}/source" ]]; then
    mkdir -p "$source_dir" || rc=1
    _self_sync_source_tree "${backup_dir}/source" "$source_dir" 1 "${backup_dir}/source-excludes.txt" "${backup_dir}/rsync-args.txt" || rc=1
    if [[ -f "${backup_dir}/docker-link-target" ]]; then
      target="$(cat "${backup_dir}/docker-link-target" 2>/dev/null || true)"
      if [[ -n "$target" ]]; then
        if [[ -e "$docker_dir" && ! -L "$docker_dir" ]]; then
          _self_safe_rm_path "$docker_dir" || rc=1
        fi
        ln -sfn "$target" "$docker_dir" || rc=1
      fi
    fi
    _self_harden_docker_state_perms "$docker_dir"
  else
    _self_safe_rm_path "$source_dir" || rc=1
    if [[ -e "${backup_dir}/source" ]]; then
      mkdir -p "$(dirname "$source_dir")" || rc=1
      cp -RPp "${backup_dir}/source" "$source_dir" || rc=1
      _self_normalize_copy_permissions "$source_dir" || rc=1
    fi

    _self_safe_rm_path "$docker_dir" || rc=1
    if [[ -f "${backup_dir}/docker-link-target" ]]; then
      target="$(cat "${backup_dir}/docker-link-target" 2>/dev/null || true)"
      if [[ -n "$target" ]]; then
        ln -s "$target" "$docker_dir" || rc=1
      fi
      if [[ -e "$docker_dir" && -d "${backup_dir}/docker-state" ]]; then
        local -a restore_items=()
        if [[ -f "${backup_dir}/docker-items.txt" ]]; then
          while IFS= read -r item; do
            [[ -n "$item" ]] && restore_items+=("$item")
          done < "${backup_dir}/docker-items.txt"
        else
          restore_items=(.env .secrets data mounts.json docker-compose.mounts.yml)
        fi
        for item in "${restore_items[@]+"${restore_items[@]}"}"; do
          _self_copy_if_present "${backup_dir}/docker-state/${item}" "${docker_dir}/${item}" || rc=1
        done
      fi
    elif [[ -e "${backup_dir}/docker-dir" ]]; then
      mkdir -p "$(dirname "$docker_dir")" || rc=1
      cp -RPp "${backup_dir}/docker-dir" "$docker_dir" || rc=1
      _self_normalize_copy_permissions "$docker_dir" || rc=1
    fi
    _self_harden_docker_state_perms "$docker_dir"
  fi

  mkdir -p "$HOME/.cac/bin" || rc=1

  if [[ -f "${backup_dir}/has-cac-entry" ]]; then
    _self_safe_rm_path "$bin_entry" || rc=1
    cp -RPp "${backup_dir}/cac-entry" "$bin_entry" || rc=1
    _self_normalize_copy_permissions "$bin_entry" || rc=1
  else
    _self_safe_rm_path "$bin_entry" || rc=1
  fi

  if [[ -f "${backup_dir}/has-cac-clip" ]]; then
    if [[ -L "${backup_dir}/cac-clip" || -d "${backup_dir}/cac-clip" ]]; then
      _self_safe_rm_path "$clip_entry" || rc=1
      cp -RPp "${backup_dir}/cac-clip" "$clip_entry" || rc=1
    else
      [[ -d "$clip_entry" && ! -L "$clip_entry" ]] && { _self_safe_rm_path "$clip_entry" || rc=1; }
      tmp_clip="${clip_entry}.restore.$$"
      if cp "${backup_dir}/cac-clip" "$tmp_clip" && chmod 0755 "$tmp_clip" && mv -f "$tmp_clip" "$clip_entry"; then
        :
      else
        rm -f "$tmp_clip"
        rc=1
      fi
    fi
  else
    _self_safe_rm_path "$clip_entry" || rc=1
  fi

  if [[ -f "${backup_dir}/legacy-bin-target" ]]; then
    target="$(cat "${backup_dir}/legacy-bin-target" 2>/dev/null || true)"
    [[ -n "$target" ]] && { ln -sfn "$target" "$legacy_bin" || rc=1; }
  fi
  if [[ -f "${backup_dir}/legacy-dist-target" ]]; then
    target="$(cat "${backup_dir}/legacy-dist-target" 2>/dev/null || true)"
    [[ -n "$target" ]] && { ln -sfn "$target" "$legacy_dist_bin" || rc=1; }
  fi

  return "$rc"
}

_self_find_install_dir() {
  local source="$1" tmp_dir="$2" candidate=""
  if [[ -d "$source" ]]; then
    if [[ -f "${source}/install.sh" ]]; then
      (cd "$source" && pwd -P)
      return 0
    fi
    candidate="$(find "$source" -maxdepth 2 -type f -name install.sh 2>/dev/null | LC_ALL=C sort | awk 'NR==1 { first=$0 } END { if (first != "") print first }')"
    [[ -n "$candidate" ]] || return 1
    (cd "$(dirname "$candidate")" && pwd -P)
    return 0
  fi

  if [[ -f "$source" && "$source" == *.zip ]]; then
    command -v unzip >/dev/null 2>&1 || _die "unzip is required to upgrade from a zip archive"
    echo "Unpacking release archive ..." >&2
    unzip -q "$source" -d "$tmp_dir" &
    _wait_with_progress "Unpacking release archive" "$!" || return 1
    candidate="$(find "$tmp_dir" -maxdepth 2 -type f -name install.sh 2>/dev/null | LC_ALL=C sort | awk 'NR==1 { first=$0 } END { if (first != "") print first }')"
    [[ -n "$candidate" ]] || return 1
    (cd "$(dirname "$candidate")" && pwd -P)
    return 0
  fi
  return 1
}

_self_validate_upgraded_install() {
  local bin_entry="$HOME/.cac/bin/cac" clip_entry="$HOME/.cac/bin/cac-clip" docker_dir="$HOME/.cac/docker"
  [[ -x "$bin_entry" ]] || return 1
  "$bin_entry" --help >/dev/null || return 1
  if [[ -f "${docker_dir}/docker-compose.yml" ]]; then
    "$bin_entry" docker help >/dev/null || return 1
  fi
  if [[ -e "$clip_entry" || -L "$clip_entry" ]]; then
    [[ -x "$clip_entry" ]] || return 1
    "$clip_entry" version --short >/dev/null 2>&1 || return 1
  fi
}

_self_validate_preserved_state() {
  local backup_dir="$1" docker_dir="$HOME/.cac/docker" source_dir="$HOME/.cac/source" item="" tool="" mode="migrated"
  if [[ -f "${backup_dir}/preserved-manifest.json" ]] && tool="$(_self_preserved_state_tool 2>/dev/null || true)" && [[ -n "$tool" ]]; then
    [[ -f "${backup_dir}/docker-in-place" ]] && mode="in-place"
    python3 "$tool" verify \
      --manifest "${backup_dir}/preserved-manifest.json" \
      --source-dir "$source_dir" \
      --docker-dir "$docker_dir" \
      --mode "$mode" || return 1
    return 0
  fi
  if [[ -f "${backup_dir}/preserved-manifest" ]]; then
    while IFS= read -r item; do
      [[ -n "$item" ]] || continue
      [[ -e "${docker_dir}/${item}" || -L "${docker_dir}/${item}" ]] || return 1
    done < "${backup_dir}/preserved-manifest"
    return 0
  fi
  for item in .env .secrets data mounts.json docker-compose.mounts.yml; do
    [[ ! -e "${backup_dir}/docker-state/${item}" && ! -e "${backup_dir}/docker-dir/${item}" ]] || [[ -e "${docker_dir}/${item}" ]] || return 1
  done
}

_self_curl_github() {
  local url="$1" output="$2" accept="${3:-application/vnd.github+json}" token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
  [[ "$url" == https://* ]] || return 1
  local -a args=(--proto '=https' --tlsv1.2 -fsSL -H "Accept: ${accept}" -H "X-GitHub-Api-Version: 2022-11-28")
  if [[ -z "$token" ]] && command -v gh >/dev/null 2>&1; then
    token="$(gh auth token 2>/dev/null || true)"
  fi
  local cfg=""
  if [[ -n "$token" ]]; then
    local escaped_tok="${token//\\/\\\\}"
    escaped_tok="${escaped_tok//\"/\\\"}"
    cfg="header = \"Authorization: Bearer ${escaped_tok}\""
  fi
  if [[ -n "$output" ]]; then
    if [[ -n "$cfg" ]]; then
      printf '%s\n' "$cfg" | curl -K - "${args[@]}" -o "$output" "$url"
    else
      curl "${args[@]}" -o "$output" "$url"
    fi
  else
    if [[ -n "$cfg" ]]; then
      printf '%s\n' "$cfg" | curl -K - "${args[@]}" "$url"
    else
      curl "${args[@]}" "$url"
    fi
  fi
}

_self_latest_stable_asset_info() {
  local release_json="$1"
  python3 - "$release_json" <<'PY'
import json, re, sys

with open(sys.argv[1], "r", encoding="utf-8") as fh:
    data = json.load(fh)

if data.get("draft") or data.get("prerelease"):
    raise SystemExit("latest release is not stable")

SAFE_ZIP_RE = re.compile(r"cac-docker-claude-source-[A-Za-z0-9._-]+\.zip")
assets = data.get("assets") or []
zip_assets = [
    item for item in assets
    if SAFE_ZIP_RE.fullmatch(str(item.get("name", "")))
]
if not zip_assets:
    raise SystemExit("stable release has no cac-docker-claude source zip asset")

def safe_https_url(item):
    if not item:
        return ""
    u = str(item.get("url") or item.get("browser_download_url") or "")
    return u if u.startswith("https://") else ""

def _semver_key(item):
    name = str(item.get("name", ""))
    nums = [int(n) for n in re.findall(r"\d+", name)]
    return (tuple(nums), name)

zip_asset = sorted(zip_assets, key=_semver_key)[-1]
expected_sha_name = str(zip_asset.get("name", ""))[:-4] + ".sha256"
sha_asset = next((item for item in assets if item.get("name") == expected_sha_name), None)
expected_sig_name = str(zip_asset.get("name", "")) + ".sig"
sig_asset = next((item for item in assets if item.get("name") == expected_sig_name), None)

print(str(data.get("tag_name") or "").replace("\n", ""))
print(str(zip_asset.get("name") or ""))
print(safe_https_url(zip_asset))
print(str(sha_asset.get("name")) if sha_asset else "")
print(safe_https_url(sha_asset))
print(str(sig_asset.get("name")) if sig_asset else "")
print(safe_https_url(sig_asset))
PY
}

_self_host_clip_artifact_name() {
  _cac_host_clip_artifact_name
}

_self_installed_cli_version() {
  local utils_file="${HOME}/.cac/source/src/utils.sh" bin_file="${HOME}/.cac/bin/cac"
  [[ -f "$utils_file" && -x "$bin_file" ]] || return 1
  sed -n 's/^CAC_VERSION="\([^"]*\)".*/\1/p' "$utils_file" | head -n 1
}

_self_stage_release_clip_binary() {
  local release_json="$1" tmp_dir="$2" verify_pubkey="${3:-}"
  local art="" clip_info="${tmp_dir}/clip-asset-info" clip_dl="${tmp_dir}/clip-dl"
  local bin_url="" sha_url="" sig_url=""
  [[ -f "$release_json" ]] || return 0
  art="$(_self_host_clip_artifact_name 2>/dev/null || true)"
  [[ -n "$art" ]] || return 0

  if ! python3 - "$release_json" "$art" > "$clip_info" <<'PY' 2>/dev/null
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
want = sys.argv[2]
assets = data.get("assets") or []
b = next((a for a in assets if a.get("name") == want), None)
if not b:
    raise SystemExit(1)
s = next((a for a in assets if a.get("name") == want + ".sha256"), None)
g = next((a for a in assets if a.get("name") == want + ".sig"), None)
print(b.get("url") or b.get("browser_download_url") or "")
print((s.get("url") or s.get("browser_download_url") or "") if s else "")
print((g.get("url") or g.get("browser_download_url") or "") if g else "")
PY
  then
    return 0
  fi

  bin_url="$(sed -n '1p' "$clip_info")"
  sha_url="$(sed -n '2p' "$clip_info")"
  sig_url="$(sed -n '3p' "$clip_info")"
  [[ -n "$bin_url" ]] || return 0
  [[ -n "$sha_url" ]] || _die "stable release is missing required ${art}.sha256 checksum asset"
  if [[ -n "$verify_pubkey" && -z "$sig_url" ]]; then
    _die "stable release is missing required ${art}.sig signature asset"
  fi

  mkdir -p "$clip_dl" || _die "failed to create clip staging directory"
  _self_curl_github "$sha_url" "${clip_dl}/${art}.sha256" "application/octet-stream" || _die "failed to download ${art}.sha256"

  # Reuse existing installed cac-clip when SHA-256 already matches (avoids 8-12 MB re-download).
  local existing_clip="${HOME}/.cac/bin/cac-clip"
  if [[ -x "$existing_clip" ]] && python3 - "$existing_clip" "${clip_dl}/${art}.sha256" "$art" <<'PY' 2>/dev/null
import hashlib, sys
bin_path, sha_path, art = sys.argv[1:4]
expected = ""
with open(sha_path, "r", encoding="utf-8") as fh:
    for line in fh:
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[1].lstrip("* ") == art:
            expected = parts[0].lower()
            break
if not expected:
    raise SystemExit(1)
h = hashlib.sha256()
with open(bin_path, "rb") as fh:
    for chunk in iter(lambda: fh.read(65536), b""):
        h.update(chunk)
raise SystemExit(0 if h.hexdigest().lower() == expected else 1)
PY
  then
    if [[ -n "$verify_pubkey" ]]; then
      _self_curl_github "$sig_url" "${clip_dl}/${art}.sig" "application/octet-stream" || _die "failed to download ${art}.sig"
      _verify_ssh_signature "$existing_clip" "${clip_dl}/${art}.sig" "$verify_pubkey" || _die "signature verification failed for existing ${art}"
    fi
    echo "  Reusing existing $art (SHA-256 matches)" >&2
    mkdir -p "${tmp_dir}/staged-clip" || _die "failed to stage ${art}"
    cp "$existing_clip" "${tmp_dir}/staged-clip/${art}" || _die "failed to stage ${art}"
    chmod 0755 "${tmp_dir}/staged-clip/${art}" || _die "failed to chmod ${art}"
    return 0
  fi

  echo "  Downloading: $art" >&2
  _self_curl_github "$bin_url" "${clip_dl}/${art}" "application/octet-stream" || _die "failed to download ${art}"
  _verify_sha256_file "$clip_dl" "${art}.sha256" "$art" || _die "checksum verification failed for ${art}"
  if [[ -n "$verify_pubkey" ]]; then
    _self_curl_github "$sig_url" "${clip_dl}/${art}.sig" "application/octet-stream" || _die "failed to download ${art}.sig"
    _verify_ssh_signature "${clip_dl}/${art}" "${clip_dl}/${art}.sig" "$verify_pubkey" || _die "signature verification failed for ${art}"
  fi

  mkdir -p "${tmp_dir}/staged-clip" || _die "failed to stage ${art}"
  cp "${clip_dl}/${art}" "${tmp_dir}/staged-clip/${art}" || _die "failed to stage ${art}"
  chmod 0755 "${tmp_dir}/staged-clip/${art}" || _die "failed to chmod ${art}"
}

_self_download_latest_stable_release() {
  local repo="${1:-$_SELF_STABLE_REPO}" tmp_dir="$2" force="${3:-0}" verify_pubkey="${4:-${CAC_VERIFY_PUBKEY:-}}"
  local release_json="$tmp_dir/release.json" info_file="$tmp_dir/stable-asset-info"
  local tag zip_name zip_url sha_name sha_url sig_name sig_url zip_path sha_path sig_path
  [[ -n "$repo" ]] || _die "stable release repo is empty"

  echo "  Stable release repo: $(_cyan "$repo")" >&2
  _self_curl_github "https://api.github.com/repos/${repo}/releases/latest" "$release_json" "application/vnd.github+json" \
    || _die "failed to fetch latest stable release metadata from $repo"

  _self_latest_stable_asset_info "$release_json" > "$info_file" \
    || _die "latest release is not a usable stable source release"
  tag="$(sed -n '1p' "$info_file")"
  zip_name="$(sed -n '2p' "$info_file")"
  zip_url="$(sed -n '3p' "$info_file")"
  sha_name="$(sed -n '4p' "$info_file")"
  sha_url="$(sed -n '5p' "$info_file")"
  sig_name="$(sed -n '6p' "$info_file")"
  sig_url="$(sed -n '7p' "$info_file")"
  [[ -n "$tag" && -n "$zip_name" && -n "$zip_url" ]] || _die "stable release metadata is incomplete"
  [[ -n "$sha_name" && -n "$sha_url" ]] || _die "stable release ${tag} is missing required .sha256 checksum asset"
  if [[ -n "$verify_pubkey" ]]; then
    [[ -n "$sig_name" && -n "$sig_url" ]] || _die "stable release ${tag} is missing required .sig signature asset"
  fi

  local installed_ver=""
  installed_ver="$(_self_installed_cli_version 2>/dev/null || true)"
  if [[ "$force" != "1" && -n "$installed_ver" && ! -f "${HOME}/.cac/.install-state" ]] && [[ "$(_normalize_release_version "$tag")" == "$(_normalize_release_version "$installed_ver")" ]]; then
    # Even if CLI version matches, install missing host cac-clip binary if the release now provides it.
    local host_art=""
    host_art="$(_self_host_clip_artifact_name 2>/dev/null || true)"
    if [[ -n "$host_art" && ( ! -f "${HOME}/.cac/bin/cac-clip" || ! -x "${HOME}/.cac/bin/cac-clip" ) ]]; then
      if [[ -d "${HOME}/.cac/bin/cac-clip" ]]; then
        _die "failed to install missing host binary ${host_art} into ${HOME}/.cac/bin/cac-clip (target path is a directory)"
      fi
      _self_stage_release_clip_binary "$release_json" "$tmp_dir" "$verify_pubkey" || return 1
      if [[ -x "${tmp_dir}/staged-clip/${host_art}" ]]; then
        local tmp_clip_bin="${HOME}/.cac/bin/.cac-clip.tmp.$$"
        if ! mkdir -p "${HOME}/.cac/bin" \
          || ! cp "${tmp_dir}/staged-clip/${host_art}" "$tmp_clip_bin" \
          || ! chmod 0755 "$tmp_clip_bin" \
          || ! "$tmp_clip_bin" version --short >/dev/null 2>&1 \
          || [[ -d "${HOME}/.cac/bin/cac-clip" ]] \
          || ! mv -f "$tmp_clip_bin" "${HOME}/.cac/bin/cac-clip" \
          || [[ ! -f "${HOME}/.cac/bin/cac-clip" || ! -x "${HOME}/.cac/bin/cac-clip" ]]; then
          rm -f "$tmp_clip_bin" 2>/dev/null || true
          _die "failed to install missing host binary ${host_art} into ${HOME}/.cac/bin/cac-clip"
        fi
        echo "  Installed missing host binary: $(_green "$host_art")" >&2
      fi
    fi
    echo "  Latest stable: $(_green "$tag")" >&2
    echo "  Current version: $(_green "v${installed_ver}")" >&2
    echo "$(_green_bold "Already up to date") $(_dim "no installation needed")" >&2
    printf '%s\n' "__CAC_ALREADY_CURRENT__"
    return 0
  fi

  zip_path="$tmp_dir/$zip_name"
  echo "  Stable release: $(_cyan "$tag")" >&2
  echo "  Downloading: $zip_name" >&2
  _self_curl_github "$zip_url" "$zip_path" "application/octet-stream" &
  _wait_with_progress "Downloading $zip_name" "$!" || _die "failed to download $zip_name"

  sha_path="$tmp_dir/$sha_name"
  _self_curl_github "$sha_url" "$sha_path" "application/octet-stream" &
  _wait_with_progress "Downloading $sha_name" "$!" || _die "failed to download $sha_name"
  _verify_sha256_file "$tmp_dir" "$sha_name" "$zip_name" || _die "checksum verification failed for $zip_name"
  echo "  Checksum: $(_green "OK")" >&2

  if [[ -n "$verify_pubkey" ]]; then
    sig_path="$tmp_dir/$sig_name"
    _self_curl_github "$sig_url" "$sig_path" "application/octet-stream" &
    _wait_with_progress "Downloading $sig_name" "$!" || _die "failed to download $sig_name"
    _verify_ssh_signature "$zip_path" "$sig_path" "$verify_pubkey" || _die "signature verification failed for $zip_name"
    echo "  Signature: $(_green "OK")" >&2
  fi

  _self_stage_release_clip_binary "$release_json" "$tmp_dir" "$verify_pubkey"

  printf '%s\n' "$zip_path"
}

_self_install_pid_is_live() {
  local pid="${1:-}" cmdline=""
  [[ "$pid" =~ ^[1-9][0-9]*$ && "$pid" != "$$" ]] || return 1
  if command -v ps >/dev/null 2>&1; then
    cmdline="$(ps -p "$pid" -o args= 2>/dev/null || ps -p "$pid" -o command= 2>/dev/null || true)"
    [[ -n "$cmdline" ]] || return 1
    case "$cmdline" in
      *install.sh*|*install-stable.sh*|*install-lan.sh*|*cmd_self.sh*|*cac*)
        return 0
        ;;
      *)
        return 1
        ;;
    esac
  fi
  kill -0 "$pid" 2>/dev/null
}

_self_write_install_state() {
  local state_file="${HOME}/.cac/.install-state" tmp_file=""
  local stage="$1" backup_dir="${2:-}"
  mkdir -p "${HOME}/.cac" || return 1
  tmp_file="$(umask 077 && mktemp "${state_file}.tmp.XXXXXX")" || return 1
  if {
    printf 'STAGE=%s\n' "$stage"
    printf 'PID=%s\n' "$$"
    printf 'BACKUP_DIR=%s\n' "$backup_dir"
    printf 'SOURCE_DIR=%s\n' "${HOME}/.cac/source"
  } > "$tmp_file" && chmod 0600 "$tmp_file" && mv -f "$tmp_file" "$state_file"; then
    return 0
  fi
  rm -f "$tmp_file" 2>/dev/null || true
  return 1
}

_self_clear_install_state() {
  rm -f "${HOME}/.cac/.install-state" "${HOME}/.cac/.install-state.tmp."* 2>/dev/null || true
}

_SELF_INSTALL_LOCK_HELD=0

_self_acquire_install_lock() {
  local lock_dir="${HOME}/.cac/.install.lock" attempt=0 wait_i=0 holder_pid="" stale_dir=""
  mkdir -p "${HOME}/.cac" || return 1
  while (( attempt < 3 )); do
    if (umask 077 && mkdir "$lock_dir" 2>/dev/null); then
      if printf '%s\n' "$$" > "${lock_dir}/pid.tmp.$$" \
        && mv -f "${lock_dir}/pid.tmp.$$" "${lock_dir}/pid"; then
        _SELF_INSTALL_LOCK_HELD=1
        return 0
      fi
      rm -rf "$lock_dir" 2>/dev/null || true
      return 1
    fi

    holder_pid=""
    wait_i=0
    while (( wait_i < 20 )); do
      if [[ -s "${lock_dir}/pid" ]]; then
        holder_pid="$(tr -d '[:space:]' < "${lock_dir}/pid" 2>/dev/null || true)"
        [[ -n "$holder_pid" ]] && break
      fi
      [[ -d "$lock_dir" ]] || break
      sleep 0.05
      wait_i=$((wait_i + 1))
    done

    if [[ -n "$holder_pid" ]] && _self_install_pid_is_live "$holder_pid"; then
      printf '%b\n' "$(_red "error:") another cac install/upgrade/recovery (PID ${holder_pid}) is currently in progress" >&2
      return 1
    fi
    if [[ "$holder_pid" == "$$" ]]; then
      _SELF_INSTALL_LOCK_HELD=1
      return 0
    fi

    stale_dir="${lock_dir}.stale.$$"
    if [[ -d "$lock_dir" ]] && mv "$lock_dir" "$stale_dir" 2>/dev/null; then
      rm -rf "$stale_dir" 2>/dev/null || true
    fi
    attempt=$((attempt + 1))
  done

  printf '%b\n' "$(_red "error:") failed to acquire cac install lock (${lock_dir}); another install/upgrade may be running" >&2
  return 1
}

_self_release_install_lock() {
  local lock_dir="${HOME}/.cac/.install.lock" holder_pid=""
  [[ "${_SELF_INSTALL_LOCK_HELD:-0}" -eq 1 ]] || return 0
  if [[ -d "$lock_dir" ]]; then
    holder_pid="$(tr -d '[:space:]' < "${lock_dir}/pid" 2>/dev/null || true)"
    if [[ -z "$holder_pid" || "$holder_pid" == "$$" ]]; then
      rm -rf "$lock_dir" 2>/dev/null || true
    fi
  fi
  _SELF_INSTALL_LOCK_HELD=0
}

_self_cmd_upgrade_locked() {
  local install_dir="$1" source="$2" cleanup_package="$3"
  local backup_dir="" elapsed=""
  local state_file="${HOME}/.cac/.install-state" reused_backup=0

  if [[ -f "$state_file" ]]; then
    local prev_pid="" prev_stage="" prev_backup=""
    prev_pid="$(awk -F= '$1=="PID"{print $2; exit}' "$state_file" 2>/dev/null || true)"
    prev_stage="$(awk -F= '$1=="STAGE"{print $2; exit}' "$state_file" 2>/dev/null || true)"
    prev_backup="$(awk -F= '$1=="BACKUP_DIR"{print substr($0, index($0, "=") + 1); exit}' "$state_file" 2>/dev/null || true)"
    if _self_install_pid_is_live "$prev_pid"; then
      printf '%b\n' "$(_red "error:") another cac install/upgrade (PID ${prev_pid}, stage=${prev_stage:-unknown}) is currently in progress" >&2
      return 1
    fi
    if [[ -n "$prev_backup" && -d "$prev_backup" && -f "${prev_backup}/backup-complete" ]]; then
      echo "$(_yellow "warning:") detected interrupted prior upgrade (stage=${prev_stage:-unknown}); reusing pre-crash backup: ${prev_backup}" >&2
      backup_dir="$prev_backup"
      reused_backup=1
    else
      _self_clear_install_state
    fi
  fi

  if [[ "$reused_backup" -eq 0 ]]; then
    backup_dir="$(mktemp -d "${HOME}/.cac/.upgrade-backup.XXXXXX")" || return 1
  fi

  echo "Upgrading cac from $(_cyan "$install_dir") ..."
  _timer_start
  if [[ "$reused_backup" -eq 0 ]]; then
    if ! _self_backup_current_install "$backup_dir" "$install_dir"; then
      _self_cleanup_state_dir "$backup_dir"
      printf '%b\n' "$(_red "error:") failed to back up existing ~/.cac installation; aborting upgrade without modifying ~/.cac" >&2
      return 1
    fi
  fi

  if ! _self_write_install_state "syncing" "$backup_dir"; then
    [[ "$reused_backup" -eq 0 ]] && _self_cleanup_state_dir "$backup_dir"
    printf '%b\n' "$(_red "error:") failed to write upgrade transaction journal (${state_file})" >&2
    return 1
  fi

  if (cd "$install_dir" && CAC_UPGRADE_MANAGED=1 CAC_INSTALL_VERIFY=1 bash install.sh --yes) \
    && CAC_INSTALL_VERIFY=1 _self_validate_upgraded_install \
    && _self_validate_preserved_state "$backup_dir"; then
    _self_clear_install_state
    _self_cleanup_state_dir "$backup_dir"
    elapsed=$(_timer_elapsed)
    echo "$(_green_bold "Upgraded") cac $(_dim "in $elapsed")"
    if [[ "$cleanup_package" -eq 1 && -f "$source" ]]; then
      rm -f "$source"
      echo "$(_dim "Removed installer package: $source")"
    fi
    echo "$(_dim "Source is installed under ~/.cac/source and Docker resources are available via ~/.cac/docker.")"
    echo "$(_yellow "Next:") run $(_cyan "cac migrate") to migrate config & recreate containers (or $(_cyan "cac docker restart") from your workspace directory)."
    return 0
  fi

  echo "$(_yellow "warning:") upgrade failed; rolling back previous install" >&2
  _self_write_install_state "rolling_back" "$backup_dir" || true
  if _self_restore_install_backup "$backup_dir" \
    && CAC_INSTALL_VERIFY=1 _self_validate_upgraded_install \
    && _self_validate_preserved_state "$backup_dir"; then
    _self_clear_install_state
    _self_cleanup_state_dir "$backup_dir"
    printf '%b\n' "$(_red "error:") upgrade failed and previous install was restored" >&2
    return 1
  fi

  printf '%b\n' "$(_red "error:") upgrade failed and automatic rollback failed; backup preserved at: $backup_dir" >&2
  printf '%b\n' "$(_yellow "hint:") recover with: cac --recover-upgrade" >&2
  return 1
}

_self_cmd_upgrade() {
  local source="" tmp_dir="" install_dir="" cleanup_package=0 rc=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cleanup-package) cleanup_package=1; shift ;;
      *) source="$1"; shift ;;
    esac
  done
  [[ -n "$source" ]] || { printf '%b\n' "$(_red "error:") missing release path" >&2; return 1; }

  source="$(python3 - "$source" <<'PY'
import os, sys
print(os.path.realpath(os.path.expanduser(sys.argv[1])))
PY
)" || return 1
  if [[ ! -e "$source" ]]; then
    printf '%b\n' "$(_red "error:") release path not found: $source" >&2
    return 1
  fi

  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-upgrade.XXXXXX")" || return 1
  if ! install_dir="$(_self_find_install_dir "$source" "$tmp_dir")"; then
    _self_safe_rm_path "$tmp_dir" || true
    printf '%b\n' "$(_red "error:") could not find install.sh in release path: $source" >&2
    return 1
  fi

  if [[ -f "$source" && -d "$(dirname "$source")/staged-clip" ]]; then
    mkdir -p "${install_dir}/dist/clip" || {
      _self_safe_rm_path "$tmp_dir" || true
      return 1
    }
    cp -R "$(dirname "$source")/staged-clip/." "${install_dir}/dist/clip/" || {
      _self_safe_rm_path "$tmp_dir" || true
      return 1
    }
  fi

  if ! _self_validate_staged_source "$install_dir"; then
    _self_safe_rm_path "$tmp_dir" || true
    printf '%b\n' "$(_red "error:") staged release failed pre-install validation: $install_dir" >&2
    return 1
  fi

  mkdir -p "$HOME/.cac" || {
    _self_safe_rm_path "$tmp_dir" || true
    return 1
  }

  if ! _self_acquire_install_lock; then
    _self_safe_rm_path "$tmp_dir" || true
    return 1
  fi

  if _self_cmd_upgrade_locked "$install_dir" "$source" "$cleanup_package"; then
    rc=0
  else
    rc=$?
  fi
  _self_release_install_lock
  _self_safe_rm_path "$tmp_dir" || true
  return "$rc"
}

_self_cmd_update_stable() {
  local repo="${1:-$_SELF_STABLE_REPO}" force="${2:-0}" verify_pubkey="${3:-${CAC_VERIFY_PUBKEY:-}}" tmp_dir="" zip_path="" rc=0
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-stable-update.XXXXXX")" || return 1
  echo "Updating cac Docker install to latest stable release ..."
  if ! zip_path="$(_self_download_latest_stable_release "$repo" "$tmp_dir" "$force" "$verify_pubkey")"; then
    _self_safe_rm_path "$tmp_dir" || true
    return 1
  fi
  if [[ "$zip_path" == "__CAC_ALREADY_CURRENT__" ]]; then
    _self_safe_rm_path "$tmp_dir" || true
    return 0
  fi
  if _self_cmd_upgrade --cleanup-package "$zip_path"; then
    rc=0
  else
    rc=$?
  fi
  _self_safe_rm_path "$tmp_dir" || true
  return "$rc"
}

_self_reject_plaintext_http() {
  local candidate="$1" lower=""
  lower="$(printf '%s' "$candidate" | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    -*|http://*|git://*)
      printf '%b\n' "$(_red "error:") insecure or invalid repository source (${candidate}); use SSH (ssh://...) or verified HTTPS (https://...)" >&2
      return 1
      ;;
  esac
}

_self_validate_git_ref() {
  local ref="$1"
  if [[ -z "$ref" || "$ref" == -* || "$ref" == *$'\n'* || "$ref" == *$'\r'* ]]; then
    printf '%b\n' "$(_red "error:") invalid git ref: ${ref}" >&2
    return 1
  fi
}

_self_git_https_origin() {
  python3 - "$1" <<'PY'
import sys, urllib.parse
p = urllib.parse.urlsplit(sys.argv[1])
if p.scheme.lower() != "https" or not p.netloc:
    raise SystemExit(1)
print(f"https://{p.netloc}")
PY
}

_self_lan_run_git() {
  local repo_url="$1" ca_bundle="${2:-${CAC_HTTPS_CA_BUNDLE:-}}" lower_url=""
  shift 2
  _self_reject_plaintext_http "$repo_url" || return 1
  lower_url="$(printf '%s' "$repo_url" | tr '[:upper:]' '[:lower:]')"
  local -a git_args=()
  local -a env_args=(GIT_TERMINAL_PROMPT=0)
  if [[ "$lower_url" == https://* ]]; then
    git_args+=(-c "http.sslVerify=true" -c "http.followRedirects=initial")
    [[ -n "$ca_bundle" ]] && git_args+=(-c "http.sslCAInfo=${ca_bundle}")
    if [[ -n "${GITEA_TOKEN:-}" ]]; then
      local origin=""
      origin="$(_self_git_https_origin "$repo_url")" || return 1
      env_args+=(
        GIT_CONFIG_COUNT=1
        "GIT_CONFIG_KEY_0=http.${origin}/.extraHeader"
        "GIT_CONFIG_VALUE_0=Authorization: token ${GITEA_TOKEN}"
      )
    fi
  fi
  (
    [[ "${#env_args[@]}" -gt 0 ]] && export "${env_args[@]}"
    exec git ${git_args[@]+"${git_args[@]}"} "$@"
  )
}

_self_lan_https_endpoints() {
  local base_url="$1" ref="$2" has_token="0"
  [[ -n "${GITEA_TOKEN:-}" ]] && has_token="1"
  python3 - "$base_url" "$ref" "$has_token" <<'PY'
import sys
from urllib.parse import quote, urlsplit

raw_url, ref, has_token = sys.argv[1:4]
token = has_token == "1"
parts = urlsplit(raw_url.rstrip("/"))
if parts.scheme.lower() != "https" or not parts.netloc:
    raise SystemExit(1)
path = parts.path.strip("/")
if path.endswith(".git"):
    path = path[:-4]
origin = f"https://{parts.netloc}"
encoded_ref = quote(ref, safe="")
release_api = f"{origin}/api/v1/repos/{path}/releases/tags/{encoded_ref}"
api_archive = f"{origin}/api/v1/repos/{path}/archive/{encoded_ref}.tar.gz"
web_archive = f"{origin}/{path}/archive/{encoded_ref}.tar.gz"

print(f"RELEASE_API\t{release_api}")
if token:
    print(f"ARCHIVE\t{api_archive}")
    print(f"ARCHIVE\t{web_archive}")
else:
    print(f"ARCHIVE\t{web_archive}")
    print(f"ARCHIVE\t{api_archive}")
PY
}

_self_lan_verify_archive() {
  local archive_path="$1" expected_sha256="${2:-}" verify_pubkey="${3:-}" sha_sidecar="${4:-}" sig_sidecar="${5:-}"
  if [[ -n "$expected_sha256" ]]; then
    if ! _verify_sha256_value "$archive_path" "$expected_sha256"; then
      printf '%b\n' "$(_red "error:") SHA-256 verification failed for ${archive_path}" >&2
      return 1
    fi
  elif [[ -n "$sha_sidecar" && -s "$sha_sidecar" ]]; then
    if ! _verify_sha256_file "$(dirname "$archive_path")" "$(basename "$sha_sidecar")" "$(basename "$archive_path")"; then
      printf '%b\n' "$(_red "error:") SHA-256 sidecar verification failed" >&2
      return 1
    fi
  fi

  if [[ -n "$verify_pubkey" ]]; then
    if [[ -z "$sig_sidecar" || ! -s "$sig_sidecar" ]]; then
      printf '%b\n' "$(_red "error:") signature verification required (--verify-pubkey), but no .sig signature asset was available" >&2
      return 1
    fi
    if ! _verify_ssh_signature "$archive_path" "$sig_sidecar" "$verify_pubkey"; then
      printf '%b\n' "$(_red "error:") SSH signature verification failed for ${archive_path}" >&2
      return 1
    fi
  fi
}

_self_lan_stage_release_clip_binary() {
  local rel_json="$1" src_root="$2" tmp_dir="$3" auth_header="${4:-}" ca_bundle="${5:-}" verify_pubkey="${6:-}" origin_url="${7:-}"
  local art="" clip_info="${tmp_dir}/lan-clip-asset-info" clip_dl="${tmp_dir}/lan-clip-dl"
  local bin_url="" sha_url="" sig_url=""
  [[ -f "$rel_json" && -d "$src_root" ]] || return 0
  art="$(_self_host_clip_artifact_name 2>/dev/null || true)"
  [[ -n "$art" ]] || return 0

  if ! python3 - "$rel_json" "$art" > "$clip_info" <<'PY' 2>/dev/null
import json, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
want = sys.argv[2]
assets = data.get("assets") or []
b = next((a for a in assets if a.get("name") == want), None)
if not b:
    raise SystemExit(1)
s = next((a for a in assets if a.get("name") == want + ".sha256"), None)
g = next((a for a in assets if a.get("name") == want + ".sig"), None)
print(b.get("browser_download_url") or b.get("url") or "")
print((s.get("browser_download_url") or s.get("url") or "") if s else "")
print((g.get("browser_download_url") or g.get("url") or "") if g else "")
PY
  then
    return 0
  fi

  bin_url="$(sed -n '1p' "$clip_info")"
  sha_url="$(sed -n '2p' "$clip_info")"
  sig_url="$(sed -n '3p' "$clip_info")"
  [[ -n "$bin_url" ]] || return 0
  if [[ -z "$sha_url" ]]; then
    printf '%b\n' "$(_red "error:") LAN release is missing required ${art}.sha256 checksum asset" >&2
    return 2
  fi
  if [[ -n "$verify_pubkey" && -z "$sig_url" ]]; then
    printf '%b\n' "$(_red "error:") LAN release is missing required ${art}.sig signature asset" >&2
    return 2
  fi

  rm -rf "$clip_dl"
  mkdir -p "$clip_dl" || return 2
  _secure_https_download "$sha_url" "${clip_dl}/${art}.sha256" "$auth_header" "$ca_bundle" "1" "$origin_url" || return 2

  local existing_clip="${HOME}/.cac/bin/cac-clip"
  if [[ -x "$existing_clip" ]] && python3 - "$existing_clip" "${clip_dl}/${art}.sha256" "$art" <<'PY' 2>/dev/null
import hashlib, sys
bin_path, sha_path, art = sys.argv[1:4]
expected = ""
with open(sha_path, "r", encoding="utf-8") as fh:
    for line in fh:
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[1].lstrip("* ") == art:
            expected = parts[0].lower()
            break
if not expected:
    raise SystemExit(1)
h = hashlib.sha256()
with open(bin_path, "rb") as fh:
    for chunk in iter(lambda: fh.read(65536), b""):
        h.update(chunk)
raise SystemExit(0 if h.hexdigest().lower() == expected else 1)
PY
  then
    if [[ -n "$verify_pubkey" ]]; then
      _secure_https_download "$sig_url" "${clip_dl}/${art}.sig" "$auth_header" "$ca_bundle" "1" "$origin_url" || return 2
      _verify_ssh_signature "$existing_clip" "${clip_dl}/${art}.sig" "$verify_pubkey" || return 2
    fi
    echo "  Reusing existing $art (SHA-256 matches)" >&2
    mkdir -p "${src_root}/dist/clip" || return 2
    cp "$existing_clip" "${src_root}/dist/clip/${art}" || return 2
    chmod 0755 "${src_root}/dist/clip/${art}" || return 2
    return 0
  fi

  echo "  Downloading LAN release asset: $art" >&2
  _secure_https_download "$bin_url" "${clip_dl}/${art}" "$auth_header" "$ca_bundle" "1" "$origin_url" || return 2
  _verify_sha256_file "$clip_dl" "${art}.sha256" "$art" || return 2
  if [[ -n "$verify_pubkey" ]]; then
    _secure_https_download "$sig_url" "${clip_dl}/${art}.sig" "$auth_header" "$ca_bundle" "1" "$origin_url" || return 2
    _verify_ssh_signature "${clip_dl}/${art}" "${clip_dl}/${art}.sig" "$verify_pubkey" || return 2
  fi
  mkdir -p "${src_root}/dist/clip" || return 2
  cp "${clip_dl}/${art}" "${src_root}/dist/clip/${art}" || return 2
  chmod 0755 "${src_root}/dist/clip/${art}" || return 2
  return 0
}

_self_lan_fetch_https_archive() {
  local base_url="$1" ref="$2" unpack_dir="$3" tmp_dir="$4" expected_sha256="${5:-}" verify_pubkey="${6:-}" ca_bundle="${7:-}"
  _self_reject_plaintext_http "$base_url" || return 1
  local auth_header=""
  [[ -n "${GITEA_TOKEN:-}" ]] && auth_header="Authorization: token ${GITEA_TOKEN}"

  local kind url rel_json="$tmp_dir/gitea-release.json" info_file="$tmp_dir/gitea-assets.txt"
  while IFS=$'\t' read -r kind url; do
    [[ -n "$url" ]] || continue
    if [[ "$kind" == "RELEASE_API" ]]; then
      rm -f "$rel_json" "$info_file"
      if _secure_https_download "$url" "$rel_json" "$auth_header" "$ca_bundle" "1" "$base_url" 2>/dev/null; then
        if python3 - "$rel_json" > "$info_file" 2>/dev/null <<'PY'
import json, re, sys
data = json.load(open(sys.argv[1], "r", encoding="utf-8"))
assets = data.get("assets") or []
zips = [a for a in assets if re.fullmatch(r"cac-docker-claude-source-[A-Za-z0-9._-]+\.zip", str(a.get("name", "")))]
if not zips:
    raise SystemExit(1)
def _semver_key(a):
    name = str(a.get("name", ""))
    return (tuple(int(n) for n in re.findall(r"\d+", name)), name)

z = sorted(zips, key=_semver_key)[-1]
name = str(z.get("name", ""))
sha = next((a for a in assets if a.get("name") == name[:-4] + ".sha256"), None)
sig = next((a for a in assets if a.get("name") == name + ".sig"), None)
print(name)
print(z.get("browser_download_url") or z.get("url") or "")
print(sha.get("name") if sha else "")
print((sha.get("browser_download_url") or sha.get("url") or "") if sha else "")
print(sig.get("name") if sig else "")
print((sig.get("browser_download_url") or sig.get("url") or "") if sig else "")
PY
        then
          local z_name z_url s_name s_url g_name g_url z_path s_path="" g_path="" install_file
          z_name="$(sed -n '1p' "$info_file")"
          z_url="$(sed -n '2p' "$info_file")"
          s_name="$(sed -n '3p' "$info_file")"
          s_url="$(sed -n '4p' "$info_file")"
          g_name="$(sed -n '5p' "$info_file")"
          g_url="$(sed -n '6p' "$info_file")"
          if [[ -n "$z_name" && -n "$z_url" ]]; then
            command -v unzip >/dev/null 2>&1 || { printf '%b\n' "$(_red "error:") unzip is required" >&2; return 1; }
            z_path="$tmp_dir/$z_name"
            _secure_https_download "$z_url" "$z_path" "$auth_header" "$ca_bundle" "1" "$base_url" || return 2
            if [[ -z "$s_name" || -z "$s_url" ]] && [[ -z "$expected_sha256" ]]; then
              printf '%b\n' "$(_red "error:") release ${ref} is missing required .sha256 checksum asset" >&2
              return 2
            fi
            if [[ -n "$s_name" && -n "$s_url" ]]; then
              s_path="$tmp_dir/$s_name"
              _secure_https_download "$s_url" "$s_path" "$auth_header" "$ca_bundle" "1" "$base_url" || return 2
            fi
            if [[ -n "$g_name" && -n "$g_url" ]]; then
              g_path="$tmp_dir/$g_name"
              _secure_https_download "$g_url" "$g_path" "$auth_header" "$ca_bundle" "1" "$base_url" || return 2
            fi
            _self_lan_verify_archive "$z_path" "$expected_sha256" "$verify_pubkey" "$s_path" "$g_path" || return 2
            rm -rf "$unpack_dir"
            mkdir -p "$unpack_dir" || return 2
            unzip -q "$z_path" -d "$unpack_dir" || return 2
            install_file="$(find "$unpack_dir" -maxdepth 3 -type f -name install.sh -print 2>/dev/null | LC_ALL=C sort | awk 'NR==1{print}' || true)"
            [[ -n "$install_file" ]] || return 2
            local src_root=""
            src_root="$(cd "$(dirname "$install_file")" && pwd -P)"
            _self_lan_stage_release_clip_binary "$rel_json" "$src_root" "$tmp_dir" "$auth_header" "$ca_bundle" "$verify_pubkey" "$base_url" || return 2
            printf '%s\n' "$src_root"
            return 0
          fi
        fi
      fi
      continue
    fi

    local archive_path="$tmp_dir/source.tar.gz" sig_path="$tmp_dir/source.tar.gz.sig" install_file
    rm -rf "$unpack_dir" "$archive_path" "$sig_path"
    if _secure_https_download "$url" "$archive_path" "$auth_header" "$ca_bundle" "1" "$base_url"; then
      if [[ -n "$verify_pubkey" ]]; then
        if ! _secure_https_download "${url}.sig" "$sig_path" "$auth_header" "$ca_bundle" "1" "$base_url" 2>/dev/null; then
          rm -f "$archive_path" "$sig_path"
          return 1
        fi
      fi
      _self_lan_verify_archive "$archive_path" "$expected_sha256" "$verify_pubkey" "" "$sig_path" || return 2
      mkdir -p "$unpack_dir" || return 2
      if tar -xzf "$archive_path" -C "$unpack_dir" 2>/dev/null; then
        install_file="$(find "$unpack_dir" -maxdepth 3 -type f -name install.sh -print 2>/dev/null | LC_ALL=C sort | awk 'NR==1{print}' || true)"
        if [[ -n "$install_file" ]]; then
          (cd "$(dirname "$install_file")" && pwd -P)
          return 0
        fi
      fi
    fi
  done < <(_self_lan_https_endpoints "$base_url" "$ref")

  rm -rf "$unpack_dir"
  return 1
}

_self_lan_fetch_git_archive() {
  local repo_url="$1" ref="$2" src_dir="$3" expected_sha256="${4:-}" verify_pubkey="${5:-}"
  _self_reject_plaintext_http "$repo_url" || return 1
  _self_validate_git_ref "$ref" || return 1
  [[ -z "$expected_sha256" && -z "$verify_pubkey" ]] || return 1
  command -v git >/dev/null 2>&1 || return 1
  rm -rf "$src_dir"
  mkdir -p "$src_dir" || return 1
  if git archive --remote="$repo_url" "$ref" -- | tar -x -C "$src_dir" && [[ -f "${src_dir}/install.sh" ]]; then
    printf '%s\n' "$src_dir"
    return 0
  fi
  rm -rf "$src_dir"
  return 1
}

_self_lan_fetch_git_clone() {
  local repo_url="$1" ref="$2" src_dir="$3" expected_sha256="${4:-}" verify_pubkey="${5:-}" ca_bundle="${6:-}"
  _self_reject_plaintext_http "$repo_url" || return 1
  _self_validate_git_ref "$ref" || return 1
  if [[ -n "$expected_sha256" ]]; then
    printf '%b\n' "$(_red "error:") --sha256 applies to release/archive downloads, not raw git clone (${repo_url})" >&2
    return 1
  fi
  command -v git >/dev/null 2>&1 || { echo "$(_red "error:") git is required to fetch $repo_url" >&2; return 1; }
  rm -rf "$src_dir"
  mkdir -p "$(dirname "$src_dir")" || return 1

  local verify_target="HEAD" head_commit="" target_commit=""
  if _self_lan_run_git "$repo_url" "$ca_bundle" clone --depth 1 --branch "$ref" -- "$repo_url" "$src_dir" 2>/dev/null; then
    if git -C "$src_dir" rev-parse --verify "refs/tags/${ref}" >/dev/null 2>&1; then
      verify_target="refs/tags/${ref}"
    fi
  else
    rm -rf "$src_dir"
    mkdir -p "$src_dir" || return 1
    git -C "$src_dir" init -q || return 1
    git -C "$src_dir" remote add -- origin "$repo_url" || return 1
    if _self_lan_run_git "$repo_url" "$ca_bundle" -C "$src_dir" fetch --depth 1 origin "refs/tags/${ref}:refs/tags/${ref}" 2>/dev/null; then
      git -C "$src_dir" checkout -q "refs/tags/${ref}" -- || return 1
      verify_target="refs/tags/${ref}"
    elif _self_lan_run_git "$repo_url" "$ca_bundle" -C "$src_dir" fetch --depth 1 origin "$ref" 2>/dev/null; then
      git -C "$src_dir" checkout -q FETCH_HEAD -- || return 1
      verify_target="FETCH_HEAD"
    else
      rm -rf "$src_dir"
      _self_lan_run_git "$repo_url" "$ca_bundle" clone -- "$repo_url" "$src_dir" || return 1
      git -C "$src_dir" checkout -q "$ref" -- || return 1
      if git -C "$src_dir" rev-parse --verify "refs/tags/${ref}" >/dev/null 2>&1; then
        verify_target="refs/tags/${ref}"
      fi
    fi
  fi

  if [[ -n "$verify_pubkey" ]]; then
    head_commit="$(git -C "$src_dir" rev-parse "HEAD^{commit}" 2>/dev/null || true)"
    target_commit="$(git -C "$src_dir" rev-parse "${verify_target}^{commit}" 2>/dev/null || true)"
    if [[ -z "$head_commit" || "$head_commit" != "$target_commit" ]]; then
      # If branch and tag share a name but point to different commits, verify HEAD itself instead of the tag.
      verify_target="HEAD"
    fi
    if ! _verify_git_ref_signature "$src_dir" "$verify_target" "$verify_pubkey"; then
      printf '%b\n' "$(_red "error:") Git tag/commit signature verification failed for ${ref}" >&2
      return 1
    fi
  fi
  printf '%s\n' "$src_dir"
}

_self_fetch_lan_source() {
  local repo="${1:-}" ref="${2:-main}" tmp_dir="$3" expected_sha256="${4:-}" verify_pubkey="${5:-}" ca_bundle="${6:-}"
  local src_dir="$tmp_dir/src" resolved="" arc_rc=0

  if [[ -z "$repo" ]]; then
    if [[ -n "$_SELF_LAN_HTTPS_URL" ]]; then
      _self_reject_plaintext_http "$_SELF_LAN_HTTPS_URL" || return 1
      echo "  LAN HTTPS source: $(_cyan "${_SELF_LAN_HTTPS_URL}") ($(_cyan "$ref"))" >&2
      if resolved="$(_self_lan_fetch_https_archive "$_SELF_LAN_HTTPS_URL" "$ref" "$src_dir" "$tmp_dir" "$expected_sha256" "$verify_pubkey" "$ca_bundle")"; then
        printf '%s\n' "$resolved"
        return 0
      else
        arc_rc=$?
        [[ "$arc_rc" -eq 2 ]] && return 1
      fi
      echo "  HTTPS archive unavailable" >&2
    fi
    if [[ -z "$_SELF_LAN_SSH_REPO" ]]; then
      echo "Provide --repo or configure CAC_LAN_REPO, CAC_LAN_HTTPS_URL or CAC_LAN_SSH_REPO" >&2
      return 1
    fi
    echo "  LAN SSH source: $(_cyan "${_SELF_LAN_SSH_REPO}") ($(_cyan "$ref"))" >&2
    if resolved="$(_self_lan_fetch_git_archive "$_SELF_LAN_SSH_REPO" "$ref" "$src_dir" "$expected_sha256" "$verify_pubkey")"; then
      printf '%s\n' "$resolved"
      return 0
    fi
    resolved="$(_self_lan_fetch_git_clone "$_SELF_LAN_SSH_REPO" "$ref" "$src_dir" "$expected_sha256" "$verify_pubkey" "$ca_bundle")" || return 1
    printf '%s\n' "$resolved"
    return 0
  fi

  _self_reject_plaintext_http "$repo" || return 1
  echo "  LAN source: $(_cyan "$repo") ($(_cyan "$ref"))" >&2
  local lower_repo=""
  lower_repo="$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]')"
  case "$lower_repo" in
    https://*)
      if resolved="$(_self_lan_fetch_https_archive "$repo" "$ref" "$src_dir" "$tmp_dir" "$expected_sha256" "$verify_pubkey" "$ca_bundle")"; then
        printf '%s\n' "$resolved"
        return 0
      else
        arc_rc=$?
        [[ "$arc_rc" -eq 2 ]] && return 1
      fi
      resolved="$(_self_lan_fetch_git_clone "$repo" "$ref" "$src_dir" "$expected_sha256" "$verify_pubkey" "$ca_bundle")" || return 1
      ;;
    *)
      if ! resolved="$(_self_lan_fetch_git_archive "$repo" "$ref" "$src_dir" "$expected_sha256" "$verify_pubkey")"; then
        resolved="$(_self_lan_fetch_git_clone "$repo" "$ref" "$src_dir" "$expected_sha256" "$verify_pubkey" "$ca_bundle")" || return 1
      fi
      ;;
  esac
  printf '%s\n' "$resolved"
}

_self_cmd_update_lan() {
  local repo="${1:-${CAC_LAN_REPO:-}}"
  local ref="${2:-${CAC_LAN_REF:-main}}"
  local force="${3:-0}"
  local expected_sha256="${4:-${CAC_LAN_SHA256:-}}"
  local verify_pubkey="${5:-${CAC_VERIFY_PUBKEY:-}}"
  local ca_bundle="${6:-${CAC_HTTPS_CA_BUNDLE:-}}"
  local tmp_dir="" src_dir="" rc=0

  local installed_ver=""
  installed_ver="$(_self_installed_cli_version 2>/dev/null || true)"
  if [[ "$force" != "1" && -n "$installed_ver" && ! -f "${HOME}/.cac/.install-state" && "$ref" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
    if [[ "$(_normalize_release_version "$ref")" == "$(_normalize_release_version "$installed_ver")" ]]; then
      echo "  Target ref: $(_green "$ref")" >&2
      echo "  Current version: $(_green "v${installed_ver}")" >&2
      echo "$(_green_bold "Already up to date") $(_dim "use --force to reinstall")" >&2
      return 0
    fi
  fi

  local lan_rev_file="${HOME}/.cac/source/.cac-lan-rev" remote_sha="" saved_sha="" probe_repo=""
  probe_repo="${repo:-${_SELF_LAN_HTTPS_URL:-${_SELF_LAN_SSH_REPO:-}}}"
  if [[ -z "$expected_sha256" && -n "$probe_repo" ]] && command -v git >/dev/null 2>&1; then
    remote_sha="$(_self_lan_run_git "$probe_repo" "$ca_bundle" ls-remote -- "$probe_repo" "refs/heads/${ref}" "refs/tags/${ref}^{}" "refs/tags/${ref}" 2>/dev/null | awk '
      $2 ~ /\^\{\}$/ { deref = $1 }
      first == "" { first = $1 }
      END { print (deref != "" ? deref : first) }
    ' || true)"
    if [[ "$force" != "1" && -n "$installed_ver" && ! -f "${HOME}/.cac/.install-state" && -n "$remote_sha" && -f "$lan_rev_file" ]]; then
      saved_sha="$(tr -d ' \t\r\n' < "$lan_rev_file" 2>/dev/null || true)"
      if [[ -n "$saved_sha" && "$remote_sha" == "$saved_sha" ]]; then
        echo "  Target ref: $(_green "$ref") (${remote_sha::10})" >&2
        echo "$(_green_bold "Already up to date") $(_dim "use --force to reinstall")" >&2
        return 0
      fi
    fi
  fi

  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-lan-update.XXXXXX")" || return 1
  echo "Updating cac Docker install from LAN Git/Gitea ..."
  if ! src_dir="$(_self_fetch_lan_source "$repo" "$ref" "$tmp_dir" "$expected_sha256" "$verify_pubkey" "$ca_bundle")"; then
    _self_safe_rm_path "$tmp_dir" || true
    printf '%b\n' "$(_red "error:") failed to fetch verified LAN update (${ref})" >&2
    return 1
  fi
  if [[ -z "$remote_sha" && -d "${src_dir}/.git" ]] && command -v git >/dev/null 2>&1; then
    remote_sha="$(git -C "$src_dir" rev-parse HEAD 2>/dev/null || true)"
  fi
  if _self_cmd_upgrade "$src_dir"; then
    rc=0
    if [[ -n "$remote_sha" && -d "${HOME}/.cac/source" ]]; then
      printf '%s\n' "$remote_sha" > "$lan_rev_file" 2>/dev/null || true
    fi
  else
    rc=$?
  fi
  _self_safe_rm_path "$tmp_dir" || true
  return "$rc"
}
