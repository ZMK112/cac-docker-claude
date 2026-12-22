package main

import (
	"fmt"
	"path"
	"regexp"
	"strings"
)

var (
	validDisplayRe   = regexp.MustCompile(`^[A-Za-z0-9_.:/-]+$`)
	validSHA256Re    = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)
	validSHAPrefixRe = regexp.MustCompile(`^[0-9a-f]{16}$`)
)

// RemoteFileSpec describes an expected content-addressed file on the remote target.
type RemoteFileSpec struct {
	RemotePath string
	Size       int64
	SHA256     string
}

func validateRemoteFilePath(raw string) (string, error) {
	p := strings.TrimSpace(raw)
	if p == "" || !strings.HasPrefix(p, "/") || len(p) > 1024 {
		return "", fmt.Errorf("invalid remote file path %q", raw)
	}
	for i := 0; i < len(p); i++ {
		if p[i] < 0x20 || p[i] == 0x7f {
			return "", fmt.Errorf("remote file path contains control character: %q", raw)
		}
	}
	for _, seg := range strings.Split(p, "/") {
		if seg == ".." {
			return "", fmt.Errorf("remote file path must not contain '..': %q", raw)
		}
	}
	clean := path.Clean(p)
	if clean == "/" || !strings.HasPrefix(clean, "/") || strings.HasSuffix(raw, "/") {
		return "", fmt.Errorf("invalid remote file path %q", raw)
	}
	return clean, nil
}

const remoteSHA256FileFn = `
sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    _s="$(sha256sum < "$1")"
    _s="${_s%% *}"
    _s="${_s%%	*}"
  elif command -v shasum >/dev/null 2>&1; then
    _s="$(shasum -a 256 < "$1")"
    _s="${_s%% *}"
    _s="${_s%%	*}"
  elif command -v openssl >/dev/null 2>&1; then
    _s="$(openssl dgst -sha256 < "$1")"
    _s="${_s##* }"
  else
    _s=""
  fi
  case "$_s" in
    *[A-F]*) printf '%s\n' "$_s" | tr 'A-F' 'a-f' ;;
    *) printf '%s\n' "$_s" ;;
  esac
}
`

const remoteSHA256StdinFn = `
sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    _s="$(sha256sum)"
    _s="${_s%% *}"
    _s="${_s%%	*}"
  elif command -v shasum >/dev/null 2>&1; then
    _s="$(shasum -a 256)"
    _s="${_s%% *}"
    _s="${_s%%	*}"
  elif command -v openssl >/dev/null 2>&1; then
    _s="$(openssl dgst -sha256)"
    _s="${_s##* }"
  else
    _s=""
  fi
  case "$_s" in
    *[A-F]*) printf '%s\n' "$_s" | tr 'A-F' 'a-f' ;;
    *) printf '%s\n' "$_s" ;;
  esac
}
`

const remoteFileSizeFn = `
file_size_bytes() {
  _fsz=""
  if command -v stat >/dev/null 2>&1; then
    _fsz="$(stat -c '%s' "$1" 2>/dev/null || stat -f '%z' "$1" 2>/dev/null || true)"
  fi
  if [ -z "$_fsz" ]; then
    _fsz="$(wc -c < "$1" 2>/dev/null || true)"
    _fsz="${_fsz#"${_fsz%%[! 	]*}"}"
    _fsz="${_fsz%%[ 	]*}"
  fi
  printf '%s' "$_fsz"
}
`

const remoteEnsureSafeDirFn = `
_cur_uid="${_cur_uid:-$(id -u 2>/dev/null || true)}"
ensure_no_symlink_dir() {
  _d="$1"
  if [ -L "$_d" ]; then
    echo "remote error: refusing symlink ancestor directory: $_d" >&2
    exit 1
  fi
  if [ -e "$_d" ] && [ ! -d "$_d" ]; then
    echo "remote error: ancestor path exists and is not a directory: $_d" >&2
    exit 1
  fi
}
ensure_safe_dir() {
  _d="$1"
  if [ -L "$_d" ]; then
    echo "remote error: refusing symlink directory: $_d" >&2
    exit 1
  fi
  if [ -e "$_d" ] && [ ! -d "$_d" ]; then
    echo "remote error: path exists and is not a directory: $_d" >&2
    exit 1
  fi
  if [ ! -d "$_d" ]; then
    mkdir -p "$_d" || exit 1
    chmod 0700 "$_d" 2>/dev/null || true
  fi
  if [ -L "$_d" ] || [ ! -d "$_d" ] || [ ! -w "$_d" ]; then
    echo "remote error: remote directory is not a writable directory: $_d" >&2
    exit 1
  fi
  if [ -n "$_cur_uid" ] && command -v stat >/dev/null 2>&1; then
    _owner="$(stat -c '%u' "$_d" 2>/dev/null || stat -f '%u' "$_d" 2>/dev/null || true)"
    if [ -z "$_owner" ]; then
      echo "remote error: unable to verify directory owner for: $_d" >&2
      exit 1
    fi
    if [ "$_owner" != "$_cur_uid" ]; then
      echo "remote error: refusing directory not owned by current user: $_d" >&2
      exit 1
    fi
  elif [ -n "$_cur_uid" ] && [ ! -O "$_d" ]; then
    echo "remote error: refusing directory not owned by current user: $_d" >&2
    exit 1
  fi
}
`

func buildParentDirChecks(cleanDir string) string {
	var parentChecks strings.Builder
	for _, rootPrefix := range []string{"/tmp/", "/var/tmp/"} {
		if strings.HasPrefix(cleanDir, rootPrefix) {
			rel := strings.TrimPrefix(cleanDir, rootPrefix)
			parts := strings.Split(rel, "/")
			cur := strings.TrimSuffix(rootPrefix, "/")
			for i := 0; i < len(parts)-1; i++ {
				if parts[i] == "" {
					continue
				}
				cur = cur + "/" + parts[i]
				fmt.Fprintf(&parentChecks, "ensure_safe_dir %s\n", shellSingleQuote(cur))
			}
			return parentChecks.String()
		}
	}
	// For custom remote directories outside /tmp and /var/tmp, check every existing
	// ancestor component so an intermediate symlink can never redirect uploads.
	parts := strings.Split(strings.TrimPrefix(cleanDir, "/"), "/")
	cur := ""
	for i := 0; i < len(parts)-1; i++ {
		if parts[i] == "" {
			continue
		}
		cur = cur + "/" + parts[i]
		fmt.Fprintf(&parentChecks, "ensure_no_symlink_dir %s\n", shellSingleQuote(cur))
	}
	return parentChecks.String()
}

func validateDisplayOverride(display string) (string, error) {
	d := strings.TrimSpace(display)
	if d == "" {
		return "", nil
	}
	if !validDisplayRe.MatchString(d) {
		return "", fmt.Errorf("invalid X11 display %q", display)
	}
	return d, nil
}

func shellSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", "'\"'\"'") + "'"
}

// remoteReadEnvValFn lives outside fmt.Sprintf so POSIX shell `%%` parameter
// expansion is never mangled into single `%` by Go format verb parsing.
const remoteReadEnvValFn = `
_read_env_val() {
  _f="$1"
  _pfx="$2"
  [ -r "$_f" ] || return 1
  while IFS= read -r _line || [ -n "$_line" ]; do
    case "$_line" in
      "${_pfx}"*)
        _v="${_line#"$_pfx"}"
        _v="${_v%$(printf '\r')}"
        case "$_v" in
          \"*\") _v="${_v#\"}"; _v="${_v%\"}" ;;
          \'*\') _v="${_v#\'}"; _v="${_v%\'}" ;;
        esac
        _v="${_v#"${_v%%[! ]*}"}"
        _v="${_v%"${_v##*[! ]}"}"
        printf '%s' "$_v"
        return 0
        ;;
    esac
  done < "$_f"
  return 1
}
`

func resolveRemoteDisplaySnippet(displayOverride string) string {
	override := shellSingleQuote(displayOverride)
	return remoteReadEnvValFn + fmt.Sprintf(`disp=%s
[ -n "$disp" ] || disp="${DISPLAY:-}"
[ -n "$disp" ] || disp="$(_read_env_val /etc/cac/runtime.env 'export DISPLAY=' || true)"
[ -n "$disp" ] || disp="$(_read_env_val /etc/environment 'DISPLAY=' || true)"
if [ -z "$disp" ] && [ -n "${HOME:-}" ]; then
  disp="$(_read_env_val "$HOME/.cac-env" 'export DISPLAY=' || true)"
fi
if [ -z "$disp" ] && [ -S /tmp/.X11-unix/X99 ]; then
  disp=":99"
fi
if [ -z "$disp" ]; then
  for _sock in /tmp/.X11-unix/X*; do
    [ -S "$_sock" ] || continue
    disp=":${_sock##*/X}"
    break
  done
fi
[ -n "$disp" ] || disp=":99"

if [ -z "${XAUTHORITY:-}" ] || [ ! -r "${XAUTHORITY:-}" ]; then
  _cur_uid="$(id -u 2>/dev/null || true)"
  if [ -n "$_cur_uid" ] && [ -r "/run/user/${_cur_uid}/Xauthority" ]; then
    XAUTHORITY="/run/user/${_cur_uid}/Xauthority"
    export XAUTHORITY
  elif [ -n "${HOME:-}" ] && [ -r "$HOME/.Xauthority" ]; then
    XAUTHORITY="$HOME/.Xauthority"
    export XAUTHORITY
  elif _xa="$(_read_env_val /etc/cac/runtime.env 'export XAUTHORITY=')" && [ -n "$_xa" ] && [ -r "$_xa" ]; then
    XAUTHORITY="$_xa"
    export XAUTHORITY
  fi
fi
`, override)
}

// BuildRemotePushScript returns a POSIX sh script that enforces a strict byte cap,
// verifies PNG framing, dimensions, IEND trailer, and SHA-256 digest before touching
// xclip, and confirms X11 selection readback before emitting an OK receipt.
func BuildRemotePushScript(displayOverride string, expectedBytes int, expectedSHA256 string, maxBytes int) (string, error) {
	d, err := validateDisplayOverride(displayOverride)
	if err != nil {
		return "", err
	}
	if maxBytes <= 0 {
		maxBytes = MaxImageBytes
	}
	if expectedBytes <= 0 {
		return "", fmt.Errorf("invalid expected PNG size %d", expectedBytes)
	}
	if expectedBytes > maxBytes {
		return "", fmt.Errorf("%w (%d > %d bytes)", ErrImageTooLarge, expectedBytes, maxBytes)
	}
	shaLower := strings.ToLower(strings.TrimSpace(expectedSHA256))
	if !validSHA256Re.MatchString(shaLower) {
		return "", fmt.Errorf("invalid expected SHA-256 digest %q", expectedSHA256)
	}
	readCap := maxBytes + 1

	return resolveRemoteDisplaySnippet(d) + remoteSHA256FileFn + remoteSHA256StdinFn + remoteFileSizeFn + fmt.Sprintf(`
command -v xclip >/dev/null 2>&1 || { echo "remote error: xclip is not installed on target" >&2; exit 127; }
max_bytes=%d
read_cap=%d
exp_bytes=%d
exp_sha=%s

tmp_dir="${XDG_RUNTIME_DIR:-/tmp}"
[ -d "$tmp_dir" ] && [ -w "$tmp_dir" ] || tmp_dir="/tmp"
umask 077
tmp_work="$(mktemp -d "${tmp_dir%%/}/cac-clip.XXXXXX")" || exit 1
tmp="${tmp_work}/in.png"
trap 'rm -rf "$tmp_work"' EXIT INT TERM

head -c "$read_cap" > "$tmp" || exit 1
size="$(file_size_bytes "$tmp")"
if [ -z "$size" ] || [ "$size" -le 0 ]; then
  echo "remote error: clipboard payload is empty" >&2
  exit 1
fi
if [ "$size" -gt "$max_bytes" ]; then
  echo "remote error: clipboard payload exceeds maximum size (${max_bytes} bytes)" >&2
  exit 1
fi
if [ "$size" -ne "$exp_bytes" ]; then
  echo "remote error: clipboard payload truncated or size mismatch (got ${size}, expected ${exp_bytes})" >&2
  exit 1
fi
if [ "$size" -lt 57 ]; then
  echo "remote error: clipboard payload is too short to be a valid PNG" >&2
  exit 1
fi

hdr="$(od -A n -t x1 -N 24 "$tmp" 2>/dev/null | tr -d ' \t\r\n')"
case "$hdr" in
  89504e470d0a1a0a0000000d49484452????????????????) ;;
  *)
    echo "remote error: clipboard payload is not valid PNG bytes" >&2
    exit 1
    ;;
esac
_wh="${hdr#????????????????????????????????}"
w_hex="${_wh%%????????}"
h_hex="${_wh#????????}"
img_w=$((0x$w_hex))
img_h=$((0x$h_hex))
if [ "$img_w" -le 0 ] || [ "$img_h" -le 0 ] || [ "$img_w" -gt %d ] || [ "$img_h" -gt %d ] || [ $((img_w * img_h)) -gt %d ]; then
  echo "remote error: PNG dimensions (${img_w}x${img_h}) exceed safety limits" >&2
  exit 1
fi

tail_hex="$(tail -c 12 "$tmp" 2>/dev/null | od -A n -t x1 2>/dev/null | tr -d ' \t\r\n')"
if [ "$tail_hex" != "0000000049454e44ae426082" ]; then
  echo "remote error: truncated PNG payload (missing IEND trailer)" >&2
  exit 1
fi

got_sha="$(sha256_file "$tmp")"
if [ -z "$got_sha" ]; then
  echo "remote error: no SHA-256 tool (sha256sum/shasum/openssl) available on target" >&2
  exit 1
fi
if [ "$got_sha" != "$exp_sha" ]; then
  echo "remote error: clipboard payload SHA-256 mismatch (got ${got_sha}, expected ${exp_sha})" >&2
  exit 1
fi

xclip -display "$disp" -selection clipboard -t image/png -i "$tmp" </dev/null >/dev/null 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
  echo "remote error: xclip failed on DISPLAY=$disp (exit $rc)" >&2
  exit "$rc"
fi

read_ok=0
for _try in 1 2 3; do
  sel_sha="$(xclip -display "$disp" -selection clipboard -t image/png -o 2>/dev/null | sha256_stdin)"
  if [ -n "$sel_sha" ] && [ "$sel_sha" = "$got_sha" ]; then
    read_ok=1
    break
  fi
done
if [ "$read_ok" != "1" ]; then
  echo "remote error: X11 selection readback verification failed on DISPLAY=$disp" >&2
  exit 1
fi

printf 'OK %%s %%s %%s\n' "$disp" "$size" "$got_sha"
`, maxBytes, readCap, expectedBytes, shellSingleQuote(shaLower), MaxImageDim, MaxImageDim, MaxImagePixels), nil
}

// BuildRemotePingScript returns a POSIX sh script that verifies xclip and the
// target X11 display are reachable on the remote host/container.
func BuildRemotePingScript(displayOverride string) (string, error) {
	d, err := validateDisplayOverride(displayOverride)
	if err != nil {
		return "", err
	}
	return resolveRemoteDisplaySnippet(d) + `
command -v xclip >/dev/null 2>&1 || { echo "remote error: xclip is not installed on target" >&2; exit 127; }
if command -v xdpyinfo >/dev/null 2>&1; then
  xdpyinfo -display "$disp" >/dev/null 2>&1 || { echo "remote error: X11 display $disp is not reachable" >&2; exit 1; }
elif command -v xprop >/dev/null 2>&1; then
  xprop -display "$disp" -root >/dev/null 2>&1 || { echo "remote error: X11 display $disp is not reachable" >&2; exit 1; }
else
  disp_num="${disp#:}"
  disp_num="${disp_num%%.*}"
  [ -S "/tmp/.X11-unix/X${disp_num}" ] || { echo "remote error: X11 socket for $disp not found" >&2; exit 1; }
fi
printf 'READY %s\n' "$disp"
`, nil
}

// BuildRemoteHasPNGScript returns a POSIX sh script that checks whether the
// remote X11 CLIPBOARD selection currently holds an image/png whose SHA-256
// digest matches expectedSHA256, transferring zero image bytes over the wire.
func BuildRemoteHasPNGScript(displayOverride string, expectedSHA256 string) (string, error) {
	d, err := validateDisplayOverride(displayOverride)
	if err != nil {
		return "", err
	}
	shaLower := strings.ToLower(strings.TrimSpace(expectedSHA256))
	if !validSHA256Re.MatchString(shaLower) {
		return "", fmt.Errorf("invalid expected SHA-256 digest %q", expectedSHA256)
	}
	return resolveRemoteDisplaySnippet(d) + remoteSHA256StdinFn + fmt.Sprintf(`
command -v xclip >/dev/null 2>&1 || { echo "remote error: xclip is not installed on target" >&2; exit 127; }
exp_sha=%s

_err_file="$(mktemp 2>/dev/null || true)"
_targets=""
if [ -n "$_err_file" ]; then
  _targets="$(xclip -display "$disp" -selection clipboard -t TARGETS -o 2>"$_err_file" || true)"
  if grep -Eqi "can't open display|cannot open display|unable to open display|authorization required" "$_err_file" 2>/dev/null; then
    cat "$_err_file" >&2
    rm -f "$_err_file"
    exit 1
  fi
  rm -f "$_err_file"
else
  _targets="$(xclip -display "$disp" -selection clipboard -t TARGETS -o 2>/dev/null || true)"
fi

if printf '%%s\n' "$_targets" | grep -Fxq "image/png"; then
  got_sha="$(xclip -display "$disp" -selection clipboard -t image/png -o 2>/dev/null | sha256_stdin)"
  if [ -n "$got_sha" ] && [ "$got_sha" = "$exp_sha" ]; then
    printf 'HIT %%s %%s\n' "$disp" "$got_sha"
    exit 0
  fi
fi
printf 'MISS %%s\n' "$disp"
`, shellSingleQuote(shaLower)), nil
}

// BuildRemoteCheckFilesScript returns a POSIX sh script that verifies (in a single
// round-trip with zero file bytes transferred) which files already exist on remote
// disk with matching size, ownership, and SHA-256, and whether the remote X11
// CLIPBOARD selection already holds the expected text/uri-list digest.
func BuildRemoteCheckFilesScript(displayOverride string, files []RemoteFileSpec, expectedURIListSHA256 string) (string, error) {
	d, err := validateDisplayOverride(displayOverride)
	if err != nil {
		return "", err
	}
	if len(files) == 0 || len(files) > MaxFilesPerSync {
		return "", fmt.Errorf("invalid file check count %d", len(files))
	}
	uriSHA := strings.ToLower(strings.TrimSpace(expectedURIListSHA256))
	if !validSHA256Re.MatchString(uriSHA) {
		return "", fmt.Errorf("invalid expected URI-list SHA-256 digest %q", expectedURIListSHA256)
	}

	var b strings.Builder
	b.WriteString(resolveRemoteDisplaySnippet(d))
	b.WriteString(`
command -v xclip >/dev/null 2>&1 || { echo "remote error: xclip is not installed on target" >&2; exit 127; }
`)
	b.WriteString(remoteSHA256FileFn)
	b.WriteString(remoteSHA256StdinFn)
	b.WriteString(remoteFileSizeFn)
	b.WriteString(`
_cur_uid="${_cur_uid:-$(id -u 2>/dev/null || true)}"
_has_stat=0
command -v stat >/dev/null 2>&1 && _has_stat=1
check_remote_file() {
  _idx="$1"
  _p="$2"
  _exp_sz="$3"
  _exp_sha="$4"
  if [ ! -L "$_p" ] && [ -f "$_p" ]; then
    _owner_ok=1
    _sz=""
    if [ "$_has_stat" = "1" ]; then
      _meta="$(stat -c '%u %s' "$_p" 2>/dev/null || stat -f '%u %z' "$_p" 2>/dev/null || true)"
      if [ -n "$_meta" ]; then
        _owner="${_meta%% *}"
        _sz="${_meta#* }"
        if [ -n "$_cur_uid" ] && [ -n "$_owner" ] && [ "$_owner" != "$_cur_uid" ]; then
          _owner_ok=0
        fi
      fi
    fi
    if [ "$_owner_ok" = "1" ]; then
      [ -n "$_sz" ] || _sz="$(file_size_bytes "$_p")"
      if [ "$_sz" = "$_exp_sz" ]; then
        _got="$(sha256_file "$_p")"
        if [ -n "$_got" ] && [ "$_got" = "$_exp_sha" ]; then
          printf 'FILE_OK %s\n' "$_idx"
          return 0
        fi
      fi
    fi
  fi
  printf 'FILE_MISS %s\n' "$_idx"
}
`)

	for i, f := range files {
		cleanPath, verr := validateRemoteFilePath(f.RemotePath)
		if verr != nil {
			return "", verr
		}
		if f.Size < 0 {
			return "", fmt.Errorf("invalid file size %d for %q", f.Size, f.RemotePath)
		}
		shaLower := strings.ToLower(strings.TrimSpace(f.SHA256))
		if !validSHA256Re.MatchString(shaLower) {
			return "", fmt.Errorf("invalid file SHA-256 digest %q", f.SHA256)
		}
		fmt.Fprintf(&b, "check_remote_file %d %s %d %s\n", i, shellSingleQuote(cleanPath), f.Size, shellSingleQuote(shaLower))
	}

	fmt.Fprintf(&b, `
exp_uri_sha=%s
if xclip -display "$disp" -selection clipboard -t TARGETS -o 2>/dev/null | grep -Fxq "text/uri-list"; then
  got_clip_sha="$(xclip -display "$disp" -selection clipboard -t text/uri-list -o 2>/dev/null | sha256_stdin)"
  if [ -n "$got_clip_sha" ] && [ "$got_clip_sha" = "$exp_uri_sha" ]; then
    printf 'CLIP_HIT %%s %%s\n' "$disp" "$got_clip_sha"
    exit 0
  fi
fi
printf 'CLIP_MISS %%s\n' "$disp"
`, shellSingleQuote(uriSHA))

	return b.String(), nil
}

// BuildRemotePushFileScript returns a POSIX sh script that streams a single file
// over stdin into <remoteDir>/<shaPrefix>/<safeName> atomically, enforcing strict
// byte bounds, symlink/ownership guards, and SHA-256 verification before committing.
func BuildRemotePushFileScript(remoteDir string, shaPrefix string, safeName string, expectedBytes int64, expectedSHA256 string, maxFileBytes int64) (string, error) {
	cleanDir, err := validateRemoteDir(remoteDir)
	if err != nil {
		return "", err
	}
	effMax := effectiveMaxFileBytes(maxFileBytes)
	if expectedBytes < 0 {
		return "", fmt.Errorf("invalid expected file size %d", expectedBytes)
	}
	if expectedBytes > effMax {
		return "", fmt.Errorf("%w (%d > %d bytes)", ErrFileTooLarge, expectedBytes, effMax)
	}
	shaLower := strings.ToLower(strings.TrimSpace(expectedSHA256))
	if !validSHA256Re.MatchString(shaLower) {
		return "", fmt.Errorf("invalid expected file SHA-256 digest %q", expectedSHA256)
	}
	prefixLower := strings.ToLower(strings.TrimSpace(shaPrefix))
	if !validSHAPrefixRe.MatchString(prefixLower) || prefixLower != shaLower[:16] {
		return "", fmt.Errorf("invalid SHA prefix %q for digest %s", shaPrefix, shaLower)
	}
	if safeName == "" || safeName == "." || safeName == ".." || strings.ContainsAny(safeName, `/\`) || sanitizeRemoteFilename(safeName) != safeName {
		return "", fmt.Errorf("invalid remote filename %q", safeName)
	}
	readCap := effMax + 1

	// Verify every intermediate parent directory under shared world-writable roots (/tmp, /var/tmp)
	// so symlink or foreign-owner hijacks at any depth are rejected before mkdir -p / write.
	parentCheck := buildParentDirChecks(cleanDir)

	return remoteSHA256FileFn + remoteFileSizeFn + remoteEnsureSafeDirFn + fmt.Sprintf(`
umask 077
remote_dir=%s
sha_prefix=%s
safe_name=%s
max_bytes=%d
read_cap=%d
exp_bytes=%d
exp_sha=%s

%sensure_safe_dir "$remote_dir"
dst_dir="${remote_dir}/${sha_prefix}"
ensure_safe_dir "$dst_dir"
dst_file="${dst_dir}/${safe_name}"

tmp_file="$(mktemp "${dst_dir}/.cac-clip-part.XXXXXX")" || exit 1
trap 'rm -f "$tmp_file"' EXIT INT TERM

if [ "$exp_bytes" -eq 0 ]; then
  head -c 1 > "$tmp_file" || exit 1
else
  head -c "$read_cap" > "$tmp_file" || exit 1
fi

size="$(file_size_bytes "$tmp_file")"
if [ -z "$size" ]; then
  echo "remote error: could not determine uploaded file size" >&2
  exit 1
fi
if [ "$size" -gt "$max_bytes" ]; then
  echo "remote error: uploaded file exceeds maximum size (${max_bytes} bytes)" >&2
  exit 1
fi
if [ "$size" -ne "$exp_bytes" ]; then
  echo "remote error: uploaded file truncated or size mismatch (got ${size}, expected ${exp_bytes})" >&2
  exit 1
fi

got_sha="$(sha256_file "$tmp_file")"
if [ -z "$got_sha" ]; then
  echo "remote error: no SHA-256 tool (sha256sum/shasum/openssl) available on target" >&2
  exit 1
fi
if [ "$got_sha" != "$exp_sha" ]; then
  echo "remote error: uploaded file SHA-256 mismatch (got ${got_sha}, expected ${exp_sha})" >&2
  exit 1
fi

chmod 0600 "$tmp_file" 2>/dev/null || true
if [ -L "$dst_file" ] || [ -d "$dst_file" ]; then
  echo "remote error: refusing to overwrite symlink or directory destination: $dst_file" >&2
  exit 1
fi
mv -f "$tmp_file" "$dst_file" || exit 1
trap - EXIT INT TERM

printf 'OK_FILE %%s %%s\n' "$size" "$got_sha"
`, shellSingleQuote(cleanDir), shellSingleQuote(prefixLower), shellSingleQuote(safeName),
		effMax, readCap, expectedBytes, shellSingleQuote(shaLower), parentCheck), nil
}

// RemoteBatchFileSpec describes one file entry in a multi-file framed upload batch.
type RemoteBatchFileSpec struct {
	SHAPrefix string
	SafeName  string
	Size      int64
	SHA256    string
}

// BuildRemotePushFilesBatchScript returns a POSIX sh script that reads N concatenated
// length-framed files from a single stdin stream into <remoteDir>/<shaPrefix>/<safeName>,
// verifying per-file byte bounds, symlink/ownership guards, and SHA-256 digests atomically.
func BuildRemotePushFilesBatchScript(remoteDir string, files []RemoteBatchFileSpec, maxFileBytes int64) (string, error) {
	cleanDir, err := validateRemoteDir(remoteDir)
	if err != nil {
		return "", err
	}
	if len(files) == 0 || len(files) > MaxFilesPerSync {
		return "", fmt.Errorf("invalid batch file count %d", len(files))
	}
	effMax := effectiveMaxFileBytes(maxFileBytes)

	parentCheck := buildParentDirChecks(cleanDir)

	var b strings.Builder
	b.WriteString(remoteSHA256FileFn)
	b.WriteString(remoteFileSizeFn)
	b.WriteString(remoteEnsureSafeDirFn)
	fmt.Fprintf(&b, `
umask 077
remote_dir=%s
max_bytes=%d
_stage_count=0
_cur_tmp=""
cleanup_staged() {
  [ -n "$_cur_tmp" ] && rm -f "$_cur_tmp"
  _ci=0
  while [ "$_ci" -lt "$_stage_count" ]; do
    eval "_ct=\"\${_st_tmp_${_ci}:-}\""
    [ -n "$_ct" ] && rm -f "$_ct"
    _ci=$((_ci + 1))
  done
}
trap cleanup_staged EXIT INT TERM

%sensure_safe_dir "$remote_dir"

_dd_fullblock=0
if dd if=/dev/zero of=/dev/null bs=1 count=1 iflag=fullblock 2>/dev/null; then
  _dd_fullblock=1
fi
_has_py3=0
if [ "$_dd_fullblock" != "1" ] && command -v python3 >/dev/null 2>&1; then
  _has_py3=1
fi

copy_exact() {
  _want="$1"
  _out="$2"
  if [ "$_want" -eq 0 ]; then
    : > "$_out"
    return 0
  fi
  if [ "$_dd_fullblock" = "1" ]; then
    _blk=$((_want / 65536))
    _rem=$((_want %% 65536))
    {
      if [ "$_blk" -gt 0 ]; then
        dd bs=65536 count="$_blk" iflag=fullblock 2>/dev/null || return 1
      fi
      if [ "$_rem" -gt 0 ]; then
        dd bs="$_rem" count=1 iflag=fullblock 2>/dev/null || return 1
      fi
    } > "$_out"
  elif [ "$_has_py3" = "1" ]; then
    # Unbuffered os.read(0, ...) reads exact byte count in 64KiB chunks with zero stdin read-ahead.
    python3 -c '
import os, sys
rem = int(sys.argv[1])
out_path = sys.argv[2]
with open(out_path, "wb") as out:
    while rem > 0:
        chunk = os.read(0, 65536 if rem > 65536 else rem)
        if not chunk:
            break
        out.write(chunk)
        rem -= len(chunk)
' "$_want" "$_out" || return 1
  else
    dd bs=1 count="$_want" > "$_out" 2>/dev/null || return 1
  fi
}

stage_one_file() {
  _idx="$1"
  _sha_prefix="$2"
  _safe_name="$3"
  _exp_bytes="$4"
  _exp_sha="$5"
  dst_dir="${remote_dir}/${_sha_prefix}"
  ensure_safe_dir "$dst_dir"
  dst_file="${dst_dir}/${_safe_name}"
  if [ -L "$dst_file" ] || [ -d "$dst_file" ]; then
    echo "remote error: refusing to overwrite symlink or directory destination: $dst_file" >&2
    exit 1
  fi
  _cur_tmp="$(mktemp "${dst_dir}/.cac-clip-part.XXXXXX")" || exit 1
  copy_exact "$_exp_bytes" "$_cur_tmp" || exit 1
  size="$(file_size_bytes "$_cur_tmp")"
  if [ -z "$size" ] || [ "$size" -gt "$max_bytes" ] || [ "$size" -ne "$_exp_bytes" ]; then
    echo "remote error: batch file ${_idx} truncated or size mismatch (got ${size}, expected ${_exp_bytes})" >&2
    exit 1
  fi
  got_sha="$(sha256_file "$_cur_tmp")"
  if [ -z "$got_sha" ]; then
    echo "remote error: no SHA-256 tool (sha256sum/shasum/openssl) available on target" >&2
    exit 1
  fi
  if [ "$got_sha" != "$_exp_sha" ]; then
    echo "remote error: batch file ${_idx} SHA-256 mismatch (got ${got_sha}, expected ${_exp_sha})" >&2
    exit 1
  fi
  chmod 0600 "$_cur_tmp" 2>/dev/null || true
  eval "_st_tmp_${_stage_count}=\$_cur_tmp"
  eval "_st_dst_${_stage_count}=\$dst_file"
  eval "_st_idx_${_stage_count}=\$_idx"
  eval "_st_sz_${_stage_count}=\$size"
  eval "_st_sha_${_stage_count}=\$got_sha"
  _cur_tmp=""
  _stage_count=$((_stage_count + 1))
}

commit_staged_files() {
  _ci=0
  while [ "$_ci" -lt "$_stage_count" ]; do
    eval "_ct=\"\$_st_tmp_${_ci}\""
    eval "_cd=\"\$_st_dst_${_ci}\""
    eval "_cidx=\"\$_st_idx_${_ci}\""
    eval "_csz=\"\$_st_sz_${_ci}\""
    eval "_csha=\"\$_st_sha_${_ci}\""
    if [ -L "$_cd" ] || [ -d "$_cd" ]; then
      echo "remote error: refusing to overwrite symlink or directory destination: $_cd" >&2
      exit 1
    fi
    mv -f "$_ct" "$_cd" || exit 1
    eval "_st_tmp_${_ci}=''"
    printf 'OK_FILE %%s %%s %%s\n' "$_cidx" "$_csz" "$_csha"
    _ci=$((_ci + 1))
  done
}
`, shellSingleQuote(cleanDir), effMax, parentCheck)

	for i, f := range files {
		if f.Size < 0 {
			return "", fmt.Errorf("invalid expected file size %d", f.Size)
		}
		if f.Size > effMax {
			return "", fmt.Errorf("%w (%d > %d bytes)", ErrFileTooLarge, f.Size, effMax)
		}
		shaLower := strings.ToLower(strings.TrimSpace(f.SHA256))
		if !validSHA256Re.MatchString(shaLower) {
			return "", fmt.Errorf("invalid expected file SHA-256 digest %q", f.SHA256)
		}
		prefixLower := strings.ToLower(strings.TrimSpace(f.SHAPrefix))
		if !validSHAPrefixRe.MatchString(prefixLower) || prefixLower != shaLower[:16] {
			return "", fmt.Errorf("invalid SHA prefix %q for digest %s", f.SHAPrefix, shaLower)
		}
		if f.SafeName == "" || f.SafeName == "." || f.SafeName == ".." || strings.ContainsAny(f.SafeName, `/\`) || sanitizeRemoteFilename(f.SafeName) != f.SafeName {
			return "", fmt.Errorf("invalid remote filename %q", f.SafeName)
		}
		fmt.Fprintf(&b, "stage_one_file %d %s %s %d %s\n",
			i, shellSingleQuote(prefixLower), shellSingleQuote(f.SafeName), f.Size, shellSingleQuote(shaLower))
	}

	b.WriteString(`
_extra="$(head -c 1 | wc -c)"
_extra="${_extra#"${_extra%%[! 	]*}"}"
_extra="${_extra%%[ 	]*}"
if [ "${_extra:-0}" -ne 0 ]; then
  echo "remote error: unexpected trailing bytes after batch file upload" >&2
  exit 1
fi
commit_staged_files
trap - EXIT INT TERM
`)
	return b.String(), nil
}

// BuildRemoteSetFilesClipboardScript returns a POSIX sh script that verifies all
// remotePaths exist as regular non-symlink files, validates the RFC 2483 text/uri-list
// payload read from stdin against expectedURIListBytes and expectedURIListSHA256,
// sets the remote X11 CLIPBOARD selection to text/uri-list via xclip, and confirms
// selection readback before returning an OK_CLIP receipt.
func BuildRemoteSetFilesClipboardScript(displayOverride string, remotePaths []string, expectedURIListBytes int, expectedURIListSHA256 string) (string, error) {
	d, err := validateDisplayOverride(displayOverride)
	if err != nil {
		return "", err
	}
	if len(remotePaths) == 0 || len(remotePaths) > MaxFilesPerSync {
		return "", fmt.Errorf("invalid remote file count %d", len(remotePaths))
	}
	if expectedURIListBytes <= 0 || expectedURIListBytes > MaxFileListClipboardBytes {
		return "", fmt.Errorf("invalid expected URI-list size %d", expectedURIListBytes)
	}
	shaLower := strings.ToLower(strings.TrimSpace(expectedURIListSHA256))
	if !validSHA256Re.MatchString(shaLower) {
		return "", fmt.Errorf("invalid expected URI-list SHA-256 digest %q", expectedURIListSHA256)
	}

	for _, rp := range remotePaths {
		if _, verr := validateRemoteFilePath(rp); verr != nil {
			return "", verr
		}
	}
	readCap := MaxFileListClipboardBytes + 1

	return resolveRemoteDisplaySnippet(d) + `
command -v xclip >/dev/null 2>&1 || { echo "remote error: xclip is not installed on target" >&2; exit 127; }
` + remoteSHA256FileFn + remoteSHA256StdinFn + remoteFileSizeFn + fmt.Sprintf(`
max_bytes=%d
read_cap=%d
exp_bytes=%d
exp_sha=%s

tmp_dir="${XDG_RUNTIME_DIR:-/tmp}"
[ -d "$tmp_dir" ] && [ -w "$tmp_dir" ] || tmp_dir="/tmp"
umask 077
tmp_work="$(mktemp -d "${tmp_dir%%/}/cac-clip.XXXXXX")" || exit 1
tmp="${tmp_work}/uris.txt"
paths_file="${tmp_work}/paths.txt"
trap 'rm -rf "$tmp_work"' EXIT INT TERM

head -c "$read_cap" > "$tmp" || exit 1
size="$(file_size_bytes "$tmp")"
if [ -z "$size" ] || [ "$size" -le 0 ]; then
  echo "remote error: URI-list clipboard payload is empty" >&2
  exit 1
fi
if [ "$size" -gt "$max_bytes" ]; then
  echo "remote error: URI-list clipboard payload exceeds maximum size (${max_bytes} bytes)" >&2
  exit 1
fi
if [ "$size" -ne "$exp_bytes" ]; then
  echo "remote error: URI-list clipboard payload size mismatch (got ${size}, expected ${exp_bytes})" >&2
  exit 1
fi

got_sha="$(sha256_file "$tmp")"
if [ -z "$got_sha" ]; then
  echo "remote error: no SHA-256 tool (sha256sum/shasum/openssl) available on target" >&2
  exit 1
fi
if [ "$got_sha" != "$exp_sha" ]; then
  echo "remote error: URI-list clipboard payload SHA-256 mismatch (got ${got_sha}, expected ${exp_sha})" >&2
  exit 1
fi

LC_ALL=C awk '
BEGIN { hex = "0123456789abcdef"; count = 0 }
{
  sub(/\r$/, "")
  if ($0 == "" || substr($0, 1, 1) == "#") next
  if (substr($0, 1, 7) != "file://") exit 2
  s = substr($0, 8)
  out = ""
  i = 1
  n = length(s)
  while (i <= n) {
    c = substr(s, i, 1)
    if (c == "%%" && i + 2 <= n) {
      h1 = index(hex, tolower(substr(s, i + 1, 1))) - 1
      h2 = index(hex, tolower(substr(s, i + 2, 1))) - 1
      if (h1 >= 0 && h2 >= 0) {
        out = out sprintf("%%c", h1 * 16 + h2)
        i += 3
        continue
      }
    }
    out = out c
    i++
  }
  print out
  count++
}
END { if (count == 0) exit 3 }
' "$tmp" > "$paths_file" || {
  echo "remote error: invalid file URI list payload" >&2
  exit 1
}

while IFS= read -r _rf; do
  if [ -L "$_rf" ] || [ ! -f "$_rf" ]; then
    printf 'remote error: target file missing on remote: %%s\n' "$_rf" >&2
    exit 1
  fi
done < "$paths_file"

xclip -display "$disp" -selection clipboard -t text/uri-list -i "$tmp" </dev/null >/dev/null 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
  echo "remote error: xclip failed on DISPLAY=$disp (exit $rc)" >&2
  exit "$rc"
fi

read_ok=0
for _try in 1 2 3; do
  sel_sha="$(xclip -display "$disp" -selection clipboard -t text/uri-list -o 2>/dev/null | sha256_stdin)"
  if [ -n "$sel_sha" ] && [ "$sel_sha" = "$got_sha" ]; then
    read_ok=1
    break
  fi
done
if [ "$read_ok" != "1" ]; then
  echo "remote error: X11 text/uri-list selection readback verification failed on DISPLAY=$disp" >&2
  exit 1
fi

printf 'OK_CLIP %%s %%s %%s\n' "$disp" "$size" "$got_sha"
`, MaxFileListClipboardBytes, readCap, expectedURIListBytes, shellSingleQuote(shaLower)), nil
}
