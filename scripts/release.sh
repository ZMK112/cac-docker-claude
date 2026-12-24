#!/usr/bin/env bash
# Prepare a release from a clean main branch. No remote writes without --publish or --resume.
set -euo pipefail
workspace=$PWD
cd "$(dirname "$0")/.."
usage() {
  echo 'Usage: bash scripts/release.sh vX.Y.Z [--prepare | --publish [--deploy] | --resume]'
  echo 'Default: check the version and show the plan. --prepare tests and builds locally.'
}
case "${1:-}" in -h|--help) usage; exit 0 ;; esac
tag="${1:-}"
mode="${2:---dry-run}"
deploy="${3:-}"
[[ $# -le 3 && "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || { usage; exit 2; }
case "$mode:$deploy" in --dry-run:|--prepare:|--publish:|--publish:--deploy|--resume:) ;; *) usage; exit 2 ;; esac
repo=ZMK112/cac-docker-claude
old=$(sed -n 's/^CAC_VERSION="\([^"]*\)"/\1/p' src/utils.sh)
check_publish_target() {
  [[ "$(git branch --show-current)" == main ]] || { echo 'Publish from main' >&2; exit 1; }
  case "$(git remote get-url --push origin)" in
    "git@github.com:$repo.git"|"https://github.com/$repo.git"|"https://github.com/$repo") ;;
    *) echo 'Unexpected origin push URL' >&2; exit 1 ;;
  esac
  gh auth status --hostname github.com >/dev/null
  local ident identity
  for ident in GIT_AUTHOR_IDENT GIT_COMMITTER_IDENT; do
    identity=$(git var "$ident")
    if ! grep -Eq '<[^<> ]+@users[.]noreply[.]github[.]com>' <<<"$identity"; then
      echo "Use a GitHub noreply address before publishing." >&2
      exit 1
    fi
  done
}
# Atomicity is per server. Retrying the same non-forced push repairs a partial
# multi-URL push even when GitHub already has the tag.
sync_release_refs() {
  local urls url refs expected
  urls=$(git remote get-url --push --all origin)
  [[ -n "$urls" ]] || return 1
  git push --atomic --no-follow-tags origin HEAD:refs/heads/main "refs/tags/$tag:refs/tags/$tag" || return 1
  expected=$(printf '%s\trefs/heads/main\n%s\trefs/tags/%s' "$head" "$head" "$tag")
  while IFS= read -r url; do
    refs=$(git ls-remote --refs "$url" refs/heads/main "refs/tags/$tag") || return 1
    if [[ "$refs" != "$expected" ]]; then
      echo "Push target does not match main and $tag. Check remotes before resuming." >&2
      return 1
    fi
  done <<<"$urls"
}
out="$PWD/dist/$tag"
if [[ "$mode" == --resume ]]; then
  check_publish_target
  head=$(git rev-parse HEAD)
  [[ "v$old" == "$tag" && "$(git rev-parse "refs/tags/$tag")" == "$head" && -f "$out.manifest.json" ]] || exit 1
  [[ -z "$(git status --porcelain)" ]] || exit 1
  python3 scripts/check-release-privacy.py "$out"
  python3 scripts/publish-assets.py check "$tag" "$out" "$head"
  sync_release_refs
  python3 scripts/publish-assets.py publish "$tag" "$out" "$head"
  exit
fi
python3 - "$old" "${tag#v}" <<'PY'
import sys
if tuple(map(int, sys.argv[1].split('.'))) >= tuple(map(int, sys.argv[2].split('.'))):
    sys.exit('Choose a version newer than the current release')
PY
echo "v$old -> $tag ($mode $deploy)"
echo 'Plan: validate, build source + clip + eBPF, verify 15 assets'
if [[ "$mode" == --dry-run ]]; then exit 0; fi
[[ -z "$(git status --porcelain)" ]] || { echo 'Commit changes before packaging.' >&2; exit 1; }
head=$(git rev-parse HEAD)
if git rev-parse --verify --quiet "refs/tags/$tag" >/dev/null; then echo "Tag exists: $tag" >&2; exit 1; fi
if [[ "$mode" == --publish ]]; then
  check_publish_target
  remote=$(git ls-remote origin refs/heads/main "refs/tags/$tag")
  [[ "$remote" == *$'\trefs/heads/main' && "$remote" != *$'\n'* ]] || exit 1
  git merge-base --is-ancestor "${remote%%$'\t'*}" "$head" || { echo 'Fetch and reconcile origin/main'; exit 1; }
  [[ ! -e "$out" && ! -e "$out.manifest.json" ]] || { echo 'Release files already exist. Inspect or resume.'; exit 1; }
fi

tmp=$(mktemp -d)
net=""
cleanup() {
  if [[ -n "$net" ]]; then docker network rm "$net" >/dev/null || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT
files=(README.md src/utils.sh docker/docker-compose{,.cpp,.dind-privileged,.dind-rootless}.yml)
if [[ "$mode" == --prepare ]]; then out="$out-preview"; fi
if [[ -e "$out" ]]; then out="$out-$(basename "$tmp")"; fi
mkdir -p "$tmp/src" "$tmp/assets" "$tmp/bin" dist
git archive "$head" | tar -xf - -C "$tmp/src"
image="${CAC_TEST_IMAGE:-ghcr.io/zmk112/cac-docker-claude-cpp:v$old}"
arch=$(docker image inspect -f '{{.Architecture}}' "$image")
net=$(docker network create --internal "cac-test-$$")
(
  cd "$tmp/src"
  python3 - "$old" "${tag#v}" "${files[@]}" <<'PY'
from pathlib import Path
import sys
old, new = sys.argv[1:3]
for name in sys.argv[3:]:
    p = Path(name)
    text = p.read_text()
    if old not in text:
        sys.exit(f'Missing version in {name}')
    text = text.replace('v'+old, 'v'+new).replace(f'CAC_VERSION="{old}"', f'CAC_VERSION="{new}"')
    p.write_text(text)
PY
  python3 scripts/check-release-privacy.py .
  gitleaks dir --redact --no-banner .
  bats tests/maintenance.bats
  bash scripts/lint.sh
  export PYTHONDONTWRITEBYTECODE=1
  export PKG_VERSION="$tag" VERSION="${tag#v}"
  unset CAC_PACKAGE_GIT_REF PKG_NAME
  OUT_DIR="$tmp/assets" bash scripts/package-source.sh
  cp scripts/install-stable.sh "$tmp/assets/"
  (cd cac-clip && go test -count=1 ./...)
  (cd cac-ebpf && GOOS=linux GOARCH="$arch" CGO_ENABLED=0 go test -c -o "$tmp/bin/" ./...)
  # Isolated Linux tests need /proc and eth0. Do not expose the host Docker socket.
  COPYFILE_DISABLE=1 tar -cf - . -C "$tmp" bin | docker run --rm -i --pull=never --network "$net" \
    --user 1001:1001 --entrypoint bash "$image" -ec '
      mkdir /tmp/repo; cd /tmp/repo; tar --no-same-owner --warning=no-unknown-keyword -xf -
      export HOME=/home/cherny USER=cherny LANG=C.UTF-8
      for f in bin/*.test; do
        pkg=${f##*/}; pkg=${pkg%.test}
        (cd "cac-ebpf/internal/$pkg" && "/tmp/repo/$f" -test.timeout 90s)
      done
      bash scripts/validate.sh --suite fast'
  OUT_DIR="$tmp/bin" bash cac-clip/scripts/build.sh &
  clip_pid=$!
  OUT_DIR="$tmp/bin" bash cac-ebpf/scripts/build.sh &
  ebpf_pid=$!
  build_rc=0
  wait "$clip_pid" || build_rc=1
  wait "$ebpf_pid" || build_rc=1
  (( build_rc == 0 )) || exit 1
  cp "$tmp/bin"/cac-clip-{windows,linux}-* "$tmp/bin"/cac-ebpf-linux-* "$tmp/assets/"
)
(
  cd "$tmp/assets"
  shasum -a 256 -c ./*.sha256
  unzip -tq "cac-docker-claude-source-$tag.zip"
  assets=(*)
  expected=15
  if [[ -n "${CAC_SIGNING_KEY:-}" ]]; then expected=16; fi
  [[ ${#assets[@]} == "$expected" ]] || { echo 'Unexpected asset count' >&2; exit 1; }
)
python3 scripts/check-release-privacy.py "$tmp/assets"
mv "$tmp/assets" "$out"
echo "Verified $out"
[[ "$mode" == --publish ]] || exit 0
[[ "$(git rev-parse HEAD)" == "$head" && "$(git branch --show-current)" == main && -z "$(git status --porcelain)" ]] || exit 1
for f in "${files[@]}"; do cp "$tmp/src/$f" "$f"; done
git commit -m "chore(release): bump version to $tag [skip ci]" -- "${files[@]}"
git tag "$tag"
python3 scripts/publish-assets.py record "$tag" "$out" "$(git rev-parse HEAD)"
head=$(git rev-parse HEAD)
sync_release_refs
python3 scripts/publish-assets.py publish "$tag" "$out" "$(git rev-parse HEAD)"
if [[ "$deploy" == --deploy ]]; then
  [[ "$(git rev-parse HEAD)" == "$(git rev-parse "$tag")" && -z "$(git status --porcelain)" ]] || exit 1
  bash install.sh --yes
  cac_bin="$HOME/.cac/bin/cac"
  "$cac_bin" docker rebuild </dev/null
  (cd "$workspace" && "$cac_bin" docker start)
  "$cac_bin" docker check
fi
