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
    sha256sum < "$1" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 < "$1" | awk '{print tolower($1)}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 < "$1" | awk '{print tolower($NF)}'
  else
    printf ''
  fi
}
`

const remoteSHA256StdinFn = `
sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print tolower($1)}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 | awk '{print tolower($NF)}'
  else
    printf ''
  fi
}
`

const remoteEnsureSafeDirFn = `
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
  if command -v stat >/dev/null 2>&1; then
    _uid="$(id -u 2>/dev/null || true)"
    _owner="$(stat -c '%u' "$_d" 2>/dev/null || stat -f '%u' "$_d" 2>/dev/null || true)"
    if [ -n "$_uid" ] && [ -n "$_owner" ] && [ "$_owner" != "$_uid" ]; then
      echo "remote error: refusing directory not owned by current user: $_d" >&2
      exit 1
    fi
  fi
}
`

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

func resolveRemoteDisplaySnippet(displayOverride string) string {
	override := shellSingleQuote(displayOverride)
	return fmt.Sprintf(`
disp=%s
[ -n "$disp" ] || disp="${DISPLAY:-}"
if [ -z "$disp" ] && [ -r /etc/cac/runtime.env ]; then
  disp="$(grep '^export DISPLAY=' /etc/cac/runtime.env 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"'\'' \r')"
fi
if [ -z "$disp" ] && [ -r /etc/environment ]; then
  disp="$(grep '^DISPLAY=' /etc/environment 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"'\'' \r')"
fi
if [ -z "$disp" ] && [ -n "${HOME:-}" ] && [ -r "$HOME/.cac-env" ]; then
  disp="$(grep '^export DISPLAY=' "$HOME/.cac-env" 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"'\'' \r')"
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
  _uid="$(id -u 2>/dev/null || true)"
  if [ -n "$_uid" ] && [ -r "/run/user/${_uid}/Xauthority" ]; then
    XAUTHORITY="/run/user/${_uid}/Xauthority"
    export XAUTHORITY
  elif [ -n "${HOME:-}" ] && [ -r "$HOME/.Xauthority" ]; then
    XAUTHORITY="$HOME/.Xauthority"
    export XAUTHORITY
  elif [ -r /etc/cac/runtime.env ]; then
    _xa="$(grep '^export XAUTHORITY=' /etc/cac/runtime.env 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"'\'' \r')"
    if [ -n "$_xa" ] && [ -r "$_xa" ]; then
      XAUTHORITY="$_xa"
      export XAUTHORITY
    fi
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

	return resolveRemoteDisplaySnippet(d) + fmt.Sprintf(`
command -v xclip >/dev/null 2>&1 || { echo "remote error: xclip is not installed on target" >&2; exit 127; }
max_bytes=%d
read_cap=%d
exp_bytes=%d
exp_sha=%s

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print tolower($1)}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$1" | awk '{print tolower($NF)}'
  else
    printf ''
  fi
}

tmp_dir="${XDG_RUNTIME_DIR:-/tmp}"
[ -d "$tmp_dir" ] && [ -w "$tmp_dir" ] || tmp_dir="/tmp"
umask 077
tmp_work="$(mktemp -d "${tmp_dir%%/}/cac-clip.XXXXXX")" || exit 1
tmp="${tmp_work}/in.png"
sel_tmp="${tmp_work}/read.png"
trap 'rm -rf "$tmp_work"' EXIT INT TERM

head -c "$read_cap" > "$tmp" || exit 1
size="$(wc -c < "$tmp" | tr -d ' \t\r\n')"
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
w_hex="$(printf '%%s' "$hdr" | cut -c 33-40)"
h_hex="$(printf '%%s' "$hdr" | cut -c 41-48)"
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
  if xclip -display "$disp" -selection clipboard -t image/png -o > "$sel_tmp" 2>/dev/null; then
    sel_size="$(wc -c < "$sel_tmp" | tr -d ' \t\r\n')"
    sel_sha="$(sha256_file "$sel_tmp")"
    rm -f "$sel_tmp"
    if [ "$sel_size" = "$size" ] && [ "$sel_sha" = "$got_sha" ]; then
      read_ok=1
      break
    fi
  fi
  rm -f "$sel_tmp"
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
	return resolveRemoteDisplaySnippet(d) + fmt.Sprintf(`
command -v xclip >/dev/null 2>&1 || { echo "remote error: xclip is not installed on target" >&2; exit 127; }
exp_sha=%s

sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print tolower($1)}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 | awk '{print tolower($NF)}'
  else
    printf ''
  fi
}

if xclip -display "$disp" -selection clipboard -t TARGETS -o 2>/dev/null | grep -Fxq "image/png"; then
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
	b.WriteString(`
_cur_uid="$(id -u 2>/dev/null || true)"
check_remote_file() {
  _idx="$1"
  _p="$2"
  _exp_sz="$3"
  _exp_sha="$4"
  if [ ! -L "$_p" ] && [ -f "$_p" ]; then
    _owner_ok=1
    if command -v stat >/dev/null 2>&1 && [ -n "$_cur_uid" ]; then
      _owner="$(stat -c '%u' "$_p" 2>/dev/null || stat -f '%u' "$_p" 2>/dev/null || true)"
      if [ -n "$_owner" ] && [ "$_owner" != "$_cur_uid" ]; then
        _owner_ok=0
      fi
    fi
    if [ "$_owner_ok" = "1" ]; then
      _sz="$(wc -c < "$_p" 2>/dev/null | tr -d ' \t\r\n')"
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
			break
		}
	}
	parentCheck := parentChecks.String()

	return remoteSHA256FileFn + remoteEnsureSafeDirFn + fmt.Sprintf(`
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

size="$(wc -c < "$tmp_file" | tr -d ' \t\r\n')"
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
` + remoteSHA256FileFn + fmt.Sprintf(`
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
sel_tmp="${tmp_work}/read.txt"
trap 'rm -rf "$tmp_work"' EXIT INT TERM

head -c "$read_cap" > "$tmp" || exit 1
size="$(wc -c < "$tmp" | tr -d ' \t\r\n')"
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
  if xclip -display "$disp" -selection clipboard -t text/uri-list -o > "$sel_tmp" 2>/dev/null; then
    sel_size="$(wc -c < "$sel_tmp" | tr -d ' \t\r\n')"
    sel_sha="$(sha256_file "$sel_tmp")"
    rm -f "$sel_tmp"
    if [ "$sel_size" = "$size" ] && [ "$sel_sha" = "$got_sha" ]; then
      read_ok=1
      break
    fi
  fi
  rm -f "$sel_tmp"
done
if [ "$read_ok" != "1" ]; then
  echo "remote error: X11 text/uri-list selection readback verification failed on DISPLAY=$disp" >&2
  exit 1
fi

printf 'OK_CLIP %%s %%s %%s\n' "$disp" "$size" "$got_sha"
`, MaxFileListClipboardBytes, readCap, expectedURIListBytes, shellSingleQuote(shaLower)), nil
}
