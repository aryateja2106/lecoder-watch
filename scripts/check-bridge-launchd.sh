#!/bin/sh
# Proof, under real launchd, that the terminal bridge follows `mesh token rotate` and `mesh upgrade`.
#
# check-bridge-restart.sh proves the same two commands with the tmux fallback, because no
# service is registered under its test prefix. On a Mac the bridge and meshd run under
# launchd, and that restart path is other code: `launchctl kickstart -k` for the bridge,
# bootout and bootstrap for a meshd whose plist changed. This check runs it for real.
#
# It registers two launchd jobs for the time of the run, so it is opt-in:
#   MESH_LAUNCHD_LIVE=1 sh scripts/check-bridge-launchd.sh
#
# WHAT THIS PROVES (the real command, a real meshd and a real bridge, both started by
# launchd from plists written by install.sh's own emit_launchd_plist):
#   * rotation: the bridge is restarted through launchd (a new process), refuses the
#     previous token and takes the new one; meshd is reloaded with the new token; no
#     token reaches a command line;
#   * rotation: a bridge whose job is not loaded stays stopped;
#   * upgrade: a running bridge that answered anyone is replaced and restarted through
#     launchd (a new process) and asks for the token afterwards; meshd reports the new
#     version;
#   * the jobs with the real labels (ai.lesearch.meshd, ai.lesearch.rmux-bridge), where
#     this machine has them, keep their process the whole time.
#
# WHAT THIS DOES NOT PROVE:
#   * install.sh itself. The plists come from its function, but the installer is not
#     run. One difference: the bridge's plist here also carries HOME, so that the bridge
#     reads the throwaway token file. The installer gives the bridge no HOME.
#   * systemd, and the remote (-H) forms.
#
# Everything runs under a throwaway HOME and the label prefix "meshlaunchdcheck", on
# side ports. Both jobs are removed at the end, also after a failure.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ "${MESH_LAUNCHD_LIVE:-}" = "1" ] || { echo "check-bridge-launchd: SKIP (registers launchd jobs; set MESH_LAUNCHD_LIVE=1 to run it)"; exit 0; }
[ "$(uname -s)" = "Darwin" ] || { echo "check-bridge-launchd: SKIP (launchd is macOS only)"; exit 0; }
command -v bun >/dev/null 2>&1 || { echo "check-bridge-launchd: SKIP (bun not installed)"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "check-bridge-launchd: SKIP (curl not installed)"; exit 0; }
U="$(id -u)"
launchctl print "gui/$U" >/dev/null 2>&1 || { echo "check-bridge-launchd: SKIP (this user has no gui launchd domain: not logged in at a desktop)"; exit 0; }

TH="$(mktemp -d)"
CLI="$ROOT/install/payload/bin/mesh"
PAYLOAD="$ROOT/install/payload"
BUN="$(command -v bun)"
PREFIX=meshlaunchdcheck
M_LABEL="$PREFIX.meshd"
B_LABEL="$PREFIX.rmux-bridge"
HM="$TH/home"; MH="$HM/.mesh"; LA="$HM/Library/LaunchAgents"

fail() { echo "FAIL: $*"; exit 1; }
cleanup() {
  ec=$?
  launchctl bootout "gui/$U/$M_LABEL" 2>/dev/null || true
  launchctl bootout "gui/$U/$B_LABEL" 2>/dev/null || true
  rm -rf "$TH" 2>/dev/null || true
  exit "$ec"
}
trap cleanup EXIT INT TERM
# Left over from a run that was killed: they are ours by name.
launchctl bootout "gui/$U/$M_LABEL" 2>/dev/null || true
launchctl bootout "gui/$U/$B_LABEL" 2>/dev/null || true

# Every request of this check comes as a stranger: the forwarding header makes the bridge
# withdraw its trust in loopback.
code() { curl -s -o /dev/null -w '%{http_code}' -m 5 -H 'X-Forwarded-For: 192.0.2.1' "$@"; }
free_port() { # first, last
  bun -e 'const [a,b]=process.argv.slice(1).map(Number);for(let p=a;p<b;p++){try{Bun.serve({port:p,hostname:"0.0.0.0",fetch:()=>new Response("")}).stop(true);console.log(p);break}catch{}}' "$1" "$2"
}
wait_up() { i=0; while [ "$i" -lt 80 ]; do curl -s -m 1 -o /dev/null "$1" 2>/dev/null && return 0; i=$((i + 1)); sleep 0.25; done; return 1; }
wait_gone() { i=0; while [ "$i" -lt 40 ]; do curl -s -m 1 -o /dev/null "$1" 2>/dev/null || return 0; i=$((i + 1)); sleep 0.25; done; return 1; }
# A token goes into a header file and never into a command line, where `ps` shows it.
with_token() { # token-file url
  printf 'Authorization: Bearer %s\n' "$(cat "$1")" > "$TH/one.hdr"
  code -H @"$TH/one.hdr" "$2"
}
pid_of() { launchctl print "gui/$U/$1" 2>/dev/null | sed -n 's/^[[:space:]]*pid = //p' | head -1; }

# The process of the real jobs, to show at the end that nothing here touched them.
LIVE_M="$(pid_of ai.lesearch.meshd)"; LIVE_B="$(pid_of ai.lesearch.rmux-bridge)"

# ---------- a throwaway install, started by launchd ----------

# install.sh's own plist writer, taken from the file, so the plists have its exact form.
eval "$(sed -n -e '/^xml_escape() /p' -e '/^emit_launchd_plist() {$/,/^}$/p' "$ROOT/install/install.sh")"
type emit_launchd_plist >/dev/null 2>&1 && type xml_escape >/dev/null 2>&1 \
  || fail "could not take emit_launchd_plist out of install/install.sh"

mkdir -p "$MH" "$LA"
cp -R "$PAYLOAD/meshd" "$MH/meshd"
cp -R "$PAYLOAD/rmux-bridge" "$MH/rmux-bridge"
sed 's/^const VERSION = .*/const VERSION = "0.0.1-test";/' "$MH/meshd/server.ts" > "$MH/v" && mv "$MH/v" "$MH/meshd/server.ts"
NEW_VERSION="$(sed -n 's/^const VERSION = "\(.*\)";/\1/p' "$PAYLOAD/meshd/server.ts")"
[ -n "$NEW_VERSION" ] || fail "could not read the repo's meshd VERSION"
bun -e 'const b=new Uint8Array(32);crypto.getRandomValues(b);await Bun.write(process.argv[1],Array.from(b,x=>x.toString(16).padStart(2,"0")).join("")+"\n")' "$MH/token"
chmod 600 "$MH/token"

# 9700-9739: no other check uses it.
PORT="$(free_port 9700 9720)";  [ -n "$PORT" ]  || fail "no free port in 9700-9719"
BPORT="$(free_port 9720 9740)"; [ -n "$BPORT" ] || fail "no free port in 9720-9739"
B="http://127.0.0.1:$BPORT"
SPATH="$(dirname "$BUN"):/usr/bin:/bin:/usr/sbin:/sbin"

( umask 077
  { printf 'PATH=%s\n' "$SPATH"; printf 'HOME=%s\n' "$HM"; printf 'USER=%s\n' "$(id -un)"
    printf 'MESHD_TOKEN=%s\n' "$(cat "$MH/token")"; printf 'MESHD_PORT=%s\n' "$PORT"
    printf 'MESHD_HOST=127.0.0.1\n'; printf 'MESHD_TELEMETRY=off\n'
  } | emit_launchd_plist "$M_LABEL" "$MH/meshd" "$BUN" server.ts "$TH/meshd.log" > "$LA/$M_LABEL.plist"
  { printf 'PATH=%s\n' "$SPATH"; printf 'HOME=%s\n' "$HM"
    printf 'PORT=%s\n' "$BPORT"; printf 'BRIDGE_HOST=127.0.0.1\n'; printf 'MUX=/nonexistent-mux\n'
  } | emit_launchd_plist "$B_LABEL" "$MH/rmux-bridge" "$BUN" src/server.ts "$TH/bridge.log" > "$LA/$B_LABEL.plist" )
launchctl bootstrap "gui/$U" "$LA/$M_LABEL.plist" || fail "launchd did not take the test meshd job"
launchctl bootstrap "gui/$U" "$LA/$B_LABEL.plist" || fail "launchd did not take the test bridge job"
wait_up "http://127.0.0.1:$PORT/health" || { cat "$TH/meshd.log" 2>/dev/null; fail "the test meshd never answered on port $PORT"; }
wait_up "$B/health" || { cat "$TH/bridge.log" 2>/dev/null; fail "the test bridge never answered on port $BPORT"; }

mesh() { # log, then the command's words. Sets RC.
  log="$1"; shift
  RC=0
  HOME="$HM" MESH_HOME="$MH" MESH_LABEL_PREFIX="$PREFIX" MESHD_HOST=127.0.0.1 MESHD_PORT="$PORT" \
    bun "$CLI" "$@" >"$log" 2>&1 || RC=$?
}

# ---------- rotation ----------
[ "$(code "$B/")" = "401" ] || fail "baseline is wrong: the bridge answers a stranger without a token"
[ "$(with_token "$MH/token" "$B/")" = "200" ] || fail "baseline is wrong: the bridge refuses the seeded token"
cp "$MH/token" "$TH/prev-token"
B_PID="$(pid_of "$B_LABEL")"; M_PID="$(pid_of "$M_LABEL")"
[ -n "$B_PID" ] && [ -n "$M_PID" ] || fail "baseline is wrong: launchd does not report a process for the test jobs"
mesh "$TH/rotate.log" token rotate --yes
[ "$RC" -eq 0 ] || { cat "$TH/rotate.log"; fail "the rotation exited $RC"; }
if cmp -s "$MH/token" "$TH/prev-token"; then fail "the token did not change"; fi
[ "$(with_token "$TH/prev-token" "$B/")" = "401" ] \
  || { cat "$TH/rotate.log"; fail "after the rotation the PREVIOUS token still opens the terminal bridge"; }
[ "$(with_token "$MH/token" "$B/")" = "200" ] || fail "after the rotation the bridge refuses the new token"
[ "$(pid_of "$B_LABEL")" != "$B_PID" ] || fail "the bridge is the same process as before the rotation: launchd did not restart it"
[ "$(pid_of "$M_LABEL")" != "$M_PID" ] || fail "meshd is the same process as before the rotation"
grep -q 'terminal bridge restarted via launchd' "$TH/rotate.log" || { cat "$TH/rotate.log"; fail "the rotation does not say that it restarted the bridge through launchd"; }
grep -q 'restarted via launchd (reloaded)' "$TH/rotate.log" || { cat "$TH/rotate.log"; fail "the rotation does not say that launchd read meshd's changed plist again"; }
# The command's own proof for meshd: a pairing code claimed over loopback hands back the
# token that the daemon runs with.
grep -q 'the running daemon serves the new token' "$TH/rotate.log" || { cat "$TH/rotate.log"; fail "the rotation did not prove that meshd serves the new token"; }
grep -qFf "$MH/token" "$LA/$M_LABEL.plist" || fail "meshd's plist does not hold the new token"
if grep -qFf "$TH/prev-token" "$LA/$M_LABEL.plist"; then fail "meshd's plist still holds the previous token"; fi
cat "$TH/prev-token" "$MH/token" > "$TH/secrets"
ps ax -o args= > "$TH/ps.txt" 2>/dev/null || true
if grep -qFf "$TH/secrets" "$TH/ps.txt"; then fail "a token is visible in a process command line"; fi
if grep -qFf "$TH/secrets" "$TH/rotate.log"; then fail "the rotation printed a token"; fi

# ---------- a bridge whose job is not loaded stays stopped ----------
launchctl bootout "gui/$U/$B_LABEL" || fail "could not take the test bridge job out"
wait_gone "$B/health" || fail "the test bridge did not stop"
mesh "$TH/rotate-stopped.log" token rotate --yes
[ "$RC" -eq 0 ] || { cat "$TH/rotate-stopped.log"; fail "the rotation with the bridge stopped exited $RC"; }
if curl -s -m 1 -o /dev/null "$B/health"; then cat "$TH/rotate-stopped.log"; fail "the rotation started a bridge whose job was not loaded"; fi
if launchctl print "gui/$U/$B_LABEL" >/dev/null 2>&1; then fail "the rotation loaded the bridge job again"; fi
grep -q 'none answers' "$TH/rotate-stopped.log" || { cat "$TH/rotate-stopped.log"; fail "the rotation does not say that no bridge answered"; }

# ---------- upgrade: a running bridge that answers anyone ----------
cat > "$MH/rmux-bridge/src/server.ts" <<'EOF'
Bun.serve({ port: Number(process.env.PORT), hostname: "127.0.0.1", fetch: () => new Response("a terminal for anyone") });
EOF
launchctl bootstrap "gui/$U" "$LA/$B_LABEL.plist" || fail "launchd did not take the test bridge job the second time"
wait_up "$B/" || fail "the old bridge program never answered"
[ "$(code "$B/")" = "200" ] || fail "baseline is wrong: the old bridge program does not answer without a token"
B_PID="$(pid_of "$B_LABEL")"; M_PID="$(pid_of "$M_LABEL")"
mesh "$TH/upgrade.log" upgrade --src "$ROOT/install"
[ "$RC" -eq 0 ] || { cat "$TH/upgrade.log"; fail "mesh upgrade exited $RC"; }
LIVE="$(curl -fsS "http://127.0.0.1:$PORT/health" 2>/dev/null | sed -n 's/.*"meshdVersion":"\([^"]*\)".*/\1/p')"
[ "$LIVE" = "$NEW_VERSION" ] || { cat "$TH/upgrade.log"; fail "after the upgrade meshd reports '${LIVE:-nothing}', not $NEW_VERSION"; }
grep -q 'terminal bridge restarted via launchd' "$TH/upgrade.log" || { cat "$TH/upgrade.log"; fail "the upgrade does not say that it restarted the bridge through launchd"; }
[ "$(code "$B/")" = "401" ] \
  || { cat "$TH/upgrade.log"; fail "after the upgrade the bridge still answers without a token: the old program is still running"; }
[ "$(with_token "$MH/token" "$B/")" = "200" ] || fail "after the upgrade the bridge refuses the token"
[ "$(pid_of "$B_LABEL")" != "$B_PID" ] || fail "the bridge is the same process as before the upgrade"
[ "$(pid_of "$M_LABEL")" != "$M_PID" ] || fail "meshd is the same process as before the upgrade"

# ---------- the real jobs were not touched ----------
[ "$(pid_of ai.lesearch.meshd)" = "$LIVE_M" ] || fail "the real meshd job (ai.lesearch.meshd) changed its process during this check"
[ "$(pid_of ai.lesearch.rmux-bridge)" = "$LIVE_B" ] || fail "the real bridge job (ai.lesearch.rmux-bridge) changed its process during this check"

echo "check-bridge-launchd: OK (under launchd: a rotation restarts the bridge and reloads meshd, the previous token opens neither; a bridge whose job is not loaded stays stopped; an upgrade replaces and restarts a bridge that answered anyone; the real jobs kept their process)"
