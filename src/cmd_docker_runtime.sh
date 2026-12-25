# ── cac docker — runtime/build/compose helpers ──────────────────────
# shellcheck disable=SC2154  # globals are defined in cmd_docker_common.sh before sourcing

_dk_host_docker() {
  env -u DOCKER_HOST -u DOCKER_CONTEXT docker "$@"
}

_dk_container_state() {
  local container_name state
  container_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}"
  container_name="${container_name:-boris-main}"
  state="$(_dk_compose ps --all --format '{{.State}}' "$_dk_service" 2>/dev/null | head -n 1 || true)"
  if [[ -n "$state" && "$state" != "not created" ]]; then
    printf '%s\n' "$state"
    return 0
  fi
  state="$(_dk_host_docker inspect -f '{{.State.Status}}' "$container_name" 2>/dev/null || true)"
  printf '%s\n' "${state:-not created}"
}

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

_dk_workspace_host_abs() {
  if [[ -n "${CAC_WORKSPACE_HOST:-}" ]]; then
    python3 - "$CAC_WORKSPACE_HOST" <<'PY'
import os, sys
path = os.path.realpath(sys.argv[1])
if not os.path.isdir(path):
    raise SystemExit(1)
print(path)
PY
    return
  fi
  local cwd=""
  cwd="$(pwd -P 2>/dev/null)" || return 1
  [[ -n "$cwd" && -d "$cwd" ]] || return 1
  printf '%s\n' "$cwd"
}

_dk_workspace_host_mounted() {
  local container_name source
  container_name=$(_dk_read_env CAC_CONTAINER_NAME)
  container_name="${container_name:-boris-main}"
  source=$(_dk_host_docker inspect -f '{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}' "$container_name" 2>/dev/null || true)
  [[ -n "$source" ]] || return 1
  printf '%s\n' "$source"
}

_dk_workspace_host_current() {
  local source
  source="$(_dk_workspace_host_mounted 2>/dev/null || true)"
  if [[ -n "$source" ]]; then
    printf '%s\n' "$source"
  else
    _dk_workspace_host_abs
  fi
}

_dk_ro_platform_key=""
_dk_ro_platform_val=""
_dk_ro_compose_ver_val=""
_dk_ro_img_refs=()
_dk_ro_img_ids=()
_dk_ro_img_plats=()
_dk_img_cache_idx=-1
# shellcheck disable=SC2034  # populated by _dk_parse_compose_ps_states / _dk_inspect_stack_containers
_dk_ps_main_state=""
# shellcheck disable=SC2034
_dk_ps_main_health=""
# shellcheck disable=SC2034
_dk_ps_net_state=""
# shellcheck disable=SC2034
_dk_ps_net_health=""
# shellcheck disable=SC2034
_dk_ps_dind_state=""
# shellcheck disable=SC2034
_dk_ps_dind_health=""
# shellcheck disable=SC2034
_dk_ps_unhealthy_svc=""
# shellcheck disable=SC2034
_dk_ps_matched_any=0
# shellcheck disable=SC2034
_dk_insp_main_found=0
# shellcheck disable=SC2034
_dk_insp_main_state="not created"
# shellcheck disable=SC2034
_dk_insp_main_health=""
# shellcheck disable=SC2034
_dk_insp_main_img_id=""
# shellcheck disable=SC2034
_dk_insp_main_img_ref=""
# shellcheck disable=SC2034
_dk_insp_main_workspace=""
# shellcheck disable=SC2034
_dk_insp_net_found=0
# shellcheck disable=SC2034
_dk_insp_net_state="not created"
# shellcheck disable=SC2034
_dk_insp_net_health=""
# shellcheck disable=SC2034
_dk_insp_dind_found=0
# shellcheck disable=SC2034
_dk_insp_dind_state="not created"
# shellcheck disable=SC2034
_dk_insp_dind_health=""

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

_dk_init_readonly() {
  local docker_dir=""
  _dk_ro_cache_reset
  docker_dir=$(_docker_dir)
  if [[ -z "$docker_dir" ]]; then
    _err "Cannot find docker/ directory. Run from the cac repo, or install it first."
    return 1
  fi
  _dk_env_file="${docker_dir}/.env"
  if [[ -f "$_dk_env_file" ]] && declare -F _dk_env_cache_ensure >/dev/null 2>&1; then
    _dk_env_cache_ensure "$_dk_env_file" >/dev/null 2>&1 || true
  fi
  _dk_assert_supported_platform || return 1
  _dk_compose_base=(-f "${docker_dir}/docker-compose.yml")
  _dk_resolve_effective_images_readonly
}

_dk_refresh_legacy_tun_address() {
  [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" && -w "$_dk_env_file" ]] || return 0
  if _dk_caller_set_env_var TUN_ADDRESS; then
    return 0
  fi
  if [[ "$(_dk_read_env TUN_ADDRESS 2>/dev/null || true)" == "172.19.0.1/30" ]]; then
    _warn "Migrating legacy default TUN_ADDRESS (172.19.0.1/30 -> 198.18.0.1/30) in Docker .env"
    _dk_write_env TUN_ADDRESS "198.18.0.1/30" || return 1
  fi
}

_dk_init() {
  _dk_init_readonly || return 1
  _dk_refresh_image_ref || return 1
  _dk_refresh_legacy_tun_address || return 1
  _dk_refresh_build_mode
  _dk_mounts_refresh_compose || return 1
  _dk_sync_secret_files || return 1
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

_dk_prompt_value() {
  local label="$1" default="${2:-}" required="${3:-0}" input=""
  while true; do
    if [[ -n "$default" ]]; then
      read -r -p "  ${label} [${default}]: " input || return 1
    else
      read -r -p "  ${label}: " input || return 1
    fi
    input="${input:-$default}"
    if [[ "$required" == "1" && -z "$input" ]]; then
      _warn "${label} is required" >&2
      continue
    fi
    printf '%s\n' "$input"
    return 0
  done
}

_dk_prompt_yes_no() {
  local label="$1" default="${2:-N}" input=""
  while true; do
    read -r -p "  ${label} [${default}]: " input || return 1
    input="${input:-$default}"
    case "$input" in
      y|Y|yes|YES) return 0 ;;
      n|N|no|NO) return 1 ;;
      *) _warn "Please answer y or n" >&2 ;;
    esac
  done
}

_dk_prompt_secret() {
  local label="$1" confirm="${2:-0}" first="" second=""
  while true; do
    if [[ -t 0 ]]; then
      read -r -s -p "  ${label}: " first || return 1
      printf '\n' >&2
    else
      read -r first || return 1
    fi
    if [[ -z "$first" || "$confirm" != "1" ]]; then
      printf '%s\n' "$first"
      return 0
    fi
    if [[ -t 0 ]]; then
      read -r -s -p "  Confirm ${label}: " second || return 1
      printf '\n' >&2
    else
      read -r second || return 1
    fi
    if [[ "$first" == "$second" ]]; then
      printf '%s\n' "$first"
      return 0
    fi
    _warn "Passwords did not match; please try again." >&2
  done
}

_dk_proxy_parse_tsv() {
  local uri="$1" docker_dir
  docker_dir="$(_docker_dir)"
  python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
from lib.protocols import parse

proxy = parse(sys.stdin.read().strip())
print("\t".join([proxy.type, proxy.server, str(proxy.port), proxy.username, proxy.password]))
' "$docker_dir" <<<"$uri"
}

_dk_validate_proxy_uri_for_singbox() {
  local uri="$1" allow_unverified_hy2_pin="${2:-0}" raw_display="${3:-$1}" docker_dir="" py_err="" py_rc=0 line=""
  docker_dir="$(_docker_dir)"
  [[ -f "${docker_dir}/lib/protocols.py" ]] || return 0
  py_err="$(CAC_ALLOW_UNVERIFIED_HY2_PIN="$allow_unverified_hy2_pin" python3 -c '
import os, sys
sys.path.insert(0, sys.argv[1])
from lib.protocols import parse

try:
    proxy = parse(sys.stdin.read().strip())
except Exception:
    raise SystemExit(2)

if os.path.isfile(os.path.join(sys.argv[1], "lib", "singbox.py")):
    from lib.singbox import build_outbound
    try:
        build_outbound(proxy)
    except Exception as exc:
        print(str(exc), file=sys.stderr)
        raise SystemExit(3)
' "$docker_dir" <<<"$uri" 2>&1 >/dev/null)" || py_rc=$?
  if [[ "$py_rc" -eq 0 ]]; then
    if [[ -n "$py_err" ]]; then
      while IFS= read -r line; do
        [[ -n "$line" ]] && _warn "${line#Warning: }"
      done <<<"$py_err"
    fi
    return 0
  fi
  if [[ "$py_rc" -eq 3 && -n "$py_err" ]]; then
    while IFS= read -r line; do
      [[ -n "$line" ]] && _err "$line"
    done <<<"$py_err"
    return 1
  fi
  _err "Unsupported or invalid proxy URI: $(_dk_mask_proxy_display "$raw_display")"
  return 1
}

_dk_format_socks5_uri() {
  local scheme="$1" raw="$2" docker_dir=""
  docker_dir="$(_docker_dir)"
  python3 -c '
import sys
from urllib.parse import quote
sys.path.insert(0, sys.argv[1])
from lib.protocols import parse

proxy = parse(sys.stdin.read().strip())
auth = ""
if proxy.username:
    auth = quote(proxy.username, safe="")
    if proxy.password:
        auth += ":" + quote(proxy.password, safe="")
    auth += "@"
host = f"[{proxy.server}]" if ":" in proxy.server and not proxy.server.startswith("[") else proxy.server
print(f"{sys.argv[2]}://{auth}{host}:{proxy.port}")
' "$docker_dir" "$scheme" <<<"$raw"
}

_dk_canonicalize_proxy_uri() {
  local raw="$1"
  case "$raw" in
    socks://*)
      _dk_format_socks5_uri "socks5" "$raw"
      return $?
      ;;
  esac
  printf '%s\n' "$raw"
}

_dk_proxy_uri_for_host_probe() {
  local raw="$1" probe_uri=""
  probe_uri="$(_dk_canonicalize_proxy_uri "$raw")" || return 1
  probe_uri="${probe_uri//host.docker.internal/127.0.0.1}"
  if [[ "$probe_uri" != *"://"* ]]; then
    probe_uri="$(_dk_format_socks5_uri "socks5h" "$probe_uri")" || return 1
  fi
  printf '%s\n' "$probe_uri"
}

_dk_tcp_probe() {
  python3 - "$1" "$2" <<'PY'
import socket, sys
try:
    with socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5):
        pass
except OSError:
    raise SystemExit(1)
PY
}

_dk_udp_endpoint_resolvable() {
  python3 - "$1" "$2" <<'PY'
import socket, sys
host, port = sys.argv[1], int(sys.argv[2])
try:
    infos = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_DGRAM)
    if not infos:
        raise SystemExit(1)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.connect(infos[0][4])
    finally:
        sock.close()
except OSError:
    raise SystemExit(1)
PY
}

_dk_proxy_http_probe() {
  local proxy_url="$1" url escaped_proxy=""
  escaped_proxy="${proxy_url//\\/\\\\}"
  escaped_proxy="${escaped_proxy//\"/\\\"}"
  for url in "https://api.ipify.org" "https://www.google.com/generate_204"; do
    if printf 'proxy = "%s"\n' "$escaped_proxy" | curl -K - --connect-timeout 8 --max-time 15 -fsS -o /dev/null "$url" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

_dk_probe_proxy_uri() {
  local raw="$1" probe_uri="" info="" proxy_type="" server="" port="" _user="" _pass=""
  probe_uri="$(_dk_proxy_uri_for_host_probe "$raw")" || {
    _warn "Proxy probe failed: could not normalize the proxy URI"
    return 1
  }

  info="$(_dk_proxy_parse_tsv "$probe_uri" 2>/dev/null)" || {
    _warn "Proxy probe failed: unsupported or invalid proxy format"
    return 1
  }
  IFS=$'\t' read -r proxy_type server port _user _pass <<<"$info"
  if [[ -z "$proxy_type" || -z "$server" || -z "$port" ]]; then
    _warn "Proxy probe failed: incomplete proxy endpoint information"
    return 1
  fi

  if [[ "$proxy_type" == "hysteria2" ]]; then
    if ! _dk_udp_endpoint_resolvable "$server" "$port"; then
      _warn "Proxy probe failed: cannot resolve or route to UDP/QUIC endpoint \033[1m${server}:${port}\033[0m from the host"
      return 1
    fi
    _ok "Proxy probe resolved Hysteria2 UDP/QUIC endpoint: \033[1m${server}:${port}\033[0m"
    _info "QUIC handshake is verified inside the gateway; run \033[1mcac docker check\033[0m after start for end-to-end validation"
    return 0
  fi

  if ! _dk_tcp_probe "$server" "$port"; then
    _warn "Proxy probe failed: cannot reach \033[1m${server}:${port}\033[0m from the host"
    return 1
  fi

  case "$proxy_type" in
    http|socks5)
      if _dk_proxy_http_probe "$probe_uri"; then
        _ok "Proxy probe passed: outbound requests succeed through \033[1m${server}:${port}\033[0m"
        return 0
      fi
      _warn "Proxy endpoint \033[1m${server}:${port}\033[0m is reachable, but outbound verification through it failed"
      _info "Fix or verify the proxy first, then rerun \033[1mcac docker setup\033[0m or validate with \033[1mcac docker check\033[0m"
      return 1
      ;;
    shadowsocks|vmess|vless|trojan)
      _ok "Proxy probe reached the upstream endpoint: \033[1m${server}:${port}\033[0m"
      _info "Share-link probe is basic reachability only; run \033[1mcac docker check\033[0m after start for end-to-end validation"
      return 0
      ;;
    *)
      _warn "Proxy probe failed: unsupported parsed proxy type \033[1m${proxy_type}\033[0m"
      return 1
      ;;
  esac
}

_dk_normalize_proxy_uri() {
  local raw="$1" scheme="" rest="" authority="" suffix="" auth="" target=""
  raw="$(_dk_canonicalize_proxy_uri "$raw" 2>/dev/null || printf '%s\n' "$raw")"
  [[ -n "$raw" ]] || return 0

  case "$raw" in
    127.0.0.1:*|localhost:*)
      printf 'host.docker.internal:%s\n' "${raw#*:}"
      return 0
      ;;
    *://*)
      scheme="${raw%%://*}"
      rest="${raw#*://}"
      authority="${rest%%[/?#]*}"
      suffix="${rest#"$authority"}"
      if [[ "$authority" == *"@"* ]]; then
        auth="${authority%@*}@"
        target="${authority##*@}"
      else
        target="$authority"
      fi
      case "$target" in
        127.0.0.1:*|localhost:*)
          printf '%s://%shost.docker.internal:%s%s\n' "$scheme" "$auth" "${target#*:}" "$suffix"
          return 0
          ;;
      esac
      ;;
  esac

  printf '%s\n' "$raw"
}

_dk_net_tuning_enabled() {
  local val=""
  if [[ -n "${CAC_NET_TUNING+x}" ]]; then
    val="$CAC_NET_TUNING"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    val="$(_dk_read_env CAC_NET_TUNING 2>/dev/null || true)"
  fi
  case "${val:-1}" in
    0|false|False|FALSE|off|OFF) return 1 ;;
    1|true|True|TRUE|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

_dk_probe_docker_daemon_bbr() {
  if [[ -n "${_dk_docker_kernel_bbr_cached+x}" ]]; then
    return "$_dk_docker_kernel_bbr_cached"
  fi
  command -v docker >/dev/null 2>&1 || return 1
  local net_name="" avail="" probe_img=""
  net_name="${CAC_NET_CONTAINER_NAME:-$(_dk_read_env CAC_NET_CONTAINER_NAME 2>/dev/null || true)}"
  net_name="${net_name:-boris-net}"
  avail="$(_dk_host_docker exec "$net_name" cat /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)"
  if [[ -z "$avail" ]]; then
    for probe_img in "$(_dk_resolved_net_image_ref 2>/dev/null || true)" "$(_dk_resolved_base_image_ref 2>/dev/null || true)"; do
      [[ -n "$probe_img" ]] || continue
      if _dk_host_docker image inspect "$probe_img" >/dev/null 2>&1; then
        avail="$(_dk_host_docker run --rm --entrypoint cat "$probe_img" /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null || true)"
        [[ -n "$avail" ]] && break
      fi
    done
  fi
  # Never cache an inconclusive probe (e.g. before net/base images exist during initial local build).
  [[ -n "$avail" ]] || return 1
  if grep -qw bbr <<<"$avail"; then
    _dk_docker_kernel_bbr_cached=0
  else
    _dk_docker_kernel_bbr_cached=1
  fi
  return "$_dk_docker_kernel_bbr_cached"
}

_dk_net_tuning_bbr_enabled() {
  local val="" avail_file="${CAC_HOST_TCP_CC_FILE:-/proc/sys/net/ipv4/tcp_available_congestion_control}"
  if [[ -n "${CAC_NET_TUNING_BBR+x}" ]]; then
    val="$CAC_NET_TUNING_BBR"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    val="$(_dk_read_env CAC_NET_TUNING_BBR 2>/dev/null || true)"
  fi
  case "${val:-auto}" in
    0|false|False|FALSE|off|OFF) return 1 ;;
    1|true|True|TRUE|on|ON) return 0 ;;
    auto|"")
      if [[ -n "${CAC_HOST_TCP_CC_FILE+x}" ]]; then
        [[ -r "$avail_file" ]] && grep -qw bbr "$avail_file" 2>/dev/null
      elif [[ -r "$avail_file" ]]; then
        grep -qw bbr "$avail_file" 2>/dev/null
      else
        _dk_probe_docker_daemon_bbr
      fi
      ;;
    *) return 1 ;;
  esac
}

_dk_ssh_enabled() {
  local val=""
  if [[ -n "${CAC_ENABLE_SSH+x}" && -n "${CAC_ENABLE_SSH}" ]]; then
    val="$CAC_ENABLE_SSH"
  elif [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" ]]; then
    val="$(_dk_read_env CAC_ENABLE_SSH 2>/dev/null || true)"
  fi
  [[ "${val:-1}" != "0" ]]
}

_dk_host_ipv6_disabled() {
  local host_os="" proc_dir="${CAC_HOST_IPV6_PROC_DIR:-/proc/sys/net/ipv6}"
  host_os="$(_cac_host_os 2>/dev/null || echo macos)"
  [[ "$host_os" == "linux" && ! -d "$proc_dir" ]]
}

_dk_compose_version_short_into() {
  local _out_var="$1" raw=""
  printf -v "$_out_var" '%s' ""
  if [[ -n "${CAC_COMPOSE_VERSION_OVERRIDE:-}" ]]; then
    printf -v "$_out_var" '%s' "$CAC_COMPOSE_VERSION_OVERRIDE"
    return 0
  fi
  if [[ -n "$_dk_ro_compose_ver_val" ]] && _dk_fn_has_marker _dk_host_docker "env -u DOCKER_HOST"; then
    printf -v "$_out_var" '%s' "$_dk_ro_compose_ver_val"
    return 0
  fi
  raw="$(_dk_host_docker compose version --short 2>/dev/null | head -n 1 || true)"
  raw="${raw%$'\r'}"
  if [[ ! "$raw" =~ ^v?([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    raw="$(_dk_host_docker compose version 2>/dev/null | head -n 1 || true)"
    raw="${raw%$'\r'}"
    if [[ "$raw" =~ v?([0-9]+\.[0-9]+\.[0-9]+) ]]; then
      raw="${BASH_REMATCH[1]}"
    fi
  fi
  if [[ -n "$raw" ]] && _dk_fn_has_marker _dk_host_docker "env -u DOCKER_HOST"; then
    _dk_ro_compose_ver_val="$raw"
  fi
  printf -v "$_out_var" '%s' "$raw"
}

_dk_compose_version_short() {
  local _ver=""
  _dk_compose_version_short_into _ver
  printf '%s\n' "$_ver"
}

_dk_compose_assert_yaml_tags_supported() {
  local arg="" need_tags=0 ver="" major=0 minor=0 patch=0 reason_text="" i=0
  local -a reasons=()
  for arg in "$@"; do
    case "$arg" in
      */docker-compose.no-ipv6-sysctls.yml|docker-compose.no-ipv6-sysctls.yml)
        need_tags=1
        reasons+=("Linux ipv6.disable=1 host compatibility")
        ;;
      */docker-compose.dind.no-ipv6-sysctls.yml|docker-compose.dind.no-ipv6-sysctls.yml)
        need_tags=1
        ;;
      */docker-compose.no-ssh.yml|docker-compose.no-ssh.yml)
        need_tags=1
        reasons+=("CAC_ENABLE_SSH=0")
        ;;
    esac
  done
  [[ "$need_tags" -eq 1 ]] || return 0
  _dk_compose_version_short_into ver
  ver="${ver%$'\r'}"
  if [[ "$ver" =~ ^v?([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    major=$((10#${BASH_REMATCH[1]}))
    minor=$((10#${BASH_REMATCH[2]}))
    patch=$((10#${BASH_REMATCH[3]}))
    if (( major < 2 || (major == 2 && (minor < 24 || (minor == 24 && patch < 4))) )); then
      if (( ${#reasons[@]} > 0 )); then
        reason_text="${reasons[0]}"
        for (( i = 1; i < ${#reasons[@]}; i++ )); do
          reason_text+=", ${reasons[$i]}"
        done
      else
        reason_text="Compose override YAML tags (!override/!reset)"
      fi
      _err "Docker Compose v2.24.4+ is required for ${reason_text} (detected: ${ver})"
      _info "Upgrade Docker Compose (e.g., docker-compose-plugin >= 2.24.4) and retry."
      return 1
    fi
  fi
  return 0
}

_dk_compose_files() {
  local docker_dir mounts_file build_local=0 cpp_on=0 dind_on=0 dind_mode="" ipv6_disabled=0
  _dk_compose_files_result=()
  docker_dir=$(_docker_dir)
  _dk_compose_files_result+=("${_dk_compose_base[@]}")
  if _dk_host_ipv6_disabled; then
    ipv6_disabled=1
    if [[ ! -f "${docker_dir}/docker-compose.no-ipv6-sysctls.yml" ]]; then
      _err "Host kernel has IPv6 disabled, but required Compose override is missing: ${docker_dir}/docker-compose.no-ipv6-sysctls.yml"
      _info "Restore docker/docker-compose.no-ipv6-sysctls.yml (or re-run 'cac update' / install.sh) before continuing."
      return 1
    fi
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.no-ipv6-sysctls.yml")
  fi
  if ! _dk_ssh_enabled; then
    if [[ ! -f "${docker_dir}/docker-compose.no-ssh.yml" ]]; then
      _err "SSH is disabled (CAC_ENABLE_SSH=0), but required Compose override is missing: ${docker_dir}/docker-compose.no-ssh.yml"
      _info "Restore docker/docker-compose.no-ssh.yml (or re-run 'cac update' / install.sh) before continuing."
      return 1
    fi
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.no-ssh.yml")
  fi
  if _dk_should_build_local; then
    build_local=1
    _dk_compose_files_result+=("-f" "${docker_dir}/${_dk_build_file}")
  fi
  if _dk_net_tuning_enabled && [[ -f "${docker_dir}/docker-compose.net-tuning.yml" ]]; then
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.net-tuning.yml")
    if _dk_net_tuning_bbr_enabled && [[ -f "${docker_dir}/docker-compose.net-tuning-bbr.yml" ]]; then
      _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.net-tuning-bbr.yml")
    fi
  fi
  if [[ "${_dk_suppress_cpp_compose:-0}" != "1" ]]; then
    if [[ "${_dk_force_cpp_compose:-0}" == "1" ]]; then
      cpp_on=1
    elif declare -F _dk_cpp_enabled >/dev/null 2>&1 && _dk_cpp_enabled; then
      cpp_on=1
    fi
  fi
  if [[ "$cpp_on" -eq 1 && -f "${docker_dir}/docker-compose.cpp.yml" ]]; then
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.cpp.yml")
    if [[ "$build_local" -eq 1 && -f "${docker_dir}/docker-compose.cpp.build.yml" ]]; then
      _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.cpp.build.yml")
    fi
  fi
  if [[ "$build_local" -eq 1 && -n "${CAC_SEED_CACHE_DIR:-}" && -d "${CAC_SEED_CACHE_DIR}" && -f "${docker_dir}/docker-compose.seed-cache.yml" ]]; then
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.seed-cache.yml")
  fi
  if [[ "${_dk_suppress_dind_compose:-0}" != "1" ]]; then
    if [[ "${_dk_force_dind_compose:-0}" == "1" ]]; then
      dind_on=1
    elif declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
      dind_on=1
    fi
  fi
  if [[ "$dind_on" -eq 1 && -f "${docker_dir}/docker-compose.dind.yml" ]]; then
    dind_mode="${_dk_force_dind_mode:-}"
    if [[ -z "$dind_mode" ]] && declare -F _dk_dind_mode >/dev/null 2>&1; then
      dind_mode="$(_dk_dind_mode)" || return 1
    fi
    dind_mode="${dind_mode:-privileged}"
    _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.dind.yml")
    if [[ "$ipv6_disabled" -eq 1 ]]; then
      if [[ ! -f "${docker_dir}/docker-compose.dind.no-ipv6-sysctls.yml" ]]; then
        _err "Host kernel has IPv6 disabled with DinD enabled, but required Compose override is missing: ${docker_dir}/docker-compose.dind.no-ipv6-sysctls.yml"
        _info "Restore docker/docker-compose.dind.no-ipv6-sysctls.yml (or re-run 'cac update' / install.sh) before continuing."
        return 1
      fi
      _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.dind.no-ipv6-sysctls.yml")
    fi
    if [[ -f "${docker_dir}/docker-compose.dind-${dind_mode}.yml" ]]; then
      _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.dind-${dind_mode}.yml")
    fi
    if [[ "$build_local" -eq 1 && -f "${docker_dir}/docker-compose.dind.build.yml" ]]; then
      _dk_compose_files_result+=("-f" "${docker_dir}/docker-compose.dind.build.yml")
    fi
  fi
  mounts_file="$(_dk_mounts_compose_file)"
  if [[ -f "$mounts_file" ]]; then
    _dk_compose_files_result+=("-f" "$mounts_file")
  fi
}

_dk_normalize_compose_project_name() {
  local raw="${1:-}" norm=""
  norm="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-')"
  while [[ -n "$norm" && "${norm:0:1}" != [a-z0-9] ]]; do
    norm="${norm:1}"
  done
  printf '%s\n' "$norm"
}

_dk_default_compose_project() {
  local base=""
  base="$(_dk_normalize_compose_project_name "$(basename "$(_docker_dir)")")"
  printf '%s\n' "${base:-docker}"
}

_dk_caller_compose_project_owns_dind_volume() {
  local proj="$1" vol_suffix="" vol_out=""
  [[ -n "$proj" && "$proj" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || return 1
  for vol_suffix in cac_dind_data cac_dind_rootless_data cac_dind_rootless_meta; do
    vol_out="$(_dk_host_docker volume inspect -f '{{.Name}}|{{index .Labels "com.docker.compose.project"}}|{{index .Labels "com.docker.compose.volume"}}' "${proj}_${vol_suffix}" 2>/dev/null || true)"
    vol_out="${vol_out//$'\r'/}"
    vol_out="${vol_out%%$'\n'*}"
    if [[ "$vol_out" == "${proj}_${vol_suffix}|${proj}|${vol_suffix}" ]]; then
      return 0
    fi
  done
  return 1
}

_dk_existing_compose_project() {
  local include_dind=0 extra_dir=""
  local -a owned_dirs=() owned_dirs_real=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --include-dind)
        include_dind=1
        shift
        ;;
      --extra-dir)
        extra_dir="${2:-}"
        if [[ -n "$extra_dir" ]]; then
          owned_dirs+=("$extra_dir")
          owned_dirs_real+=("$(cd -P "$extra_dir" 2>/dev/null && pwd || printf '%s' "$extra_dir")")
        fi
        shift 2
        ;;
      *)
        shift
        ;;
    esac
  done

  local docker_dir="" docker_dir_real="" net_name="" main_name="" dind_name=""
  local entry="" cname="" raw="" proj="" svc="" workdir="" cfg_files=""
  local workdir_real="" cfg_item="" cfg_dir="" cfg_dir_real="" owned=0 od="" odr=""
  local found_proj="" found_cname=""
  local -a candidates=()

  docker_dir="$(_docker_dir)"
  docker_dir_real="$(cd -P "$docker_dir" 2>/dev/null && pwd || printf '%s' "$docker_dir")"
  owned_dirs=("$docker_dir" ${owned_dirs[@]+"${owned_dirs[@]}"})
  owned_dirs_real=("$docker_dir_real" ${owned_dirs_real[@]+"${owned_dirs_real[@]}"})

  net_name="${CAC_NET_CONTAINER_NAME:-$(_dk_read_env CAC_NET_CONTAINER_NAME 2>/dev/null || true)}"
  net_name="${net_name:-boris-net}"
  main_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME 2>/dev/null || true)}"
  main_name="${main_name:-boris-main}"
  candidates+=("${net_name}:${_dk_net_service}" "${main_name}:${_dk_service}")

  if [[ "$include_dind" -eq 1 || "${_dk_force_dind_compose:-0}" == "1" ]] ||
     { [[ "${_dk_suppress_dind_compose:-0}" != "1" ]] && declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; }; then
    if declare -F _dk_dind_container_name >/dev/null 2>&1; then
      dind_name="$(_dk_dind_container_name 2>/dev/null || true)"
    else
      dind_name="${CAC_DIND_CONTAINER_NAME:-$(_dk_read_env CAC_DIND_CONTAINER_NAME 2>/dev/null || true)}"
      dind_name="${dind_name:-boris-dind}"
    fi
    [[ -n "$dind_name" ]] && candidates+=("${dind_name}:dind")
  fi

  local -a inspect_names=()
  for entry in "${candidates[@]}"; do
    cname="${entry%%:*}"
    [[ -n "$cname" ]] && inspect_names+=("$cname")
  done
  local raw_lines=""
  if (( ${#inspect_names[@]} > 0 )); then
    raw_lines="$(_dk_host_docker inspect -f '{{.Name}}|{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}|{{index .Config.Labels "com.docker.compose.project.config_files"}}' "${inspect_names[@]}" 2>/dev/null || true)"
  fi

  local inspected_name=""
  while IFS= read -r raw; do
    raw="${raw//$'\r'/}"
    [[ "$raw" == *"|"* ]] || continue
    IFS='|' read -r inspected_name proj svc workdir cfg_files <<<"$raw"
    inspected_name="${inspected_name#/}"
    [[ -n "$inspected_name" && -n "$proj" && "$proj" != "<no value>" && "$proj" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || continue
    cname=""
    for entry in "${candidates[@]}"; do
      if [[ "${entry%%:*}" == "$inspected_name" && "${entry#*:}" == "$svc" ]]; then
        cname="${entry%%:*}"
        break
      fi
    done
    [[ -n "$cname" ]] || continue

    owned=0
    if [[ -n "$workdir" && "$workdir" != "<no value>" ]]; then
      workdir_real="$(cd -P "$workdir" 2>/dev/null && pwd || printf '%s' "$workdir")"
      for od in "${owned_dirs[@]}"; do
        [[ "$workdir" == "$od" ]] && { owned=1; break; }
      done
      if [[ "$owned" -eq 0 ]]; then
        for odr in "${owned_dirs_real[@]}"; do
          [[ "$workdir_real" == "$odr" ]] && { owned=1; break; }
        done
      fi
    fi
    if [[ "$owned" -eq 0 && -n "$cfg_files" && "$cfg_files" != "<no value>" ]]; then
      while IFS= read -r cfg_item; do
        [[ -n "$cfg_item" ]] || continue
        cfg_dir="$(dirname "$cfg_item")"
        cfg_dir_real="$(cd -P "$cfg_dir" 2>/dev/null && pwd || printf '%s' "$cfg_dir")"
        for od in "${owned_dirs[@]}"; do
          [[ "$cfg_dir" == "$od" ]] && { owned=1; break 2; }
        done
        for odr in "${owned_dirs_real[@]}"; do
          [[ "$cfg_dir_real" == "$odr" ]] && { owned=1; break 2; }
        done
      done < <(printf '%s\n' "$cfg_files" | tr ',' '\n')
    fi
    [[ "$owned" -eq 1 ]] || continue

    if [[ -n "$found_proj" && "$proj" != "$found_proj" ]]; then
      _err "Conflicting Compose project labels across stack containers (${found_cname}=${found_proj}, ${cname}=${proj}); resolve the conflict or set COMPOSE_PROJECT_NAME (or CAC_COMPOSE_PROJECT_NAME) in docker/.env"
      return 1
    fi
    found_proj="$proj"
    found_cname="$cname"
  done <<<"$raw_lines"

  [[ -n "$found_proj" ]] && printf '%s\n' "$found_proj"
  return 0
}

# shellcheck disable=SC2120
_dk_resolve_compose_project() {
  local include_dind_flag="" existing_proj="" explicit_proj="" saved_proj="" caller_proj="" default_proj=""
  [[ "${1:-}" == "--include-dind" ]] && include_dind_flag="--include-dind"

  if [[ -n "${_dk_pinned_compose_project:-}" ]]; then
    printf '%s\n' "$_dk_pinned_compose_project"
    return 0
  fi

  explicit_proj="${CAC_COMPOSE_PROJECT_NAME:-$(_dk_read_env CAC_COMPOSE_PROJECT_NAME 2>/dev/null || true)}"
  if [[ -n "$explicit_proj" ]]; then
    if [[ ! "$explicit_proj" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
      _err "Invalid CAC_COMPOSE_PROJECT_NAME: ${explicit_proj}"
      return 1
    fi
    printf '%s\n' "$explicit_proj"
    return 0
  fi

  # Honor explicit COMPOSE_PROJECT_NAME saved in docker/.env (including as manual conflict resolution)
  # before inspecting container labels; returning empty lets Docker Compose read it from docker/.env.
  saved_proj="$(_dk_read_env COMPOSE_PROJECT_NAME 2>/dev/null || true)"
  if [[ -n "$saved_proj" ]]; then
    return 0
  fi

  existing_proj="$(_dk_existing_compose_project ${include_dind_flag:+"$include_dind_flag"})" || return 1
  if [[ -n "$existing_proj" ]]; then
    printf '%s\n' "$existing_proj"
    return 0
  fi

  caller_proj="${COMPOSE_PROJECT_NAME:-}"
  if [[ -n "$caller_proj" ]]; then
    default_proj="$(_dk_default_compose_project)"
    if [[ "$caller_proj" != "$default_proj" ]] && _dk_caller_compose_project_owns_dind_volume "$caller_proj"; then
      printf '%s\n' "$caller_proj"
      return 0
    fi
  fi

  return 0
}

_dk_persist_compose_project_if_needed() {
  local proj="$1" best_effort="${2:-0}" explicit_proj="" saved_proj="" default_proj=""
  [[ -n "$proj" ]] || return 0
  explicit_proj="${CAC_COMPOSE_PROJECT_NAME:-$(_dk_read_env CAC_COMPOSE_PROJECT_NAME 2>/dev/null || true)}"
  if [[ -n "$explicit_proj" ]]; then
    return 0
  fi
  saved_proj="$(_dk_read_env COMPOSE_PROJECT_NAME 2>/dev/null || true)"
  default_proj="$(_dk_default_compose_project)"
  if [[ -n "$saved_proj" || "$proj" == "$default_proj" ]]; then
    return 0
  fi
  if [[ -n "${_dk_env_file:-}" && -f "$_dk_env_file" && -w "$_dk_env_file" ]] &&
     _dk_write_env COMPOSE_PROJECT_NAME "$proj" >/dev/null 2>&1; then
    _info "Preserved Compose project name '${proj}' in docker/.env"
    return 0
  fi
  if [[ "$best_effort" -eq 1 ]]; then
    _warn "Existing stack uses non-default Compose project '${proj}', but docker/.env could not be updated; set COMPOSE_PROJECT_NAME=${proj} in docker/.env before running 'cac docker start' to retain project-scoped volumes"
    return 0
  fi
  _err "Existing stack uses non-default Compose project '${proj}', but docker/.env could not be updated"
  _info "Set COMPOSE_PROJECT_NAME=${proj} in docker/.env and retry."
  return 1
}

_dk_preserve_existing_compose_project() {
  local best_effort=0 include_dind_flag="" explicit_proj="" discovered_proj="" saved_proj="" caller_proj="" default_proj=""
  _dk_preserved_compose_project=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --best-effort) best_effort=1; shift ;;
      --include-dind) include_dind_flag="--include-dind"; shift ;;
      *) shift ;;
    esac
  done

  if [[ -n "${_dk_pinned_compose_project:-}" ]]; then
    _dk_preserved_compose_project="$_dk_pinned_compose_project"
    return 0
  fi

  explicit_proj="${CAC_COMPOSE_PROJECT_NAME:-$(_dk_read_env CAC_COMPOSE_PROJECT_NAME 2>/dev/null || true)}"
  if [[ -n "$explicit_proj" ]]; then
    if [[ ! "$explicit_proj" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
      _err "Invalid CAC_COMPOSE_PROJECT_NAME: ${explicit_proj}"
      return 1
    fi
    _dk_preserved_compose_project="$explicit_proj"
    return 0
  fi

  saved_proj="$(_dk_read_env COMPOSE_PROJECT_NAME 2>/dev/null || true)"
  if [[ -n "$saved_proj" ]]; then
    return 0
  fi

  discovered_proj="$(_dk_existing_compose_project ${include_dind_flag:+"$include_dind_flag"})" || return 1
  default_proj="$(_dk_default_compose_project)"

  if [[ -z "$discovered_proj" ]]; then
    caller_proj="${COMPOSE_PROJECT_NAME:-}"
    if [[ -n "$caller_proj" && "$caller_proj" != "$default_proj" ]] && _dk_caller_compose_project_owns_dind_volume "$caller_proj"; then
      discovered_proj="$caller_proj"
    fi
  fi

  if [[ -z "$discovered_proj" ]]; then
    return 0
  fi

  _dk_persist_compose_project_if_needed "$discovered_proj" "$best_effort" || return 1
  _dk_preserved_compose_project="$discovered_proj"
  return 0
}

# Resolve static Compose invocation arguments once for a bounded polling loop.
# Callers declare local _dk_compose_prepared=1 and the _dk_prepared_* variables so
# cached state is strictly scoped to that wait call and never leaks to later commands.
_dk_compose_prepare_context() {
  _dk_compose_files || return 1
  _dk_prepared_compose_files=("${_dk_compose_files_result[@]}")
  _dk_compose_assert_yaml_tags_supported "${_dk_prepared_compose_files[@]}" || return 1
  _dk_prepared_workspace_host="$(_dk_workspace_host_abs 2>/dev/null || printf '%s' "${CAC_WORKSPACE_HOST:-/tmp}")"
  _dk_docker_platform_into _dk_prepared_platform || return 1
  _dk_prepared_uid="$(_dk_runtime_uid)"
  _dk_prepared_gid="$(_dk_runtime_gid)"
  _dk_prepared_dind_mode="privileged"
  _dk_prepared_dind_ws_mode="rw"
  if declare -F _dk_dind_mode >/dev/null 2>&1; then
    _dk_prepared_dind_mode="${_dk_force_dind_mode:-$(_dk_dind_mode 2>/dev/null || echo privileged)}"
  fi
  if declare -F _dk_dind_workspace_mode >/dev/null 2>&1; then
    _dk_prepared_dind_ws_mode="$(_dk_dind_workspace_mode)"
  fi
  _dk_prepared_base_image="$(_dk_resolved_base_image_ref)"
  _dk_prepared_net_image="$(_dk_resolved_net_image_ref)"
  _dk_prepared_cpp_image="$(_dk_resolved_cpp_image_ref)"
  _dk_prepared_dind_image="$(_dk_resolved_dind_image_ref privileged)"
  _dk_prepared_dind_rootless_image="$(_dk_resolved_dind_image_ref rootless)"
  _dk_prepared_image_version="${CAC_IMAGE_VERSION:-$(_dk_effective_image_tag)}"
  _dk_prepared_ssh_bind="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND 2>/dev/null || true)}"
  _dk_prepared_compose_project="$(_dk_resolve_compose_project)" || return 1
}

_dk_compose() {
  local workspace_host platform data_dir_abs subcmd="${1:-}" dind_mode="privileged" dind_ws_mode="rw"
  local runtime_uid runtime_gid ssh_bind_raw="" existing_proj=""
  local resolved_base_img="" resolved_net_img="" resolved_cpp_img="" resolved_dind_img="" resolved_dind_rl_img="" resolved_image_ver=""
  local -a files=() compose_extra_env=() compose_unset_env=()
  if [[ "${_dk_compose_prepared:-0}" == "1" ]]; then
    files=("${_dk_prepared_compose_files[@]}")
    workspace_host="$_dk_prepared_workspace_host"
    platform="$_dk_prepared_platform"
    runtime_uid="$_dk_prepared_uid"
    runtime_gid="$_dk_prepared_gid"
    dind_mode="$_dk_prepared_dind_mode"
    dind_ws_mode="$_dk_prepared_dind_ws_mode"
    resolved_base_img="${_dk_prepared_base_image:-$(_dk_resolved_base_image_ref)}"
    resolved_net_img="${_dk_prepared_net_image:-$(_dk_resolved_net_image_ref)}"
    resolved_cpp_img="${_dk_prepared_cpp_image:-$(_dk_resolved_cpp_image_ref)}"
    resolved_dind_img="${_dk_prepared_dind_image:-$(_dk_resolved_dind_image_ref privileged)}"
    resolved_dind_rl_img="${_dk_prepared_dind_rootless_image:-$(_dk_resolved_dind_image_ref rootless)}"
    resolved_image_ver="${_dk_prepared_image_version:-v${CAC_VERSION:-dev}}"
    ssh_bind_raw="${_dk_prepared_ssh_bind:-}"
    existing_proj="${_dk_prepared_compose_project:-}"
  else
    case "$subcmd" in
      up|create|run|restart)
        _dk_mounts_refresh_compose || return 1
        _dk_sync_secret_files || return 1
        ;;
    esac
    _dk_compose_files || return 1
    files=("${_dk_compose_files_result[@]}")
    _dk_compose_assert_yaml_tags_supported "${files[@]}" || return 1
    case "$subcmd" in
      stop|down|logs|ps|images|rm|config|build)
        workspace_host="$(_dk_workspace_host_abs 2>/dev/null || printf '%s' "${CAC_WORKSPACE_HOST:-/tmp}")"
        ;;
      *)
        if [[ "${_dk_net_only_compose:-0}" == "1" ]]; then
          workspace_host="$(_dk_workspace_host_abs 2>/dev/null || printf '%s' "${CAC_WORKSPACE_HOST:-/tmp}")"
        else
          workspace_host=$(_dk_workspace_host_abs) || return 1
        fi
        ;;
    esac
    _dk_docker_platform_into platform || return 1
    runtime_uid="$(_dk_runtime_uid)"
    runtime_gid="$(_dk_runtime_gid)"
    if declare -F _dk_dind_mode >/dev/null 2>&1; then
      dind_mode="${_dk_force_dind_mode:-$(_dk_dind_mode 2>/dev/null || echo privileged)}"
    fi
    if declare -F _dk_dind_workspace_mode >/dev/null 2>&1; then
      dind_ws_mode="$(_dk_dind_workspace_mode)"
    fi
    resolved_base_img="$(_dk_resolved_base_image_ref)"
    resolved_net_img="$(_dk_resolved_net_image_ref)"
    resolved_cpp_img="$(_dk_resolved_cpp_image_ref)"
    resolved_dind_img="$(_dk_resolved_dind_image_ref privileged)"
    resolved_dind_rl_img="$(_dk_resolved_dind_image_ref rootless)"
    resolved_image_ver="${CAC_IMAGE_VERSION:-$(_dk_effective_image_tag)}"
    ssh_bind_raw="${CAC_HOST_SSH_BIND:-$(_dk_read_env CAC_HOST_SSH_BIND 2>/dev/null || true)}"
    existing_proj="$(_dk_resolve_compose_project)" || return 1
  fi
  case "$subcmd" in
    up|create|run)
      data_dir_abs="$(_dk_data_dir_abs)" || return 1
      _dk_assert_safe_data_dir_path "$data_dir_abs" || return 1
      if [[ "${_dk_net_only_compose:-0}" != "1" ]]; then
        _dk_assert_safe_host_mount_path "$workspace_host" "/workspace" CAC_ALLOW_UNSAFE_WORKSPACE || return 1
      fi
      if [[ "${_dk_suppress_dind_compose:-0}" != "1" ]] && declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
        _dk_dind_assert_mode_allowed "$dind_mode" || return 1
        if [[ "${_dk_skip_dind_host_preflight:-0}" != "1" ]] && declare -F _dk_dind_preflight_rootless_host >/dev/null 2>&1; then
          _dk_dind_preflight_rootless_host "$dind_mode" || return 1
        fi
        [[ "${_dk_net_only_compose:-0}" != "1" ]] && _dk_dind_warn_sensitive_workspace "$workspace_host"
      fi
      mkdir -p "${data_dir_abs}/root" "${data_dir_abs}/home" 2>/dev/null || true
      ;;
  esac
  if [[ "$subcmd" == up && -n "${_dk_restore_main:-}" ]]; then
    resolved_base_img="$_dk_restore_main"
    resolved_cpp_img="$_dk_restore_main"
    resolved_net_img="$_dk_restore_net"
    if [[ "$_dk_restore_dind" != - ]]; then
      resolved_dind_img="$_dk_restore_dind"
      resolved_dind_rl_img="$_dk_restore_dind"
    fi
  fi
  if [[ "$ssh_bind_raw" == "localhost" ]]; then
    compose_extra_env+=(CAC_HOST_SSH_BIND=127.0.0.1)
  fi
  compose_unset_env=(
    -u DOCKER_HOST -u DOCKER_CONTEXT
    -u COMPOSE_ENV_FILES -u COMPOSE_DISABLE_ENV_FILE
    -u COMPOSE_FILE -u COMPOSE_PROFILES -u COMPOSE_PATH_SEPARATOR -u COMPOSE_IGNORE_ORPHANS
    -u PROXY_URI -u CAC_SINGBOX_CONFIG_B64
    -u CAC_SSH_PASSWORD -u CAC_ROOT_PASSWORD -u CAC_ROOT_PASSWORD_HASH
  )
  if [[ -n "$existing_proj" ]]; then
    compose_extra_env+=(COMPOSE_PROJECT_NAME="$existing_proj")
  else
    compose_unset_env+=(-u COMPOSE_PROJECT_NAME)
  fi
  env "${compose_unset_env[@]}" \
    BUILDKIT_PROGRESS="${BUILDKIT_PROGRESS:-plain}" \
    COMPOSE_PROGRESS="${COMPOSE_PROGRESS:-plain}" \
    CAC_DOCKER_PLATFORM="$platform" \
    DOCKER_DEFAULT_PLATFORM="$platform" \
    CAC_IMAGE_VERSION="$resolved_image_ver" \
    CAC_DOCKER_IMAGE="$resolved_base_img" \
    CAC_NET_IMAGE="$resolved_net_img" \
    CAC_CPP_IMAGE="$resolved_cpp_img" \
    CAC_DIND_IMAGE="$resolved_dind_img" \
    CAC_DIND_ROOTLESS_IMAGE="$resolved_dind_rl_img" \
    CAC_WORKSPACE_HOST="$workspace_host" \
    CAC_FAKE_UID="$runtime_uid" \
    CAC_FAKE_GID="$runtime_gid" \
    CAC_DIND_MODE="$dind_mode" \
    CAC_DIND_WORKSPACE_MODE="$dind_ws_mode" \
    ${compose_extra_env[@]+"${compose_extra_env[@]}"} \
    docker compose "${files[@]}" "$@"
}

_dk_timeout_seconds() {
  local value="$1"
  if [[ "$value" =~ ^[0-9]{1,9}$ ]] && (( 10#$value > 0 )); then
    echo "$((10#$value))"
  else
    echo "$2"
  fi
}

_dk_parse_compose_ps_states() {
  local ps_out="$1" dind_on="${2:-0}"
  local ps_svc="" ps_state="" ps_health=""
  _dk_ps_main_state=""
  _dk_ps_main_health=""
  _dk_ps_net_state=""
  _dk_ps_net_health=""
  _dk_ps_dind_state=""
  _dk_ps_dind_health=""
  _dk_ps_unhealthy_svc=""
  _dk_ps_matched_any=0

  while read -r ps_svc ps_state ps_health _; do
    ps_svc="${ps_svc%$'\r'}"
    ps_state="${ps_state%$'\r'}"
    ps_health="${ps_health%$'\r'}"
    case "$ps_svc" in
      "$_dk_service"|"$_dk_net_service") ;;
      dind) [[ "$dind_on" == "1" ]] || continue ;;
      *) continue ;;
    esac
    [[ -n "$ps_state" ]] || continue
    _dk_ps_matched_any=1
    if [[ "$ps_state" == "running" && "$ps_health" == "unhealthy" && -z "$_dk_ps_unhealthy_svc" ]]; then
      _dk_ps_unhealthy_svc="$ps_svc"
    fi
    case "$ps_svc" in
      "$_dk_net_service")
        if [[ "$_dk_ps_net_state" != "running" ]]; then
          _dk_ps_net_state="$ps_state"
          _dk_ps_net_health="$ps_health"
        fi
        ;;
      "$_dk_service")
        if [[ "$_dk_ps_main_state" != "running" ]]; then
          _dk_ps_main_state="$ps_state"
          _dk_ps_main_health="$ps_health"
        fi
        ;;
      dind)
        if [[ "$_dk_ps_dind_state" != "running" ]]; then
          _dk_ps_dind_state="$ps_state"
          _dk_ps_dind_health="$ps_health"
        fi
        ;;
    esac
  done <<<"$ps_out"
}

_dk_query_compose_service_states() {
  local dind_on="${1:-0}" ps_out=""
  if [[ "${_dk_compose_prepared:-0}" != "1" ]] && _dk_fn_has_marker _dk_compose "_dk_compose_files_result"; then
    local _dk_compose_prepared=1 _dk_prepared_workspace_host="" _dk_prepared_platform="" _dk_prepared_ssh_bind="" _dk_prepared_compose_project=""
    local _dk_prepared_uid="" _dk_prepared_gid="" _dk_prepared_dind_mode="privileged" _dk_prepared_dind_ws_mode="rw"
    local _dk_prepared_base_image="" _dk_prepared_net_image="" _dk_prepared_cpp_image="" _dk_prepared_dind_image="" _dk_prepared_dind_rootless_image="" _dk_prepared_image_version=""
    local -a _dk_prepared_compose_files=()
    if _dk_compose_prepare_context 2>/dev/null; then
      ps_out="$(_dk_compose ps --all --format '{{.Service}} {{.State}} {{.Health}}' 2>/dev/null || true)"
      _dk_parse_compose_ps_states "$ps_out" "$dind_on"
      return 0
    fi
  fi
  ps_out="$(_dk_compose ps --all --format '{{.Service}} {{.State}} {{.Health}}' 2>/dev/null || true)"
  _dk_parse_compose_ps_states "$ps_out" "$dind_on"
}

# Batch read-only container metadata for stack services in a single `docker inspect`.
# Missing containers are skipped without failing; existing services keep their fields.
_dk_inspect_stack_containers() {
  local include_dind="${1:-0}"
  local main_name="" net_name="" dind_name="" raw="" line=""
  local cname="" svc="" st="" hl="" img_id="" img_ref="" ws=""
  local -a names=()

  _dk_insp_main_found=0
  _dk_insp_main_state="not created"
  _dk_insp_main_health=""
  _dk_insp_main_img_id=""
  _dk_insp_main_img_ref=""
  _dk_insp_main_workspace=""
  _dk_insp_net_found=0
  _dk_insp_net_state="not created"
  _dk_insp_net_health=""
  _dk_insp_dind_found=0
  _dk_insp_dind_state="not created"
  _dk_insp_dind_health=""

  main_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME 2>/dev/null || true)}"
  main_name="${main_name:-boris-main}"
  net_name="${CAC_NET_CONTAINER_NAME:-$(_dk_read_env CAC_NET_CONTAINER_NAME 2>/dev/null || true)}"
  net_name="${net_name:-boris-net}"
  names=("$main_name" "$net_name")
  if [[ "$include_dind" == "1" ]]; then
    if declare -F _dk_dind_container_name >/dev/null 2>&1; then
      dind_name="$(_dk_dind_container_name 2>/dev/null || true)"
    else
      dind_name="${CAC_DIND_CONTAINER_NAME:-$(_dk_read_env CAC_DIND_CONTAINER_NAME 2>/dev/null || true)}"
    fi
    dind_name="${dind_name:-boris-dind}"
    names+=("$dind_name")
  fi

  raw="$(_dk_host_docker inspect -f '{{.Name}}|{{index .Config.Labels "com.docker.compose.service"}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}|{{.Image}}|{{.Config.Image}}|{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}' "${names[@]}" 2>/dev/null || true)"
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ "$line" == *"|"* ]] || continue
    IFS='|' read -r cname svc st hl img_id img_ref ws <<<"$line"
    cname="${cname#/}"
    [[ "$svc" == "<no value>" ]] && svc=""
    if [[ "$cname" == "$main_name" || "$svc" == "$_dk_service" ]]; then
      _dk_insp_main_found=1
      _dk_insp_main_state="${st:-not created}"
      _dk_insp_main_health="$hl"
      _dk_insp_main_img_id="$img_id"
      _dk_insp_main_img_ref="$img_ref"
      _dk_insp_main_workspace="$ws"
    elif [[ "$cname" == "$net_name" || "$svc" == "$_dk_net_service" ]]; then
      _dk_insp_net_found=1
      _dk_insp_net_state="${st:-not created}"
      _dk_insp_net_health="$hl"
    elif [[ "$include_dind" == "1" && ( "$cname" == "$dind_name" || "$svc" == "dind" ) ]]; then
      _dk_insp_dind_found=1
      _dk_insp_dind_state="${st:-not created}"
      _dk_insp_dind_health="$hl"
    fi
  done <<<"$raw"
}

_dk_wait_runtime_ready() {
  local last_restart_id="" initial_restarts=0 restart_id="" restarts=""
  local net_state="" dind_state="" state="" runtime_rc="" runtime_user="" runtime_home="" phase="" detail="" last_detail="" dind_on=0
  local timeout_sec="" deadline=0
  local _dk_compose_prepared=1 _dk_prepared_workspace_host="" _dk_prepared_platform="" _dk_prepared_ssh_bind="" _dk_prepared_compose_project=""
  local _dk_prepared_uid="" _dk_prepared_gid="" _dk_prepared_dind_mode="privileged" _dk_prepared_dind_ws_mode="rw"
  local _dk_prepared_base_image="" _dk_prepared_net_image="" _dk_prepared_cpp_image="" _dk_prepared_dind_image="" _dk_prepared_dind_rootless_image="" _dk_prepared_image_version=""
  local -a _dk_prepared_compose_files=()

  runtime_user="$(_dk_runtime_user_name)"
  runtime_home="${CAC_FAKE_HOME:-$(_dk_read_env CAC_FAKE_HOME)}"
  runtime_home="${runtime_home:-/home/${runtime_user}}"
  if declare -F _dk_dind_enabled >/dev/null 2>&1 && _dk_dind_enabled; then
    dind_on=1
  fi
  _dk_compose_prepare_context || return 1

  timeout_sec="$(_dk_timeout_seconds "${CAC_RUNTIME_READY_TIMEOUT:-}" 90)"
  deadline=$((SECONDS + timeout_sec))

  while true; do
    _dk_query_compose_service_states "$dind_on"
    if [[ -n "$_dk_ps_unhealthy_svc" ]]; then
      _err "$_dk_ps_unhealthy_svc is running but unhealthy"
      return 1
    fi
    net_state="$_dk_ps_net_state"
    [[ "$net_state" == "running" && "$_dk_ps_net_health" == "starting" ]] && net_state="starting"
    state="$_dk_ps_main_state"
    [[ "$state" == "running" && "$_dk_ps_main_health" == "starting" ]] && state="starting"
    dind_state="$_dk_ps_dind_state"
    [[ "$dind_state" == "running" && "$_dk_ps_dind_health" == "starting" ]] && dind_state="starting"

    if [[ "$net_state" != "running" ]]; then
      phase="gateway"
      detail="${net_state:-starting}"
    elif [[ "$dind_on" -eq 1 && "$dind_state" != "running" ]]; then
      phase="dind"
      detail="${dind_state:-starting}"
    elif [[ "$state" != "running" ]]; then
      phase="state"
      detail="${state:-starting}"
    else
      local _rem_sec=$(( deadline - SECONDS )) _inner_tries=1
      (( _rem_sec < 1 )) && _rem_sec=1
      _inner_tries=$(( _rem_sec * 2 ))
      (( _inner_tries > 6 )) && _inner_tries=6
      runtime_rc="$(
        _dk_compose exec -T -u "$runtime_user" -e CAC_RUNTIME_HOME="$runtime_home" -e CAC_WAIT_TRIES="$_inner_tries" "$_dk_service" sh -c \
          'i=0; max="${CAC_WAIT_TRIES:-1}"; rc=1; while [ "$i" -lt "$max" ]; do if test "$(id -u)" != "0" && test -f /run/cac/runtime-ready && test "$(cat /run/cac/runtime-ready)" = "$(awk '\''{print $22}'\'' /proc/1/stat)" && test -f "$CAC_RUNTIME_HOME/.cac-env" && test -d "$CAC_RUNTIME_HOME/.cac/shim-bin"; then rc=0; break; fi; i=$((i + 1)); [ "$i" -lt "$max" ] && sleep 0.5; done; printf "%s" "$rc"' \
          2>/dev/null | tr -d '\r\n'
      )"
      if [[ "$runtime_rc" == "0" ]]; then
        return 0
      fi
      phase="runtime"
      detail="${runtime_rc:-waiting}"
    fi

    if [[ "$detail" == restarting ]]; then
      local service="$_dk_service" cid=""
      case "$phase" in gateway) service="$_dk_net_service" ;; dind) service=dind ;; esac
      cid="$(_dk_compose ps -aq "$service" 2>/dev/null || true)"
      if [[ "$cid" =~ ^[a-f0-9]{12,64}$ ]]; then
        read -r restart_id restarts <<<"$(_dk_host_docker inspect -f '{{.Id}} {{.RestartCount}}' "$cid" 2>/dev/null || true)"
        if [[ -n "$restart_id" && "$restarts" =~ ^[0-9]+$ ]]; then
          if [[ "$restart_id" != "$last_restart_id" ]]; then
            initial_restarts="$restarts"
            last_restart_id="$restart_id"
          elif (( restarts - initial_restarts >= 3 )); then
            _err "$service restarted repeatedly during startup (restart count $restarts)"
            return 1
          fi
        fi
      fi
    fi
    if [[ "$phase:$detail" != "$last_detail" ]]; then
      case "$phase" in
        gateway) _info "Waiting for network gateway state: \033[1m${detail}\033[0m" ;;
        dind)    _info "Waiting for isolated DinD sidecar state: \033[1m${detail}\033[0m" ;;
        state)   _info "Waiting for main container state: \033[1m${detail}\033[0m" ;;
        runtime) _info "Container running; waiting for workstation runtime environment..." ;;
      esac
      last_detail="$phase:$detail"
    fi
    (( SECONDS >= deadline )) && break
    sleep 0.5
  done
  return 1
}

_dk_wait_net_ready() {
  local net_state="" ready_rc="" singbox_enabled="" ps_out="" ps_svc="" ps_state="" timeout_sec="" deadline=0
  local _dk_compose_prepared=1 _dk_prepared_workspace_host="" _dk_prepared_platform="" _dk_prepared_ssh_bind="" _dk_prepared_compose_project=""
  local _dk_prepared_uid="" _dk_prepared_gid="" _dk_prepared_dind_mode="privileged" _dk_prepared_dind_ws_mode="rw"
  local _dk_prepared_base_image="" _dk_prepared_net_image="" _dk_prepared_cpp_image="" _dk_prepared_dind_image="" _dk_prepared_dind_rootless_image="" _dk_prepared_image_version=""
  local -a _dk_prepared_compose_files=()

  singbox_enabled="${SINGBOX_ENABLE:-$(_dk_read_env SINGBOX_ENABLE)}"
  singbox_enabled="${singbox_enabled:-1}"
  [[ "$singbox_enabled" == "0" || "$singbox_enabled" == "1" ]] || {
    _err "Invalid SINGBOX_ENABLE value: ${singbox_enabled} (expected 0 or 1)"
    return 1
  }
  _dk_compose_prepare_context || return 1

  timeout_sec="$(_dk_timeout_seconds "${CAC_NET_READY_TIMEOUT:-}" 60)"
  deadline=$((SECONDS + timeout_sec))

  while true; do
    net_state=""
    ps_out="$(_dk_compose ps --all --format '{{.Service}} {{.State}}' 2>/dev/null || true)"
    while read -r ps_svc ps_state _; do
      ps_state="${ps_state%$'\r'}"
      if [[ "$ps_svc" == "$_dk_net_service" && "$net_state" != "running" ]]; then
        net_state="$ps_state"
      fi
    done <<<"$ps_out"
    if [[ "$net_state" == "running" ]]; then
      local _net_rem=$(( deadline - SECONDS )) _net_tries=1
      (( _net_rem < 1 )) && _net_rem=1
      _net_tries=$(( _net_rem * 2 ))
      (( _net_tries > 6 )) && _net_tries=6
      ready_rc="$(
        _dk_compose exec -T -e SINGBOX_ENABLE="$singbox_enabled" -e CAC_WAIT_TRIES="$_net_tries" "$_dk_net_service" sh -c \
          'i=0; max="${CAC_WAIT_TRIES:-1}"; rc=1; while [ "$i" -lt "$max" ]; do if [ -x /usr/local/bin/net-entrypoint.sh ] && grep -q -- "--healthcheck" /usr/local/bin/net-entrypoint.sh 2>/dev/null; then /usr/local/bin/net-entrypoint.sh --healthcheck && { rc=0; break; }; else if test -f /run/cac-net/ready && test "$(cat /run/cac-net/ready)" = "$(awk '\''{print $22}'\'' /proc/1/stat)" && { [ "$SINGBOX_ENABLE" != "1" ] || { ip -o link show tun0 >/dev/null 2>&1 && pgrep -x sing-box >/dev/null 2>&1; }; }; then rc=0; break; fi; fi; i=$((i + 1)); [ "$i" -lt "$max" ] && sleep 0.5; done; printf "%s" "$rc"' \
          2>/dev/null | tr -d '\r\n'
      )"
      [[ "$ready_rc" == "0" ]] && return 0
    fi
    (( SECONDS >= deadline )) && break
    sleep 0.5
  done
  return 1
}

_dk_check_main_net_restart_drift() {
  local container_name="" target_ref="" raw_inspect="" line="" k="" v="" desired="" drifted=""
  container_name="${CAC_CONTAINER_NAME:-$(_dk_read_env CAC_CONTAINER_NAME)}"
  container_name="${container_name:-boris-main}"
  if [[ ${#_dk_compose_base[@]} -gt 0 ]]; then
    target_ref="$(_dk_compose ps -aq "$_dk_service" 2>/dev/null | head -n 1 || true)"
    target_ref="${target_ref%$'\r'}"
  fi
  target_ref="${target_ref:-$container_name}"
  raw_inspect="$(_dk_host_docker inspect -f '{{range .Config.Env}}ENV:{{println .}}{{end}}{{range .NetworkSettings.Networks}}IP:{{println .IPAddress}}{{end}}' "$target_ref" 2>/dev/null || true)"
  [[ -n "$raw_inspect" ]] || return 0

  local run_gw="" run_main="" run_lan="" run_ssh_port="" run_ssh_en="" run_ips="" ip_matched=0 ip_item=""
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "$line" in
      ENV:*)
        line="${line#ENV:}"
        [[ "$line" == *=* ]] || continue
        k="${line%%=*}"
        v="${line#*=}"
        case "$k" in
          CAC_GATEWAY_IP) run_gw="$v" ;;
          CAC_MAIN_IP) run_main="$v" ;;
          CAC_LAN_SUBNET) run_lan="$v" ;;
          CAC_SSH_CONTAINER_PORT) run_ssh_port="$v" ;;
          CAC_ENABLE_SSH) run_ssh_en="$v" ;;
        esac
        ;;
      IP:*)
        ip_item="${line#IP:}"
        [[ -n "$ip_item" ]] && run_ips+="${run_ips:+,}${ip_item}"
        ;;
    esac
  done <<<"$raw_inspect"

  if [[ -n "$run_gw" ]]; then
    desired="${CAC_GATEWAY_IP:-$(_dk_read_env CAC_GATEWAY_IP)}"
    desired="${desired:-192.168.188.2}"
    [[ "$run_gw" != "$desired" ]] && drifted+="  - CAC_GATEWAY_IP: running=${run_gw} vs config=${desired}"$'\n'
  fi
  desired="${CAC_MAIN_IP:-$(_dk_read_env CAC_MAIN_IP)}"
  desired="${desired:-192.168.188.10}"
  if [[ -n "$run_main" ]]; then
    [[ "$run_main" != "$desired" ]] && drifted+="  - CAC_MAIN_IP: running=${run_main} vs config=${desired}"$'\n'
  elif [[ -n "$run_ips" ]]; then
    ip_matched=0
    case ",${run_ips}," in
      *",${desired},"*) ip_matched=1 ;;
    esac
    [[ "$ip_matched" -eq 0 ]] && drifted+="  - CAC_MAIN_IP: running=${run_ips} vs config=${desired}"$'\n'
  fi
  if [[ -n "$run_lan" ]]; then
    desired="${CAC_LAN_SUBNET:-$(_dk_read_env CAC_LAN_SUBNET)}"
    desired="${desired:-192.168.188.0/24}"
    [[ "$run_lan" != "$desired" ]] && drifted+="  - CAC_LAN_SUBNET: running=${run_lan} vs config=${desired}"$'\n'
  fi
  if [[ -n "$run_ssh_port" ]]; then
    desired="${CAC_SSH_CONTAINER_PORT:-$(_dk_read_env CAC_SSH_CONTAINER_PORT)}"
    desired="${desired:-22}"
    [[ "$run_ssh_port" != "$desired" ]] && drifted+="  - CAC_SSH_CONTAINER_PORT: running=${run_ssh_port} vs config=${desired}"$'\n'
  fi
  if [[ -n "$run_ssh_en" ]]; then
    desired="${CAC_ENABLE_SSH:-$(_dk_read_env CAC_ENABLE_SSH)}"
    desired="${desired:-1}"
    [[ "$run_ssh_en" != "$desired" ]] && drifted+="  - CAC_ENABLE_SSH: running=${run_ssh_en} vs config=${desired}"$'\n'
  fi

  if [[ -n "$drifted" ]]; then
    _err "Refusing net-only restart: running workstation container (${container_name}) differs from current gateway config:"
    printf '%s' "$drifted" >&2
    _info "Run full stack restart instead so workstation and gateway stay aligned: \033[1mcac docker restart\033[0m"
    return 1
  fi
  return 0
}

_dk_restart_net_only() {
  local workspace_host="" main_state="" proxy_kind="" proxy_source=""
  _dk_init || return 1
  _dk_load_env
  main_state="$(_dk_container_state)"
  case "$main_state" in
    running|restarting|paused)
      _dk_check_main_net_restart_drift || return 1
      ;;
  esac
  proxy_kind="${CAC_PROXY_CONFIG_KIND:-$(_dk_read_env CAC_PROXY_CONFIG_KIND)}"
  proxy_source="${CAC_PROXY_CHAIN_SOURCE:-$(_dk_read_env CAC_PROXY_CHAIN_SOURCE)}"
  if [[ "${_dk_skip_mihomo_refresh:-0}" != "1" && "$proxy_kind" == "mihomo-chain" && -n "$proxy_source" ]]; then
    if [[ -f "$proxy_source" ]]; then
      _info "Refreshing sing-box config from Mihomo YAML: \033[1m${proxy_source}\033[0m"
      if ! _dk_refresh_mihomo_chain_configs "$proxy_source"; then
        _err "Failed to refresh Mihomo proxy chain config from ${proxy_source}; refusing to restart gateway with stale cached config."
        return 1
      fi
      _dk_load_env
    else
      _warn "Mihomo proxy chain source file not found (${proxy_source}); using cached sing-box config."
    fi
  fi
  workspace_host="$(_dk_workspace_host_mounted 2>/dev/null || _dk_workspace_host_abs 2>/dev/null || printf '%s' "${CAC_WORKSPACE_HOST:-/tmp}")"
  _info "Restarting network gateway only (workstation container stays running)..."
  _dk_net_only_compose=1 _dk_skip_dind_host_preflight=1 CAC_WORKSPACE_HOST="$workspace_host" _dk_compose up -d --no-deps --force-recreate "$_dk_net_service" || return 1
  if _dk_wait_net_ready; then
    if [[ "$main_state" == "running" ]]; then
      _ok "Network gateway restarted; workstation container stayed running and reconnected automatically"
    else
      _ok "Network gateway restarted (workstation state: ${main_state:-not created})"
    fi
    return 0
  fi
  _err "Network gateway did not become ready after restart"
  _info "Logs: cac docker net logs"
  return 1
}

# Keep only known startup messages. The ERR trap can include commands with secrets.
_dk_startup_diagnostics() {
  local id ids
  ids="$(_dk_compose ps -aq 2>/dev/null)" || return 1
  [[ -n "$ids" ]] || return 1
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    _dk_host_docker inspect -f '{{.Name}} state={{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}} restarts={{.RestartCount}}{{if .State.Health}} health={{.State.Health.Status}} failures={{.State.Health.FailingStreak}}{{end}}' "$id" 2>/dev/null || continue
    _dk_host_docker logs --tail 80 "$id" 2>&1 | LC_ALL=C awk '
      { sub(/\r$/, "") }
      /^CAC_ENABLE_(DESKTOP|SSH)=1 but (openbox|Xvfb|xauth|dbus-daemon|sshd) is not installed$/ ||
      /^(Xvfb|Openbox|D-Bus session daemon) exited unexpectedly$/ ||
      /^SSH service failed to start$/ { print; next }
      /^\[entrypoint\] failed at line [0-9]+:/ { print substr($0, 1, index($0, ":") - 1); next }
      /^(Xvfb|Openbox) failed to become ready on / { print $1 " failed to become ready"; next }
      /^D-Bus session socket failed to appear at / { print "D-Bus session socket missing"; next }
      {
        if (match($0, /^(Preparing runtime user|Detecting exit geolocation|Writing runtime shims|Starting SSH service|Starting virtual desktop)/)) print substr($0, 1, RLENGTH)
      }
    ' || true
  done <<<"$ids"
}

_dk_abort_startup() {
  local report="" summary=""
  summary="$(_dk_startup_diagnostics)" || true
  if [[ -n "$summary" ]]; then
    printf '%s\n' "$summary" >&2
    if report="$(mktemp "${CAC_DIR:-$HOME/.cac}/startup-failure.XXXXXX" 2>/dev/null)" &&
       printf '%s\n' "$summary" >"$report"; then
      _info "Startup diagnostics: $report"
    fi
  fi
  _warn "Startup readiness failed; stopping the Docker container to avoid a half-started state"
  _dk_compose down >/dev/null 2>&1 || true
}

# Capture only healthy members of this Compose project, before replacing images.
_dk_recovery_snapshot() {
  local id ids rows svc image health privileged main="" net="" dind="-" workspace
  workspace="$(_dk_workspace_host_mounted)" || return 1
  [[ -d "$workspace" && "$workspace" != *$'\n'* ]] || return 1
  ids="$(_dk_compose ps -q)" || return 1
  local -a targets=()
  while IFS= read -r id; do
    [[ "$id" =~ ^[0-9a-f]{12,64}$ ]] || return 1
    targets+=("$id")
  done <<<"$ids"
  rows="$(_dk_host_docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}} {{.Image}} {{if .State.Health}}{{.State.Health.Status}}{{else}}unknown{{end}} {{.HostConfig.Privileged}}' "${targets[@]}")" || return 1
  while read -r svc image health privileged; do
    [[ "$health" == healthy && "$image" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    case "$svc" in
      "$_dk_service") main="$image" ;;
      "$_dk_net_service") net="$image" ;;
      dind)
        if [[ "$(_dk_dind_mode)" == privileged ]]; then
          [[ "$privileged" == true ]] || return 1
        else
          [[ "$privileged" == false ]] || return 1
        fi
        dind="$image" ;;
      *) return 1 ;;
    esac
  done <<<"$rows"
  [[ -n "$main" && -n "$net" ]] || return 1
  if _dk_dind_enabled; then [[ "$dind" != - ]] || return 1
  else [[ "$dind" == - ]] || return 1
  fi
  printf '%s %s %s %s\n' "$main" "$net" "$dind" "$workspace"
}

_dk_recover_stack() {
  [[ -n "${1:-}" ]] || return 0
  local _dk_restore_main _dk_restore_net _dk_restore_dind workspace
  read -r _dk_restore_main _dk_restore_net _dk_restore_dind workspace <<<"$1"
  [[ -d "$workspace" ]] || return 1
  _warn "Trying the previous healthy images and workspace with current settings."
  if CAC_WORKSPACE_HOST="$workspace" \
       _dk_compose up -d --no-build --pull never --force-recreate &&
     CAC_WORKSPACE_HOST="$workspace" _dk_wait_runtime_ready; then
    _warn "Previous images restored. The requested change failed."
    _dk_clip_autostart_if_supported
    return 0
  fi
  _err "Recovery failed. Inspect startup diagnostics before retrying."
  _dk_abort_startup
  return 1
}
