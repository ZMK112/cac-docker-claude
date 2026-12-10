package main

import (
	"fmt"
	"regexp"
	"strings"
)

var validDisplayRe = regexp.MustCompile(`^[A-Za-z0-9_.:/-]+$`)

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
if [ -z "$disp" ] && [ -r /etc/environment ]; then
  disp="$(grep '^DISPLAY=' /etc/environment 2>/dev/null | head -n1 | cut -d= -f2- | tr -d '"'\'' \r')"
fi
if [ -z "$disp" ] && [ -r "$HOME/.cac-env" ]; then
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
`, override)
}

// BuildRemotePushScript returns a POSIX sh script that validates PNG bytes from
// stdin and writes them into the remote X11 clipboard via xclip without blocking.
func BuildRemotePushScript(displayOverride string) (string, error) {
	d, err := validateDisplayOverride(displayOverride)
	if err != nil {
		return "", err
	}
	return resolveRemoteDisplaySnippet(d) + `
command -v xclip >/dev/null 2>&1 || { echo "remote error: xclip is not installed on target" >&2; exit 127; }
tmp_dir="${XDG_RUNTIME_DIR:-/tmp}"
[ -d "$tmp_dir" ] && [ -w "$tmp_dir" ] || tmp_dir="/tmp"
umask 077
tmp="$(mktemp "${tmp_dir%/}/cac-clip.XXXXXX")" || exit 1
trap 'rm -f "$tmp"' EXIT INT TERM
cat > "$tmp" || exit 1
size="$(wc -c < "$tmp" | tr -d ' \t\r\n')"
if [ -z "$size" ] || [ "$size" -le 8 ]; then
  echo "remote error: clipboard payload is empty or truncated" >&2
  exit 1
fi
magic="$(od -A n -t x1 -N 8 "$tmp" 2>/dev/null | tr -d ' \t\r\n')"
if [ "$magic" != "89504e470d0a1a0a" ]; then
  echo "remote error: clipboard payload is not valid PNG bytes" >&2
  exit 1
fi
xclip -display "$disp" -selection clipboard -t image/png -i "$tmp" </dev/null >/dev/null 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then
  echo "remote error: xclip failed on DISPLAY=$disp (exit $rc)" >&2
  exit "$rc"
fi
printf 'OK %s %s\n' "$disp" "$size"
`, nil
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
