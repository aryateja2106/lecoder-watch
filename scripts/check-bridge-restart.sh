#!/bin/sh
# Proof that the terminal bridge follows `mesh token rotate` and `mesh upgrade`.
#
# The bridge (rmux-bridge, port 7820) types into any terminal session, which is a shell.
# Until 2026-12-25 it read the token and its own program once, when it started, and two
# commands left it behind without saying so:
#   - `mesh token rotate` restarted only meshd. The token that the rotation was meant to
#     end still opened a terminal, until the bridge happened to restart.
#   - `mesh upgrade` copied only the bridge's page. A machine installed before the bridge
#     checked tokens, and upgraded this way ever since, kept a bridge that answers anyone.
#
# WHAT THIS PROVES (the real command against a real meshd and a real bridge, with the
# bridge's trust in loopback left on, as on a real install):
#   The bridge
#   * reads a changed token file by itself: a bridge that nothing of ours runs refuses
#     the previous token after a rotation, and closes the terminal that was open, with a
#     close code after which the page loads again.
#   Rotation
#   * restarts a bridge that install.sh's fallback runs, and does not start one that is
#     not running;
#   * the restarted bridge does not take a MESHD_TOKEN that the tmux server's environment
#     still holds;
#   * ends with a failure that names the address when the previous token still opens a
#     bridge afterwards (one that keeps its token: alone, beside our session, on a second
#     address beside our own bridge, on ::1), when the page comes without any token, and
#     when a bridge does not answer in time;
#   * fails again when it is run again after such a failure: every token that was ever
#     rotated away is tried, not only the last one;
#   * fails when a backup of a rotated token cannot be read while a bridge answers, and
#     never writes a backup over an existing one;
#   * does not fail for an older bridge that answers only this machine, nor for something
#     on the port that is not a bridge and gives a stranger nothing, and sends that no
#     token at all. (Anything on the port that gives a page without a token is a
#     failure, bridge or not: the command cannot tell them apart.)
#   * when meshd does not come back, the bridge is locked to the new token all the same;
#   * a machine with no bridge installed rotates as before.
#   Upgrade
#   * rmux-bridge/src is replaced, the previous program is kept under backups/, files
#     that are not shipped stay, and no bridge appears where none was installed;
#   * a running bridge that answered without a token asks for one afterwards;
#   * a restart that `--no-restart` left out is made up by the next upgrade;
#   * a second bridge on another address, which the restart did not reach, is named;
#   * a restart after which no new bridge process answers is a failure.
#
# WHAT THIS DOES NOT PROVE:
#   * the launchd and systemd restarts. No service is registered under the test prefix,
#     so the tmux fallback is what runs. check-bridge-launchd.sh (opt-in) runs the
#     launchd one; the systemd one is not run anywhere.
#   * real tmux. A stand-in on PATH keeps each "session" as a background process, so
#     this check also runs on a machine without tmux. Two differences: a session gets
#     the caller's environment plus the file sessions/server.env (a real one gets the
#     tmux server's), and ending the meshd session waits for the process (ending the
#     bridge session does not, as with real tmux). check-token-rotate.sh and
#     check-mesh-upgrade.sh use real tmux for meshd.
#   * the remote (-H) forms; they need a second machine.
#   * an own address where no connection opens (a firewall, a tunnel): the command
#     names it and judges nothing there. That needs a packet filter to stage.
#   * BRIDGE_HOST naming another machine: the command leaves it out. That needs a
#     second machine to stage.
#   * a second bridge that is too slow for the first look and answers later: its start
#     time is older than the restart, so it is not taken for the new process. Not staged.
#   * the page in a browser after the close code. The code is asserted; that the page
#     loads again after it is read from public/index.html, not run.
#
# Everything runs against a throwaway HOME, MESH_HOME and MESH_LABEL_PREFIX, so it never
# touches the deployed ~/.mesh or a real service.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v bun >/dev/null 2>&1 || { echo "check-bridge-restart: SKIP (bun not installed)"; exit 0; }
command -v curl >/dev/null 2>&1 || { echo "check-bridge-restart: SKIP (curl not installed)"; exit 0; }

TH="$(mktemp -d)"
CLI="$ROOT/install/payload/bin/mesh"
PAYLOAD="$ROOT/install/payload"
BUN="$(command -v bun)"
PREFIX=meshbridgecheck
BRIDGE_SESSION="$PREFIX-rmux-bridge"
EXTRA=""
HAND=""
NOTES=""

# ---------- the stand-in tmux ----------
#
# Only the three forms that bin/mesh and this check use. A session is one background
# process and a file with its number.
mkdir -p "$TH/bin" "$TH/sessions"
cat > "$TH/bin/tmux" <<'EOF'
#!/bin/sh
D="$FAKE_TMUX_DIR"
stop() { # pid-file wait
  p="$(cat "$1")"; rm -f "$1"
  kill "$p" 2>/dev/null || return 0
  [ "$2" = "wait" ] || return 0
  i=0; while kill -0 "$p" 2>/dev/null && [ "$i" -lt 50 ]; do i=$((i + 1)); sleep 0.1; done
}
case "${1:-}" in
  kill-session)
    [ "${2:-}" = "-t" ] && [ -f "$D/$3.pid" ] || exit 1
    # Real tmux does not wait for the process. For the bridge that is kept, because
    # bin/mesh has to cope with it. For meshd this stand-in waits, so that this check
    # does not depend on how fast the old daemon lets go of its port.
    case "$3" in *rmux-bridge) stop "$D/$3.pid" no ;; *) stop "$D/$3.pid" wait ;; esac ;;
  new-session)
    [ "$2" = "-d" ] && [ "$3" = "-s" ] && [ "$5" = "-c" ] && [ $# -eq 7 ] || exit 1
    [ -f "$D/$4.pid" ] && exit 1
    # server.env stands for what the tmux server's own environment holds.
    ( cd "$6" && if [ -f "$D/server.env" ]; then set -a; . "$D/server.env"; set +a; fi && exec sh -c "exec $7" ) >"$D/$4.log" 2>&1 &
    echo $! > "$D/$4.pid" ;;
  kill-server)
    for f in "$D"/*.pid; do [ -f "$f" ] && stop "$f" wait; done ;;
  *) exit 1 ;;
esac
exit 0
EOF
chmod +x "$TH/bin/tmux"
PATH="$TH/bin:$PATH"; export PATH
FAKE_TMUX_DIR="$TH/sessions"; export FAKE_TMUX_DIR

cleanup() {
  ec=$?
  tmux kill-server 2>/dev/null || true
  for p in $EXTRA; do kill "$p" 2>/dev/null || true; done
  rm -rf "$TH" 2>/dev/null || true
  exit "$ec"
}
trap cleanup EXIT INT TERM

fail() { echo "FAIL: $*"; exit 1; }
# Every request of this check comes as a stranger: the forwarding header makes the bridge
# withdraw its trust in loopback.
code() { curl -s -o /dev/null -w '%{http_code}' -m 5 -H 'X-Forwarded-For: 192.0.2.1' "$@"; }
free_port() { # first, last
  bun -e 'const [a,b]=process.argv.slice(1).map(Number);for(let p=a;p<b;p++){try{Bun.serve({port:p,hostname:"0.0.0.0",fetch:()=>new Response("")}).stop(true);console.log(p);break}catch{}}' "$1" "$2"
}
wait_up() { # url
  i=0
  while [ "$i" -lt 60 ]; do
    curl -fsS -m 1 -o /dev/null "$1" 2>/dev/null && return 0
    i=$((i + 1)); sleep 0.25
  done
  return 1
}
wait_gone() { # url
  i=0
  while [ "$i" -lt 40 ]; do
    curl -s -m 1 -o /dev/null "$1" 2>/dev/null || return 0
    i=$((i + 1)); sleep 0.25
  done
  return 1
}
# A token goes into a header file and never into a command line, where `ps` shows it.
with_token() { # token-file url
  printf 'Authorization: Bearer %s\n' "$(cat "$1")" > "$TH/one.hdr"
  code -H @"$TH/one.hdr" "$2"
}
new_token() { bun -e 'const b=new Uint8Array(32);crypto.getRandomValues(b);await Bun.write(process.argv[1],Array.from(b,x=>x.toString(16).padStart(2,"0")).join("")+"\n")' "$1"; chmod 600 "$1"; }
# The bridge's env file, as install.sh writes it for the tmux fallback.
bridge_env() { # file port
  ( umask 077; printf "PORT='%s'\nBRIDGE_HOST='127.0.0.1'\nMUX='/nonexistent-mux'\n" "$2" > "$1" )
}
# The bridge as a session of ours, with install.sh's command line.
start_bridge() { # home mesh-home
  HOME="$1" MESH_HOME="$2" tmux new-session -d -s "$BRIDGE_SESSION" -c "$2/rmux-bridge" \
    "sh -c 'unset MESHD_TOKEN; set -a; . \"\$0\"; set +a; exec \"\$1\" run \"\$2\"' '$2/rmux-bridge.env' '$BUN' 'src/server.ts'" \
    || fail "could not start the seed bridge"
}
# A bridge that somebody started by hand: nothing of ours runs it.
hand_bridge() { # home mesh-home host port
  ( cd "$2/rmux-bridge" && HOME="$1" MESH_HOME="$2" PORT="$4" BRIDGE_HOST="$3" MUX=/nonexistent-mux \
      exec bun run src/server.ts ) >"$TH/hand-bridge.log" 2>&1 &
  HAND=$!; EXTRA="$EXTRA $HAND"
}
stop_hand() { kill "$HAND" 2>/dev/null || true; wait "$HAND" 2>/dev/null || true; }
# A program from before the bridge checked tokens: it answers anyone.
open_program() { # file
  cat > "$1" <<'EOF'
Bun.serve({ port: Number(process.env.PORT), hostname: "127.0.0.1", fetch: () => new Response("a terminal for anyone") });
EOF
}

# =====================================================================================
# 1. Rotation
# =====================================================================================

HM="$TH/home"; MH="$HM/.mesh"
mkdir -p "$MH"
cp -R "$PAYLOAD/meshd" "$MH/meshd"
cp -R "$PAYLOAD/rmux-bridge" "$MH/rmux-bridge"
cp "$MH/rmux-bridge/src/server.ts" "$TH/server.ts.real"
new_token "$MH/token"

# 9600-9699: no other check uses it.
PORT="$(free_port 9600 9620)";  [ -n "$PORT" ]  || fail "no free port in 9600-9619"
BPORT="$(free_port 9620 9640)"; [ -n "$BPORT" ] || fail "no free port in 9620-9639"
B="http://127.0.0.1:$BPORT"
LAN="$(bun -e 'const os=require("os");for(const l of Object.values(os.networkInterfaces()))for(const a of l)if(a.family==="IPv4"&&!a.internal){console.log(a.address);process.exit(0)}')"

( umask 077; printf 'MESHD_TOKEN=%s\nMESHD_PORT=%s\nMESHD_HOST=127.0.0.1\n' "$(cat "$MH/token")" "$PORT" > "$MH/meshd.env" )
HOME="$HM" MESH_HOME="$MH" tmux new-session -d -s "$PREFIX-meshd" -c "$MH/meshd" \
  "sh -c 'set -a; . \"\$0\"; set +a; exec bun run server.ts' $MH/meshd.env" \
  || fail "could not start the seed daemon"
bridge_env "$MH/rmux-bridge.env" "$BPORT"
wait_up "http://127.0.0.1:$PORT/health" || fail "the seed daemon never answered on port $PORT"

# The bridge of this home as a session of ours, and its end.
wait_up_any() { i=0; while [ "$i" -lt 40 ]; do curl -s -m 1 -o /dev/null "$1" && return 0; i=$((i + 1)); sleep 0.25; done; return 1; }
own_bridge() { start_bridge "$HM" "$MH"; wait_up_any "$B/" || fail "our bridge never answered ($1)"; }
end_own() { tmux kill-session -t "$BRIDGE_SESSION" 2>/dev/null || true; wait_gone "$B/" || fail "our bridge did not stop ($1)"; }
# A bridge that keeps the token of this moment for good, as one from before 2026-12-25
# does: it is given the token through its environment, which no rotation reaches.
keeping_bridge() { # host
  ( cd "$MH/rmux-bridge" && MESHD_TOKEN="$(cat "$MH/token")" HOME="$HM" MESH_HOME="$MH" PORT="$BPORT" BRIDGE_HOST="$1" \
      MUX=/nonexistent-mux exec bun run src/server.ts ) >"$TH/keeping-bridge.log" 2>&1 &
  HAND=$!; EXTRA="$EXTRA $HAND"
}
# One rotation. The token before it is kept as $TH/prev-token. Sets RC.
rotate() { # log
  cp "$MH/token" "$TH/prev-token"
  RC=0
  HOME="$HM" MESH_HOME="$MH" MESH_LABEL_PREFIX="$PREFIX" MESHD_HOST=127.0.0.1 MESHD_PORT="$PORT" \
    bun "$CLI" token rotate --yes >"$1" 2>&1 || RC=$?
  if cmp -s "$MH/token" "$TH/prev-token"; then cat "$1"; fail "the token did not change ($1)"; fi
}
must_pass() { # log what
  [ "$RC" -eq 0 ] || { cat "$1"; fail "$2: the rotation exited $RC"; }
}
must_fail() { # log words-of-the-message what
  [ "$RC" -ne 0 ] || { cat "$1"; fail "$3: the rotation exited 0"; }
  grep -q -- "$2" "$1" || { cat "$1"; fail "$3: the failure does not say '$2'"; }
}

# ---------- a bridge that install.sh's fallback runs ----------
own_bridge "the first case"
[ "$(code "$B/")" = "401" ] || fail "baseline is wrong: the bridge answers a stranger without a token"
[ "$(with_token "$MH/token" "$B/")" = "200" ] || fail "baseline is wrong: the bridge refuses the seeded token"
rotate "$TH/r-own.log"; must_pass "$TH/r-own.log" "our bridge"
[ "$(with_token "$TH/prev-token" "$B/")" = "401" ] \
  || { cat "$TH/r-own.log"; fail "after the rotation the PREVIOUS token still opens the terminal bridge"; }
[ "$(with_token "$MH/token" "$B/")" = "200" ] || fail "after the rotation the bridge refuses the new token"
grep -q 'terminal bridge restarted via tmux' "$TH/r-own.log" || { cat "$TH/r-own.log"; fail "the rotation does not say that it restarted the bridge"; }
grep -q 'refuses the previous token' "$TH/r-own.log" || fail "the rotation does not say what it found at the bridge"

# The tokens must not have reached a command line on the way.
cat "$TH/prev-token" "$MH/token" > "$TH/secrets"
{ ps ax -o args= 2>/dev/null || ps -eo args= 2>/dev/null; } > "$TH/ps.txt" || true
if grep -qFf "$TH/secrets" "$TH/ps.txt"; then fail "a token is visible in a process command line"; fi

# ---------- the tmux server still holds a MESHD_TOKEN ----------
#
# A session gets the environment of the tmux server. A server that was started from a
# shell with MESHD_TOKEN set hands that value to every bridge it starts, and for the
# bridge the environment wins over the token file. The restart must not take it over.
( umask 077; printf "MESHD_TOKEN='%s'\n" "$(cat "$MH/token")" > "$FAKE_TMUX_DIR/server.env" )
rotate "$TH/r-inherit.log"
rm -f "$FAKE_TMUX_DIR/server.env"
must_pass "$TH/r-inherit.log" "a tmux server that holds a MESHD_TOKEN"
[ "$(with_token "$TH/prev-token" "$B/")" = "401" ] \
  || { cat "$TH/r-inherit.log"; fail "the restarted bridge took the MESHD_TOKEN of the tmux server: the previous token still opens it"; }
[ "$(with_token "$MH/token" "$B/")" = "200" ] || fail "a tmux server that holds a MESHD_TOKEN: the bridge refuses the new token"

# ---------- a backup that cannot be read ----------
#
# Its token cannot be tried against the bridge that answers, so the rotation must not
# call that bridge locked. (Somebody ran an earlier rotation as another user.)
if [ "$(id -u)" != "0" ]; then
  OLDEST="$(ls -d "$MH"/token.bak-* | head -1)"
  chmod 000 "$OLDEST"
  rotate "$TH/r-unread.log"
  chmod 600 "$OLDEST"
  must_fail "$TH/r-unread.log" "$(basename "$OLDEST") in .* could not be read" "a backup that cannot be read"
else
  NOTES="$NOTES; run as root, the unreadable backup was left out"
fi

# ---------- a bridge that is not running stays that way; no backup is written over ----------
#
# The name of a backup has a resolution of one second. A file of that name is already
# there for every second of the next forty: the rotation must keep them all.
end_own "before the stopped case"
bun -e 'const [dir]=process.argv.slice(1);for(let i=-1;i<40;i++){const n=new Date(Date.now()+i*1000).toISOString().replace(/[-:]/g,"").replace("T","-").slice(0,15);await Bun.write(`${dir}/token.bak-${n}`,"decoy\n")}' "$MH"
rotate "$TH/r-stopped.log"; must_pass "$TH/r-stopped.log" "the bridge stopped"
[ "$(grep -lx decoy "$MH"/token.bak-* | wc -l | tr -d ' ')" = "41" ] \
  || fail "the rotation wrote its backup over a file that was already there: a token kept in it is lost"
KEPT=""
for f in "$MH"/token.bak-*; do [ "$(cat "$f")" = "$(cat "$TH/prev-token")" ] && KEPT="$f"; done
[ -n "$KEPT" ] || fail "the previous token was not kept under another name beside the file of the same second"
grep -lx decoy "$MH"/token.bak-* | while IFS= read -r f; do rm -f "$f"; done
if curl -s -m 1 -o /dev/null "$B/health"; then
  cat "$TH/r-stopped.log"; fail "the rotation started a bridge that was not running"
fi
grep -q 'none answers' "$TH/r-stopped.log" || fail "the rotation does not say that no bridge answered"

# ---------- a bridge started by hand follows by itself, and closes its terminal ----------
#
# Nothing of ours runs it, so nothing restarts it. It reads the changed token file. The
# stand-in for the terminal program lets one terminal stay open.
printf '#!/bin/sh\n[ "$1" = "capture-pane" ] && echo "a pane"\nexit 0\n' > "$TH/bin/fake-mux"; chmod +x "$TH/bin/fake-mux"
( cd "$MH/rmux-bridge" && HOME="$HM" MESH_HOME="$MH" PORT="$BPORT" BRIDGE_HOST=127.0.0.1 MUX="$TH/bin/fake-mux" \
    exec bun run src/server.ts ) >"$TH/hand-bridge.log" 2>&1 &
HAND=$!; EXTRA="$EXTRA $HAND"
wait_up "$B/health" || fail "the hand-started bridge never answered"
cat > "$TH/terminal.js" <<'EOF'
const [url, tokenFile, out] = process.argv.slice(2);
const token = (await Bun.file(tokenFile).text()).trim();
const ws = new WebSocket(url, { headers: { Cookie: `mesh_token=${token}`, "X-Forwarded-For": "192.0.2.1" } });
ws.onopen = () => { Bun.write(out, "open\n"); };
ws.onclose = async (e) => { await Bun.write(out, `closed ${e.code} ${e.reason}\n`); process.exit(0); };
setTimeout(() => process.exit(0), 90000);
EOF
bun "$TH/terminal.js" "ws://127.0.0.1:$BPORT/attach?session=x" "$MH/token" "$TH/terminal.state" &
EXTRA="$EXTRA $!"
sleep 2
[ "$(cat "$TH/terminal.state" 2>/dev/null)" = "open" ] \
  || { cat "$TH/hand-bridge.log"; fail "baseline is wrong: the terminal did not stay open ($(cat "$TH/terminal.state" 2>/dev/null))"; }
rotate "$TH/r-hand.log"; must_pass "$TH/r-hand.log" "a hand-started bridge"
[ "$(with_token "$TH/prev-token" "$B/")" = "401" ] \
  || { cat "$TH/r-hand.log"; fail "a bridge that nothing restarted still takes the PREVIOUS token: it does not read the changed token file"; }
[ "$(with_token "$MH/token" "$B/")" = "200" ] || fail "a bridge that nothing restarted refuses the new token"
i=0; while [ "$i" -lt 20 ] && ! grep -q '^closed' "$TH/terminal.state"; do i=$((i + 1)); sleep 0.25; done
# 4001, not 1008: after 1008 the bridge's page stays closed for good.
grep -q '^closed 4001 the token changed' "$TH/terminal.state" \
  || fail "the terminal that was opened with the previous token is still open, or closed with another code ($(cat "$TH/terminal.state"))"

# ---------- the same bridge, paused ----------
#
# It cannot be asked, so the rotation must not call itself finished. Once it runs again
# it reads the token file like any other.
kill -STOP "$HAND"
rotate "$TH/r-paused.log"
kill -CONT "$HAND"
must_fail "$TH/r-paused.log" 'did not answer in time' "a paused bridge"
wait_up "$B/health" || fail "the paused bridge did not come back"
[ "$(with_token "$TH/prev-token" "$B/")" = "401" ] || fail "the paused bridge takes the previous token after it runs again"
stop_hand; wait_gone "$B/health" || fail "the hand-started bridge did not stop"

# ---------- a bridge that keeps its token ----------
keeping_bridge 127.0.0.1
wait_up "$B/health" || fail "the keeping bridge never answered"
rotate "$TH/r-keep.log"
must_fail "$TH/r-keep.log" "127.0.0.1:$BPORT STILL takes the previous token" "a bridge that keeps its token"
[ "$(with_token "$TH/prev-token" "$B/")" = "200" ] || fail "a bridge that keeps its token: the case is not what it claims"

# ---------- the same bridge, and the rotation run again ----------
#
# What a person does after that failure. The token that this second rotation replaces
# never opened the bridge; the one that does is a backup further back. A command that
# tries only the last token calls this a success.
cp "$TH/prev-token" "$TH/first-token"
rotate "$TH/r-again.log"
must_fail "$TH/r-again.log" "127.0.0.1:$BPORT STILL takes a token that was rotated away earlier" "the rotation run again after a failure"
grep -q 'the one kept in token.bak-' "$TH/r-again.log" || { cat "$TH/r-again.log"; fail "the failure does not name the backup file of the token that still works"; }
[ "$(with_token "$TH/first-token" "$B/")" = "200" ] || fail "the rotation run again: the case is not what it claims"
[ "$(with_token "$TH/prev-token" "$B/")" = "401" ] || fail "the rotation run again: the bridge takes the token between the two, the case is not what it claims"
if grep -qFf "$TH/first-token" "$TH/r-again.log"; then fail "the failure prints the token that still works"; fi
stop_hand; wait_gone "$B/health" || fail "the keeping bridge did not stop"

# ---------- the same, with a session of ours beside it ----------
#
# The restart itself succeeds: the session ends and a new one starts. The new bridge
# finds the port taken and ends, and the keeping one goes on answering.
keeping_bridge 127.0.0.1
wait_up "$B/health" || fail "the keeping bridge never answered the second time"
HOME="$HM" MESH_HOME="$MH" tmux new-session -d -s "$BRIDGE_SESSION" -c "$TH" "sleep 600" || fail "could not start the idle session"
rotate "$TH/r-beside.log"
must_fail "$TH/r-beside.log" 'STILL takes the previous token' "a keeping bridge beside our session"
tmux kill-session -t "$BRIDGE_SESSION" 2>/dev/null || true
stop_hand; wait_gone "$B/health" || fail "the keeping bridge did not stop the second time"

# ---------- our bridge on loopback, a keeping one on a second address ----------
if [ -n "$LAN" ]; then
  own_bridge "the two-address case"
  keeping_bridge "$LAN"
  wait_up "http://$LAN:$BPORT/health" || fail "the keeping bridge on $LAN never answered"
  rotate "$TH/r-two.log"
  must_fail "$TH/r-two.log" "$LAN:$BPORT STILL takes the previous token" "a keeping bridge on a second address"
  [ "$(with_token "$TH/prev-token" "$B/")" = "401" ] || fail "the two-address case: our own bridge still takes the previous token"
  stop_hand; end_own "after the two-address case"
else
  NOTES="$NOTES; no second address on this machine, that case was left out"
fi

# ---------- a keeping bridge on ::1, and no definition to read the port from ----------
rm -f "$MH/rmux-bridge.env"
keeping_bridge "::1"
if wait_up "http://[::1]:$BPORT/health"; then
  BRIDGE_PORT="$BPORT"; export BRIDGE_PORT     # with no definition, the command reads the port here
  rotate "$TH/r-six.log"
  unset BRIDGE_PORT
  must_fail "$TH/r-six.log" "\[::1\]:$BPORT STILL takes the previous token" "a keeping bridge on ::1"
else
  NOTES="$NOTES; no ::1 on this machine, that case was left out"
fi
stop_hand
bridge_env "$MH/rmux-bridge.env" "$BPORT"

# ---------- a program from before the token check ----------
open_program "$MH/rmux-bridge/src/server.ts"
own_bridge "the old program"
rotate "$TH/r-open.log"
must_fail "$TH/r-open.log" 'WITHOUT any token' "a bridge from before the token check"
end_own "after the old program"

# ---------- an older program that answers this machine without a token ----------
#
# From 0.6 to early 0.8 the bridge checked tokens but did not know the forwarding header.
# On loopback it cannot be asked as a stranger. That is no failure: the network cannot
# reach it there.
sed 's/^  return req.headers.has("x-forwarded-for").*$/  return false;/' "$TH/server.ts.real" > "$MH/rmux-bridge/src/server.ts"
if cmp -s "$TH/server.ts.real" "$MH/rmux-bridge/src/server.ts"; then fail "could not make the older program: the line about forwarding headers was not found"; fi
own_bridge "the older program"
[ "$(code "$B/")" = "200" ] || fail "the older program: the case is not what it claims"
rotate "$TH/r-older.log"; must_pass "$TH/r-older.log" "an older program on loopback"
grep -q 'older program' "$TH/r-older.log" || { cat "$TH/r-older.log"; fail "the rotation does not say that the bridge is an older program"; }
end_own "after the older program"
cp "$TH/server.ts.real" "$MH/rmux-bridge/src/server.ts"

# ---------- something on the port that is not a bridge ----------
#
# It is left alone, and it must not be handed the new token.
cat > "$TH/other.js" <<'EOF'
const [port, log] = process.argv.slice(2);
Bun.serve({ port: Number(port), hostname: "127.0.0.1", fetch(req) {
  require("fs").appendFileSync(log, (req.headers.get("authorization") ?? "-") + "\n");
  return new Response("not here", { status: 404 });
} });
EOF
bun "$TH/other.js" "$BPORT" "$TH/other.seen" &
HAND=$!; EXTRA="$EXTRA $HAND"
wait_up_any "$B/" || fail "the other service never answered"
rotate "$TH/r-other.log"; must_pass "$TH/r-other.log" "something else on the port"
grep -q 'not the terminal bridge' "$TH/r-other.log" || { cat "$TH/r-other.log"; fail "the rotation does not say that something else holds the port"; }
if grep -qFf "$MH/token" "$TH/other.seen"; then fail "the rotation sent the NEW token to whatever holds the bridge's port"; fi
# Nor any other one: a token that was rotated away here may still be live elsewhere.
if grep -qv '^-$' "$TH/other.seen"; then fail "the rotation sent a token to something that is not a bridge"; fi
stop_hand; wait_gone "$B/" || fail "the other service did not stop"

# ---------- no bridge installed ----------
mv "$MH/rmux-bridge" "$TH/bridge-set-aside"
rotate "$TH/r-none.log"; must_pass "$TH/r-none.log" "no bridge installed"
mv "$TH/bridge-set-aside" "$MH/rmux-bridge"

# ---------- meshd does not come back ----------
#
# The rotation must end with a failure, and the bridge must be locked to the new token
# all the same.
own_bridge "the last case"
printf 'throw new Error("broken on purpose by check-bridge-restart");\n' > "$MH/meshd/server.ts"
rotate "$TH/r-meshd.log"
[ "$RC" -ne 0 ] || { cat "$TH/r-meshd.log"; fail "a rotation after which meshd does not answer exited 0"; }
grep -q 'terminal bridge' "$TH/r-meshd.log" || { cat "$TH/r-meshd.log"; fail "the failure about meshd says nothing about the bridge"; }
[ "$(with_token "$TH/prev-token" "$B/")" = "401" ] \
  || { cat "$TH/r-meshd.log"; fail "meshd did not come back, and the PREVIOUS token still opens the terminal bridge"; }
[ "$(with_token "$MH/token" "$B/")" = "200" ] || fail "meshd did not come back, and the bridge refuses the new token"
tmux kill-server

# =====================================================================================
# 2. Upgrade
# =====================================================================================

seed_meshd() { # mesh-home
  mkdir -p "$1"
  cp -R "$PAYLOAD/meshd" "$1/meshd"
  sed 's/^const VERSION = .*/const VERSION = "0.0.1-test";/' "$1/meshd/server.ts" > "$1/v" && mv "$1/v" "$1/meshd/server.ts"
  new_token "$1/token"
}
# A machine whose running bridge answers anyone.
seed_open_bridge() { # home port
  seed_meshd "$1/.mesh"
  cp -R "$PAYLOAD/rmux-bridge" "$1/.mesh/rmux-bridge"
  open_program "$1/.mesh/rmux-bridge/src/server.ts"
  bridge_env "$1/.mesh/rmux-bridge.env" "$2"
  start_bridge "$1" "$1/.mesh"
  wait_up "http://127.0.0.1:$2/" || fail "the old bridge never answered on port $2"
  [ "$(code "http://127.0.0.1:$2/")" = "200" ] || fail "baseline is wrong: the old bridge does not answer without a token"
}
upgrade() { # home meshd-port log [flag]
  HOME="$1" MESH_HOME="$1/.mesh" MESH_LABEL_PREFIX="$PREFIX" MESHD_HOST=127.0.0.1 MESHD_PORT="$2" \
    bun "$CLI" upgrade --src "$ROOT/install" ${4:-} >"$3" 2>&1 \
    || { cat "$3"; fail "mesh upgrade ${4:-} exited nonzero ($3)"; }
}
NEW_VERSION="$(sed -n 's/^const VERSION = "\(.*\)";/\1/p' "$PAYLOAD/meshd/server.ts")"
[ -n "$NEW_VERSION" ] || fail "could not read the repo's meshd VERSION"
DEAD_PORT=8998

# ---------- the files, with nothing running ----------
UH="$TH/up"
seed_meshd "$UH/.mesh"
mkdir -p "$UH/.mesh/rmux-bridge/src" "$UH/.mesh/rmux-bridge/public"
printf 'the bridge program of an older release\n' > "$UH/.mesh/rmux-bridge/src/server.ts"
printf 'mine, keep it\n' > "$UH/.mesh/rmux-bridge/src/my-notes.txt"
upgrade "$UH" "$DEAD_PORT" "$TH/up.log" --no-restart
cmp -s "$UH/.mesh/rmux-bridge/src/server.ts" "$PAYLOAD/rmux-bridge/src/server.ts" \
  || fail "the upgrade left the old rmux-bridge/src/server.ts in place — a fix in the bridge never reaches a machine that upgrades"
[ -f "$UH/.mesh/rmux-bridge/src/my-notes.txt" ] || fail "the upgrade removed a file it does not ship"
grep -rqs 'the bridge program of an older release' "$UH/.mesh/backups" \
  || fail "the previous bridge program was not kept under backups/"
grep -q 'terminal bridge' "$TH/up.log" || fail "the upgrade does not say that the bridge program changed"

# ---------- no bridge installed: none appears ----------
NH="$TH/nobridge"
seed_meshd "$NH/.mesh"
upgrade "$NH" "$DEAD_PORT" "$TH/nobridge.log" --no-restart
[ ! -e "$NH/.mesh/rmux-bridge" ] || fail "the upgrade installed a bridge on a machine that had none"

# ---------- a running bridge that answers anyone ----------
RH="$TH/rhome"
RPORT="$(free_port 9640 9660)";  [ -n "$RPORT" ]  || fail "no free port in 9640-9659"
RBPORT="$(free_port 9660 9680)"; [ -n "$RBPORT" ] || fail "no free port in 9660-9679"
RB="http://127.0.0.1:$RBPORT"
seed_open_bridge "$RH" "$RBPORT"
upgrade "$RH" "$RPORT" "$TH/restart.log"
LIVE="$(curl -fsS "http://127.0.0.1:$RPORT/health" 2>/dev/null | sed -n 's/.*"meshdVersion":"\([^"]*\)".*/\1/p')"
[ "$LIVE" = "$NEW_VERSION" ] || { cat "$TH/restart.log"; fail "the restarted daemon reports '${LIVE:-nothing}', not $NEW_VERSION"; }
[ "$(code "$RB/")" = "401" ] \
  || { cat "$TH/restart.log"; fail "after the upgrade the bridge still answers without a token — the old program is still running"; }
[ "$(with_token "$RH/.mesh/token" "$RB/")" = "200" ] || fail "after the upgrade the bridge refuses the token"
grep -q 'terminal bridge restarted' "$TH/restart.log" || fail "the upgrade does not say that it restarted the bridge"
tmux kill-server

# ---------- a restart that --no-restart left out ----------
#
# The first upgrade replaces the files and restarts nothing. The second one finds no
# file to replace, and must restart the bridge all the same.
QH="$TH/qhome"
QPORT="$(free_port 9680 9690)";  [ -n "$QPORT" ]  || fail "no free port in 9680-9689"
QBPORT="$(free_port 9690 9700)"; [ -n "$QBPORT" ] || fail "no free port in 9690-9699"
QB="http://127.0.0.1:$QBPORT"
seed_open_bridge "$QH" "$QBPORT"
upgrade "$QH" "$QPORT" "$TH/q1.log" --no-restart
[ "$(code "$QB/")" = "200" ] || fail "--no-restart restarted the bridge"
grep -q "next 'mesh upgrade' restarts it" "$TH/q1.log" || fail "--no-restart does not say that the running bridge is the previous program"
upgrade "$QH" "$QPORT" "$TH/q2.log"
[ "$(code "$QB/")" = "401" ] \
  || { cat "$TH/q2.log"; fail "the upgrade after a --no-restart left the open bridge running"; }
[ "$(with_token "$QH/.mesh/token" "$QB/")" = "200" ] || fail "the upgrade after a --no-restart: the bridge refuses the token"

tmux kill-server

# ---------- a second bridge on another address ----------
#
# Ours listens on loopback and restarts. One that somebody started by hand listens on
# the same port at the machine's other address, and still runs what it started with.
# The upgrade cannot restart it; it must say where it is.
if [ -n "$LAN" ]; then
  WH="$TH/whome"
  WPORT="$(free_port 9640 9660)";  [ -n "$WPORT" ]  || fail "no free port in 9640-9659 (two bridges)"
  WBPORT="$(free_port 9660 9680)"; [ -n "$WBPORT" ] || fail "no free port in 9660-9679 (two bridges)"
  seed_meshd "$WH/.mesh"
  cp -R "$PAYLOAD/rmux-bridge" "$WH/.mesh/rmux-bridge"
  bridge_env "$WH/.mesh/rmux-bridge.env" "$WBPORT"
  start_bridge "$WH" "$WH/.mesh"
  wait_up "http://127.0.0.1:$WBPORT/health" || fail "two bridges: ours never answered"
  hand_bridge "$WH" "$WH/.mesh" "$LAN" "$WBPORT"
  wait_up "http://$LAN:$WBPORT/health" || fail "two bridges: the one on $LAN never answered"
  upgrade "$WH" "$WPORT" "$TH/w.log"
  grep -q 'terminal bridge restarted' "$TH/w.log" || { cat "$TH/w.log"; fail "two bridges: the upgrade does not say that it restarted ours"; }
  grep -q "what answers at $LAN:$WBPORT did not come from this restart" "$TH/w.log" \
    || { cat "$TH/w.log"; fail "the upgrade says nothing about the second bridge on $LAN, which still runs the previous program"; }
  stop_hand
  tmux kill-server
fi

# ---------- a restart after which no new bridge answers ----------
#
# Another bridge holds the port beside our session. The restart command succeeds, and the
# process that answers is the same one as before.
FH="$TH/fhome"
FPORT="$(free_port 9640 9660)";  [ -n "$FPORT" ]  || fail "no free port in 9640-9659 (second use)"
FBPORT="$(free_port 9660 9680)"; [ -n "$FBPORT" ] || fail "no free port in 9660-9679 (second use)"
seed_meshd "$FH/.mesh"
cp -R "$PAYLOAD/rmux-bridge" "$FH/.mesh/rmux-bridge"
bridge_env "$FH/.mesh/rmux-bridge.env" "$FBPORT"
hand_bridge "$FH" "$FH/.mesh" 127.0.0.1 "$FBPORT"
wait_up "http://127.0.0.1:$FBPORT/health" || fail "the bridge that holds the port never answered"
HOME="$FH" MESH_HOME="$FH/.mesh" tmux new-session -d -s "$BRIDGE_SESSION" -c "$TH" "sleep 600" || fail "could not start the idle session"
if HOME="$FH" MESH_HOME="$FH/.mesh" MESH_LABEL_PREFIX="$PREFIX" MESHD_HOST=127.0.0.1 MESHD_PORT="$FPORT" \
    bun "$CLI" upgrade --src "$ROOT/install" >"$TH/f.log" 2>&1; then
  cat "$TH/f.log"; fail "an upgrade after which the same bridge process still answers exited 0"
fi
grep -q 'no new bridge process answers' "$TH/f.log" || { cat "$TH/f.log"; fail "the failure does not say that no new bridge process answers"; }

echo "check-bridge-restart: OK (the bridge reads a changed token file and closes its terminals; rotation: a bridge that still takes any token that was rotated away, gives its page without one, or cannot be asked is a failure, so is a backup that cannot be read, no backup is written over, a stopped bridge stays stopped, a MESHD_TOKEN of the tmux server is not taken over; upgrade: bridge program replaced and restarted, a missed restart is made up, a second bridge is named, a restart with no new process is a failure$NOTES)"
