# ── self-update / upgrade with atomic backup & rollback ────────────────

_SELF_STABLE_REPO="${CAC_STABLE_REPO:-${CAC_RELEASE_REPO:-ZMK112/cac-docker-claude}}"
_SELF_LAN_HTTP_URL="${CAC_LAN_HTTP_URL:-http://192.168.31.173:3300/zmk/cac-sandbox}"
_SELF_LAN_SSH_REPO="${CAC_LAN_SSH_REPO:-ssh://git@192.168.31.173:2222/zmk/cac-sandbox.git}"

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
  _self_safe_rm_path "$dst" || return 1
  cp -R "$src" "$dst" || return 1
  _self_normalize_copy_permissions "$dst"
}

_self_copy_if_present_with_progress() {
  local src="$1" dst="$2" label="$3"
  [[ -e "$src" || -L "$src" ]] || return 0
  _self_safe_rm_path "$dst" || return 1
  cp -R "$src" "$dst" &
  _wait_with_progress "$label" "$!" || return 1
  _self_normalize_copy_permissions "$dst"
}

_self_backup_current_install() {
  local backup_dir="$1" bin_entry="$HOME/.cac/bin/cac" docker_dir="$HOME/.cac/docker" source_dir="$HOME/.cac/source"
  local source_docker_abs="" docker_abs="" in_place=0 item
  mkdir -p "$backup_dir"
  _self_copy_if_present "$bin_entry" "${backup_dir}/cac-entry"

  [[ -d "${source_dir}/docker" ]] && source_docker_abs="$(cd "${source_dir}/docker" && pwd -P)"
  [[ -e "$docker_dir" ]] && docker_abs="$(cd "$docker_dir" 2>/dev/null && pwd -P || true)"
  [[ -n "$source_docker_abs" && "$docker_abs" == "$source_docker_abs" ]] && in_place=1

  if [[ -d "$source_dir" ]]; then
    if [[ "$in_place" -eq 1 ]]; then
      mkdir -p "${backup_dir}/source"
      rsync -a \
        --exclude 'docker/data/' \
        --exclude 'docker/.env' \
        --exclude 'docker/mounts.json' \
        --exclude 'docker/docker-compose.mounts.yml' \
        "${source_dir}/" "${backup_dir}/source/" &
      _wait_with_progress "Backing up source tree" "$!"
      printf '1\n' > "${backup_dir}/docker-in-place"
    else
      _self_copy_if_present_with_progress "$source_dir" "${backup_dir}/source" "Backing up source tree"
    fi
  fi

  if [[ -L "$docker_dir" ]]; then
    readlink "$docker_dir" > "${backup_dir}/docker-link-target" 2>/dev/null || true
    if [[ "$in_place" -ne 1 ]]; then
      mkdir -p "${backup_dir}/docker-state"
      for item in .env data mounts.json docker-compose.mounts.yml; do
        _self_copy_if_present "${docker_dir}/${item}" "${backup_dir}/docker-state/${item}"
      done
    fi
  elif [[ -e "$docker_dir" && "$in_place" -ne 1 ]]; then
    _self_copy_if_present_with_progress "$docker_dir" "${backup_dir}/docker-dir" "Backing up Docker resources"
  fi
}

_self_restore_install_backup() {
  local backup_dir="$1" bin_entry="$HOME/.cac/bin/cac" docker_dir="$HOME/.cac/docker" source_dir="$HOME/.cac/source"
  local item

  mkdir -p "$HOME/.cac/bin"
  _self_safe_rm_path "$bin_entry" || true
  if [[ -e "${backup_dir}/cac-entry" || -L "${backup_dir}/cac-entry" ]]; then
    cp -R "${backup_dir}/cac-entry" "$bin_entry"
    _self_normalize_copy_permissions "$bin_entry"
  fi

  if [[ -f "${backup_dir}/docker-in-place" && -d "${backup_dir}/source" ]]; then
    mkdir -p "$source_dir"
    rsync -a --delete \
      --exclude 'docker/data/' \
      --exclude 'docker/.env' \
      --exclude 'docker/mounts.json' \
      --exclude 'docker/docker-compose.mounts.yml' \
      "${backup_dir}/source/" "${source_dir}/"
    if [[ -f "${backup_dir}/docker-link-target" ]]; then
      local target
      target="$(cat "${backup_dir}/docker-link-target")"
      [[ -n "$target" ]] && ln -sfn "$target" "$docker_dir"
    fi
    return 0
  fi

  _self_safe_rm_path "$source_dir" || true
  if [[ -e "${backup_dir}/source" ]]; then
    mkdir -p "$(dirname "$source_dir")"
    cp -R "${backup_dir}/source" "$source_dir"
    _self_normalize_copy_permissions "$source_dir"
  fi

  _self_safe_rm_path "$docker_dir" || true
  if [[ -f "${backup_dir}/docker-link-target" ]]; then
    local target
    target="$(cat "${backup_dir}/docker-link-target")"
    [[ -n "$target" ]] && ln -s "$target" "$docker_dir"
    if [[ -e "$docker_dir" && -d "${backup_dir}/docker-state" ]]; then
      for item in .env data mounts.json docker-compose.mounts.yml; do
        _self_copy_if_present "${backup_dir}/docker-state/${item}" "${docker_dir}/${item}"
      done
    fi
  elif [[ -e "${backup_dir}/docker-dir" ]]; then
    mkdir -p "$(dirname "$docker_dir")"
    cp -R "${backup_dir}/docker-dir" "$docker_dir"
    _self_normalize_copy_permissions "$docker_dir"
  fi
}

_self_find_install_dir() {
  local source="$1" tmp_dir="$2" candidate=""
  if [[ -d "$source" ]]; then
    if [[ -f "${source}/install.sh" ]]; then
      (cd "$source" && pwd -P)
      return 0
    fi
    candidate="$(find "$source" -maxdepth 2 -type f -name install.sh 2>/dev/null | head -n1)"
    [[ -n "$candidate" ]] || return 1
    (cd "$(dirname "$candidate")" && pwd -P)
    return 0
  fi

  if [[ -f "$source" && "$source" == *.zip ]]; then
    command -v unzip >/dev/null 2>&1 || _die "unzip is required to upgrade from a zip archive"
    echo "Unpacking release archive ..." >&2
    unzip -q "$source" -d "$tmp_dir" &
    _wait_with_progress "Unpacking release archive" "$!" || return 1
    candidate="$(find "$tmp_dir" -maxdepth 2 -type f -name install.sh 2>/dev/null | head -n1)"
    [[ -n "$candidate" ]] || return 1
    (cd "$(dirname "$candidate")" && pwd -P)
    return 0
  fi
  return 1
}

_self_validate_upgraded_install() {
  local bin_entry="$HOME/.cac/bin/cac" docker_dir="$HOME/.cac/docker"
  [[ -x "$bin_entry" ]] || return 1
  "$bin_entry" --help >/dev/null || return 1
  if [[ -f "${docker_dir}/docker-compose.yml" ]]; then
    "$bin_entry" docker help >/dev/null || return 1
  fi
}

_self_validate_preserved_state() {
  local backup_dir="$1" docker_dir="$HOME/.cac/docker" item
  for item in .env data mounts.json docker-compose.mounts.yml; do
    [[ ! -e "${backup_dir}/docker-state/${item}" && ! -e "${backup_dir}/docker-dir/${item}" ]] || [[ -e "${docker_dir}/${item}" ]] || return 1
  done
}

_self_curl_github() {
  local url="$1" output="$2" accept="${3:-application/vnd.github+json}" token="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
  local -a args=(-fsSL -H "Accept: ${accept}" -H "X-GitHub-Api-Version: 2022-11-28")
  if [[ -z "$token" ]] && command -v gh >/dev/null 2>&1; then
    token="$(gh auth token 2>/dev/null || true)"
  fi
  [[ -n "$token" ]] && args+=(-H "Authorization: Bearer ${token}")
  if [[ -n "$output" ]]; then
    curl "${args[@]}" -o "$output" "$url"
  else
    curl "${args[@]}" "$url"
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

assets = data.get("assets") or []
zip_assets = [
    item for item in assets
    if re.match(r"^cac-docker-claude-source-.+\.zip$", str(item.get("name", "")))
]
if not zip_assets:
    raise SystemExit("stable release has no cac-docker-claude source zip asset")

zip_asset = sorted(zip_assets, key=lambda item: str(item.get("name", "")))[-1]
expected_sha_name = str(zip_asset.get("name", ""))[:-4] + ".sha256"
sha_asset = next((item for item in assets if item.get("name") == expected_sha_name), None)

print(data.get("tag_name") or "")
print(zip_asset.get("name") or "")
print(zip_asset.get("url") or zip_asset.get("browser_download_url") or "")
print(sha_asset.get("name") if sha_asset else "")
print((sha_asset.get("url") or sha_asset.get("browser_download_url") or "") if sha_asset else "")
PY
}

_self_download_latest_stable_release() {
  local repo="${1:-$_SELF_STABLE_REPO}" tmp_dir="$2" force="${3:-0}"
  local release_json="$tmp_dir/release.json" info_file="$tmp_dir/stable-asset-info"
  local tag zip_name zip_url sha_name sha_url zip_path sha_path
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
  [[ -n "$tag" && -n "$zip_name" && -n "$zip_url" ]] || _die "stable release metadata is incomplete"

  if [[ "$force" != "1" ]] && [[ "$(_normalize_release_version "$tag")" == "$(_normalize_release_version "$CAC_VERSION")" ]]; then
    echo "  Latest stable: $(_green "$tag")" >&2
    echo "  Current version: $(_green "v${CAC_VERSION}")" >&2
    echo "$(_green_bold "Already up to date") $(_dim "no installation needed")" >&2
    printf '%s\n' "__CAC_ALREADY_CURRENT__"
    return 0
  fi

  zip_path="$tmp_dir/$zip_name"
  echo "  Stable release: $(_cyan "$tag")" >&2
  echo "  Downloading: $zip_name" >&2
  _self_curl_github "$zip_url" "$zip_path" "application/octet-stream" &
  _wait_with_progress "Downloading $zip_name" "$!" || _die "failed to download $zip_name"

  if [[ -n "$sha_name" && -n "$sha_url" ]]; then
    sha_path="$tmp_dir/$sha_name"
    _self_curl_github "$sha_url" "$sha_path" "application/octet-stream" &
    _wait_with_progress "Downloading $sha_name" "$!" || _die "failed to download $sha_name"
    _verify_sha256_file "$tmp_dir" "$sha_name" || _die "checksum verification failed for $zip_name"
    echo "  Checksum: $(_green "OK")" >&2
  else
    echo "$(_yellow "warning:") stable release has no .sha256 asset; skipping checksum verification" >&2
  fi

  printf '%s\n' "$zip_path"
}

_self_cmd_upgrade() {
  local source="" tmp_dir="" backup_dir="" install_dir="" elapsed cleanup_package=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --cleanup-package) cleanup_package=1; shift ;;
      *) source="$1"; shift ;;
    esac
  done
  [[ -n "$source" ]] || _die "missing release path"

  source="$(python3 - "$source" <<'PY'
import os, sys
print(os.path.realpath(os.path.expanduser(sys.argv[1])))
PY
)"
  [[ -e "$source" ]] || _die "release path not found: $source"

  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-upgrade.XXXXXX")"
  backup_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-upgrade-backup.XXXXXX")"
  install_dir="$(_self_find_install_dir "$source" "$tmp_dir")" || {
    _self_safe_rm_path "$tmp_dir" || true
    _self_cleanup_state_dir "$backup_dir"
    printf '%b\n' "$(_red "error:") could not find install.sh in release path: $source" >&2
    return 1
  }

  echo "Upgrading cac from $(_cyan "$install_dir") ..."
  _timer_start
  _self_backup_current_install "$backup_dir"

  if (cd "$install_dir" && bash install.sh --yes) \
    && _self_validate_upgraded_install \
    && _self_validate_preserved_state "$backup_dir"; then
    _self_safe_rm_path "$tmp_dir" || true
    _self_cleanup_state_dir "$backup_dir"
    elapsed=$(_timer_elapsed)
    echo "$(_green_bold "Upgraded") cac $(_dim "in $elapsed")"
    if [[ "$cleanup_package" -eq 1 && -f "$source" ]]; then
      rm -f "$source"
      echo "$(_dim "Removed installer package: $source")"
    fi
    echo "$(_dim "Source is installed under ~/.cac/source and Docker resources are available via ~/.cac/docker.")"
    return 0
  fi

  echo "$(_yellow "warning:") upgrade failed; rolling back previous install" >&2
  _self_restore_install_backup "$backup_dir"
  _self_safe_rm_path "$tmp_dir" || true
  _self_cleanup_state_dir "$backup_dir"
  printf '%b\n' "$(_red "error:") upgrade failed and previous install was restored" >&2
  return 1
}

_self_cmd_update_stable() {
  local repo="${1:-$_SELF_STABLE_REPO}" force="${2:-0}" tmp_dir="" zip_path="" rc=0
  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-stable-update.XXXXXX")"
  echo "Updating cac Docker install to latest stable release ..."
  if ! zip_path="$(_self_download_latest_stable_release "$repo" "$tmp_dir" "$force")"; then
    _self_safe_rm_path "$tmp_dir" || true
    return 1
  fi
  if [[ "$zip_path" == "__CAC_ALREADY_CURRENT__" ]]; then
    _self_safe_rm_path "$tmp_dir" || true
    return 0
  fi
  _self_cmd_upgrade --cleanup-package "$zip_path" || rc=$?
  _self_safe_rm_path "$tmp_dir" || true
  return "$rc"
}

_self_lan_run_git() {
  local repo_url="$1"
  shift
  if [[ -n "${GITEA_TOKEN:-}" && ( "$repo_url" == http://* || "$repo_url" == https://* ) ]]; then
    git -c "http.extraHeader=Authorization: token ${GITEA_TOKEN}" "$@"
  else
    git "$@"
  fi
}

_self_lan_archive_urls() {
  local base_url="$1" ref="$2"
  python3 - "$base_url" "$ref" "${GITEA_TOKEN:-}" <<'PY'
import sys
from urllib.parse import quote, urlsplit

raw_url, ref, token = sys.argv[1:4]
parts = urlsplit(raw_url.rstrip("/"))
path = parts.path.strip("/")
if path.endswith(".git"):
    path = path[:-4]
origin = f"{parts.scheme}://{parts.netloc}"
encoded_ref = quote(ref, safe="/")
web_url = f"{origin}/{path}/archive/{encoded_ref}.tar.gz"
api_url = f"{origin}/api/v1/repos/{path}/archive/{encoded_ref}.tar.gz"

if token:
    print(api_url)
    print(web_url)
else:
    print(web_url)
    print(api_url)
PY
}

_self_lan_fetch_http_archive() {
  local base_url="$1" ref="$2" unpack_dir="$3" archive_path="$4"
  local url install_file
  command -v curl >/dev/null 2>&1 || return 1

  while IFS= read -r url; do
    [[ -n "$url" ]] || continue
    rm -rf "$unpack_dir" "$archive_path"
    mkdir -p "$unpack_dir"
    if [[ -n "${GITEA_TOKEN:-}" ]]; then
      curl -fsSL --connect-timeout 3 --max-time 60 \
        -H "Authorization: token ${GITEA_TOKEN}" \
        -o "$archive_path" "$url" 2>/dev/null || continue
    else
      curl -fsSL --connect-timeout 3 --max-time 60 \
        -o "$archive_path" "$url" 2>/dev/null || continue
    fi
    if tar -xzf "$archive_path" -C "$unpack_dir" 2>/dev/null; then
      install_file="$(find "$unpack_dir" -maxdepth 3 -type f -name install.sh -print -quit 2>/dev/null || true)"
      if [[ -n "$install_file" ]]; then
        (cd "$(dirname "$install_file")" && pwd -P)
        return 0
      fi
    fi
  done < <(_self_lan_archive_urls "$base_url" "$ref")

  rm -rf "$unpack_dir" "$archive_path"
  return 1
}

_self_lan_fetch_git_archive() {
  local repo_url="$1" ref="$2" src_dir="$3"
  command -v git >/dev/null 2>&1 || return 1
  rm -rf "$src_dir"
  mkdir -p "$src_dir"
  if git archive --remote="$repo_url" "$ref" | tar -x -C "$src_dir" && [[ -f "${src_dir}/install.sh" ]]; then
    printf '%s\n' "$src_dir"
    return 0
  fi
  rm -rf "$src_dir"
  return 1
}

_self_lan_fetch_git_clone() {
  local repo_url="$1" ref="$2" src_dir="$3"
  command -v git >/dev/null 2>&1 || { echo "$(_red "error:") git is required to fetch $repo_url" >&2; return 1; }
  rm -rf "$src_dir"
  mkdir -p "$(dirname "$src_dir")"
  if _self_lan_run_git "$repo_url" clone --depth 1 --branch "$ref" "$repo_url" "$src_dir" 2>/dev/null; then
    printf '%s\n' "$src_dir"
    return 0
  fi
  rm -rf "$src_dir"
  mkdir -p "$src_dir"
  git -C "$src_dir" init -q || return 1
  git -C "$src_dir" remote add origin "$repo_url" || return 1
  if _self_lan_run_git "$repo_url" -C "$src_dir" fetch --depth 1 origin "$ref" 2>/dev/null; then
    git -C "$src_dir" checkout -q FETCH_HEAD || return 1
    printf '%s\n' "$src_dir"
    return 0
  fi
  rm -rf "$src_dir"
  _self_lan_run_git "$repo_url" clone "$repo_url" "$src_dir" || return 1
  git -C "$src_dir" checkout -q "$ref" || return 1
  printf '%s\n' "$src_dir"
}

_self_fetch_lan_source() {
  local repo="${1:-}" ref="${2:-main}" tmp_dir="$3"
  local src_dir="$tmp_dir/src" archive_path="$tmp_dir/source.tar.gz" resolved=""

  if [[ -z "$repo" ]]; then
    echo "  LAN HTTP source: $(_cyan "${_SELF_LAN_HTTP_URL}") ($(_cyan "$ref"))" >&2
    if resolved="$(_self_lan_fetch_http_archive "$_SELF_LAN_HTTP_URL" "$ref" "$src_dir" "$archive_path")"; then
      printf '%s\n' "$resolved"
      return 0
    fi
    echo "  HTTP archive unavailable; falling back to SSH: $(_cyan "${_SELF_LAN_SSH_REPO}")" >&2
    if resolved="$(_self_lan_fetch_git_archive "$_SELF_LAN_SSH_REPO" "$ref" "$src_dir")"; then
      printf '%s\n' "$resolved"
      return 0
    fi
    resolved="$(_self_lan_fetch_git_clone "$_SELF_LAN_SSH_REPO" "$ref" "$src_dir")" || return 1
    printf '%s\n' "$resolved"
    return 0
  fi

  echo "  LAN source: $(_cyan "$repo") ($(_cyan "$ref"))" >&2
  case "$repo" in
    http://*|https://*)
      if resolved="$(_self_lan_fetch_http_archive "$repo" "$ref" "$src_dir" "$archive_path")"; then
        printf '%s\n' "$resolved"
        return 0
      fi
      resolved="$(_self_lan_fetch_git_clone "$repo" "$ref" "$src_dir")" || return 1
      ;;
    *)
      if ! resolved="$(_self_lan_fetch_git_archive "$repo" "$ref" "$src_dir")"; then
        resolved="$(_self_lan_fetch_git_clone "$repo" "$ref" "$src_dir")" || return 1
      fi
      ;;
  esac
  printf '%s\n' "$resolved"
}

_self_cmd_update_lan() {
  local repo="${1:-${CAC_LAN_REPO:-}}" ref="${2:-${CAC_LAN_REF:-main}}" force="${3:-0}"
  local tmp_dir="" src_dir="" rc=0
  if [[ "$force" != "1" && "$ref" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; then
    if [[ "$(_normalize_release_version "$ref")" == "$(_normalize_release_version "$CAC_VERSION")" ]]; then
      echo "  Target ref: $(_green "$ref")" >&2
      echo "  Current version: $(_green "v${CAC_VERSION}")" >&2
      echo "$(_green_bold "Already up to date") $(_dim "use --force to reinstall")" >&2
      return 0
    fi
  fi

  tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/cac-lan-update.XXXXXX")"
  echo "Updating cac Docker install from internal Gitea ..."
  if ! src_dir="$(_self_fetch_lan_source "$repo" "$ref" "$tmp_dir")"; then
    _self_safe_rm_path "$tmp_dir" || true
    printf '%b\n' "$(_red "error:") failed to fetch LAN update (${ref})" >&2
    return 1
  fi
  _self_cmd_upgrade "$src_dir" || rc=$?
  _self_safe_rm_path "$tmp_dir" || true
  return "$rc"
}
