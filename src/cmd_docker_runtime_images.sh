# ── cac docker runtime — image refs, platform cache, local build & pinned pull ──
# shellcheck disable=SC2154  # globals are defined across sibling src/cmd_docker_*.sh modules

_dk_ro_platform_key=""
_dk_ro_platform_val=""
# shellcheck disable=SC2034  # shared with cmd_docker_runtime_compose.sh
_dk_ro_compose_ver_val=""
_dk_ro_img_refs=()
_dk_ro_img_ids=()
_dk_ro_img_plats=()
_dk_img_cache_idx=-1

_dk_effective_image_registry() {
  local reg=""
  if [[ -n "${CAC_IMAGE_REGISTRY:-}" ]] && { ! declare -F _dk_env_is_loaded >/dev/null 2>&1 || ! _dk_env_is_loaded CAC_IMAGE_REGISTRY; }; then
    reg="$CAC_IMAGE_REGISTRY"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    reg="$(_dk_read_env CAC_IMAGE_REGISTRY 2>/dev/null || true)"
  fi
  reg="${reg:-${_CAC_DEFAULT_IMAGE_REGISTRY:-ghcr.io/zmk112}}"
  printf '%s\n' "${reg%/}"
}

_dk_effective_image_tag() {
  local tag=""
  if { [[ "${_CAC_CALLER_SET_IMAGE_TAG:-0}" == "1" ]] && [[ -n "${CAC_DOCKER_IMAGE_TAG:-}" ]]; } ||
     { [[ -n "${CAC_DOCKER_IMAGE_TAG:-}" ]] && [[ "$CAC_DOCKER_IMAGE_TAG" != "v${CAC_VERSION}" ]]; }; then
    tag="$CAC_DOCKER_IMAGE_TAG"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    tag="$(_dk_read_env CAC_DOCKER_IMAGE_TAG 2>/dev/null || true)"
  fi
  printf '%s\n' "${tag:-${CAC_DOCKER_IMAGE_TAG:-v${CAC_VERSION}}}"
}

_dk_image_registry_is_ephemeral_override() {
  [[ -n "${CAC_IMAGE_REGISTRY:-}" ]] || return 1
  if declare -F _dk_env_is_loaded >/dev/null 2>&1 && _dk_env_is_loaded CAC_IMAGE_REGISTRY; then
    return 1
  fi
  if [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    local saved_reg=""
    saved_reg="$(_dk_read_env CAC_IMAGE_REGISTRY 2>/dev/null || true)"
    [[ "${saved_reg%/}" == "${CAC_IMAGE_REGISTRY%/}" ]] && return 1
  fi
  return 0
}

_dk_image_tag_is_ephemeral_override() {
  [[ -n "${CAC_DOCKER_IMAGE_TAG:-}" ]] || return 1
  if declare -F _dk_env_is_loaded >/dev/null 2>&1 && _dk_env_is_loaded CAC_DOCKER_IMAGE_TAG; then
    return 1
  fi
  if [[ "${_CAC_CALLER_SET_IMAGE_TAG:-0}" == "1" ]]; then
    return 0
  fi
  if [[ "$CAC_DOCKER_IMAGE_TAG" == "v${CAC_VERSION}" ]]; then
    return 1
  fi
  if [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    local saved_tag=""
    saved_tag="$(_dk_read_env CAC_DOCKER_IMAGE_TAG 2>/dev/null || true)"
    [[ -n "$saved_tag" && "$saved_tag" == "$CAC_DOCKER_IMAGE_TAG" ]] && return 1
  fi
  return 0
}

_dk_is_managed_image_ref() {
  local image="$1" repo="" name="" prefix="" saved_reg=""
  [[ -n "$image" && "$image" != *@* ]] || return 1
  repo="${image%:*}"
  [[ "$repo" != "$image" ]] || return 1
  name="${repo##*/}"
  case "$name" in
    cac-docker-claude|cac-docker-claude-net|cac-docker-claude-cpp|cac-docker-claude-dind|cac-docker-claude-dind-rootless|cac-docker|claude-docker|claude-docker-net) ;;
    *) return 1 ;;
  esac
  prefix="${repo%/*}"
  case "$prefix" in
    ghcr.io/zmk112|ghcr.io/ZMK112|ghcr.io/nmhjklnm) return 0 ;;
  esac
  if [[ "$repo" == "${CAC_DOCKER_IMAGE_REPO:-}" || "$repo" == "${CAC_NET_IMAGE_REPO:-}" || "$repo" == "${CAC_CPP_IMAGE_REPO:-}" || "$repo" == "${CAC_DIND_IMAGE_REPO:-}" || "$repo" == "${CAC_DIND_ROOTLESS_IMAGE_REPO:-}" ]]; then
    return 0
  fi
  if [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    saved_reg="$(_dk_read_env CAC_IMAGE_REGISTRY 2>/dev/null || true)"
    saved_reg="${saved_reg%/}"
    [[ -n "$saved_reg" && "$prefix" == "$saved_reg" ]] && return 0
  fi
  return 1
}

_dk_default_image_ref() {
  local reg="" tag=""
  reg="$(_dk_effective_image_registry)"
  tag="$(_dk_effective_image_tag)"
  if [[ "$reg" != "${_CAC_DEFAULT_IMAGE_REGISTRY:-ghcr.io/zmk112}" ]]; then
    printf '%s/cac-docker-claude:%s\n' "$reg" "$tag"
  else
    printf '%s:%s\n' "${CAC_DOCKER_IMAGE_REPO}" "$tag"
  fi
}

_dk_default_net_image_ref() {
  local reg="" tag=""
  reg="$(_dk_effective_image_registry)"
  tag="$(_dk_effective_image_tag)"
  if [[ "$reg" != "${_CAC_DEFAULT_IMAGE_REGISTRY:-ghcr.io/zmk112}" ]]; then
    printf '%s/cac-docker-claude-net:%s\n' "$reg" "$tag"
  else
    printf '%s:%s\n' "${CAC_NET_IMAGE_REPO}" "$tag"
  fi
}

_dk_is_legacy_default_image_ref() {
  local image="$1" default_ref default_repo eff_tag="" saved_reg=""
  default_ref="$(_dk_default_image_ref)"
  default_repo="${default_ref%:*}"
  [[ -n "$image" && "$image" != "$default_ref" ]] || return 1
  if [[ "$image" == "${default_repo}:v0."* ]]; then
    return 0
  fi
  eff_tag="$(_dk_effective_image_tag)"
  if [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    saved_reg="$(_dk_read_env CAC_IMAGE_REGISTRY 2>/dev/null || true)"
    saved_reg="${saved_reg%/}"
  fi
  if _dk_image_registry_is_ephemeral_override; then
    if [[ "$image" == "ghcr.io/zmk112/cac-docker-claude:${eff_tag}" || "$image" == "ghcr.io/ZMK112/cac-docker-claude:${eff_tag}" || ( -n "$saved_reg" && "$image" == "${saved_reg}/cac-docker-claude:${eff_tag}" ) ]]; then
      return 1
    fi
  fi
  if [[ -n "$saved_reg" && "$image" == "${saved_reg}/cac-docker-claude:v0."* ]]; then
    return 0
  fi
  case "$image" in
    ghcr.io/nmhjklnm/cac-docker:v1.4.4-zmk.*|ghcr.io/ZMK112/cac-docker:v1.4.4-zmk.*|ghcr.io/zmk112/cac-docker:v1.4.4-zmk.*|ghcr.io/ZMK112/cac-docker-claude:v0.*|ghcr.io/zmk112/cac-docker-claude:v0.*|ghcr.io/ZMK112/claude-docker:v0.*|ghcr.io/zmk112/claude-docker:v0.*)
      return 0
      ;;
  esac
  return 1
}

_dk_is_legacy_default_net_image_ref() {
  local image="$1" default_ref default_repo eff_tag="" saved_reg=""
  default_ref="$(_dk_default_net_image_ref)"
  default_repo="${default_ref%:*}"
  [[ -n "$image" && "$image" != "$default_ref" ]] || return 1
  if [[ "$image" == "${default_repo}:v0."* ]]; then
    return 0
  fi
  eff_tag="$(_dk_effective_image_tag)"
  if [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    saved_reg="$(_dk_read_env CAC_IMAGE_REGISTRY 2>/dev/null || true)"
    saved_reg="${saved_reg%/}"
  fi
  if _dk_image_registry_is_ephemeral_override; then
    if [[ "$image" == "ghcr.io/zmk112/cac-docker-claude-net:${eff_tag}" || "$image" == "ghcr.io/ZMK112/cac-docker-claude-net:${eff_tag}" || ( -n "$saved_reg" && "$image" == "${saved_reg}/cac-docker-claude-net:${eff_tag}" ) ]]; then
      return 1
    fi
  fi
  if [[ -n "$saved_reg" && "$image" == "${saved_reg}/cac-docker-claude-net:v0."* ]]; then
    return 0
  fi
  case "$image" in
    ghcr.io/ZMK112/claude-docker-net:v0.*|ghcr.io/zmk112/claude-docker-net:v0.*|ghcr.io/ZMK112/cac-docker-claude-net:v0.*|ghcr.io/zmk112/cac-docker-claude-net:v0.*)
      return 0
      ;;
  esac
  return 1
}

_dk_is_legacy_default_dind_image_ref() {
  local image="$1" mode="${2:-privileged}" default_ref="" default_repo="" eff_tag="" saved_reg="" img_name=""
  if declare -F _dk_default_dind_image_ref >/dev/null 2>&1; then
    default_ref="$(_dk_default_dind_image_ref "$mode" 2>/dev/null || true)"
  else
    local reg="" tag=""
    reg="$(_dk_effective_image_registry)"
    tag="$(_dk_effective_image_tag)"
    if [[ "$mode" == "rootless" ]]; then
      default_ref="${reg}/cac-docker-claude-dind-rootless:${tag}"
    else
      default_ref="${reg}/cac-docker-claude-dind:${tag}"
    fi
  fi
  default_repo="${default_ref%:*}"
  [[ -n "$image" && "$image" != "$default_ref" ]] || return 1
  if [[ "$image" == "${default_repo}:v0."* ]]; then
    return 0
  fi
  eff_tag="$(_dk_effective_image_tag)"
  if [[ "$mode" == "rootless" ]]; then
    img_name="cac-docker-claude-dind-rootless"
  else
    img_name="cac-docker-claude-dind"
  fi
  if [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    saved_reg="$(_dk_read_env CAC_IMAGE_REGISTRY 2>/dev/null || true)"
    saved_reg="${saved_reg%/}"
  fi
  if _dk_image_registry_is_ephemeral_override; then
    if [[ "$image" == "ghcr.io/zmk112/${img_name}:${eff_tag}" || "$image" == "ghcr.io/ZMK112/${img_name}:${eff_tag}" || ( -n "$saved_reg" && "$image" == "${saved_reg}/${img_name}:${eff_tag}" ) ]]; then
      return 1
    fi
  fi
  if [[ -n "$saved_reg" && "$image" == "${saved_reg}/${img_name}:v0."* ]]; then
    return 0
  fi
  case "$mode:$image" in
    privileged:ghcr.io/ZMK112/cac-docker-claude-dind:v0.*|privileged:ghcr.io/zmk112/cac-docker-claude-dind:v0.*|rootless:ghcr.io/ZMK112/cac-docker-claude-dind-rootless:v0.*|rootless:ghcr.io/zmk112/cac-docker-claude-dind-rootless:v0.*)
      return 0
      ;;
  esac
  return 1
}

_dk_is_legacy_default_cpp_image_ref() {
  local image="$1" default_ref="" default_repo="" eff_tag="" saved_reg=""
  if declare -F _dk_default_cpp_image_ref >/dev/null 2>&1; then
    default_ref="$(_dk_default_cpp_image_ref 2>/dev/null || true)"
  else
    local reg="" tag=""
    reg="$(_dk_effective_image_registry)"
    tag="$(_dk_effective_image_tag)"
    default_ref="${reg}/cac-docker-claude-cpp:${tag}"
  fi
  default_repo="${default_ref%:*}"
  [[ -n "$image" && "$image" != "$default_ref" ]] || return 1
  if [[ "$image" == "${default_repo}:v0."* ]]; then
    return 0
  fi
  eff_tag="$(_dk_effective_image_tag)"
  if [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    saved_reg="$(_dk_read_env CAC_IMAGE_REGISTRY 2>/dev/null || true)"
    saved_reg="${saved_reg%/}"
  fi
  if _dk_image_registry_is_ephemeral_override; then
    if [[ "$image" == "ghcr.io/zmk112/cac-docker-claude-cpp:${eff_tag}" || "$image" == "ghcr.io/ZMK112/cac-docker-claude-cpp:${eff_tag}" || ( -n "$saved_reg" && "$image" == "${saved_reg}/cac-docker-claude-cpp:${eff_tag}" ) ]]; then
      return 1
    fi
  fi
  if [[ -n "$saved_reg" && "$image" == "${saved_reg}/cac-docker-claude-cpp:v0."* ]]; then
    return 0
  fi
  case "$image" in
    ghcr.io/ZMK112/cac-docker-claude-cpp:v0.*|ghcr.io/zmk112/cac-docker-claude-cpp:v0.*)
      return 0
      ;;
  esac
  return 1
}

_dk_is_pinned_image_ref() {
  local image="$1" tail tag
  [[ -n "$image" ]] || return 1
  [[ "$image" == *@sha256:* ]] && return 0
  tail="${image##*/}"
  [[ "$tail" == *:* ]] || return 1
  tag="${tail##*:}"
  [[ -n "$tag" && "$tag" != "latest" ]]
}

_dk_apply_ephemeral_image_override() {
  local saved="$1" default_ref="$2"
  if _dk_is_managed_image_ref "$saved"; then
    if _dk_image_tag_is_ephemeral_override; then
      printf '%s\n' "$default_ref"
      return 0
    elif _dk_image_registry_is_ephemeral_override; then
      if _dk_is_legacy_default_image_ref "$saved" ||
         _dk_is_legacy_default_net_image_ref "$saved" ||
         _dk_is_legacy_default_cpp_image_ref "$saved" ||
         _dk_is_legacy_default_dind_image_ref "$saved" privileged ||
         _dk_is_legacy_default_dind_image_ref "$saved" rootless; then
        printf '%s\n' "$default_ref"
        return 0
      fi
      local saved_tag="${saved##*:}" default_repo="${default_ref%:*}"
      printf '%s:%s\n' "$default_repo" "$saved_tag"
      return 0
    fi
  fi
  printf '%s\n' "$saved"
}

_dk_caller_set_env_var() {
  local key="$1"
  [[ -n "${!key:-}" ]] || return 1
  if declare -F _dk_env_is_loaded >/dev/null 2>&1 && _dk_env_is_loaded "$key"; then
    return 1
  fi
  return 0
}

_dk_resolve_service_image_ref() {
  local env_key="$1" default_ref="$2" saved=""
  if _dk_caller_set_env_var "$env_key"; then
    printf '%s\n' "${!env_key}"
    return 0
  fi
  if [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    saved="$(_dk_read_env "$env_key" 2>/dev/null || true)"
    if [[ -n "$saved" ]]; then
      _dk_apply_ephemeral_image_override "$saved" "$default_ref"
      return 0
    fi
  fi
  printf '%s\n' "$default_ref"
}

_dk_resolved_base_image_ref() {
  _dk_resolve_service_image_ref CAC_DOCKER_IMAGE "$(_dk_default_image_ref)"
}

_dk_resolved_net_image_ref() {
  _dk_resolve_service_image_ref CAC_NET_IMAGE "$(_dk_default_net_image_ref)"
}

_dk_resolved_cpp_image_ref() {
  local default_ref="" reg="" tag=""
  if declare -F _dk_default_cpp_image_ref >/dev/null 2>&1; then
    default_ref="$(_dk_default_cpp_image_ref)"
  else
    reg="$(_dk_effective_image_registry)"
    tag="$(_dk_effective_image_tag)"
    if [[ "$reg" != "${_CAC_DEFAULT_IMAGE_REGISTRY:-ghcr.io/zmk112}" ]]; then
      default_ref="${reg}/cac-docker-claude-cpp:${tag}"
    else
      default_ref="${CAC_CPP_IMAGE_REPO}:${tag}"
    fi
  fi
  _dk_resolve_service_image_ref CAC_CPP_IMAGE "$default_ref"
}

# shellcheck disable=SC2120  # optional mode arg passed by sibling modules (cmd_docker_runtime_compose.sh, cmd_docker_dind.sh)
_dk_resolved_dind_image_ref() {
  local mode="${1:-}" env_key="" default_ref="" reg="" tag=""
  if [[ -z "$mode" ]]; then
    if declare -F _dk_dind_mode >/dev/null 2>&1; then
      mode="$(_dk_dind_mode)" || return 1
    else
      mode="privileged"
    fi
  fi
  if [[ "$mode" == "rootless" ]]; then
    env_key="CAC_DIND_ROOTLESS_IMAGE"
  else
    env_key="CAC_DIND_IMAGE"
  fi
  if declare -F _dk_default_dind_image_ref >/dev/null 2>&1; then
    default_ref="$(_dk_default_dind_image_ref "$mode")"
  else
    reg="$(_dk_effective_image_registry)"
    tag="$(_dk_effective_image_tag)"
    if [[ "$mode" == "rootless" ]]; then
      if [[ "$reg" != "${_CAC_DEFAULT_IMAGE_REGISTRY:-ghcr.io/zmk112}" ]]; then
        default_ref="${reg}/cac-docker-claude-dind-rootless:${tag}"
      else
        default_ref="${CAC_DIND_ROOTLESS_IMAGE_REPO}:${tag}"
      fi
    else
      if [[ "$reg" != "${_CAC_DEFAULT_IMAGE_REGISTRY:-ghcr.io/zmk112}" ]]; then
        default_ref="${reg}/cac-docker-claude-dind:${tag}"
      else
        default_ref="${CAC_DIND_IMAGE_REPO}:${tag}"
      fi
    fi
  fi
  _dk_resolve_service_image_ref "$env_key" "$default_ref"
}

_dk_resolve_image_ref() {
  local image explicit="" default_ref=""
  if [[ -n "${CAC_DOCKER_IMAGE:-}" ]] && { ! declare -F _dk_env_is_loaded >/dev/null 2>&1 || ! _dk_env_is_loaded CAC_DOCKER_IMAGE; }; then
    explicit="$CAC_DOCKER_IMAGE"
  fi
  image="${explicit:-$(_dk_read_env CAC_DOCKER_IMAGE)}"
  default_ref="$(_dk_default_image_ref)"
  if [[ -n "$image" ]]; then
    if [[ -z "$explicit" ]]; then
      if _dk_image_registry_is_ephemeral_override || _dk_image_tag_is_ephemeral_override; then
        _dk_apply_ephemeral_image_override "$image" "$default_ref"
        return 0
      fi
      if _dk_is_legacy_default_image_ref "$image"; then
        printf '%s\n' "$default_ref"
        return 0
      fi
    fi
    printf '%s\n' "$image"
  else
    printf '%s\n' "$default_ref"
  fi
}

_dk_pending_main_image=""
_dk_pending_net_image=""

_dk_resolve_effective_images_readonly() {
  local raw_image raw_net_image default_main default_net ephemeral_override=0
  local caller_main=0 caller_net=0
  default_main="$(_dk_default_image_ref)"
  default_net="$(_dk_default_net_image_ref)"
  _dk_pending_main_image=""
  _dk_pending_net_image=""
  if _dk_image_registry_is_ephemeral_override || _dk_image_tag_is_ephemeral_override; then
    ephemeral_override=1
  fi

  if _dk_caller_set_env_var CAC_DOCKER_IMAGE; then
    caller_main=1
    raw_image="$CAC_DOCKER_IMAGE"
  else
    raw_image="$(_dk_read_env CAC_DOCKER_IMAGE)"
    [[ -n "$raw_image" ]] || raw_image="${CAC_DOCKER_IMAGE:-}"
  fi
  if [[ -n "$raw_image" ]]; then
    if [[ "$ephemeral_override" -eq 1 && "$caller_main" -eq 0 ]]; then
      _dk_image="$(_dk_apply_ephemeral_image_override "$raw_image" "$default_main")"
    else
      _dk_image="$raw_image"
      if [[ "$ephemeral_override" -eq 0 && "$caller_main" -eq 0 ]] && _dk_is_legacy_default_image_ref "$raw_image"; then
        _dk_pending_main_image="$default_main"
      fi
    fi
  else
    _dk_image="$default_main"
  fi

  if _dk_caller_set_env_var CAC_NET_IMAGE; then
    caller_net=1
    raw_net_image="$CAC_NET_IMAGE"
  else
    raw_net_image="$(_dk_read_env CAC_NET_IMAGE)"
    [[ -n "$raw_net_image" ]] || raw_net_image="${CAC_NET_IMAGE:-}"
  fi
  if [[ -n "$raw_net_image" ]]; then
    if [[ "$ephemeral_override" -eq 1 && "$caller_net" -eq 0 ]]; then
      _dk_net_image="$(_dk_apply_ephemeral_image_override "$raw_net_image" "$default_net")"
    else
      _dk_net_image="$raw_net_image"
      if [[ "$ephemeral_override" -eq 0 && "$caller_net" -eq 0 ]] && _dk_is_legacy_default_net_image_ref "$raw_net_image"; then
        _dk_pending_net_image="$default_net"
      fi
    fi
  else
    _dk_net_image="$default_net"
  fi
}

_dk_refresh_image_ref() {
  local raw_image raw_net_image raw_dind_image raw_dind_rootless_image raw_cpp_image target_ref=""
  local ephemeral_override=0
  local caller_main=0 caller_net=0 caller_dind=0 caller_dind_rl=0 caller_cpp=0
  local -a migrate_ops=()
  _dk_pending_main_image=""
  _dk_pending_net_image=""

  # Never persist migrated image refs into .env when the caller supplied an ephemeral
  # CAC_IMAGE_REGISTRY or CAC_DOCKER_IMAGE_TAG override via process environment.
  if _dk_image_registry_is_ephemeral_override || _dk_image_tag_is_ephemeral_override; then
    ephemeral_override=1
  fi

  if _dk_caller_set_env_var CAC_DOCKER_IMAGE; then
    caller_main=1
    raw_image="$CAC_DOCKER_IMAGE"
  else
    raw_image="$(_dk_read_env CAC_DOCKER_IMAGE)"
    [[ -n "$raw_image" ]] || raw_image="${CAC_DOCKER_IMAGE:-}"
  fi
  _dk_image="$(_dk_resolve_image_ref)"
  if [[ "$ephemeral_override" -eq 0 && "$caller_main" -eq 0 && -n "$raw_image" && "$raw_image" != "$_dk_image" ]] && _dk_is_legacy_default_image_ref "$raw_image"; then
    _warn "Migrating old default Docker image ref '$raw_image' to '$(_dk_default_image_ref)'"
    migrate_ops+=(set CAC_DOCKER_IMAGE "$_dk_image")
  fi
  if _dk_caller_set_env_var CAC_NET_IMAGE; then
    caller_net=1
    raw_net_image="$CAC_NET_IMAGE"
  else
    raw_net_image="$(_dk_read_env CAC_NET_IMAGE)"
    [[ -n "$raw_net_image" ]] || raw_net_image="${CAC_NET_IMAGE:-}"
  fi
  if [[ "$caller_net" -eq 0 && -n "$raw_net_image" ]]; then
    if [[ "$ephemeral_override" -eq 1 ]]; then
      _dk_net_image="$(_dk_apply_ephemeral_image_override "$raw_net_image" "$(_dk_default_net_image_ref)")"
    elif _dk_is_legacy_default_net_image_ref "$raw_net_image"; then
      _dk_net_image="$(_dk_default_net_image_ref)"
      _warn "Migrating old default gateway image ref '$raw_net_image' to '$_dk_net_image'"
      migrate_ops+=(set CAC_NET_IMAGE "$_dk_net_image")
    else
      _dk_net_image="$raw_net_image"
    fi
  else
    _dk_net_image="${raw_net_image:-$(_dk_default_net_image_ref)}"
  fi
  if _dk_caller_set_env_var CAC_DIND_IMAGE; then
    caller_dind=1
    raw_dind_image="$CAC_DIND_IMAGE"
  else
    raw_dind_image="$(_dk_read_env CAC_DIND_IMAGE)"
    [[ -n "$raw_dind_image" ]] || raw_dind_image="${CAC_DIND_IMAGE:-}"
  fi
  if [[ "$ephemeral_override" -eq 0 && "$caller_dind" -eq 0 && -n "$raw_dind_image" ]] && _dk_is_legacy_default_dind_image_ref "$raw_dind_image" "privileged"; then
    if declare -F _dk_default_dind_image_ref >/dev/null 2>&1; then
      target_ref="$(_dk_default_dind_image_ref privileged)"
    else
      target_ref="$(_dk_effective_image_registry)/cac-docker-claude-dind:$(_dk_effective_image_tag)"
    fi
    _warn "Migrating old default DinD image ref '$raw_dind_image' to '$target_ref'"
    migrate_ops+=(set CAC_DIND_IMAGE "$target_ref")
  fi
  if _dk_caller_set_env_var CAC_DIND_ROOTLESS_IMAGE; then
    caller_dind_rl=1
    raw_dind_rootless_image="$CAC_DIND_ROOTLESS_IMAGE"
  else
    raw_dind_rootless_image="$(_dk_read_env CAC_DIND_ROOTLESS_IMAGE)"
    [[ -n "$raw_dind_rootless_image" ]] || raw_dind_rootless_image="${CAC_DIND_ROOTLESS_IMAGE:-}"
  fi
  if [[ "$ephemeral_override" -eq 0 && "$caller_dind_rl" -eq 0 && -n "$raw_dind_rootless_image" ]] && _dk_is_legacy_default_dind_image_ref "$raw_dind_rootless_image" "rootless"; then
    if declare -F _dk_default_dind_image_ref >/dev/null 2>&1; then
      target_ref="$(_dk_default_dind_image_ref rootless)"
    else
      target_ref="$(_dk_effective_image_registry)/cac-docker-claude-dind-rootless:$(_dk_effective_image_tag)"
    fi
    _warn "Migrating old default rootless DinD image ref '$raw_dind_rootless_image' to '$target_ref'"
    migrate_ops+=(set CAC_DIND_ROOTLESS_IMAGE "$target_ref")
  fi
  if _dk_caller_set_env_var CAC_CPP_IMAGE; then
    caller_cpp=1
    raw_cpp_image="$CAC_CPP_IMAGE"
  else
    raw_cpp_image="$(_dk_read_env CAC_CPP_IMAGE)"
    [[ -n "$raw_cpp_image" ]] || raw_cpp_image="${CAC_CPP_IMAGE:-}"
  fi
  if [[ "$ephemeral_override" -eq 0 && "$caller_cpp" -eq 0 && -n "$raw_cpp_image" ]] && _dk_is_legacy_default_cpp_image_ref "$raw_cpp_image"; then
    if declare -F _dk_default_cpp_image_ref >/dev/null 2>&1; then
      target_ref="$(_dk_default_cpp_image_ref)"
    else
      target_ref="$(_dk_effective_image_registry)/cac-docker-claude-cpp:$(_dk_effective_image_tag)"
    fi
    _warn "Migrating old default C++ image ref '$raw_cpp_image' to '$target_ref'"
    migrate_ops+=(set CAC_CPP_IMAGE "$target_ref")
  fi
  # Remove obsolete dind-client image overrides now that Docker CLI ships inside the base workstation image.
  if _dk_has_env CAC_DIND_CLIENT_IMAGE; then
    migrate_ops+=(del CAC_DIND_CLIENT_IMAGE)
  fi
  if _dk_has_env CAC_CPP_DIND_CLIENT_IMAGE; then
    migrate_ops+=(del CAC_CPP_DIND_CLIENT_IMAGE)
  fi
  if [[ "${#migrate_ops[@]}" -gt 0 ]]; then
    _dk_write_env_batch "${migrate_ops[@]}" || return 1
  fi
}

_dk_assert_pinned_image_ref() {
  local image="$1"
  if ! _dk_is_pinned_image_ref "$image"; then
    _err "Docker image reference must be pinned to an exact tag or digest"
    _err "Rejecting mutable image ref: $image"
    _err "Use ${CAC_DOCKER_IMAGE_REPO}:${CAC_DOCKER_IMAGE_TAG} or ${CAC_DOCKER_IMAGE_REPO}@sha256:<digest>"
    return 1
  fi
}

_dk_ro_cache_reset() {
  _dk_ro_platform_key=""
  _dk_ro_platform_val=""
  _dk_ro_img_refs=()
  _dk_ro_img_ids=()
  _dk_ro_img_plats=()
}

_dk_fn_has_marker() {
  [[ "$(declare -f "$1" 2>/dev/null || true)" == *"$2"* ]]
}

_dk_docker_platform_impl() {
  if [[ -z "${CAC_DOCKER_PLATFORM:-}" && -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    local saved_plat=""
    saved_plat="$(_dk_read_env CAC_DOCKER_PLATFORM 2>/dev/null || true)"
    if [[ -n "$saved_plat" ]]; then
      CAC_DOCKER_PLATFORM="$saved_plat" _cac_docker_platform
      return $?
    fi
  fi
  _cac_docker_platform
}

_dk_docker_platform() {
  _dk_docker_platform_impl
}

_dk_docker_platform_into() {
  local _out_var="$1" _plat="" _key=""
  printf -v "$_out_var" '%s' ""
  if _dk_fn_has_marker _dk_docker_platform "_dk_docker_platform_impl" &&
     _dk_fn_has_marker _cac_uname_s "uname -s" &&
     _dk_fn_has_marker _cac_uname_m "uname -m"; then
    _key="${CAC_DOCKER_PLATFORM:-}|${_dk_env_file:-}|${_dk_env_cache_sig:-}"
    if [[ -n "$_dk_ro_platform_val" && "$_key" == "$_dk_ro_platform_key" ]]; then
      printf -v "$_out_var" '%s' "$_dk_ro_platform_val"
      return 0
    fi
    _plat="$(_dk_docker_platform_impl)" || return 1
    _dk_ro_platform_key="$_key"
    _dk_ro_platform_val="$_plat"
    printf -v "$_out_var" '%s' "$_plat"
    return 0
  fi
  _plat="$(_dk_docker_platform)" || return 1
  printf -v "$_out_var" '%s' "$_plat"
}

_dk_assert_supported_platform() {
  local _plat=""
  _cac_host_os >/dev/null || return 1
  _cac_host_arch >/dev/null || return 1
  _dk_docker_platform_into _plat || return 1
}

_dk_image_meta_cache_find() {
  local ref="$1" i=0 n=${#_dk_ro_img_refs[@]}
  _dk_img_cache_idx=-1
  while (( i < n )); do
    if [[ "${_dk_ro_img_refs[$i]}" == "$ref" ]]; then
      _dk_img_cache_idx="$i"
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}

_dk_image_meta_cache_put() {
  local ref="$1" img_id="$2" img_plat="$3"
  if _dk_image_meta_cache_find "$ref"; then
    _dk_ro_img_ids[_dk_img_cache_idx]="$img_id"
    _dk_ro_img_plats[_dk_img_cache_idx]="$img_plat"
  else
    _dk_ro_img_refs+=("$ref")
    _dk_ro_img_ids+=("$img_id")
    _dk_ro_img_plats+=("$img_plat")
  fi
}

_dk_image_ref_matches_row() {
  local ref="$1" row_id="$2" row_tags="$3" row_digests="$4"
  local norm_ref="$ref" last_seg="${ref##*/}"
  if [[ "$ref" == "$row_id" || "sha256:${ref}" == "$row_id" ]]; then
    return 0
  fi
  if [[ "$ref" == *"@"* ]]; then
    [[ ",${row_digests}," == *",${ref},"* ]] && return 0
    return 1
  fi
  if [[ "$last_seg" != *":"* ]]; then
    norm_ref="${ref}:latest"
  fi
  case ",${row_tags}," in
    *",${ref},"*|*",${norm_ref},"*|*",docker.io/library/${norm_ref},"*|*",library/${norm_ref},"*|*",docker.io/${norm_ref},"*)
      return 0
      ;;
  esac
  # Handle short image IDs (>=12 hex chars) queried directly.
  if [[ "$ref" =~ ^[0-9a-f]{12,64}$ && "$row_id" == "sha256:${ref}"* ]]; then
    return 0
  fi
  return 1
}

_dk_image_meta_prefetch() {
  local ref="" seen="|" raw="" line="" row_id="" row_plat="" row_tags="" row_digests=""
  local -a to_query=()
  # Skip batch prefetch when unit tests override _dk_image_platform or _dk_local_image_matches_platform.
  if ! _dk_fn_has_marker _dk_image_platform "_dk_image_platform_impl"; then
    return 0
  fi
  for ref in "$@"; do
    [[ -n "$ref" ]] || continue
    [[ "$seen" == *"|${ref}|"* ]] && continue
    seen="${seen}${ref}|"
    if ! _dk_image_meta_cache_find "$ref"; then
      to_query+=("$ref")
    fi
  done
  (( ${#to_query[@]} > 0 )) || return 0

  local -a row_ids=() row_plats=() row_tags_arr=() row_digests_arr=()
  raw="$(_dk_host_docker image inspect -f '{{.Id}}|{{.Os}}/{{.Architecture}}|{{range .RepoTags}}{{.}},{{end}}|{{range .RepoDigests}}{{.}},{{end}}' "${to_query[@]}" 2>/dev/null || true)"
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ "$line" == *"|"* ]] || continue
    IFS='|' read -r row_id row_plat row_tags row_digests <<<"$line"
    row_ids+=("$row_id")
    row_plats+=("$row_plat")
    row_tags_arr+=("$row_tags")
    row_digests_arr+=("$row_digests")
  done <<<"$raw"

  local i=0 n_rows=${#row_ids[@]} matched=0 matched_total=0
  local -a unmatched=()
  for ref in "${to_query[@]}"; do
    matched=0
    i=0
    while (( i < n_rows )); do
      if _dk_image_ref_matches_row "$ref" "${row_ids[$i]}" "${row_tags_arr[$i]}" "${row_digests_arr[$i]}"; then
        _dk_image_meta_cache_put "$ref" "${row_ids[$i]}" "${row_plats[$i]}"
        matched=1
        matched_total=$((matched_total + 1))
        break
      fi
      i=$((i + 1))
    done
    if [[ "$matched" -eq 0 ]]; then
      unmatched+=("$ref")
    fi
  done

  # If Docker returned rows that did not match by canonical RepoTags/RepoDigests/Id
  # (e.g. registry alias normalization), resolve unmatched refs individually so we
  # never misclassify an existing local image as absent.
  if (( ${#unmatched[@]} > 0 )); then
    if (( matched_total < n_rows )); then
      for ref in "${unmatched[@]}"; do
        raw="$(_dk_host_docker image inspect -f '{{.Id}}|{{.Os}}/{{.Architecture}}' "$ref" 2>/dev/null | head -n1 | tr -d '\r\n' || true)"
        if [[ "$raw" == *"|"* ]]; then
          _dk_image_meta_cache_put "$ref" "${raw%%|*}" "${raw#*|}"
        else
          _dk_image_meta_cache_put "$ref" "" ""
        fi
      done
    else
      for ref in "${unmatched[@]}"; do
        _dk_image_meta_cache_put "$ref" "" ""
      done
    fi
  fi
}

_dk_image_platform_into() {
  local _out_var="$1" _img="$2" _val=""
  printf -v "$_out_var" '%s' ""
  [[ -n "$_img" ]] || return 0
  if ! _dk_fn_has_marker _dk_image_platform "_dk_image_platform_impl"; then
    _val="$(_dk_image_platform "$_img")"
    printf -v "$_out_var" '%s' "$_val"
    return 0
  fi
  if ! _dk_image_meta_cache_find "$_img"; then
    _dk_image_meta_prefetch "$_img"
    _dk_image_meta_cache_find "$_img" || return 0
  fi
  printf -v "$_out_var" '%s' "${_dk_ro_img_plats[$_dk_img_cache_idx]}"
}

_dk_image_id_into() {
  local _out_var="$1" _img="$2" _raw=""
  printf -v "$_out_var" '%s' ""
  [[ -n "$_img" ]] || return 0
  if _dk_fn_has_marker _dk_image_platform "_dk_image_platform_impl"; then
    if ! _dk_image_meta_cache_find "$_img"; then
      _dk_image_meta_prefetch "$_img"
    fi
    if _dk_image_meta_cache_find "$_img"; then
      printf -v "$_out_var" '%s' "${_dk_ro_img_ids[$_dk_img_cache_idx]}"
      return 0
    fi
  fi
  _raw="$(_dk_host_docker image inspect -f '{{.Id}}' "$_img" 2>/dev/null | head -n1 | tr -d '\r\n' || true)"
  printf -v "$_out_var" '%s' "$_raw"
}

_dk_image_platform_impl() {
  local image="$1" raw=""
  if _dk_image_meta_cache_find "$image"; then
    printf '%s' "${_dk_ro_img_plats[$_dk_img_cache_idx]}"
    return 0
  fi
  raw="$(_dk_host_docker image inspect -f '{{.Os}}/{{.Architecture}}' "$image" 2>/dev/null || true)"
  printf '%s' "$raw" | head -n1 | tr -d '\r\n'
}

_dk_image_platform() {
  _dk_image_platform_impl "$1"
}

_dk_local_image_matches_platform() {
  local image="$1" expected="$2" actual=""
  _dk_image_platform_into actual "$image"
  [[ -n "$actual" && "$actual" == "$expected" ]]
}

_dk_can_build_local() {
  local docker_dir repo_root
  docker_dir=$(_docker_dir)
  repo_root="${docker_dir%/docker}"
  [[ -f "${docker_dir}/${_dk_build_file}" ]] &&
  [[ -f "${docker_dir}/Dockerfile" ]] &&
  [[ -f "${docker_dir}/Dockerfile.net" ]] &&
  [[ -f "${repo_root}/src/fingerprint-hook.js" ]]
}

_dk_default_build_local() {
  if _dk_can_build_local; then
    printf '1\n'
  else
    printf '0\n'
  fi
}

_dk_refresh_build_mode() {
  local raw_build
  [[ -z "${CAC_DOCKER_BUILD_LOCAL:-}" ]] || return 0
  [[ -f "$_dk_env_file" ]] || return 0
  _dk_can_build_local || return 0
  if _dk_has_env CAC_DOCKER_BUILD_LOCAL; then
    raw_build="$(_dk_read_env CAC_DOCKER_BUILD_LOCAL)"
    [[ -n "$raw_build" ]] && return 0
  fi
  _warn "Full local source is available; using local Docker image builds by default"
  _dk_write_env CAC_DOCKER_BUILD_LOCAL "1"
}

_dk_force_local_rebuild() {
  [[ "${CAC_DOCKER_REBUILD:-0}" == "1" ]]
}

_dk_wants_local_build() {
  local flag=""
  if [[ -n "${CAC_DOCKER_BUILD_LOCAL+x}" && -n "${CAC_DOCKER_BUILD_LOCAL}" ]]; then
    flag="$CAC_DOCKER_BUILD_LOCAL"
  elif [[ -f "$_dk_env_file" ]] && _dk_has_env CAC_DOCKER_BUILD_LOCAL; then
    flag="$(_dk_read_env CAC_DOCKER_BUILD_LOCAL)"
  else
    flag="$(_dk_default_build_local)"
  fi
  [[ "$flag" == "1" || "$flag" == "true" ]] || _dk_force_local_rebuild
}

_dk_should_build_local() {
  _dk_can_build_local && _dk_wants_local_build
}

_dk_guess_build_proxy_url() {
  local raw="$1" auth="" host="" port="" compact_user="" compact_pass=""
  [[ -n "$raw" ]] || return 0
  raw="$(_dk_canonicalize_proxy_uri "$raw" 2>/dev/null || printf '%s\n' "$raw")"

  case "$raw" in
    *://*)
      case "$raw" in
        socks5://*|socks5h://*|http://*|https://*)
          printf '%s\n' "$(_dk_normalize_proxy_uri "$raw")"
          return 0
          ;;
        *) return 0 ;;
      esac
      ;;
    *)
      IFS=: read -r host port compact_user compact_pass <<<"$raw"
      [[ -n "$host" && -n "$port" ]] || return 0
      [[ -n "$compact_user" ]] && auth="${compact_user}:${compact_pass}@"
      if [[ "$host" == "127.0.0.1" || "$host" == "localhost" ]]; then
        host="host.docker.internal"
      fi
      printf 'socks5h://%s%s:%s\n' "$auth" "$host" "$port"
      ;;
  esac
}

_dk_build_proxy_hint() {
  local proxy_uri="$1" suggestion="" masked=""
  suggestion="$(_dk_guess_build_proxy_url "$proxy_uri")"

  _warn "Docker image builds use the host/build network by default."
  _warn "If the build failed while downloading external assets, set \033[1mBUILD_PROXY\033[0m in \033[1m$_dk_env_file\033[0m and retry."
  if [[ -n "$suggestion" ]]; then
    masked="$(_dk_mask_proxy_display "$suggestion")"
    _info "Suggested setting (fill in credentials privately inside $_dk_env_file if required):"
    printf '  BUILD_PROXY=%s\n' "$masked"
  else
    _info "Suggested setting:"
    printf '  BUILD_PROXY=socks5h://host.docker.internal:7890\n'
  fi
  _info "Then retry with: \033[1mcac docker create\033[0m"
}

_dk_seed_cache_arch_for_platform() {
  local platform="${1:-linux/amd64}"
  case "$platform" in
    *arm64*|*aarch64*) printf 'arm64\n' ;;
    *) printf 'amd64\n' ;;
  esac
}

_dk_seed_cache_dir_for_platform() {
  local platform="${1:-linux/amd64}" arch="" root=""
  arch="$(_dk_seed_cache_arch_for_platform "$platform")"
  root="${CAC_SEED_CACHE_ROOT:-${HOME}/.cac/cache/seeds}"
  printf '%s/%s\n' "${root%/}" "$arch"
}

# Prepare host local seed cache (~/.cac/cache/seeds/<arch>/{claude,agy}) so local
# Docker rebuilds reuse existing 320 MB Claude Code & 317 MB Agy binaries with 0 MB
# external download unless explicit --refresh-* flags are passed.
_dk_prepare_seed_cache() {
  local platform="${1:-linux/amd64}" arch="" cache_dir="" data_dir="" runtime_user="" harvest_home="" summary=""
  [[ "${CAC_DISABLE_SEED_CACHE:-0}" == "1" ]] && return 1
  arch="$(_dk_seed_cache_arch_for_platform "$platform")"
  cache_dir="$(_dk_seed_cache_dir_for_platform "$platform")"
  mkdir -p "${cache_dir}/claude/versions" "${cache_dir}/agy" 2>/dev/null || return 1
  harvest_home="${CAC_SEED_CACHE_HARVEST_HOME:-0}"
  if [[ "$harvest_home" == "1" ]]; then
    data_dir="$(_dk_data_dir_abs 2>/dev/null || true)"
  fi
  runtime_user="$(_dk_runtime_user_name 2>/dev/null || echo cherny)"

  summary="$(python3 - "$cache_dir" "$arch" "$data_dir" "$runtime_user" "$harvest_home" <<'PY' 2>/dev/null || true
import os, re, shutil, subprocess, sys

cache_dir, arch, data_dir, runtime_user, harvest_home = sys.argv[1:6]
allow_home_harvest = harvest_home == "1" and bool(data_dir)
expected_machine = {
    "amd64": b"\x3e\x00",
    "arm64": b"\xb7\x00",
}.get(arch)

def is_matching_elf(path: str) -> bool:
    if not expected_machine or not os.path.isfile(path) or os.path.islink(path):
        return False
    try:
        if os.path.getsize(path) < 64:
            return False
        with open(path, "rb") as fh:
            hdr = fh.read(20)
        return len(hdr) == 20 and hdr[:4] == b"\x7fELF" and hdr[18:20] == expected_machine
    except OSError:
        return False

def ver_key(name: str):
    nums = [int(x) for x in re.findall(r"\d+", name)]
    return (tuple(nums), name)

def copy_isolated(src: str, dst: str) -> None:
    tmp = f"{dst}.tmp.{os.getpid()}"
    try:
        if os.path.exists(dst):
            try:
                if not os.path.samefile(src, dst):
                    st_src, st_dst = os.stat(src), os.stat(dst)
                    if st_src.st_size == st_dst.st_size and int(st_src.st_mtime) == int(st_dst.st_mtime):
                        return
            except OSError:
                pass
        if os.path.exists(tmp):
            os.unlink(tmp)
        copied = False
        if sys.platform == "darwin":
            try:
                if subprocess.run(["cp", "-c", src, tmp], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
                    copied = True
            except OSError:
                pass
        elif sys.platform.startswith("linux"):
            try:
                if subprocess.run(["cp", "--reflink=auto", src, tmp], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
                    copied = True
            except OSError:
                pass
        if not copied:
            shutil.copyfile(src, tmp)
        try:
            st = os.stat(src)
            os.utime(tmp, (st.st_atime, st.st_mtime))
        except OSError:
            pass
        os.chmod(tmp, 0o755)
        os.replace(tmp, dst)
    finally:
        if os.path.exists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass

claude_cache_vers = os.path.join(cache_dir, "claude", "versions")
claude_ver_file = os.path.join(cache_dir, "claude", "version")
os.makedirs(claude_cache_vers, exist_ok=True)

# Only harvest binaries from untrusted container data/home when explicitly opted in
# (CAC_SEED_CACHE_HARVEST_HOME=1). By default, seed-cache is populated solely from
# verified image build outputs via _dk_export_image_seeds_to_cache.
candidates = []
for name in os.listdir(claude_cache_vers):
    p = os.path.join(claude_cache_vers, name)
    if ".tmp." not in name and not name.endswith(".tmp") and is_matching_elf(p):
        candidates.append((ver_key(name), name, p, True))

if allow_home_harvest:
    home_vers = os.path.join(data_dir, "home", runtime_user, ".local", "share", "claude", "versions")
    if os.path.isdir(home_vers):
        for name in os.listdir(home_vers):
            p = os.path.join(home_vers, name)
            if ".tmp." not in name and is_matching_elf(p):
                candidates.append((ver_key(name), name, p, False))

claude_ver = ""
if candidates:
    candidates.sort(key=lambda item: (item[0], 1 if item[3] else 0))
    _, best_name, best_path, already_cached = candidates[-1]
    dst_bin = os.path.join(claude_cache_vers, best_name)
    if not already_cached:
        copy_isolated(best_path, dst_bin)
    elif data_dir:
        # Break any pre-existing hard-linked cache entry so cache & data/home never share an inode.
        home_same = os.path.join(data_dir, "home", runtime_user, ".local", "share", "claude", "versions", best_name)
        try:
            if os.path.exists(home_same) and os.path.samefile(home_same, dst_bin):
                copy_isolated(home_same, dst_bin)
        except OSError:
            pass
    with open(claude_ver_file, "w", encoding="utf-8") as fh:
        fh.write(f"{best_name}\n")
    # Keep only the newest version inside seed-cache so BuildKit context stays lean.
    for name in os.listdir(claude_cache_vers):
        if name != best_name:
            try:
                os.unlink(os.path.join(claude_cache_vers, name))
            except OSError:
                pass
    claude_ver = best_name

agy_cache_dir = os.path.join(cache_dir, "agy")
agy_cache_bin = os.path.join(agy_cache_dir, "agy")
agy_ver_file = os.path.join(agy_cache_dir, "version")
os.makedirs(agy_cache_dir, exist_ok=True)
agy_ver = ""
if allow_home_harvest:
    home_agy = os.path.join(data_dir, "home", runtime_user, ".local", "bin", "agy")
    if is_matching_elf(home_agy):
        refresh_from_home = not is_matching_elf(agy_cache_bin)
        if not refresh_from_home:
            try:
                if os.path.samefile(home_agy, agy_cache_bin):
                    # Break any pre-existing hard link between home_agy and agy_cache_bin.
                    refresh_from_home = True
                elif os.path.getmtime(home_agy) > os.path.getmtime(agy_cache_bin):
                    refresh_from_home = True
            except OSError:
                pass
        if refresh_from_home:
            copy_isolated(home_agy, agy_cache_bin)
            with open(agy_ver_file, "w", encoding="utf-8") as fh:
                fh.write("cached\n")
if is_matching_elf(agy_cache_bin):
    try:
        agy_ver = open(agy_ver_file, "r", encoding="utf-8").read().strip() or "cached"
    except OSError:
        agy_ver = "cached"

print(f"{claude_ver}|{agy_ver}")
PY
)"
  local claude_ver="" agy_ver=""
  IFS='|' read -r claude_ver agy_ver <<<"$summary"
  # Expose validated ELF cache-hit booleans so export skipping never trusts raw file existence.
  # shellcheck disable=SC2034
  _dk_seed_cache_claude_hit=0
  # shellcheck disable=SC2034
  _dk_seed_cache_agy_hit=0
  [[ -n "$claude_ver" ]] && _dk_seed_cache_claude_hit=1
  [[ -n "$agy_ver" ]] && _dk_seed_cache_agy_hit=1
  if [[ -n "$claude_ver" || -n "$agy_ver" ]]; then
    _info "Local seed cache (${arch}): claude=${claude_ver:-miss}, agy=${agy_ver:-miss} (${cache_dir})"
  fi
  mkdir -p "${cache_dir}-playwright" || return 1
  CAC_SEED_CACHE_DIR="$cache_dir"
  return 0
}

_dk_codex_bust_file() {
  local platform="${1:-linux/amd64}" cache_dir=""
  cache_dir="$(_dk_seed_cache_dir_for_platform "$platform")"
  printf '%s/codex.bust\n' "$cache_dir"
}

# Export freshly built Claude & Agy seeds from a built image back into the host
# seed cache so subsequent rebuilds/prunes reuse them with 0 MB external traffic.
_dk_export_image_seeds_to_cache() {
  local image_ref="$1" platform="${2:-linux/amd64}" skip_claude="${3:-0}" skip_agy="${4:-0}"
  local cache_dir="" cid="" tmp_dir="" ver=""
  [[ "${CAC_SKIP_SEED_CACHE_EXPORT:-0}" == "1" ]] && return 0
  [[ -n "$image_ref" ]] || return 0
  cache_dir="$(_dk_seed_cache_dir_for_platform "$platform")"
  local pw="" pw_dir="${cache_dir}-playwright"
  pw="$(_dk_host_docker image inspect -f '{{index .Config.Labels "com.cac-docker-claude.playwright"}}' "$image_ref" 2>/dev/null || true)"
  if [[ ! "$pw" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || -e "$pw_dir/$pw" ]]; then pw=""; fi
  [[ "$skip_claude" == "1" && "$skip_agy" == "1" && -z "$pw" ]] && return 0
  mkdir -p "${cache_dir}/claude/versions" "${cache_dir}/agy" 2>/dev/null || return 0
  tmp_dir="$(mktemp -d 2>/dev/null || true)"
  [[ -n "$tmp_dir" ]] || return 0
  cid="$(_dk_host_docker create --platform "$platform" "$image_ref" /bin/true 2>/dev/null || true)"
  if [[ -z "$cid" ]]; then
    rm -rf "$tmp_dir"
    return 0
  fi
  if [[ -n "$pw" ]] && mkdir -p "$pw_dir"; then
    local stage_pw=""
    if stage_pw="$(mktemp -d "$pw_dir/.export.XXXXXX")"; then
      if _dk_host_docker cp "$cid:/ms-playwright/." "$stage_pw" >/dev/null 2>&1 && [[ ! -e "$pw_dir/$pw" ]]; then
        mv "$stage_pw" "$pw_dir/$pw" || _warn "Browser cache export failed"
      fi
      [[ ! -d "$stage_pw" ]] || rm -rf "$stage_pw"
    fi
  fi
  if [[ "$skip_claude" != "1" ]] && _dk_host_docker cp "${cid}:/usr/local/share/cac-claude-seed/." "${tmp_dir}/claude" >/dev/null 2>&1; then
    ver="$(tr -d ' \t\r\n' < "${tmp_dir}/claude/version" 2>/dev/null || true)"
    if [[ -n "$ver" && -f "${tmp_dir}/claude/versions/${ver}" ]]; then
      local stage_claude="${cache_dir}/claude/versions/.${ver}.tmp.$$" old_claude=""
      if cp -f "${tmp_dir}/claude/versions/${ver}" "$stage_claude" 2>/dev/null \
        && chmod 0755 "$stage_claude" 2>/dev/null \
        && mv -f "$stage_claude" "${cache_dir}/claude/versions/${ver}" 2>/dev/null; then
        for old_claude in "${cache_dir}/claude/versions/"*; do
          [[ -f "$old_claude" && "$old_claude" != "${cache_dir}/claude/versions/${ver}" ]] && rm -f "$old_claude" 2>/dev/null || true
        done
        printf '%s\n' "$ver" > "${cache_dir}/claude/version.tmp.$$" 2>/dev/null \
          && mv -f "${cache_dir}/claude/version.tmp.$$" "${cache_dir}/claude/version" 2>/dev/null || true
      else
        rm -f "$stage_claude" 2>/dev/null || true
      fi
    fi
  fi
  if [[ "$skip_agy" != "1" ]] && _dk_host_docker cp "${cid}:/usr/local/share/cac-agy-seed/." "${tmp_dir}/agy" >/dev/null 2>&1; then
    if [[ -f "${tmp_dir}/agy/agy" ]]; then
      local stage_agy="${cache_dir}/agy/.agy.tmp.$$"
      if cp -f "${tmp_dir}/agy/agy" "$stage_agy" 2>/dev/null \
        && chmod 0755 "$stage_agy" 2>/dev/null \
        && mv -f "$stage_agy" "${cache_dir}/agy/agy" 2>/dev/null; then
        ver="$(tr -d ' \t\r\n' < "${tmp_dir}/agy/version" 2>/dev/null || echo cached)"
        printf '%s\n' "${ver:-cached}" > "${cache_dir}/agy/version.tmp.$$" 2>/dev/null \
          && mv -f "${cache_dir}/agy/version.tmp.$$" "${cache_dir}/agy/version" 2>/dev/null || true
      else
        rm -f "$stage_agy" 2>/dev/null || true
      fi
    fi
  fi
  _dk_host_docker rm -f "$cid" >/dev/null 2>&1 || true
  rm -rf "$tmp_dir"
}

_dk_build_runtime_image_locally() {
  local proxy_uri platform main_actual="" net_actual=""
  local dind_on=0 cpp_on=0
  local dind_img="" dind_actual=""
  local cpp_img="" cpp_actual=""
  local target_ws_img="" target_ws_actual=""
  local agent_bust="${CAC_AGENT_CACHE_BUST:-0}"
  local claude_bust="${CAC_CLAUDE_CACHE_BUST:-0}"
  local codex_bust="${CAC_CODEX_CACHE_BUST:-0}"
  local agy_bust="${CAC_AGY_CACHE_BUST:-0}"
  local seed_cache_dir="" codex_bust_file="" saved_codex_bust=""
  platform="$(_dk_docker_platform)" || return 1
  if [[ "$agent_bust" != "0" ]]; then
    [[ "$claude_bust" == "0" ]] && claude_bust="$agent_bust"
    [[ "$codex_bust" == "0" ]] && codex_bust="$agent_bust"
    [[ "$agy_bust" == "0" ]] && agy_bust="$agent_bust"
    agent_bust="0"
  fi
  codex_bust_file="$(_dk_codex_bust_file "$platform")"
  if [[ "$codex_bust" == "0" && "${CAC_DISABLE_SEED_CACHE:-0}" != "1" && -r "$codex_bust_file" ]]; then
    saved_codex_bust="$(tr -d ' \t\r\n' < "$codex_bust_file" 2>/dev/null || true)"
    if [[ "$saved_codex_bust" =~ ^[0-9A-Za-z._-]+$ ]]; then
      codex_bust="$saved_codex_bust"
    fi
  fi
  proxy_uri="${PROXY_URI:-$(_dk_read_env PROXY_URI)}"
  _dk_image="$(_dk_resolved_base_image_ref)" || return 1
  _dk_net_image="$(_dk_resolved_net_image_ref)" || return 1
  main_actual="$(_dk_image_platform "$_dk_image")"
  net_actual="$(_dk_image_platform "$_dk_net_image")"
  if declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
    cpp_on=1
    cpp_img="$(_dk_resolved_cpp_image_ref)" || return 1
    cpp_actual="$(_dk_image_platform "$cpp_img")"
    target_ws_img="$cpp_img"
    target_ws_actual="$cpp_actual"
  else
    target_ws_img="$_dk_image"
    target_ws_actual="$main_actual"
  fi
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    dind_on=1
    dind_img="$(_dk_resolved_dind_image_ref)" || return 1
    dind_actual="$(_dk_image_platform "$dind_img")"
  fi

  local need_ws_build=0 need_net_build=0 need_dind_build=0
  if _dk_force_local_rebuild; then
    need_ws_build=1
    need_net_build=1
    [[ "$dind_on" -eq 1 ]] && need_dind_build=1
  else
    if [[ "$target_ws_actual" != "$platform" ]]; then
      need_ws_build=1
      if [[ -n "$target_ws_actual" ]]; then
        _warn "Local workstation image \033[1m${target_ws_img}\033[0m is ${target_ws_actual}, expected ${platform}; rebuilding..."
      fi
    else
      _info "Local workstation image already present: \033[1m${target_ws_img}\033[0m (${platform})"
    fi
    if [[ "$net_actual" != "$platform" ]]; then
      need_net_build=1
      if [[ -n "$net_actual" ]]; then
        _warn "Local gateway image \033[1m${_dk_net_image}\033[0m is ${net_actual}, expected ${platform}; rebuilding..."
      fi
    else
      _info "Local gateway image already present: \033[1m${_dk_net_image}\033[0m (${platform})"
    fi
    if [[ "$dind_on" -eq 1 ]]; then
      if [[ "$dind_actual" != "$platform" ]]; then
        need_dind_build=1
      else
        _info "Local DinD sidecar image already present: \033[1m${dind_img}\033[0m (${platform})"
      fi
    fi
  fi

  # Prepare local seed cache only when the workstation image actually needs building.
  local _skip_claude_export=0 _skip_agy_export=0
  local _dk_seed_cache_claude_hit=0 _dk_seed_cache_agy_hit=0
  if [[ "$need_ws_build" -eq 1 ]]; then
    local prev_seed_cache_dir="${CAC_SEED_CACHE_DIR:-}"
    if _dk_prepare_seed_cache "$platform"; then
      seed_cache_dir="$CAC_SEED_CACHE_DIR"
      CAC_SEED_CACHE_DIR="$prev_seed_cache_dir"
    fi
    if [[ -n "$seed_cache_dir" && "$agent_bust" == "0" ]]; then
      [[ "$claude_bust" == "0" && "$_dk_seed_cache_claude_hit" -eq 1 ]] && _skip_claude_export=1
      [[ "$agy_bust" == "0" && "$_dk_seed_cache_agy_hit" -eq 1 ]] && _skip_agy_export=1
    fi
  fi

  local _net_pid="" _dind_pid="" _net_rc=0 _dind_rc=0 _ws_rc=0
  if [[ "$need_net_build" -eq 1 ]]; then
    _info "Building local gateway image (\033[1m${_dk_net_image}\033[0m) for \033[1m${platform}\033[0m..."
    if [[ "$need_ws_build" -eq 1 || "$need_dind_build" -eq 1 ]]; then
      (
        # shellcheck disable=SC2034
        _dk_suppress_cpp_compose=1 _dk_suppress_dind_compose=1 _dk_compose build "$_dk_net_service"
      ) &
      _net_pid=$!
    else
      # shellcheck disable=SC2034
      if ! _dk_suppress_cpp_compose=1 _dk_suppress_dind_compose=1 _dk_compose build "$_dk_net_service"; then
        _dk_build_proxy_hint "$proxy_uri"
        return 1
      fi
    fi
  fi

  if [[ "$need_dind_build" -eq 1 && "$need_ws_build" -eq 1 ]]; then
    _info "Building local DinD sidecar image (\033[1m${dind_img}\033[0m) for \033[1m${platform}\033[0m..."
    (
      _dk_compose build dind
    ) &
    _dind_pid=$!
  fi

  if [[ "$need_ws_build" -eq 1 ]]; then
    if [[ "$cpp_on" -eq 1 ]]; then
      _info "Building local C++ workstation image (\033[1m${cpp_img}\033[0m) for \033[1m${platform}\033[0m..."
    else
      _info "Building local workstation image (\033[1m${_dk_image}\033[0m) for \033[1m${platform}\033[0m..."
    fi
    # shellcheck disable=SC2034
    if ! CAC_AGENT_CACHE_BUST="$agent_bust" \
      CAC_CLAUDE_CACHE_BUST="$claude_bust" \
      CAC_CODEX_CACHE_BUST="$codex_bust" \
      CAC_AGY_CACHE_BUST="$agy_bust" \
      CAC_SEED_CACHE_DIR="$seed_cache_dir" \
      _dk_suppress_dind_compose=1 \
      _dk_compose build "$_dk_service"; then
      _ws_rc=1
    fi
  fi

  if [[ "$need_dind_build" -eq 1 && -z "$_dind_pid" ]]; then
    _info "Building local DinD sidecar image (\033[1m${dind_img}\033[0m) for \033[1m${platform}\033[0m..."
    _dk_compose build dind || _dind_rc=1
  fi

  if [[ -n "$_net_pid" ]]; then
    wait "$_net_pid" || _net_rc=1
  fi
  if [[ -n "$_dind_pid" ]]; then
    wait "$_dind_pid" || _dind_rc=1
  fi

  if [[ "$_ws_rc" -ne 0 || "$_net_rc" -ne 0 || "$_dind_rc" -ne 0 ]]; then
    _dk_build_proxy_hint "$proxy_uri"
    return 1
  fi

  if [[ "$need_ws_build" -eq 1 ]]; then
    _dk_export_image_seeds_to_cache "$target_ws_img" "$platform" "$_skip_claude_export" "$_skip_agy_export"
    if [[ "$codex_bust" != "0" && "${CAC_SKIP_SEED_CACHE_EXPORT:-0}" != "1" ]]; then
      mkdir -p "$(dirname "$codex_bust_file")" 2>/dev/null || true
      printf '%s\n' "$codex_bust" > "$codex_bust_file" 2>/dev/null || true
    fi
  fi
  _dk_ro_cache_reset
}

_dk_prepare_pinned_runtime_image() {
  local platform img actual_platform="" ws_img="" net_img="" dind_img="" cpp_on=0 dind_on=0
  local -a targets=()
  if declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
    cpp_on=1
  fi
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    dind_on=1
  fi

  if [[ "$cpp_on" -eq 1 ]]; then
    ws_img="$(_dk_resolved_cpp_image_ref)" || return 1
  else
    ws_img="$(_dk_resolved_base_image_ref)" || return 1
  fi
  net_img="$(_dk_resolved_net_image_ref)" || return 1
  _dk_net_image="$net_img"
  _dk_assert_pinned_image_ref "$ws_img" || return 1
  _dk_assert_pinned_image_ref "$net_img" || return 1
  targets=("$ws_img" "$net_img")
  if [[ "$dind_on" -eq 1 ]]; then
    dind_img="$(_dk_resolved_dind_image_ref)" || return 1
    _dk_assert_pinned_image_ref "$dind_img" || return 1
    targets+=("$dind_img")
  fi
  _dk_docker_platform_into platform || return 1
  _dk_image_meta_prefetch "${targets[@]}"

  local -a pull_targets=() pull_pids=()
  local failed_img="" pid_idx=0
  for img in "${targets[@]}"; do
    if [[ "${CAC_DOCKER_REBUILD:-0}" != "1" ]] && _dk_local_image_matches_platform "$img" "$platform"; then
      _info "Pinned image already present: \033[1m${img}\033[0m (${platform})"
      continue
    fi
    _dk_image_platform_into actual_platform "$img"
    if [[ -n "$actual_platform" && "$actual_platform" != "$platform" ]]; then
      _warn "Local image \033[1m${img}\033[0m is ${actual_platform}, expected ${platform}; pulling matching architecture..."
    fi
    _info "Pulling pinned image: \033[1m${img}\033[0m (${platform})"
    pull_targets+=("$img")
  done

  if (( ${#pull_targets[@]} == 1 )); then
    img="${pull_targets[0]}"
    if ! _dk_host_docker pull --platform "$platform" "$img"; then
      failed_img="$img"
    else
      _dk_ro_cache_reset
      if ! _dk_local_image_matches_platform "$img" "$platform"; then
        failed_img="$img"
      fi
    fi
  elif (( ${#pull_targets[@]} > 1 )); then
    for img in "${pull_targets[@]}"; do
      (
        _dk_host_docker pull --platform "$platform" "$img" && _dk_ro_cache_reset && _dk_local_image_matches_platform "$img" "$platform"
      ) &
      pull_pids+=("$!")
    done
    for pid_idx in "${!pull_pids[@]}"; do
      if ! wait "${pull_pids[$pid_idx]}"; then
        [[ -z "$failed_img" ]] && failed_img="${pull_targets[$pid_idx]}"
      fi
    done
    _dk_ro_cache_reset
  fi

  if [[ -n "$failed_img" ]]; then
    if _dk_can_build_local; then
      _warn "Pinned image pull failed or lacked ${platform}; falling back to local source build (${platform})"
      CAC_DOCKER_BUILD_LOCAL=1 _dk_build_runtime_image_locally
      return $?
    fi
    _err "Pinned image pull failed for ${failed_img} (${platform}) and no local source build fallback is available"
    return 1
  fi
}
