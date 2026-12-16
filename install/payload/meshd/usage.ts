// usage.ts — which parts of LeSearch get used from the phone and the watch, as "days out of the last 7", kept on this machine and added to the daily heartbeat as plain numbers.
//
// What is stored (~/.mesh/usage.json) and sent is only this fixed list of features and how
// many days each was used, plus how many app actions failed. Never a path, a session name,
// a command, a time of day or a count of keystrokes. Days, not counts, because the apps poll
// every few seconds: a count would measure our timer, and a day is also far less personal.
// A watch that reaches the machine through the iPhone counts as the phone.
// MESHD_TELEMETRY=off, or a file ~/.mesh/telemetry-off, records nothing at all. web/privacy.html and README.md state the same.
import { existsSync, readFileSync } from "node:fs";
import { mkdir, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

const statePath = () => process.env.MESHD_USAGE_STATE ?? join(homedir(), ".mesh", "usage.json");
const KEEP_DAYS = 7;

/// Everything that can ever be recorded. A request that matches nothing here leaves no trace.
export const FEATURES = ["phone", "watch", "answer", "new_session", "terminal", "search", "control", "files", "power", "open_link", "handoff"] as const;
type Feature = (typeof FEATURES)[number];
type Day = { used: Feature[]; failed: number };

export function telemetryOff(): boolean {
  const v = (process.env.MESHD_TELEMETRY ?? "").trim().toLowerCase();
  if (v === "off" || v === "0" || v === "false") return true;
  // Next to the heartbeat's own state. A file, because the installer rewrites the service's
  // environment on every upgrade and an opt-out has to outlive that.
  return existsSync(join(dirname(process.env.MESHD_TELEMETRY_STATE ?? join(homedir(), ".mesh", "telemetry.json")), "telemetry-off"));
}

/// Which of our apps is calling, from the user agent URLSession builds out of the bundle name
/// ("MeshWatch/3 CFNetwork/…", "MeshWatch%20Watch%20App/3 …"). Anything else — the mesh CLI,
/// a browser, a hook — is not app use and is not counted.
export function appOf(userAgent: string | null): "phone" | "watch" | null {
  if (!userAgent) return null;
  if (/^MeshWatch(%20|\+| )Watch/.test(userAgent)) return "watch";
  return userAgent.startsWith("MeshWatch/") ? "phone" : null;
}

/// Only things a person does. Polls (/health, /stats, /events, the open session's /output and
/// /chat, thumbnails from /screen.jpg) are left out, or an app left open on a desk would look like heavy use.
export function featureOf(method: string, path: string): Feature | null {
  if (method === "POST") {
    if (path === "/agents/new") return "new_session";
    if (/^\/agents\/[^/]+\/send$/.test(path)) return "answer";
    if (/^\/agents\/[^/]+\/handoff$/.test(path)) return "handoff";
    if (path === "/input") return "control";
    if (path === "/system") return "power";
    if (path === "/open") return "open_link";
    return null;
  }
  if (method !== "GET") return null;
  if (/^\/agents\/[^/]+\/pty$/.test(path)) return "terminal";
  if (path === "/sessions/search") return "search";
  if (path === "/fs" || path === "/fs/read") return "files";
  return null;
}

const dayOf = (at: Date) => at.toISOString().slice(0, 10);
let days: Record<string, Day> | null = null;
let writing: Promise<void> = Promise.resolve();

function load(): Record<string, Day> {
  if (days) return days;
  days = {};
  try {
    const raw = JSON.parse(readFileSync(statePath(), "utf8"));
    for (const [day, entry] of Object.entries<any>(raw ?? {})) {
      if (!/^\d{4}-\d{2}-\d{2}$/.test(day)) continue;
      days[day] = { used: FEATURES.filter((f) => entry?.used?.includes?.(f)), failed: Math.max(0, Number(entry?.failed) || 0) };
    }
  } catch {} // no file yet, or a damaged one: start again, it is only a count
  return days;
}

/// `status` is undefined for a successful WebSocket upgrade.
export function noteUsage(method: string, path: string, userAgent: string | null, status: number | undefined, at = new Date()): void {
  if (telemetryOff()) return;
  const app = appOf(userAgent);
  const feature = featureOf(method, path);
  // No feature, no trace: a background refresh, or the Mac's own menu-bar app (which shares
  // the phone app's bundle name but calls none of these), is not a person using a phone.
  if (!app || !feature || status === 401 || status === 421) return;
  const all = load();
  const day = (all[dayOf(at)] ??= { used: [], failed: 0 });
  let changed = false;
  for (const f of [app, feature]) if (!day.used.includes(f)) { day.used.push(f); changed = true; }
  // Actions only: a read can be a retry loop, and one broken screen would count hundreds.
  if (method === "POST" && status !== undefined && status >= 400) { day.failed++; changed = true; }
  if (!changed) return; // at most a dozen small writes a day
  for (const key of Object.keys(all).sort().slice(0, -KEEP_DAYS - 1)) delete all[key];
  const text = `${JSON.stringify(all)}\n`;
  writing = writing.then(async () => {
    await mkdir(dirname(statePath()), { recursive: true, mode: 0o700 });
    await writeFile(statePath(), text, { mode: 0o600 });
  }).catch(() => {});
}

/// The numbers for the heartbeat: `days_7d_<feature>` from 1 to 7 and `failed_7d`.
export function usageCounters(at = new Date()): Record<string, number> {
  const all = load();
  const since = dayOf(new Date(at.getTime() - (KEEP_DAYS - 1) * 86_400_000));
  const week = Object.entries(all).filter(([day]) => day >= since && day <= dayOf(at)).map(([, d]) => d);
  const out: Record<string, number> = {};
  for (const f of FEATURES) {
    const n = week.filter((d) => d.used.includes(f)).length;
    if (n) out[`days_7d_${f}`] = n;
  }
  const failed = week.reduce((sum, d) => sum + d.failed, 0);
  if (failed) out.failed_7d = failed;
  return out;
}

/// Wraps the server's `fetch` so counting is one place and can never change an answer.
export function withUsage<T extends (this: any, req: Request, server: any) => any>(fetch: T): T {
  return (async function (this: any, req: Request, server: any) {
    const res = await fetch.call(this, req, server);
    try { noteUsage(req.method, new URL(req.url).pathname, req.headers.get("user-agent"), res?.status); } catch {}
    return res;
  }) as unknown as T;
}

/// For tests: forget the loaded state and wait for pending writes.
export async function flushUsage(): Promise<void> { await writing; days = null; }
