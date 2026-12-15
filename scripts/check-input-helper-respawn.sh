#!/bin/sh
# Self-check: remote input recovers when the mesh-input helper dies.
#
# meshd keeps one helper process alive and writes events to it. A helper ended by a signal
# was still counted as running, so /input went on answering ok:true while nothing happened,
# until someone restarted meshd. This starts a scratch daemon, kills its helper, and expects
# a new one. It sends an event type the helper ignores, so no pointer or key moves.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ "$(uname)" = "Darwin" ] || { echo "SKIP: macOS only"; exit 0; }
command -v bun >/dev/null 2>&1 || { echo "FAIL: bun is required — meshd is a bun program"; exit 1; }
TMP="$(mktemp -d)"
DAEMON=""
trap '[ -z "$DAEMON" ] || kill "$DAEMON" 2>/dev/null || true; rm -rf "$TMP"' EXIT
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"

cd "$ROOT/install/payload/meshd"
# HOME is scratch too: the helper is built into ~/.mesh/bin, and the real one is live.
HOME="$TMP" MESH_HOME="$TMP/.mesh" MESHD_PORT="$PORT" MESHD_HOST=127.0.0.1 MESHD_TOKEN=throwaway \
  MESHD_TELEMETRY=off bun run server.ts >"$TMP/log" 2>&1 &
DAEMON=$!
n=0
until curl -s -m 1 "http://127.0.0.1:$PORT/health" >/dev/null; do
  n=$((n + 1)); [ "$n" -lt 30 ] || { echo "FAIL: scratch meshd did not start"; tail -5 "$TMP/log"; exit 1; }
  sleep 0.5
done

poke() {
  curl -s -m 120 -X POST -H 'authorization: Bearer throwaway' -H 'content-type: application/json' \
    -d '{"events":[{"t":"noop"}]}' "http://127.0.0.1:$PORT/input" | grep -q '"ok":true' \
    || { echo "FAIL: /input did not answer ok"; tail -5 "$TMP/log"; exit 1; }
  sleep 0.3
}
helper() { pgrep -P "$DAEMON" -f "$TMP/.mesh/bin/mesh-input" || true; }

poke; first="$(helper)"
[ -n "$first" ] || { echo "FAIL: no helper after the first event"; exit 1; }
kill "$first"; sleep 0.3
poke; second="$(helper)"
if [ -z "$second" ] || [ "$second" = "$first" ]; then
  echo "FAIL: the helper died and meshd did not start another — input is dead but answers ok"
  exit 1
fi
echo "check-input-helper-respawn: OK (helper replaced after it was killed)"
