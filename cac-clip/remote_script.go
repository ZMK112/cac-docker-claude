package main

import (
	"fmt"
	"regexp"
	"strings"
)

var (
	validDisplayRe = regexp.MustCompile(`^[A-Za-z0-9_.:/-]+$`)
	validSHA256Re  = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)
)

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
