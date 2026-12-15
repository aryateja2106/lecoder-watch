#!/bin/sh
# Check that the cmux bridge launches Bun from the installer directory or the shell's PATH.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HOOK="$ROOT/install/payload/hooks/cmux-bridge.zsh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

port=
for candidate in 8936 8937 8938 8939; do
  if ! lsof -ti "tcp:$candidate" -sTCP:LISTEN >/dev/null 2>&1; then
    port="$candidate"
    break
  fi
done
[ -n "$port" ] || { echo "FAIL: no free port for the cmux hook check"; exit 1; }

home_bun="$TMP/home/.bun/bin/bun"
custom_bin="$TMP/custom Bun's bin"
mkdir -p "$TMP/home/.bun/bin" "$TMP/mesh/meshd" "$custom_bin"
cat >"$home_bun" <<'BUN'
#!/bin/sh
printf '%s %s\n' "$0" "$*" >&3
BUN
chmod +x "$home_bun"

check_bun() {
  label="$1"
  expected_bun="$2"
  actual="$(HOME="$TMP/home" MESH_HOME="$TMP/mesh" TMPDIR="$TMP" CMUX_BRIDGE_PORT="$port" \
    PATH="$3:/usr/bin:/bin" /bin/zsh -f -c '
    unsetopt BG_NICE
    expected_bun="$2"
    nohup() { "$@" >&3 2>&3; }
    # Forward the hook command to the test shell without involving the GUI session.
    launchctl() {
      [[ "$1" == asuser && "$3" == /bin/zsh && "$4" == -lc ]] || return 1
      local log=/tmp/cmux-bridge.log
      eval "${5//$log//dev/null}"
    }
    # Guard against a real Bun invocation on machines that have Homebrew Bun.
    function exec {
      if [[ "$1" != "$expected_bun" ]]; then
        print -r -- "attempted $1" >&3
        return 1
      fi
      builtin exec "$@"
    }
    # A listener that arrives after the free-port probe must never be killed.
    lsof() { return 1; }
    source "$1"
    # Wait for the stub so its result is captured before checking it.
    disable disown
    disown() { wait "$!"; }
    start_cmux_bridge
  ' cmux-bridge-check "$HOOK" "$expected_bun" 3>&1)"
  if [ "$actual" != "$expected_bun run cmux-bridge.ts" ]; then
    printf 'FAIL: %s expected the fake Bun at %s, got %s\n' "$label" "$expected_bun" "${actual:-no invocation}" >&2
    return 1
  fi
  printf 'check-cmux-bridge-bun: OK (%s)\n' "$label"
}

failed=0
check_bun 'installer directory' "$home_bun" "$custom_bin" || failed=1
mv "$home_bun" "$custom_bin/bun"
check_bun 'custom PATH' "$custom_bin/bun" "$custom_bin" || failed=1
exit "$failed"
