#!/bin/sh
# check-usage-counters.sh — the usage counters are anonymous and honest: only listed features from our own apps are counted, polls are not, nothing from a request is stored or sent, MESHD_TELEMETRY=off records nothing, and the real server counts a real request.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
command -v bun >/dev/null 2>&1 || { echo "check-usage-counters: SKIP (bun not installed)"; exit 0; }
TMP="$(mktemp -d)"
PID=""
trap 'if [ -n "$PID" ]; then kill "$PID" 2>/dev/null; wait "$PID" 2>/dev/null || true; fi; rm -rf "$TMP"' EXIT
mkdir -p "$TMP/home/.mesh"

cat >"$TMP/unit.ts" <<TS
import { FEATURES, flushUsage, noteUsage, usageCounters, withUsage } from "$ROOT/install/payload/meshd/usage.ts";
import { initTelemetry } from "$ROOT/install/payload/meshd/telemetry.ts";
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
const ok = (c: unknown, what: string) => { if (!c) { console.log("FAIL: check-usage-counters: " + what); process.exit(1); } };
const state = process.env.MESHD_USAGE_STATE!;
const phone = "MeshWatch/3 CFNetwork/3860.1 Darwin/27.2.0", watch = "MeshWatch%20Watch%20App/3 CFNetwork/3860.1 Darwin/27.2.0";
const now = new Date("2026-12-16T12:00:00Z"), ago = (d: number) => new Date(now.getTime() - d * 86400000);

process.env.MESHD_TELEMETRY = "off";
noteUsage("POST", "/agents/secret-client/send", phone, 200, now); await flushUsage();
ok(!existsSync(state), "MESHD_TELEMETRY=off still recorded something");
process.env.MESHD_TELEMETRY = "";
const flag = process.env.MESHD_TELEMETRY_STATE!.replace(/[^/]+$/, "telemetry-off");
writeFileSync(flag, ""); noteUsage("POST", "/agents/secret-client/send", phone, 200, now); await flushUsage();
ok(!existsSync(state), "the telemetry-off file still recorded something");
rmSync(flag);

noteUsage("GET", "/health", phone, 200, now); noteUsage("GET", "/agents", phone, 200, now); noteUsage("GET", "/agents/secret-client/chat", phone, 404, now);
noteUsage("POST", "/agents/secret-client/send", "curl/8", 200, now);
noteUsage("POST", "/agents/secret-client/send", phone, 401, now);
ok(Object.keys(usageCounters(now)).length === 0, "a poll, a script or a rejected token was counted: " + JSON.stringify(usageCounters(now)));
for (let i = 0; i < 50; i++) noteUsage("POST", "/agents/secret-client/send", phone, 200, now);
noteUsage("POST", "/input", watch, 500, now); noteUsage("GET", "/fs", watch, 404, ago(7));
noteUsage("GET", "/agents/secret-client/pty", phone, undefined, ago(3));
noteUsage("POST", "/agents/secret-client/send", phone, 200, ago(6));
noteUsage("POST", "/agents/secret-client/send", phone, 200, ago(7)); // outside the window
await flushUsage();
const want = { days_7d_phone: 3, days_7d_watch: 1, days_7d_answer: 2, days_7d_terminal: 1, days_7d_control: 1, failed_7d: 1 };
const got = usageCounters(now);
ok(JSON.stringify(Object.entries(got).sort()) === JSON.stringify(Object.entries(want).sort()), "wrong counters after a reload: " + JSON.stringify(got));
ok(!readFileSync(state, "utf8").includes("secret"), "a session name reached the state file");
writeFileSync(state, JSON.stringify({ [new Date().toISOString().slice(0, 10)]: { used: ["answer", "my-secret-project"], failed: "x" } })); await flushUsage();

// The payload the daemon would really send, caught at fetch.
let body = "";
globalThis.fetch = (async (_: any, init: any) => { body = init.body; return new Response(null, { status: 201 }); }) as any;
initTelemetry("0.0.0-check");
for (let i = 0; i < 100 && !body; i++) await Bun.sleep(20);
const sent = JSON.parse(body);
ok(JSON.stringify(Object.keys(sent).sort()) === JSON.stringify(["counters", "daemon_version", "install_id", "platform", "uptime_hours"]), "unexpected fields in the heartbeat");
ok(sent.counters.days_7d_answer === 1, "usage is not in the heartbeat");
const allowed = new Set([...FEATURES.map((f) => "days_7d_" + f), "failed_7d", "events_7d", "events_7d_error", "events_7d_warning", "events_7d_info", "events_7d_other"]);
for (const [k, v] of Object.entries(sent.counters)) ok(allowed.has(k) && typeof v === "number", "counter not on the list: " + k);

const wrapped = withUsage(async () => { throw new Error("boom"); });
ok(await wrapped(new Request("http://x/agents"), null).then(() => false, (e: Error) => e.message === "boom"), "the wrapper changed an error");
process.exit(0);
TS
HOME="$TMP/home" MESHD_USAGE_STATE="$TMP/usage.json" MESHD_TELEMETRY_STATE="$TMP/telemetry.json" MESHD_EVENTS_PATH="$TMP/events.jsonl" bun "$TMP/unit.ts" >"$TMP/unit.log" 2>&1 \
  || { grep FAIL "$TMP/unit.log" || { echo "FAIL: check-usage-counters"; tail -5 "$TMP/unit.log"; }; exit 1; }

# The installer's side of the off switch: set, kept when unset, carried over from an older
# install's service file, and taken back.
sed -n '/^telemetry_choice() {/,/^}/p' "$ROOT/install/install.sh" >"$TMP/choice.sh"
grep -q telemetry-off "$TMP/choice.sh" || { echo "FAIL: check-usage-counters: install.sh has no telemetry_choice"; exit 1; }
choice() { # VALUE SERVICE_FILE
  MESHD_TELEMETRY="$1" MESH_HOME="$TMP/mh" SVC="$2" sh -euc 'launchd_plist() { echo "$SVC"; }; systemd_unit() { echo /none; }; . "$0"; telemetry_choice; [ -e "$MESH_HOME/telemetry-off" ] && echo off || echo on' "$TMP/choice.sh"
}
printf '<key>MESHD_TELEMETRY</key>\n<string>off</string>\n' >"$TMP/old.plist"
printf 'Environment="MESHD_TELEMETRY=off"\n' >"$TMP/old.service"
printf '<key>MESHD_PORT</key>\n<string>8899</string>\n' >"$TMP/plain.plist"
got="$(choice "" "$TMP/plain.plist") $(choice off /none) $(choice "" /none) $(choice on /none) $(choice "" "$TMP/old.plist") $(choice 1 /none) $(choice "" "$TMP/old.service")"
[ "$got" = "on off off on off on off" ] || { echo "FAIL: check-usage-counters: the installer's off switch: $got"; exit 1; }

# The real server: one answer from the phone's user agent must land in the file. Telemetry has
# to be on for that, so the send clock is set to "just sent" and nothing can leave.
PORT=$((20000 + $$ % 20000))
TOKEN="throwaway-$$-$(date +%s)-for-this-check-only"
NOW=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
printf '{"installId":"00000000-0000-4000-8000-000000000000","lastSentISO":"%s"}\n' "$NOW" >"$TMP/sent.json"
env -i PATH="$PATH" HOME="$TMP/home" MESHD_PORT="$PORT" MESHD_HOST=127.0.0.1 MESHD_TOKEN="$TOKEN" MESH_MUX=false \
  MESHD_USAGE_STATE="$TMP/live.json" MESHD_TELEMETRY_STATE="$TMP/sent.json" MESHD_EVENTS_PATH="$TMP/events.jsonl" \
  bun "$ROOT/install/payload/meshd/server.ts" >"$TMP/log" 2>&1 &
PID=$!
for _ in $(seq 1 50); do curl -fs "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break; sleep 0.1; done
curl -s -o /dev/null -A 'MeshWatch/3 CFNetwork/3860.1 Darwin/27.2.0' -H "Authorization: Bearer $TOKEN" "http://127.0.0.1:$PORT/fs?path=$TMP/home"
for _ in $(seq 1 20); do [ -f "$TMP/live.json" ] && break; sleep 0.1; done
grep -q '"files"' "$TMP/live.json" 2>/dev/null || { echo "FAIL: check-usage-counters: the running server did not count a real request"; tail -5 "$TMP/log"; exit 1; }
! grep -q "$TMP" "$TMP/live.json" || { echo "FAIL: check-usage-counters: a path reached the usage file"; exit 1; }

for word in 'last seven days' 'actions failed'; do
  tr '\n' ' ' <"$ROOT/web/privacy.html" | tr -s ' ' | grep -q "$word" || { echo "FAIL: check-usage-counters: web/privacy.html does not say \"$word\""; exit 1; }
done
grep -q 'last 7 days' "$ROOT/README.md" || { echo "FAIL: check-usage-counters: README.md does not describe the counters"; exit 1; }
echo "check-usage-counters: OK — listed features only, as days; nothing identifying stored or sent; off means off"
