// meshd — one per machine. System stats + agent (rmux) control + OpenUsage, over Tailscale.
// bun + TypeScript. Auth: Bearer <MESHD_TOKEN>. Bind <MESHD_HOST>:<MESHD_PORT>.
import os from "node:os";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { appendFile, chmod, mkdir, readFile } from "node:fs/promises";
import { kbPut, kbGet, kbSearch } from "./kb";
import { handleInput } from "./input";
import { handleFiles } from "./files";
import { handleBrain } from "./brain";
import { handlePush, pushAlert, passesPushGate, notePushDecision, pushLiveActivity } from "./push";
import { handlePair } from "./pair";
import { isAuthorized } from "./auth";
import { loopbackExempt } from "./loopback-trust";
import { redact, redactAndRecord, record, addKnownSecrets, envSecrets, handleExposures, listExposures, type Finding } from "./redact";
import { chatFor, outputPage } from "./chat";
import { handleApps, serveApp } from "./apps";
import { handleHandoff } from "./handoff";
import { handleDoctor, tokenWeakness, AGENT_CLIS } from "./doctor";
import { sendWake, primaryMac, primaryIPv4, magicPacket } from "./wol";
import { initTelemetry } from "./telemetry";
import { withUsage } from "./usage";
import { isHerdrAgent, herdrSessions, herdrOutput, herdrSend, herdrPanes, herdrPaneCount } from "./herdr";
import { handlePtyUpgrade, ptyWebSocket } from "./pty";
import { handleSessions, mirrorReadAllowed, resumedTranscript, snapshot as snapshotTranscript, startSessionMirror, startSessionSweep } from "./sessions";
import { findClaudeTranscript, findCodexRollout } from "./chat";

const PORT = Number(process.env.MESHD_PORT ?? "8899");
const HOST = process.env.MESHD_HOST ?? "0.0.0.0";
const TOKEN = process.env.MESHD_TOKEN ?? "";
const VERSION = "0.8.0";
// 0.5.0 additions, all additive so a 0.4.x daemon and a 0.5 app (or the reverse)
// keep working: screenRegion (rect+quality on /screen.jpg), openUrl (POST /open),
// power (shutdown/restart on /system, results now truthful), laPush (POST /la/token
// + Live Activity pushes), sessionStatus (status fields on /agents rows), paste
// (bracketed multiline paste on /agents/<s>/send), captureJoin (join=1/plain=1 on
// the output route). Clients must gate new behavior on these strings, not on version.
// 0.5.4 adds "herdr": panes of the herdr multiplexer are enumerated, peekable and
// keyable under `herdr:<pane_id>` names. Clients gate the herdr row label and its
// reduced key set on this string, not on version.
// 0.6.0 adds "redact": secrets in event and output text are replaced before they leave
// this machine, and GET /exposures lists what was seen (fingerprints, never values).
// "chat": GET /agents/<s>/chat serves the session's conversation read from the agent's own
// transcript (Claude Code, Codex), falling back to capture-pane lines as one system block.
// "apps": GET /built-apps lists what `mesh apps` registered (/apps is the Mac app switcher);
// web apps are served token-free at /a/<slug>-<key>/ (Safari cannot send a header);
// POST /built-apps/<slug>/install pushes a native
// build to the paired iPhone or a simulator through the same CLI the terminal uses.
// "handoff": POST /agents/<s>/handoff {to} writes HANDOFF.md from the conversation and
// relaunches the pane under another CLI agent; GET /resumable?cwd= and
// GET /agents/<s>/resumable list the conversations each CLI can reopen, with the command.
const CAPABILITIES = ["events", "newPane", "paneTarget", "usage", "agents", "cmux", "herdr", "tailscale", "kb", "screenPeek", "input", "files", "push", "pair", "doctor", "wake", "screenRegion", "openUrl", "power", "laPush", "sessionStatus", "paste", "captureJoin", "redact", "chat", "apps", "handoff", "brain", "captureAnsi", "chatSearch", "pty", "sessions"];
const IS_MAC = process.platform === "darwin";
// Multiplexer: rmux on macOS, tmux on Linux (tmux-compatible). Override with MESH_MUX.
const MUX = process.env.MESH_MUX ?? (IS_MAC ? "rmux" : "tmux");
const CMUX = process.env.CMUX_BIN ?? "cmux";
const CMUX_SOCKET_HINT = process.env.CMUX_SOCKET_HINT ?? "/tmp/cmux-last-socket-path";
const CMUX_BRIDGE = process.env.CMUX_BRIDGE ?? "http://127.0.0.1:8901";
const EVENTS_PATH = process.env.MESHD_EVENTS_PATH ?? join(homedir(), ".mesh", "agent-events.jsonl");
// The mesh CLI, for the one thing the daemon delegates to it (installing a built app).
const MESH_BIN = process.env.MESH_BIN ?? join(process.env.MESH_HOME ?? join(homedir(), ".mesh"), "bin", "mesh");

async function sh(cmd: string): Promise<string> {
  const p = Bun.spawn(["/bin/sh", "-c", cmd], { stdout: "pipe", stderr: "ignore" });
  const out = await new Response(p.stdout).text();
  await p.exited;
  return out;
}

/// sh() with nothing discarded — for the paths that must FALL BACK on failure
/// (bracketed paste, sized new-session) instead of pretending it worked.
async function shChecked(cmd: string, stdin?: string): Promise<{ out: string; err: string; code: number }> {
  // stdin is handed over as one buffer rather than written into a pipe ourselves. Writing
  // it by hand is what killed the daemon: a child that exits without draining the pipe
  // makes the write fail with EPIPE, and on a FileSink that arrives OUT OF BAND — not on
  // the returned promise — so neither a try/catch here nor the `.catch()` at the paste call
  // site can see it, and the process exits. Measured: this function returned {code:1}
  // normally, execution continued, and only then did bun print "EPIPE: broken pipe, send"
  // and die. rmux 0.3.1 does not accept `-` as stdin, so it is always the child that leaves
  // early; under ~400 KB the payload fits the kernel pipe buffer and survives, ~1 MB kills
  // it. One tap of the phone's paste button with a big clipboard took the Mac off the mesh.
  // Handing bun the whole buffer makes the broken pipe bun's to absorb: verified surviving
  // 8 MB, while `cat` still round-trips 2 MB byte-exact and exit codes still surface.
  const p = Bun.spawn(["/bin/sh", "-c", cmd], {
    stdin: stdin === undefined ? "ignore" : new TextEncoder().encode(stdin),
    stdout: "pipe", stderr: "pipe",
  });
  const [out, err] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text()]);
  return { out, err: err.trim(), code: await p.exited };
}

function num(x: string | number | undefined, d = 0): number {
  if (typeof x === "number") return Number.isFinite(x) ? x : d;
  const n = Number(String(x ?? "").trim());
  return Number.isFinite(n) ? n : d;
}

// ---------- stats ----------
async function macCpuPct(): Promise<number> {
  const out = await sh(`top -l 2 -n 0 | grep "CPU usage" | tail -1`);
  const m = out.match(/(\d+\.?\d*)%\s*idle/);
  return m ? Math.max(0, Math.min(100, 100 - parseFloat(m[1]))) : 0;
}
async function macMem(): Promise<{ usedMB: number; totalMB: number; pct: number }> {
  const totalB = os.totalmem();
  const vm = await sh(`vm_stat`);
  const pageSize = num(vm.match(/page size of (\d+)/)?.[1], 16384);
  const pages = (label: string) => num(vm.match(new RegExp(`${label}:\\s+(\\d+)`))?.[1]);
  const usedB = (pages("Pages active") + pages("Pages wired down") + pages("Pages occupied by compressor")) * pageSize;
  const totalMB = totalB / 1048576, usedMB = usedB / 1048576;
  return { usedMB, totalMB, pct: (usedMB / totalMB) * 100 };
}
async function linuxCpuPct(): Promise<number> {
  const read = async () => {
    const l = (await sh(`head -1 /proc/stat`)).trim().split(/\s+/).slice(1).map(Number);
    const idle = l[3] + (l[4] ?? 0), total = l.reduce((a, b) => a + b, 0);
    return { idle, total };
  };
  const a = await read();
  await Bun.sleep(200);
  const b = await read();
  const dt = b.total - a.total, di = b.idle - a.idle;
  return dt > 0 ? Math.max(0, Math.min(100, (100 * (dt - di)) / dt)) : 0;
}
async function linuxMem(): Promise<{ usedMB: number; totalMB: number; pct: number }> {
  const mi = await sh(`cat /proc/meminfo`);
  const kb = (k: string) => num(mi.match(new RegExp(`${k}:\\s+(\\d+)`))?.[1]);
  const totalMB = kb("MemTotal") / 1024;
  const availMB = kb("MemAvailable") / 1024;
  const usedMB = totalMB - availMB;
  return { usedMB, totalMB, pct: (usedMB / totalMB) * 100 };
}
async function disk(): Promise<{ path: string; usedGB: number; totalGB: number; pct: number }> {
  const out = await sh(`df -k / | tail -1`);
  const f = out.trim().split(/\s+/);
  // macOS df: Filesystem 1024-blocks Used Avail Capacity ... ; linux: Filesystem 1K-blocks Used Available Use% Mounted
  const totalKB = num(f[1]), usedKB = num(f[2]);
  return { path: "/", usedGB: usedKB / 1048576, totalGB: totalKB / 1048576, pct: totalKB ? (usedKB / totalKB) * 100 : 0 };
}
async function topProcs(): Promise<any[]> {
  const cmd = IS_MAC
    ? `ps -Ao pid,pcpu,rss,comm -r | head -n 9`
    : `ps -eo pid,pcpu,rss,comm --sort=-pcpu | head -n 9`;
  const out = await sh(cmd);
  return out.trim().split("\n").slice(1).map((line) => {
    const f = line.trim().split(/\s+/);
    const pid = num(f[0]), cpuPct = num(f[1]), rssKB = num(f[2]);
    const cmdName = f.slice(3).join(" ").split("/").pop() ?? f.slice(3).join(" ");
    return { pid, cmd: cmdName, cpuPct, memMB: rssKB / 1024, memPct: (rssKB / 1024 / (os.totalmem() / 1048576)) * 100 };
  }).filter((p) => p.pid > 0);
}
/// What this machine IS, for an agent choosing where to run something: the board or chip,
/// cores, total RAM, and the accelerator — Apple unified memory, CUDA (Jetson shares its RAM
/// with the GPU), or none. It never changes while the daemon runs, so it is read once.
/// Measured 2026-09-23: Mac "Apple M4 Pro" 12 cores; Pi "Raspberry Pi 5 Model B Rev 1.0";
/// Jetson "NVIDIA Jetson Orin Nano … Super", L4T R36, CUDA 12.6 (nvcc is not on PATH there,
/// so the version comes from /usr/local/cuda/version.json, not from running it).
type Hardware = { board: string; cores: number; ramMB: number; arch: string; accel: { kind: "apple" | "cuda" | "none"; name?: string; version?: string; memory: "unified" | "shared" | "dedicated" | "none" } };
let hardwareCache: Hardware | null = null;
async function hardware(): Promise<Hardware> {
  if (hardwareCache) return hardwareCache;
  const cpus = os.cpus();
  const read = (p: string) => readFile(p, "utf8").then((t) => t.replace(/\0/g, "").trim()).catch(() => "");
  let board = cpus[0]?.model?.trim() ?? "";
  let accel: Hardware["accel"] = { kind: "none", memory: "none" };
  if (IS_MAC) {
    board = (await sh("sysctl -n machdep.cpu.brand_string 2>/dev/null")).trim() || board;
    if (process.arch === "arm64") accel = { kind: "apple", name: `${board} GPU`, memory: "unified" };
  } else {
    board = (await read("/proc/device-tree/model")) || board;
    const cuda = await read("/usr/local/cuda/version.json");
    if (cuda) {
      let version = "";
      try { version = JSON.parse(cuda)?.cuda?.version ?? ""; } catch { /* keep blank */ }
      // A Jetson's GPU has no memory of its own: it takes from the same RAM the CPU uses.
      const tegra = await read("/etc/nv_tegra_release");
      accel = { kind: "cuda", name: tegra ? "NVIDIA Tegra (integrated)" : "NVIDIA", version, memory: tegra ? "shared" : "dedicated" };
    }
  }
  hardwareCache = { board, cores: cpus.length, ramMB: Math.round(os.totalmem() / 1048576), arch: process.arch, accel };
  return hardwareCache;
}

async function getStats() {
  const [cpuPct, mem, dsk, procs, rmuxCount, cmuxCount, herdrCount, hw] = await Promise.all([
    IS_MAC ? macCpuPct() : linuxCpuPct(),
    IS_MAC ? macMem() : linuxMem(),
    disk(),
    topProcs(),
    rmuxSessions().then((s) => s.length).catch(() => 0),
    cmuxSessions().then((s) => s.length).catch(() => 0),
    herdrPaneCount().catch(() => 0),
    hardware(),
  ]);
  return { host: os.hostname(), platform: process.platform, cpuPct, load: os.loadavg(), mem, disk: dsk, topProcs: procs, agentsCount: rmuxCount + cmuxCount + herdrCount, hw };
}

// ---------- agents (rmux) ----------
// One snapshot of every process: pid -> { ppid, rssKB, pcpu }. Works on mac + linux.
async function procTable(): Promise<Map<number, { ppid: number; rssKB: number; pcpu: number }>> {
  const out = await sh(`ps -A -o pid=,ppid=,rss=,pcpu= 2>/dev/null`);
  const t = new Map<number, { ppid: number; rssKB: number; pcpu: number }>();
  for (const line of out.split("\n")) {
    const f = line.trim().split(/\s+/);
    if (f.length < 4) continue;
    const pid = num(f[0]);
    if (pid > 0) t.set(pid, { ppid: num(f[1]), rssKB: num(f[2]), pcpu: num(f[3]) });
  }
  return t;
}
// Sum RSS + %CPU of each root pid AND all its descendants (the agent runs as a
// child of the pane's shell, so we must walk the tree, not just the pane pid).
function sumSubtrees(roots: number[], table: Map<number, { ppid: number; rssKB: number; pcpu: number }>) {
  const children = new Map<number, number[]>();
  for (const [pid, p] of table) {
    const arr = children.get(p.ppid) ?? [];
    arr.push(pid);
    children.set(p.ppid, arr);
  }
  let rssKB = 0, pcpu = 0;
  const seen = new Set<number>();
  const stack = [...roots];
  while (stack.length) {
    const pid = stack.pop()!;
    if (seen.has(pid)) continue;
    seen.add(pid);
    const p = table.get(pid);
    if (p) { rssKB += p.rssKB; pcpu += p.pcpu; }
    for (const c of children.get(pid) ?? []) stack.push(c);
  }
  return { memMB: rssKB / 1024, cpuPct: pcpu };
}

async function rmuxSessions(): Promise<any[]> {
  const out = await sh(`${MUX} list-sessions -F '#{session_name}|#{session_windows}|#{session_created}|#{session_attached}' 2>/dev/null`);
  if (!out.trim()) return [];
  const rows = out.trim().split("\n").map((l) => l.split("|"));
  const sessions = [] as any[];
  const HIDDEN = new Set(["meshd", "rmux-bridge"]); // infra, not user agents
  const [table, cmds] = await Promise.all([procTable(), cmdTable()]);
  for (const r of rows) {
    const name = r[0];
    if (HIDDEN.has(name)) continue;
    // One pass over this session's panes: agent type + all pane pids. The agent is
    // found in the process tree of any pane (see agentFromTree); the pane command
    // name is only the fallback.
    const paneRows = ((await sessionPanes(name, "#{pane_pid}|#{pane_current_command}")) ?? []).map((l) => l.split("|"));
    const panePids = paneRows.map((p) => num(p[0])).filter((n) => n > 0);
    const found = panePids.map((pid) => agentFromTree(pid, cmds)).find(Boolean);
    const agentType = found ? agentLabel(found) : paneRows[0]?.[1] ? mapAgent(paneRows[0][1]) : undefined;
    const { memMB, cpuPct } = sumSubtrees(panePids, table);
    sessions.push({
      name,
      windows: num(r[1]),
      createdISO: r[2] ? new Date(num(r[2]) * 1000).toISOString() : null,
      attached: r[3] === "1",
      agentType,
      memMB: Math.round(memMB),
      cpuPct: Math.round(cpuPct * 10) / 10,
    });
  }
  return sessions;
}
/// The row label for an agent basename from agentFromTree: the three the phone knows
/// keep their 0.5 spellings, the rest are shown as their command name.
function agentLabel(agent: string): string {
  return agent === "claude" ? "Claude" : agent === "codex" ? "Codex" : agent === "cursor-agent" ? "Cursor" : agent;
}
function mapAgent(cmd: string): string {
  const c = cmd.toLowerCase();
  if (c.includes("claude")) return "Claude";
  if (c.includes("codex")) return "Codex";
  if (c.includes("cursor")) return "Cursor";
  if (c.includes("node") || c.includes("bun")) return "Node";
  if (c.includes("python")) return "Python";
  return "shell";
}
function shq(s: string) { return `'${s.replace(/'/g, `'\\''`)}'`; }
function sanitize(s: string) { return s.replace(/[^a-zA-Z0-9._-]+/g, "-"); }
function isCmuxAgent(name: string) { return name.startsWith("cmux:"); }
function cmuxSurfaceRef(name: string) { return name.slice("cmux:".length); }

async function cmuxEnv(): Promise<Record<string, string | undefined>> {
  const env = { ...process.env };
  if (env.CMUX_SOCKET || env.CMUX_PORT) return env;
  try {
    const sock = (await readFile(CMUX_SOCKET_HINT, "utf8")).trim();
    if (sock) env.CMUX_SOCKET = sock;
  } catch { /* fall through */ }
  if (!env.CMUX_SOCKET && !env.CMUX_PORT) {
    // LaunchAgents often cannot talk to cmux.sock; TCP port still works.
    env.CMUX_PORT = process.env.CMUX_PORT ?? "9160";
  }
  return env;
}

async function cmuxEnvPrefix(): Promise<string> {
  const env = await cmuxEnv();
  if (env.CMUX_PORT) return `CMUX_PORT=${shq(String(env.CMUX_PORT))} `;
  if (env.CMUX_SOCKET) return `CMUX_SOCKET=${shq(String(env.CMUX_SOCKET))} `;
  return "";
}

async function cmuxJson(args: string[]): Promise<any | null> {
  try {
    const ctrl = new AbortController();
    const t = setTimeout(() => ctrl.abort(), 3000);
    const r = await fetch(`${CMUX_BRIDGE}/cmux`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ args }),
      signal: ctrl.signal,
    }).finally(() => clearTimeout(t));
    if (r.ok) {
      const body = await r.json() as { data?: any; error?: string };
      if (body.error || body.data == null) {
        return null;
      }
      return body.data ?? null;
    }
  } catch { /* bridge unreachable */ }

  return null;
}

async function pidsForTty(tty: string | null | undefined): Promise<number[]> {
  if (!tty) return [];
  const dev = tty.startsWith("tty") ? tty.slice(3) : tty;
  const out = await sh(`ps -t ${shq(dev)} -o pid= 2>/dev/null`);
  return out.trim().split("\n").map((l) => num(l)).filter((n) => n > 0);
}

async function agentTypeForTty(tty: string | null | undefined): Promise<string | undefined> {
  if (!tty) return undefined;
  const dev = tty.startsWith("tty") ? tty.slice(3) : tty;
  const out = await sh(`ps -t ${shq(dev)} -o comm= 2>/dev/null`).then((s) => s.toLowerCase());
  if (out.includes("claude")) return "Claude";
  if (out.includes("codex")) return "Codex";
  if (out.includes("herdr")) return "shell";
  return undefined;
}

function cleanCmuxLine(line: string): string {
  const m = line.match(/[│▕](.+?)[│▕]?$/);
  return (m?.[1] ?? line).trim();
}

async function cmuxBridgeReady(): Promise<boolean> {
  try {
    const ctrl = new AbortController();
    const t = setTimeout(() => ctrl.abort(), 2000);
    const r = await fetch(`${CMUX_BRIDGE}/cmux`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ args: ["tree", "--all", "--json"] }),
      signal: ctrl.signal,
    }).finally(() => clearTimeout(t));
    if (!r.ok) return false;
    const body = await r.json() as { data?: { windows?: unknown[] } };
    return Array.isArray(body.data?.windows);
  } catch {
    return false;
  }
}

async function ensureCmuxBridge(): Promise<void> {
  if (!IS_MAC) return;
  const ready = await cmuxBridgeReady();
}

async function cmuxSessions(): Promise<any[]> {
  if (!IS_MAC) return [];
  await ensureCmuxBridge();
  const tree = await cmuxJson(["tree", "--all", "--json"]);
  const listed = await cmuxJson(["workspace", "list", "--json"]);
  if (!tree?.windows) return [];

  const meta = new Map<string, { title?: string; cwd?: string; updated?: string }>();
  for (const ws of listed?.workspaces ?? []) {
    if (!ws?.ref) continue;
    meta.set(String(ws.ref), {
      title: ws.title ? String(ws.title) : undefined,
      cwd: ws.current_directory ? String(ws.current_directory) : undefined,
      updated: ws.latest_submitted_at ? String(ws.latest_submitted_at) : undefined,
    });
  }

  const table = await procTable();
  const sessions: any[] = [];
  for (const win of tree.windows ?? []) {
    for (const ws of win.workspaces ?? []) {
      const wsMeta = meta.get(String(ws.ref)) ?? {};
      for (const pane of ws.panes ?? []) {
        for (const surf of pane.surfaces ?? []) {
          if (surf.type !== "terminal" || !surf.ref) continue;
          const agentType = await agentTypeForTty(surf.tty);
          const title = String(surf.title || ws.title || wsMeta.title || surf.ref);
          // Skip idle shells with no agent process on the tty.
          if (!agentType && !title.includes("✳") && title.toLowerCase() === "herdr") {
            // herdr workspace host — still show if herdr process present
          } else if (!agentType && !title.includes("✳")) {
            continue;
          }
          const pids = await pidsForTty(surf.tty);
          const { memMB, cpuPct } = sumSubtrees(pids, table);
          sessions.push({
            name: `cmux:${surf.ref}`,
            title,
            windows: num(pane.surface_count, 1),
            createdISO: wsMeta.updated ?? null,
            attached: Boolean(surf.focused || surf.here || surf.active),
            agentType: agentType ?? (title.includes("Codex") ? "Codex" : title.includes("Claude") ? "Claude" : undefined),
            memMB: memMB ? Math.round(memMB) : undefined,
            cpuPct: cpuPct ? Math.round(cpuPct * 10) / 10 : undefined,
          });
        }
      }
    }
  }
  return sessions;
}

/// herdr reports pane ids, not pids, so the subtree walk it needs is the same one the
/// rmux lane does — one ps snapshot, shared across every pane, rather than a ps per row.
async function listHerdr(): Promise<any[]> {
  try {
    const table = await procTable();
    return await herdrSessions((pids) => sumSubtrees(pids, table));
  } catch {
    // A machine without herdr must still get its rmux and cmux rows.
    return [];
  }
}

async function listAgents() {
  const [rmux, cmux, herdr] = await Promise.all([rmuxSessions(), cmuxSessions(), listHerdr()]);
  // Additive per-row status from the event index — old clients never look at the
  // extra keys, new clients stop deriving "is it stuck?" from pane heuristics.
  const now = Date.now();
  return [...rmux, ...cmux, ...herdr].map((s) => {
    const fields = sessionStatusFields(s.name, Boolean(s.attached), now);
    // herdr panes carry herdr's own agent verdict; the event index never hears about
    // them (no hook posts under herdr:* names), so its heuristic would badge a
    // grinding agent "idle". herdrStatus stays out of the wire row itself.
    const { herdrStatus, ...row } = s as any;
    return { ...row, ...fields, ...(herdrStatus ? { status: herdrStatus } : {}) };
  });
}

async function cmuxPanes(name: string) {
  const ref = cmuxSurfaceRef(name);
  const meta = await cmuxJson(["workspace", "list", "--json"]);
  let cwd: string | undefined;
  outer: for (const win of (await cmuxJson(["tree", "--all", "--json"]))?.windows ?? []) {
    for (const ws of win.workspaces ?? []) {
      for (const pane of ws.panes ?? []) {
        for (const surf of pane.surfaces ?? []) {
          if (surf.ref === ref) {
            cwd = meta?.workspaces?.find((w: any) => w.ref === ws.ref)?.current_directory;
            break outer;
          }
        }
      }
    }
  }
  return {
    name,
    panes: [{
      paneId: ref,
      windowIndex: 0,
      paneIndex: 0,
      command: "cmux",
      active: true,
      windowName: name,
      currentPath: cwd,
    }],
  };
}

/// `null` when the surface does not resolve, so the route can 404 it. This used to
/// return an empty line array either way: a surface that had gone away read exactly
/// like a surface sitting at a blank prompt, and the phone printed "No output yet" over
/// a session that no longer existed. Measured on the live daemon before the fix —
/// GET /agents/cmux:no-such-ref/output answered 200 {"lines":[]}.
async function cmuxOutput(name: string, lines: number) {
  const ref = cmuxSurfaceRef(name);
  try {
    const ctrl = new AbortController();
    const t = setTimeout(() => ctrl.abort(), 5000);
    const r = await fetch(`${CMUX_BRIDGE}/cmux`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ args: ["read-screen", "--surface", ref, "--lines", String(Math.max(1, lines))] }),
      signal: ctrl.signal,
    }).finally(() => clearTimeout(t));
    if (r.ok) {
      const body = await r.json() as { data?: string };
      const out = typeof body.data === "string" ? body.data : "";
      const arr = out.split("\n").map(cleanCmuxLine).filter((l) => l.trim().length > 0);
      return { name, lines: arr.slice(-lines) };
    }
  } catch { /* fall through */ }
  // shChecked, not sh: the exit code is the only thing that separates "this surface is
  // gone" from "this surface is quiet", and sh() discards it along with stderr.
  const r = await shChecked(`${await cmuxEnvPrefix()}${CMUX} read-screen --surface ${shq(ref)} --lines ${Math.max(1, lines)}`)
    .catch(() => ({ out: "", err: "", code: 1 }));
  if (r.code !== 0) return null;
  const arr = r.out.split("\n").map(cleanCmuxLine).filter((l) => l.trim().length > 0);
  return { name, lines: arr.slice(-lines) };
}

const CMUX_KEYS: Record<string, string> = {
  enter: "enter",
  "ctrl-c": "ctrl+c",
  up: "up",
  down: "down",
  left: "left",
  right: "right",
  tab: "tab",
  escape: "escape",
};

async function cmuxSend(name: string, text?: string, key?: string): Promise<{ ok: boolean; error?: string }> {
  const ref = cmuxSurfaceRef(name);
  const bridgeArgs = (args: string[]) => fetch(`${CMUX_BRIDGE}/cmux`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ args }),
  }).then((r) => r.ok);

  // Both fallbacks used to be fire-and-forget: when the bridge was down AND the CLI
  // failed, this still answered ok:true and the phone showed a sent keystroke that
  // reached nothing. Measured on the live daemon before the fix — POST to
  // /agents/cmux:no-such-ref/send answered 200 {"ok":true}.
  if (text) {
    if (await bridgeArgs(["send", "--surface", ref, text]).catch(() => false)) return { ok: true };
    const r = await shChecked(`${await cmuxEnvPrefix()}${CMUX} send --surface ${shq(ref)} ${shq(text)}`)
      .catch(() => ({ out: "", err: "", code: 1 }));
    if (r.code !== 0) return { ok: false, error: r.err || "session not addressable" };
  }
  if (key) {
    const mapped = CMUX_KEYS[key];
    if (!mapped) return { ok: false, error: `unsupported key: ${key}` };
    if (await bridgeArgs(["send-key", "--surface", ref, mapped]).catch(() => false)) return { ok: true };
    const r = await shChecked(`${await cmuxEnvPrefix()}${CMUX} send-key --surface ${shq(ref)} ${mapped}`)
      .catch(() => ({ out: "", err: "", code: 1 }));
    if (r.code !== 0) return { ok: false, error: r.err || "session not addressable" };
  }
  return { ok: true };
}

async function agentPanes(name: string) {
  if (isHerdrAgent(name)) return herdrPanes(name);
  if (isCmuxAgent(name)) return cmuxPanes(name);
  const rows = await sessionPanes(name, "#{window_index}.#{pane_index}|#{pane_id}|#{pane_current_command}|#{pane_active}|#{window_name}|#{pane_current_path}");
  if (!rows) return null;
  const panes = rows.map((line) => {
    const f = line.split("|");
    const [windowIndex, paneIndex] = (f[0] ?? "").split(".");
    return {
      paneId: f[1],
      windowIndex: num(windowIndex),
      paneIndex: num(paneIndex),
      command: f[2] ?? "",
      active: f[3] === "1",
      windowName: f[4] ?? "",
      currentPath: f[5] || undefined,
    };
  });
  return { name, panes };
}
/// Does this mux's capture-pane understand -J (join soft-wrapped lines)? Probed once
/// at startup against a target that cannot exist: a mux that parses the flag answers
/// "can't find …", one that does not answers "unknown flag …" before ever looking.
/// rmux's flag surface is not pinned anywhere, so asking beats assuming — and the
/// fallback to bare -p is the contract either way.
let joinProbe: Promise<boolean> | null = null;
function muxSupportsJoin(): Promise<boolean> {
  if (!joinProbe) {
    joinProbe = sh(`${MUX} capture-pane -p -J -t mesh-join-probe-no-such-target 2>&1`)
      .then((out) => !/unknown flag|invalid option|illegal option|usage:/i.test(out))
      .catch(() => false);
  }
  return joinProbe;
}

/// Reader mode for a 20-column wrist: box-drawing (U+2500–257F) and braille spinners
/// (U+2800–28FF) removed, space runs collapsed. The chrome of a TUI is exactly what
/// shreds when 80 columns wrap four times on a watch.
function plainLine(line: string): string {
  return line.replace(/[\u2500-\u257F\u2800-\u28FF]/g, "").replace(/ {2,}/g, " ").trimEnd();
}

/// Every line the phone or watch will show passes through redact(); the same secret
/// sitting on screen across many polls is counted once per ten minutes, not per poll.
const OUTPUT_DEDUPE_MS = 10 * 60_000;
async function redactOutput<T extends { lines: string[] } | null>(res: T): Promise<T> {
  if (!res) return res;
  const findings: Finding[] = [];
  const lines = res.lines.map((line) => { const r = redact(line); findings.push(...r.findings); return r.text; });
  if (findings.length) record(findings, "output", OUTPUT_DEDUPE_MS).catch(() => {});
  return { ...res, lines };
}
async function agentOutput(name: string, lines: number, pane?: string, join = false, plain = false, ansi = false) {
  return redactOutput(await agentOutputRaw(name, lines, pane, join, plain, ansi));
}
/// `ansi` keeps the pane's SGR colour escapes (`capture-pane -e`) and adds the cursor cell,
/// so a real terminal emulator on the phone can paint the screen instead of a text blob.
async function agentOutputRaw(name: string, lines: number, pane?: string, join = false, plain = false, ansi = false) {
  if (isHerdrAgent(name)) {
    const res = await herdrOutput(name, lines, join);
    return plain && res ? { ...res, lines: res.lines.map(plainLine) } : res;
  }
  if (isCmuxAgent(name)) {
    const res = await cmuxOutput(name, lines);
    // cmux read-screen has no join concept; plain still applies.
    return plain && res ? { ...res, lines: res.lines.map(plainLine) } : res;
  }
  const target = await sessionTarget(name, pane);
  if (!target) return null;
  const joinFlag = join && (await muxSupportsJoin()) ? " -J" : "";
  // `ansi` also asks for history: the phone's terminal repaints from this on daemons
  // without the pty stream, and with only the visible screen it could never scroll back.
  const scrollback = ansi ? ` -S -${Math.min(5000, Math.max(0, lines))}` : "";
  const out = await sh(`${MUX} capture-pane -p${ansi ? " -e" : ""}${joinFlag}${scrollback} -t ${target} 2>/dev/null`);
  let arr = out.replace(/\n+$/, "").split("\n");
  if (plain) arr = arr.map(plainLine);
  if (!ansi) return { name, lines: arr.slice(-lines) };
  const cur = (await sh(`${MUX} display-message -p -t ${target} '#{cursor_x} #{cursor_y} #{pane_width} #{pane_height}' 2>/dev/null`)).trim().split(" ").map(Number);
  return { name, lines: arr.slice(-lines), cursor: cur.length === 4 && cur.every(Number.isFinite) ? { x: cur[0], y: cur[1], cols: cur[2], rows: cur[3] } : undefined };
}
// A bare name handed to the mux as a target is a guess: "web" also finds "web2" once "web"
// is gone, "0" finds window 0 of some other session, and "foo.bar" reads as window foo, pane
// bar. These three find exactly the session that was named, or nothing.
async function sessionExists(name: string): Promise<boolean> {
  const names = await sh(`${MUX} list-sessions -F '#{session_name}' 2>/dev/null`);
  if (names.trim()) return names.split("\n").includes(name);
  return (await sh(`${MUX} has-session -t ${shq(name)} 2>&1; echo $?`)).trim().endsWith("0");
}
/// One line per pane of that session, in `format`; null when there is no such session.
async function sessionPanes(name: string, format: string): Promise<string[] | null> {
  const all = await sh(`${MUX} list-panes -a -F '#{session_name}|${format}' 2>/dev/null`);
  const rows = all.split("\n").filter((l) => l.startsWith(`${name}|`)).map((l) => l.slice(name.length + 1));
  if (rows.length) return rows;
  if (!(await sessionExists(name))) return null;
  // The session is there but -a did not list it: a mux that does not know the flag.
  return (await sh(`${MUX} list-panes -s -t ${shq(name)} -F '${format}' 2>/dev/null`)).split("\n").filter(Boolean);
}
/// What to pass to -t for that session: the pane asked for, else its active pane.
async function exactTarget(name: string, pane?: string): Promise<string | null> {
  const rows = await sessionPanes(name, "#{pane_id}|#{window_active}|#{pane_active}");
  if (!rows) return null;
  return pane || rows.find((r) => r.endsWith("|1|1"))?.split("|")[0] || name;
}
/// The same, quoted for a shell line.
async function sessionTarget(name: string, pane?: string): Promise<string | null> {
  const target = await exactTarget(name, pane);
  return target && shq(target);
}
const INFRA = new Set(["meshd", "rmux-bridge"]); // never killable over the wire
async function agentKill(name: string): Promise<{ ok: boolean; error?: string }> {
  if (isHerdrAgent(name)) return { ok: false, error: "herdr panes cannot be closed from meshd" };
  if (isCmuxAgent(name)) return { ok: false, error: "cmux sessions cannot be killed from meshd" };
  if (INFRA.has(name)) return { ok: false, error: "infra session is protected" };
  if (!(await sessionExists(name))) return { ok: false, error: "no such session" };
  // The colon says "this is a session" for a name with a dot in it.
  const r = await shChecked(`${MUX} kill-session -t ${shq(name.includes(".") ? `${name}:` : name)}`);
  return r.code === 0 ? { ok: true } : { ok: false, error: `kill-session failed: ${r.err || r.code}` };
}
async function agentKillPane(name: string, paneId: string): Promise<{ ok: boolean; error?: string }> {
  if (isHerdrAgent(name)) return { ok: false, error: "herdr panes cannot be closed from meshd" };
  if (isCmuxAgent(name)) return { ok: false, error: "cmux panes cannot be killed from meshd" };
  if (INFRA.has(name)) return { ok: false, error: "infra session is protected" };
  // Pane ids are server-wide: a stale one, or one read from another session, closed
  // whatever pane holds it now — meshd's own included, past the INFRA guard above.
  const owned = await sessionPanes(name, "#{pane_id}");
  if (!owned) return { ok: false, error: "no such session" };
  if (!owned.includes(paneId)) return { ok: false, error: `no pane ${paneId} in ${name}` };
  const r = await shChecked(`${MUX} kill-pane -t ${shq(paneId)}`);
  return r.code === 0 ? { ok: true } : { ok: false, error: `kill-pane failed: ${r.err || r.code}` };
}
async function agentNewPane(name: string, dir?: string, cwd?: string): Promise<{ ok: boolean; error?: string }> {
  if (isHerdrAgent(name)) return { ok: false, error: "herdr panes do not support splitting via meshd" };
  if (isCmuxAgent(name)) return { ok: false, error: "cmux sessions do not support new panes via meshd" };
  const target = await sessionTarget(name);
  if (!target) return { ok: false, error: "no such session" };
  const flag = dir === "h" ? "-h" : dir === "v" ? "-v" : "";
  // Splitting by session name alone lands the new pane in the mux server's own
  // working directory, not the project the session is sitting in. Ask the active
  // pane where it is and start there, unless the caller named a directory.
  let start = cwd?.trim();
  if (!start) {
    start = (await sh(`${MUX} display -p -t ${target} '#{pane_current_path}' 2>/dev/null`)).trim();
  }
  const at = start ? `-c ${shq(start)} ` : "";
  let r = await shChecked(`${MUX} split-window ${flag} ${at}-t ${target}`);
  if (r.code !== 0 && at) {
    // An unreadable or vanished directory should not cost the user their pane.
    r = await shChecked(`${MUX} split-window ${flag} -t ${target}`);
  }
  return r.code === 0 ? { ok: true } : { ok: false, error: `split-window failed: ${r.err || r.code}` };
}
const KEY_SEND_KEYS: Record<string, string> = {
  enter: "Enter",
  "ctrl-c": "C-c",
  "ctrl-d": "C-d",
  up: "Up",
  down: "Down",
  left: "Left",
  right: "Right",
  tab: "Tab",
  escape: "Escape",
  backspace: "BSpace",
  delete: "DC",
  home: "Home",
  end: "End",
  "page-up": "PPage",
  "page-down": "NPage",
  "shift-tab": "BTab",
  // Claude Code's newline-without-submit is meta+return (ESC CR); tmux spells that M-Enter.
  "shift-enter": "M-Enter",
};

/// `ctrl-a`…`ctrl-y` / `alt-a`…`alt-z`: what the phone's sticky Ctrl/Alt keys produce.
/// Fifty-two table rows would each demand a watch chip; a pattern says the same thing.
///
/// `ctrl-z` is deliberately not one of them: over this route there is no client to resume
/// a suspended job, so it would strand whatever the pane was running. A phone attached to
/// the pty stream can still send the raw byte — it has a terminal to resume it with.
function modifierKey(key: string): string | undefined {
  const m = /^(ctrl|alt)-([a-z])$/.exec(key);
  if (!m || key === "ctrl-z") return undefined;
  return `${m[1] === "ctrl" ? "C" : "M"}-${m[2]}`;
}
async function agentSend(name: string, text?: string, key?: string, pane?: string, paste?: boolean): Promise<{ ok: boolean; error?: string }> {
  // paste travels: a literal write of newline bytes IS the submit-per-line problem,
  // so herdrSend wraps multi-line pastes in bracketed-paste markers itself.
  if (isHerdrAgent(name)) return herdrSend(name, text, key, paste === true);
  if (isCmuxAgent(name)) return cmuxSend(name, text, key);
  const hasText = typeof text === "string" && text.length > 0;
  const hasKey = typeof key === "string" && key.length > 0;
  if (!hasText && !hasKey) return { ok: false, error: "text or key required" };

  const sendKey = hasKey ? (KEY_SEND_KEYS[key] ?? modifierKey(key)) : undefined;
  if (hasKey && !sendKey) return { ok: false, error: `unsupported key: ${key}` };

  // send-keys to a name the mux cannot resolve fails on stderr we discard, so
  // without this check the route answered ok:true for a reply that went nowhere —
  // the silent half of the dead-reply-button defect.
  const target = await sessionTarget(name, pane);
  if (!target) return { ok: false, error: "session not addressable" };
  if (hasText) {
    let delivered = false;
    // paste:true and a newline in the text: send-keys types the newlines, and a TUI
    // treats each one as submit — a pasted paragraph becomes five submissions.
    // load-buffer + paste-buffer -p delivers it as one bracketed paste instead.
    // rmux's buffer commands are unverified, so ANY failure here falls through to
    // the hex send-keys path that has always worked — degraded, never dropped.
    if (paste === true && text.includes("\n")) {
      const load = await shChecked(`${MUX} load-buffer -`, text).catch(() => ({ code: 1, out: "", err: "" }));
      if (load.code === 0) {
        const pasted = await shChecked(`${MUX} paste-buffer -dpr -t ${target}`).catch(() => ({ code: 1, out: "", err: "" }));
        delivered = pasted.code === 0;
      }
    }
    if (!delivered) {
      // Sent in chunks, because the whole thing does not fit in one command line. Hex
      // triples the byte count and ARG_MAX is about a megabyte, so a single send-keys
      // died with "E2BIG: argument list too long" on roughly 300 KB of text — which a
      // copied log clears easily. 8 KB per chunk is ~24 KB of argument, comfortably
      // under the limit on every platform we run on, and the chunks are sent in order
      // so the pane sees the text exactly as it was written.
      const bytes = new TextEncoder().encode(text);
      const CHUNK = 8192;
      for (let i = 0; i < bytes.length; i += CHUNK) {
        const hex = Array.from(bytes.subarray(i, i + CHUNK), (b) => b.toString(16).padStart(2, "0")).join(" ");
        // No retry on the session here, unlike a key below: text typed into whichever pane
        // is active now would be an answer given to the wrong program.
        const r = await shChecked(`${MUX} send-keys -t ${target} -H -- ${hex}`).catch((e) => ({ code: 1, out: "", err: String(e) }));
        if (r.code !== 0) return { ok: false, error: `text not delivered: ${r.err || r.code}` };
      }
    }
  }
  if (sendKey) {
    // A pane target the mux cannot resolve (renumbered, stale event, rmux spelling) used to
    // vanish into sh()'s discarded stderr and still answer ok:true — "Approve" showed Sent
    // and Claude stayed on its prompt. Retry on the session itself before giving up.
    const r = await shChecked(`${MUX} send-keys -t ${target} ${sendKey}`).catch(() => ({ code: 1, out: "", err: "" }));
    if (r.code !== 0) {
      if (!pane) return { ok: false, error: `send-keys failed: ${r.err.trim() || r.code}` };
      const again = await shChecked(`${MUX} send-keys -t ${(await sessionTarget(name)) ?? target} ${sendKey}`).catch(() => ({ code: 1, out: "", err: "" }));
      if (again.code !== 0) return { ok: false, error: `send-keys failed: ${again.err.trim() || again.code}` };
    }
  }
  return { ok: true };
}

// ---------- usage (OpenUsage) ----------
const OPENUSAGE_API = "http://127.0.0.1:6736/v1/usage";
const KNOWN_LABELS = new Set(["Today", "Yesterday", "Last 30 Days", "Account", "Credits", "Usage Trend", "Rate Limit Resets"]);

function pctFromProgress(line: any): number | null {
  const used = Number(line.used);
  const limit = Number(line.limit);
  if (!Number.isFinite(used) || !Number.isFinite(limit) || limit <= 0) return null;
  return line.format?.kind === "percent" && limit === 100 ? used : (used / limit) * 100;
}

function normalizeUsage(raw: any) {
  const snapshots = Array.isArray(raw) ? raw : Object.values(raw.snapshots ?? {});
  const providers = snapshots.map((s: any) => {
    const limits: any[] = [], topModels: any[] = [];
    let today, yesterday, last30;
    for (const line of s.lines ?? []) {
      if (line.type === "progress") {
        limits.push({ label: line.label, usedPct: pctFromProgress(line), resetsAtISO: line.resetsAt ?? null, periodDurationMs: line.periodDurationMs ?? null });
      } else if (line.type === "text") {
        if (line.label === "Today") today = line.value;
        else if (line.label === "Yesterday") yesterday = line.value;
        else if (line.label === "Last 30 Days") last30 = line.value;
        else if (!KNOWN_LABELS.has(line.label) && line.label.includes("-")) topModels.push({ label: line.label, pct: line.value });
      }
    }
    return {
      id: String(s.providerId ?? s.id ?? s.displayName ?? "unknown"),
      displayName: String(s.displayName ?? s.providerId ?? "Unknown"),
      plan: s.plan ?? null,
      limits,
      today,
      yesterday,
      last30,
      topModels,
    };
  });
  const fetchedAt = snapshots.map((s: any) => s.fetchedAt).filter(Boolean).sort().at(-1);
  return { fetchedAt, providers };
}

async function fetchOpenUsageApi() {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), 1500);
  try {
    const res = await fetch(OPENUSAGE_API, { signal: ctrl.signal });
    return res.ok ? await res.json() : null;
  } finally {
    clearTimeout(timer);
  }
}

async function getUsage() {
  if (!IS_MAC) return { providers: [] };
  const live = await fetchOpenUsageApi().catch(() => null);
  if (live) return normalizeUsage(live);

  const path = join(homedir(), "Library/Application Support/com.sunstory.openusage/usage-api-cache.json");
  const file = Bun.file(path);
  if (!(await file.exists())) return { providers: [] };
  return normalizeUsage(await file.json());
}

// The /screen.jpg route — with or without a display named, full frame or region —
// lives in input.ts (captureScreen) since 0.5.0, so one parser and one capture path
// serve every client. handleInput claims it before the routes below ever match.

// ---------- agent hook events ----------
type AgentEvent = {
  id: string;
  host?: string;
  source?: string;
  session?: string;
  level?: string;
  title: string;
  body?: string;
  createdISO: string;
  // Whether /agents/<session>/send can reach this event's sender. Absent on events
  // from producers that never said — treated as "unknown", not as false, so nothing
  // that exists today changes behavior.
  replyable?: boolean;
  // Exact mux pane (#S:#I.#P) the event came from; a reply sent with this as the
  // pane target lands in the agent's pane even when another pane is active.
  pane?: string;
  // 0.6: what the hook actually knew, kept structured instead of flattened into the
  // title — the chat route reads the transcript at transcriptPath; toolName and
  // hookEvent let a client draw a card without parsing prose.
  transcriptPath?: string;
  toolName?: string;
  hookEvent?: string;
  // The identity the AGENT owns — Claude Code's session_id, Codex's thread id — which
  // exists whether or not the session is inside a multiplexer. `session` above is only
  // ever what the hook could resolve locally, and outside a pane that is a directory,
  // which matches nothing the client can list. Optional so older producers are unchanged.
  sessionId?: string;
  // The agent's working directory. A label, never an identity: two sessions can share it.
  cwd?: string;
};

async function readEvents(since?: string | null): Promise<AgentEvent[]> {
  const raw = await readFile(EVENTS_PATH, "utf8").catch(() => "");
  const events = raw.split("\n")
    .filter(Boolean)
    .map((line) => {
      try { return JSON.parse(line) as AgentEvent; } catch { return null; }
    })
    .filter((event): event is AgentEvent => Boolean(event))
    // Events appended before 0.6 were stored unredacted; clean them on the way out.
    .map((event) => ({ ...event, title: redact(event.title).text, body: event.body ? redact(event.body).text : event.body }));
  const filtered = since ? events.filter((event) => event.createdISO > since) : events;
  return filtered.slice(-100);
}

// ---------- per-session status ----------
// The last event each session posted, in memory: /agents stamps a status on every
// row from it, so both clients read one truth over the endpoint they already poll.
// Warmed once at boot from the tail of the JSONL so a daemon restart does not blank
// every row to "idle".
type LastSessionEvent = { level?: string; title: string; iso: string; atMs: number; sessionId?: string };
const lastEventBySession = new Map<string, LastSessionEvent>();
// Sessions whose current wait was announced with a Live Activity push — the set that
// still owes the Lock Screen an "end" once the wait clears.
const laActiveSessions = new Set<string>();

/// How many sessions' worth of status we keep. Session names come from callers, so
/// without a ceiling a long-lived daemon accumulates a row per name it has ever seen.
const MAX_TRACKED_SESSIONS = 500;

function noteSessionEvent(event: AgentEvent) {
  if (!event.session) return;
  const now = Date.now();
  // A clock-skewed or hand-written future timestamp would otherwise win every
  // comparison below forever, freezing the row on whatever level it arrived with.
  const atMs = Math.min(Date.parse(event.createdISO) || now, now);
  const prev = lastEventBySession.get(event.session);
  if (prev && prev.atMs > atMs) return;
  // Re-insert so the Map's insertion order tracks recency; the oldest row leaves.
  lastEventBySession.delete(event.session);
  lastEventBySession.set(event.session, { level: event.level, title: event.title, iso: event.createdISO, atMs, sessionId: event.sessionId ?? prev?.sessionId });
  while (lastEventBySession.size > MAX_TRACKED_SESSIONS) {
    const oldest = lastEventBySession.keys().next().value;
    if (oldest === undefined) break;
    lastEventBySession.delete(oldest);
    laActiveSessions.delete(oldest);
  }
}

/// The transcript file the last hook event named for each session — the chat route's first
/// choice, because it is the agent saying which conversation this pane is.
const transcriptBySession = new Map<string, string>();

/// What the chat route needs from the mux: the pane's cwd and what runs in it.
/// herdr panes are where this machine's long-lived agents actually run; their rows already
/// carry the pane's cwd and agent type (herdr.ts), so the chat route reads those instead of
/// asking a mux that does not know them. cmux sessions expose neither and fall back to output.
async function herdrRow(name: string): Promise<any | undefined> {
  try { return (await listAgents()).find((s: any) => s?.name === name); } catch { return undefined; }
}
async function paneCwd(name: string): Promise<string | null> {
  if (isCmuxAgent(name)) return null;
  if (isHerdrAgent(name)) {
    const cwd = (await herdrRow(name))?.cwd;
    return typeof cwd === "string" && cwd.startsWith("/") ? cwd : null;
  }
  const target = await sessionTarget(name);
  if (!target) return null;
  const out = (await sh(`${MUX} display -p -t ${target} '#{pane_current_path}' 2>/dev/null`)).trim();
  return out.startsWith("/") ? out : null;
}
async function paneAgentType(name: string): Promise<string | undefined> {
  if (isCmuxAgent(name)) return undefined;
  if (isHerdrAgent(name)) {
    const t = (await herdrRow(name))?.agentType;
    return typeof t === "string" ? t.toLowerCase() : undefined;
  }
  const panes = await paneAgents(name);
  const hit = panes?.map((p) => p.agent).find((a) => a === "claude" || a === "codex" || a === "cursor-agent");
  return hit === "cursor-agent" ? "cursor" : hit;
}

/// The CLI agents this daemon recognises in a process tree, by the basename of the
/// command's first word. Order matters only for the label; one process, one agent.
// AGENT_CLIS imported from doctor.ts

/// Which agent runs under a pane, walking the pane process and its descendants.
/// The pane's own command name is not enough: Claude Code's shows as its version
/// number ("2.1.260"), cursor-agent's as "node" — both read as "shell" by name alone,
/// which is why the phone badged live agents idle.
function agentFromTree(root: number, table: Map<number, { ppid: number; cmd: string }>): string | undefined {
  const children = new Map<number, number[]>();
  for (const [pid, p] of table) children.set(p.ppid, [...(children.get(p.ppid) ?? []), pid]);
  const stack = [root];
  const seen = new Set<number>();
  while (stack.length) {
    const pid = stack.shift()!;
    if (seen.has(pid)) continue;
    seen.add(pid);
    const first = (table.get(pid)?.cmd ?? "").trim().split(/\s+/)[0] ?? "";
    const base = first.split("/").pop() ?? "";
    if (AGENT_CLIS.includes(base as any)) return base;
    for (const c of children.get(pid) ?? []) stack.push(c);
  }
  return undefined;
}

async function cmdTable(): Promise<Map<number, { ppid: number; cmd: string }>> {
  const out = await sh(`ps -A -o pid=,ppid=,command= 2>/dev/null`);
  const t = new Map<number, { ppid: number; cmd: string }>();
  for (const line of out.split("\n")) {
    const m = line.match(/^\s*(\d+)\s+(\d+)\s+(.*)$/);
    if (m) t.set(num(m[1]), { ppid: num(m[2]), cmd: m[3] });
  }
  return t;
}

/// Every pane of a mux session with the agent found in it (see handoff.ts PaneInfo).
/// null for sessions the daemon cannot enumerate this way (herdr, cmux).
async function paneAgents(name: string): Promise<{ id: string; active: boolean; agent?: string }[] | null> {
  if (isCmuxAgent(name) || isHerdrAgent(name)) return null;
  const rows = (await sessionPanes(name, "#{pane_id}|#{pane_pid}|#{pane_active}|#{pane_current_command}"))?.map((l) => l.split("|"));
  if (!rows?.length) return null;
  const table = await cmdTable();
  return rows.map((r) => {
    const byName = mapAgent(r[3] ?? "");
    const agent = agentFromTree(num(r[1]), table) ?? (byName === "Claude" ? "claude" : byName === "Codex" ? "codex" : byName === "Cursor" ? "cursor-agent" : undefined);
    return { id: r[0], active: r[2] === "1", agent };
  });
}

/// Replace a pane's process with `cmd` in `cwd`. `-k` makes the multiplexer kill what
/// runs there first — the one interrupt no agent can swallow. Whatever the old pane's
/// process tree left behind (a wrapper's child that missed the hangup) is ended too,
/// so a handed-off agent never keeps working blind in the background.
async function respawnPane(pane: string, cwd: string, cmd: string): Promise<{ ok: boolean; error?: string }> {
  const before = await cmdTable();
  const panePid = num((await sh(`${MUX} display -p -t ${shq(pane)} '#{pane_pid}' 2>/dev/null`)).trim());
  const old = panePid > 0 ? subtreePids(panePid, before) : [];
  const r = await shChecked(`${MUX} respawn-pane -k -t ${shq(pane)} -c ${shq(cwd)} ${shq(cmd)}`).catch((e) => ({ code: 1, out: "", err: String(e) }));
  if (r.code !== 0) return { ok: false, error: `respawn-pane failed: ${r.err.trim().split("\n").pop() || r.code}` };
  if (old.length) {
    await new Promise((res) => setTimeout(res, 700));
    const alive = (pids: number[]) => pids.filter((p) => { try { process.kill(p, 0); return true; } catch { return false; } });
    for (const p of alive(old)) { try { process.kill(p, "SIGTERM"); } catch { /* gone */ } }
    await new Promise((res) => setTimeout(res, 1500));
    for (const p of alive(old)) { try { process.kill(p, "SIGKILL"); } catch { /* gone */ } }
  }
  return { ok: true };
}

/// A pid and every descendant, from one ps snapshot.
function subtreePids(root: number, table: Map<number, { ppid: number }>): number[] {
  const children = new Map<number, number[]>();
  for (const [pid, p] of table) children.set(p.ppid, [...(children.get(p.ppid) ?? []), pid]);
  const out: number[] = [];
  const stack = [root];
  while (stack.length) {
    const pid = stack.pop()!;
    if (out.includes(pid)) continue;
    out.push(pid);
    for (const c of children.get(pid) ?? []) stack.push(c);
  }
  return out;
}
async function agentChat(name: string, since: string | null, limit: number | null) {
  const structured = await chatFor(name, since, limit, {
    transcriptHint: (s) => transcriptBySession.get(s) ?? resumedTranscript(s),
    cwdOf: paneCwd,
    agentTypeOf: paneAgentType,
  }).catch(() => null);
  if (structured) return structured;
  const raw = await agentOutputRaw(name, 200, undefined, true, true);
  return raw ? outputPage(name, raw.lines) : null;
}

const ERROR_LEVELS = new Set(["error", "failed", "failure"]);
const WAITING_LEVELS = new Set(["warning", "needs-input", "needs_input", "needsinput"]);

/// One word per session for the list rows. Precedence: a fresh error outranks a
/// fresh question outranks liveness. "waiting"/"error" age out after an hour (a
/// question nobody answered all morning is stale, not actionable); "working" means
/// someone is attached or an event landed in the last five minutes; everything
/// else — including a finished turn once its five minutes lapse — is "idle".
function sessionStatusFields(name: string, attached: boolean, nowMs: number): { status: "working" | "waiting" | "error" | "idle"; lastEventLevel?: string; lastEventISO?: string; sessionId?: string } {
  const last = lastEventBySession.get(name);
  const ageMin = last ? (nowMs - last.atMs) / 60000 : Infinity;
  const level = String(last?.level ?? "").toLowerCase();
  let status: "working" | "waiting" | "error" | "idle";
  if (last && ageMin < 60 && ERROR_LEVELS.has(level)) status = "error";
  else if (last && ageMin < 60 && (WAITING_LEVELS.has(level) || /needs[ _-](attention|input)/i.test(last.title))) status = "waiting";
  else if (attached || (last && ageMin < 5)) status = "working";
  else status = "idle";
  // sessionId: the agent's own conversation id from its last hook event. The phone matches
  // a needs-attention event to a row by this id FIRST (Shared/Models.swift matchingAgent) and
  // never falls back to the name when the event carries one — so a row without it could not
  // own any Claude Code event, and the Monitor tab never showed an Approve for one.
  return { status, lastEventLevel: last?.level, lastEventISO: last?.iso, ...(last?.sessionId ? { sessionId: last.sessionId } : {}) };
}

/// The Live Activity card's changing half. Keys mirror ContentState in
/// Shared/SessionActivity.swift exactly; Date-typed fields stay out on purpose
/// (see pushLiveActivity in push.ts for why).
function laContentState(event: AgentEvent, stateRaw?: string): Record<string, unknown> {
  const level = String(event.level ?? "").toLowerCase();
  const source = String(event.source ?? "").toLowerCase();
  return {
    stateRaw: stateRaw ?? (ERROR_LEVELS.has(level) ? "error" : "waiting"),
    agentType: source.includes("claude") ? "claude" : source.includes("codex") ? "codex" : "shell",
    lastLine: (event.body ?? event.title).slice(0, 120),
  };
}

async function addEvent(input: any): Promise<AgentEvent> {
  const now = new Date().toISOString();
  // Redaction happens here, before the disk append, the APNs alert and the Live
  // Activity below — the one place every producer (mesh-hook, mesh-event, a direct
  // POST) funnels through. A secret an agent printed never leaves this function intact.
  const title = await redactAndRecord(String(input.title ?? "Agent event"), "event");
  const body = input.body ? await redactAndRecord(String(input.body), "event") : undefined;
  const event: AgentEvent = {
    id: sanitize(input.id ?? `${Date.now()}-${Math.random().toString(36).slice(2, 8)}`),
    host: os.hostname(),
    source: input.source ? String(input.source) : undefined,
    session: input.session ? String(input.session) : undefined,
    level: input.level ? String(input.level) : undefined,
    title: title.slice(0, 120),
    body: body ? body.slice(0, 500) : undefined,
    createdISO: input.createdISO ? String(input.createdISO) : now,
    replyable: typeof input.replyable === "boolean" ? input.replyable : undefined,
    pane: input.pane ? String(input.pane) : undefined,
    sessionId: input.sessionId ? String(input.sessionId).slice(0, 200) : undefined,
    cwd: input.cwd ? String(input.cwd).slice(0, 500) : undefined,
    transcriptPath: input.transcriptPath ? String(input.transcriptPath).slice(0, 500) : undefined,
    toolName: input.toolName ? String(input.toolName).slice(0, 80) : undefined,
    hookEvent: input.hookEvent ? String(input.hookEvent).slice(0, 80) : undefined,
  };
  // The directory the events actually live in — not ~/.mesh unconditionally, which
  // both touched the real home under a redirected MESHD_EVENTS_PATH and failed to
  // create the directory the append below needs.
  await mkdir(dirname(EVENTS_PATH), { recursive: true, mode: 0o700 });
  await appendFile(EVENTS_PATH, `${JSON.stringify(event)}\n`, { mode: 0o600 });
  noteSessionEvent(event);
  if (event.session && event.transcriptPath) transcriptBySession.set(event.session, event.transcriptPath);
  // The flood fix: every event is stored for the pollers above, but only the ones a
  // person can act on — warnings, errors, needs-input — become an APNs buzz. It used
  // to push unconditionally, which made every turn end of every session a full
  // time-insensitive interruption. All pushes stay fire-and-forget so a slow or
  // misconfigured APNs setup never blocks event ingestion.
  const worthPushing = passesPushGate(event.level, event.title);
  notePushDecision(worthPushing);
  if (worthPushing) {
    pushAlert(event.title, event.body, { level: event.level, session: event.session, host: event.host, replyable: event.replyable }).catch(() => {});
    if (event.session) {
      const session = event.session;
      const alert = { title: event.title, body: event.body };
      const attributes = { host: (event.host ?? os.hostname()).replace(/\.local$/i, ""), session };
      laActiveSessions.add(session);
      // A push-started card used to carry 3 of the 9 ContentState fields, so it
      // rendered visibly thinner than a card the app started itself. cpu/mem for the
      // session are knowable here; the lookup rides the same fire-and-forget lane as
      // the push, so a slow enumeration can never block event ingestion. Fleet counts
      // stay out — this daemon only knows itself, and a wrong "1/1 online" is worse
      // than the card hiding that line.
      (async () => {
        const contentState = laContentState(event);
        try {
          const row = (await listAgents()).find((s: any) => s?.name === session);
          if (typeof row?.cpuPct === "number") contentState.cpuPct = row.cpuPct;
          if (typeof row?.memMB === "number") contentState.memLabel = `${Math.round(row.memMB)} MB`;
        } catch { /* the thin card still beats no card */ }
        // Start conjures the card on a pocketed phone; the update refreshes a card
        // already live for this session. iOS treats a start for a live identity as an
        // update, so sending both is convergence, not duplication.
        pushLiveActivity("start", { attributes, contentState, alert }).catch(() => {});
        pushLiveActivity("update", { session, contentState, alert }).catch(() => {});
      })().catch(() => {});
    }
  } else if (event.session && laActiveSessions.has(event.session)) {
    // The wait cleared (a calm event followed the alerting one): dismiss the card
    // instead of leaving "needs attention" lying on the Lock Screen.
    laActiveSessions.delete(event.session);
    pushLiveActivity("end", { session: event.session, contentState: laContentState(event, "idle") }).catch(() => {});
  }
  return event;
}

// ---------- tailnet discovery ----------
async function getTailnet() {
  const out = await sh(`tailscale status --json 2>&1`);
  if (!out.trim()) return { ok: false, peers: [], error: "tailscale unavailable" };
  let raw: any;
  try {
    raw = JSON.parse(out);
  } catch {
    return { ok: false, peers: [], error: out.trim().slice(0, 240) };
  }
  const self = raw.Self ? [raw.Self] : [];
  const peers = [...self, ...Object.values(raw.Peer ?? {})].map((p: any) => ({
    host: String(p.HostName ?? p.DNSName ?? "").replace(/\.$/, ""),
    dnsName: p.DNSName ? String(p.DNSName).replace(/\.$/, "") : undefined,
    ips: Array.isArray(p.TailscaleIPs) ? p.TailscaleIPs : [],
    online: Boolean(p.Online),
    os: p.OS ? String(p.OS) : undefined,
  })).filter((p) => p.host || p.ips.length);
  return { ok: true, peers };
}

// ---------- server ----------
function json(data: any, status = 200) {
  return new Response(JSON.stringify(data), { status, headers: { "content-type": "application/json" } });
}
// Header-only for anything off-box, fail-closed, constant-time — see auth.ts.
// An empty MESHD_TOKEN no longer means "open": it means loopback-only, because this
// daemon executes shell commands and a misconfigured unit file must not be an RCE.
//
// Loopback is the one exception, and it is not a relaxation: a process running as
// this user on this machine can already read ~/.mesh/token (mode 600) and execute
// anything, so demanding a bearer token from 127.0.0.1 protects nothing while
// blocking this Mac's own browser from /desktop. Decided from the socket peer
// address via server.requestIP — never from a header, which a remote client controls.
// A reverse proxy on this box (Tailscale Serve for wireless app installs, Caddy, …)
// also connects from 127.0.0.1 — on behalf of someone who is NOT on this box. Every such
// proxy stamps X-Forwarded-For, so its presence withdraws the exemption. A header can
// only ever take the exemption away here, never grant it, so a client forging one gains
// nothing.
// A request a browser marks cross-site cannot be one of our clients: URLSession and
// the mesh CLI send neither header, and the /desktop page fetches same-origin. So a
// present Origin, or a cross-site Sec-Fetch-Site, is a page attacking the loopback
// interface — rejected before the exemption or the token can wave it through.
function isBrowserCrossSite(req: Request): boolean {
  const site = req.headers.get("sec-fetch-site");
  if (site) return site !== "same-origin" && site !== "none";
  const origin = req.headers.get("origin");
  if (origin === null) return false;
  // Browsers stamp Origin on every POST, same-origin included, so "any Origin" blocked
  // the console page this daemon served itself: /desktop rendered frames and every click
  // it posted to /input came back 401 — measured 2026-09-22 on the Mac's own browser and
  // the phone's Web console. A page can only carry THIS origin if meshd served it.
  const host = req.headers.get("host");
  return !host || origin.toLowerCase() !== `${new URL(req.url).protocol}//${host}`.toLowerCase();
}
function authed(req: Request, server?: any): boolean {
  if (isBrowserCrossSite(req)) return false;
  if (loopbackExempt(server, req)) return true;
  return isAuthorized(TOKEN, req.headers.get("authorization") ?? "");
}

const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "::1", "[::1]"]);

/**
 * Every NAME this machine legitimately answers to.
 *
 * This set is why 0.5.0 broke phones that had worked for months. hostAllowed() compared
 * the Host header against localIPs() — a set of IP ADDRESSES — so addressing a machine by
 * its address worked and addressing it by its name never could. The iOS client stores a
 * machine as `[ip, host]` and tries both, and Tailscale MagicDNS makes the BARE SHORT NAME
 * the natural thing to have stored, because it resolves. The FQDN passed the `.ts.net`
 * test; the short name it resolves FROM did not. Measured on one machine where all three
 * are the same machine:
 *
 *     Host: 100.94.221.115                        -> 200
 *     Host: arya-macbook-pro.tailaddf1e.ts.net    -> 200
 *     Host: arya-macbook-pro                      -> 421   <- the one a phone sends
 *
 * Letting a name in is not a hole. The guard exists to stop DNS rebinding — a hostile site
 * resolving its own domain to 127.0.0.1 so the victim's browser talks to this daemon under
 * `Host: evil.example`. An attacker cannot make a browser send THIS machine's name, because
 * a browser only sends a Host it navigated to, and that name resolves nowhere except on the
 * user's own tailnet.
 *
 * Refreshed on a timer, never per request: `tailscale status --json` costs ~100ms, and
 * letting an unauthenticated header trigger a subprocess is a second problem.
 */
let OWN_NAMES: Set<string> = new Set();
async function refreshOwnNames(): Promise<void> {
  const names = new Set<string>();
  const add = (v: unknown) => {
    const n = String(v ?? "").toLowerCase().replace(/\.$/, "").trim();
    if (!n) return;
    names.add(n);
    names.add(n.replace(/\.local$/, ""));
    names.add(n.split(".")[0]);        // the MagicDNS short label
  };
  add(os.hostname());
  try {
    const raw = JSON.parse(await sh(`tailscale status --json 2>/dev/null`));
    add(raw?.Self?.HostName);
    add(raw?.Self?.DNSName);
  } catch { /* no tailscale here: the hostname alone still has to work */ }
  names.delete("");
  OWN_NAMES = names;
}

function hostAllowed(req: Request): boolean {
  const raw = req.headers.get("host");
  if (!raw) return true; // no Host = not a browser; the auth gate still applies
  const host = raw.replace(/:\d+$/, "").toLowerCase();
  if (LOOPBACK_HOSTS.has(host)) return true;
  if (/\.ts\.net$/.test(host)) return true;   // tailscale MagicDNS
  if (OWN_NAMES.has(host)) return true;         // this machine, addressed by name
  return localIPs().has(host);                  // this machine's own IPs (incl. tailscale)
}

function localIPs(): Set<string> {
  const set = new Set<string>();
  for (const list of Object.values(os.networkInterfaces())) {
    for (const i of list ?? []) if (i.address) set.add(i.address);
  }
  return set;
}

async function peerHosts(): Promise<Map<string, { token?: string; port?: number }>> {
  const map = new Map<string, { token?: string; port?: number }>();
  try {
    const cfg = JSON.parse(await readFile(join(homedir(), ".mesh", "hosts.json"), "utf8"));
    for (const h of Object.values<any>(cfg?.hosts ?? {})) {
      if (h?.ip) map.set(String(h.ip), { token: h.token ? String(h.token) : undefined, port: h.port ? Number(h.port) : undefined });
    }
  } catch {}
  return map;
}

// Cross-machine KB search = read-federation: each machine owns its own kb.sqlite;
// we fan the same query out to online tailnet peers (federate=0 so they don't recurse),
// merge, and dedupe by (host,scope,key). No file sync, no corruption risk.
async function kbFederateSearch(local: any[], sp: URLSearchParams): Promise<any[]> {
  const tn = await getTailnet().catch(() => ({ ok: false, peers: [] as any[] }));
  const mine = localIPs();
  const qs = new URLSearchParams();
  for (const k of ["q", "scope", "kind", "limit"]) { const v = sp.get(k); if (v) qs.set(k, v); }
  qs.set("federate", "0");
  // Fan out only to hosts in ~/.mesh/hosts.json, each with its own token. Tokens are
  // per-machine since pairing, so sending OURS to arbitrary online peers both leaked
  // it to anything listening on :8899 and failed their auth anyway.
  const known = await peerHosts();
  const peers = ((tn as any).peers ?? []).filter(
    (p: any) => p.online && p.ips?.length && !p.ips.some((ip: string) => mine.has(ip))
      && p.ips.some((ip: string) => known.has(ip)),
  );
  const settled = await Promise.allSettled(peers.map((p: any) => {
    const ip = p.ips.find((x: string) => known.has(x)) ?? p.ips[0];
    const peer = known.get(ip)!;
    const ctrl = new AbortController();
    const t = setTimeout(() => ctrl.abort(), 2000);
    return fetch(`http://${ip}:${peer.port ?? PORT}/kb/search?${qs.toString()}`, {
      headers: peer.token ? { authorization: `Bearer ${peer.token}` } : {},
      signal: ctrl.signal,
    }).then((r) => (r.ok ? r.json() : { results: [] })).finally(() => clearTimeout(t));
  }));
  const merged = [...local];
  for (const r of settled) if (r.status === "fulfilled") merged.push(...((r.value as any)?.results ?? []));
  const seen = new Set<string>();
  const out: any[] = [];
  for (const e of merged) {
    const k = `${e.host}\u0000${e.scope}\u0000${e.key}`;
    if (!seen.has(k)) { seen.add(k); out.push(e); }
  }
  return out;
}

Bun.serve({
  port: PORT,
  hostname: HOST,
  fetch: withUsage(async function (req: Request, server: any) {
    const url = new URL(req.url);
    const path = url.pathname;
    if (!hostAllowed(req)) return json({ error: "bad host" }, 421);
    if (path === "/health") {
      // mac is here so a phone can cache it while this machine is up: once it sleeps,
      // nothing can be asked of it, and a peer needs the address to wake it. It is not
      // a secret — every frame on the LAN already carries it. ipv4+netmask travel for
      // the same reason: they let a phone compute this machine's directed broadcast
      // later and pick a wake peer that actually shares its LAN.
      const net = primaryIPv4();
      return json({ ok: true, host: os.hostname(), platform: process.platform, arch: process.arch, uptimeSec: Math.round(os.uptime()), meshdVersion: VERSION, capabilities: CAPABILITIES, mac: primaryMac(), ipv4: net?.address ?? null, netmask: net?.netmask ?? null });
    }
    // A web app an agent built, or a native app's wireless-install folder: token-free by
    // necessity (Safari, Add to Home Screen, iOS's installer), gated by the unguessable
    // key in the path instead. See apps.ts.
    if (path.startsWith("/a/") && req.method === "GET") {
      const served = await serveApp(path, req);
      if (served) return served;
    }
    if (isBrowserCrossSite(req)) return json({ error: "unauthorized" }, 401);
    // Claiming is token-free because the short-lived code is the credential. Minting goes
    // through authed(): the bearer, or the loopback exemption while MESHD_TRUST_LOOPBACK is
    // on (the default — check-token-rotate.sh and `mesh pair` on a fresh box rely on it).
    // With MESHD_TRUST_LOOPBACK=0 a local process can no longer mint a code without the
    // token (SEC-03). Flipping the default is a decision + a test edit for a human.
    if (path === "/pair/new" && !authed(req, server)) return json({ error: "unauthorized" }, 401);
    const paired = await handlePair(req, url, server, { port: PORT, token: TOKEN });
    if (paired) return paired;
    if (!authed(req, server)) {
      // The always-on machine's mirror token: session list, index and redacted chunks only.
      if (await mirrorReadAllowed(req, url)) return (await handleSessions(req, url, server)) ?? json({ error: "not found" }, 404);
      return json({ error: "unauthorized" }, 401);
    }
    try {
      // A terminal emulator's byte stream: the session attached in a pty over a WebSocket.
      const pty = await handlePtyUpgrade(req, url, server, exactTarget);
      if (pty !== null) return pty;
      // Lossless version history of this machine's agent transcripts.
      const sessions = await handleSessions(req, url, server);
      if (sessions) return sessions;
      // Secrets seen in agent/terminal text — fingerprints and counts, never values.
      const exposures = await handleExposures(req, url);
      if (exposures) return exposures;
      // Apps an agent built for this owner — list, and install a native build.
      const apps = await handleApps(req, url, { host: primaryIPv4()?.address ?? "127.0.0.1", port: PORT, meshBin: MESH_BIN });
      if (apps) return apps;
      // Hand a task to another agent, or list what can be resumed (see handoff.ts).
      const handed = await handleHandoff(req, url, {
        cwdOf: paneCwd,
        transcriptHint: (s) => transcriptBySession.get(s) ?? resumedTranscript(s),
        chat: (s) => agentChat(s, null, 60),
        send: (s, text, key, pane) => agentSend(s, text, key, pane),
        which: (bin) => Bun.which(bin),
        panes: paneAgents,
        respawn: respawnPane,
      });
      if (handed) return handed;
      // Setup truth: what this daemon can actually do right now — see doctor.ts.
      // The token is judged here and only a verdict travels on, so a doctor report can
      // never leak the thing it is reporting on.
      const doc = await handleDoctor(req, url, {
        tokenSet: Boolean(TOKEN),
        tokenWeak: TOKEN ? (tokenWeakness(TOKEN) ?? undefined) : undefined,
        bind: HOST, port: PORT, version: VERSION, mux: MUX,
        exposuresOpen: (await listExposures().catch(() => ({ open: 0 }))).open,
      });
      if (doc) return doc;
      // Mac remote control (cursor/keys/scroll/clipboard/volume) — see input.ts.
      const remote = await handleInput(req, url);
      if (remote) return remote;
      const brain = await handleBrain(req, url);
      if (brain) return brain;
      const files = await handleFiles(req, url);
      if (files) return files;
      // APNs device registration + status + test — see push.ts.
      const pushed = await handlePush(req, url);
      if (pushed) return pushed;
      // Wake a sleeping machine on this LAN — this daemon is the phone's only way to
      // put a magic packet on the wire. See wol.ts.
      if (path === "/wake" && req.method === "POST") {
        const body = (await req.json().catch(() => ({}))) as any;
        const mac = String(body?.mac ?? "");
        // Two catches so the phone can tell "fix the request" from "retry later": a
        // malformed MAC is 400, a packet that could not leave this machine is 502.
        try { magicPacket(mac); } catch (e: any) { return json({ error: String(e?.message ?? e) }, 400); }
        try { await sendWake(mac, body?.broadcast ? String(body.broadcast) : undefined); }
        catch (e: any) { return json({ error: String(e?.message ?? e) }, 502); }
        return json({ ok: true });
      }
      if (path === "/stats") return json(await getStats());
      if (path === "/tailnet") return json(await getTailnet());
      if (path === "/agents") return json(await listAgents());
      if (path === "/usage") return json(await getUsage());
      if (path === "/events" && req.method === "GET") return json(await readEvents(url.searchParams.get("since")));
      if (path === "/events" && req.method === "POST") {
        const input = (await req.json().catch(() => ({}))) as any;
        // claude-mem's observer is a background Claude that runs a turn after every turn of a
        // real session; its Stop hooks doubled the Monitor list with "Claude stopped" rows nobody
        // asked for. Nothing a person can act on ever comes from that cwd.
        if (typeof input.cwd === "string" && input.cwd.includes("/.claude-mem/")) return json({ ok: true, ignored: "observer" }, 202);
        // A turn just ended: snapshot that session now, before the next turn can compact it.
        // Fire-and-forget; the ten-minute sweep catches anything this misses.
        if (typeof input.cwd === "string" && input.cwd) {
          Promise.all([findClaudeTranscript(input.cwd), findCodexRollout(input.cwd)])
            .then((paths) => Promise.all(paths.filter(Boolean).map((p) => snapshotTranscript(p!))))
            .catch(() => {});
        }
        return json(await addEvent(input), 201);
      }
      if (path === "/kb" && (req.method === "PUT" || req.method === "POST")) {
        try { return json(kbPut((await req.json().catch(() => ({}))) as any, os.hostname()), 201); }
        catch (e: any) { return json({ error: String(e?.message ?? e) }, 400); }
      }
      if (path === "/kb/search" && req.method === "GET") {
        const sp = url.searchParams;
        const local = kbSearch({
          q: sp.get("q") ?? undefined, scope: sp.get("scope") ?? undefined,
          kind: sp.get("kind") ?? undefined, limit: Number(sp.get("limit") ?? "30"),
        }).map((r) => ({ ...r, host: r.host ?? os.hostname() }));
        if (sp.get("federate") === "0") return json({ results: local });
        return json({ results: await kbFederateSearch(local, sp) });
      }
      const kbGetM = path.match(/^\/kb\/([^/]+)\/([^/]+)$/);
      if (kbGetM && req.method === "GET") {
        const row = kbGet(decodeURIComponent(kbGetM[1]), decodeURIComponent(kbGetM[2]));
        return row ? json(row) : json({ error: "not found" }, 404);
      }
      const panesM = path.match(/^\/agents\/([^/]+)\/panes$/);
      if (panesM && req.method === "GET") {
        const res = await agentPanes(decodeURIComponent(panesM[1]));
        return res ? json(res) : json({ error: "no such session" }, 404);
      }
      if (panesM && req.method === "POST") {
        const body = (await req.json().catch(() => ({}))) as any;
        const res = await agentNewPane(decodeURIComponent(panesM[1]), body.dir, body.cwd);
        return json(res, res.ok ? 201 : (res.error === "no such session" ? 404 : 400));
      }
      // The conversation, structured, from the agent's transcript (see chat.ts). 404 only
      // when the session itself is gone; a session with no transcript answers with its
      // capture-pane lines as one `system` message, so a client renders one shape.
      const chatM = path.match(/^\/agents\/([^/]+)\/chat$/);
      if (chatM && req.method === "GET") {
        const name = decodeURIComponent(chatM[1]);
        const limit = url.searchParams.get("limit");
        const pageOut = await agentChat(name, url.searchParams.get("since"), limit ? Number(limit) : null);
        return pageOut ? json(pageOut) : json({ error: "no such session" }, 404);
      }
      const outM = path.match(/^\/agents\/([^/]+)\/output$/);
      if (outM && req.method === "GET") {
        const res = await agentOutput(
          decodeURIComponent(outM[1]),
          Number(url.searchParams.get("lines") ?? "80"),
          url.searchParams.get("pane") ?? undefined,
          url.searchParams.get("join") === "1",
          url.searchParams.get("plain") === "1",
          url.searchParams.get("ansi") === "1",
        );
        return res ? json(res) : json({ error: "no such session" }, 404);
      }
      const sendM = path.match(/^\/agents\/([^/]+)\/send$/);
      if (sendM && req.method === "POST") {
        const body = (await req.json().catch(() => ({}))) as any;
        const res = await agentSend(decodeURIComponent(sendM[1]), body.text, body.key, body.pane, body.paste === true);
        return json(res, res.ok ? 200 : (res.error === "session not addressable" ? 404 : 400));
      }
      const killPaneM = path.match(/^\/agents\/([^/]+)\/panes\/([^/]+)$/);
      if (killPaneM && req.method === "DELETE") {
        const res = await agentKillPane(decodeURIComponent(killPaneM[1]), decodeURIComponent(killPaneM[2]));
        return json(res, res.ok ? 200 : 400);
      }
      const killM = path.match(/^\/agents\/([^/]+)$/);
      if (killM && req.method === "DELETE") {
        const res = await agentKill(decodeURIComponent(killM[1]));
        return json(res, res.ok ? 200 : (res.error === "no such session" ? 404 : 400));
      }
      if (path === "/agents/new" && req.method === "POST") {
        const b = (await req.json().catch(() => ({}))) as any;
        const name = sanitize(b.name ?? "");
        if (!name) return json({ error: "name required" }, 400);
        // The name as the mux keeps it: older tmux stores a "." as "_".
        const stored = async () => (await sessionExists(name)) ? name : (await sessionExists(name.replace(/\./g, "_"))) ? name.replace(/\./g, "_") : null;
        if (await stored()) return json({ error: "exists" }, 409);
        // Optional cols/rows so a wrist-created session can be 60×30 instead of the
        // detached default 80×24 that wraps four times on a watch. Only sessions the
        // app itself creates are sized — nothing here ever resizes a session a person
        // attached from a desk terminal.
        const colsN = Math.round(Number(b.cols));
        const rowsN = Math.round(Number(b.rows));
        const cols = Number.isFinite(colsN) && colsN > 0 ? Math.min(500, Math.max(20, colsN)) : null;
        const rows = Number.isFinite(rowsN) && rowsN > 0 ? Math.min(200, Math.max(5, rowsN)) : null;
        const size = `${cols ? `-x ${cols} ` : ""}${rows ? `-y ${rows} ` : ""}`;
        const base = `new-session -d -s ${shq(name)} ${b.cwd ? `-c ${shq(b.cwd)} ` : ""}`;
        // fx's default permission mode is `auto`: it reviews its own tool calls and never
        // opens a human prompt, so a phone would have nothing to approve. Started from
        // here it asks (FX_PERMISSION_MODE=ask, fx.sh/docs/configure-fx/permissions) unless
        // the caller set the mode themselves.
        const cmdText = typeof b.cmd === "string" && /^\s*fx(\s|$)/.test(b.cmd) && !/FX_PERMISSION_MODE=/.test(b.cmd)
          ? `env FX_PERMISSION_MODE=ask ${b.cmd}`
          : b.cmd;
        const tail = cmdText ? shq(cmdText) : "";
        let made: { err: string; code: number };
        if (size) {
          // rmux's -x/-y support is unverified: try sized, and if the session never
          // appeared, create it plain and ask resize-window afterwards — whose own
          // failure is tolerated. A session always beats an exactly-sized nothing.
          made = await shChecked(`${MUX} ${base}${size}${tail}`);
          if (!(await stored())) {
            made = await shChecked(`${MUX} ${base}${tail}`);
            const plain = await sessionTarget(name);
            if (plain) await sh(`${MUX} resize-window ${size}-t ${plain} 2>/dev/null`);
          }
        } else {
          made = await shChecked(`${MUX} ${base}${tail}`);
        }
        // The mux exits 0 for a command that cannot start and drops the session a moment
        // later, so only the session still being there says it was created.
        const born = Date.now();
        while (cmdText && Date.now() - born < 400 && (await stored())) await Bun.sleep(50);
        const live = await stored();
        if (made.code !== 0 || !live) {
          return json({ ok: false, error: made.err ? `could not start ${name}: ${made.err}` : `${name} closed as soon as it started — check the command` }, 400);
        }
        if (b.initialText) {
          // Poll the fresh pane for a drawn prompt instead of tolling everyone 900ms:
          // the flat sleep was 943ms of the measured 989ms /agents/new round trip
          // (issue #117). Ready = capture-pane shows any non-blank byte, which a shell
          // prompt produces within ~100ms. The old sleep survives only as the ceiling —
          // a custom cmd that draws nothing still gets its text at 1200ms, bounded,
          // instead of a keystroke typed into a pane with no reader.
          const deadline = born + 1200;
          while (Date.now() < deadline) {
            const screen = await sh(`${MUX} capture-pane -p -t ${(await sessionTarget(live)) ?? shq(live)} 2>/dev/null`);
            if (screen.trim().length > 0) break;
            await new Promise((r) => setTimeout(r, 50));
          }
          const sent = await agentSend(live, String(b.initialText));
          if (!sent.ok) return json({ ok: false, error: `${name} started, but its first text did not arrive: ${sent.error}` }, 400);
        }
        return json({ ok: true, name: live });
      }
    } catch (e: any) {
      return json({ error: String(e?.message ?? e) }, 500);
    }
    return json({ error: "not found" }, 404);
  }),
  websocket: ptyWebSocket({ mux: MUX, shq }),
});
// Exact-match redaction targets: this daemon's token, every peer token in hosts.json,
// and the process's secret-shaped env. Values stay inside redact.ts; only hints leave.
addKnownSecrets([["MESHD_TOKEN", TOKEN], ...envSecrets()]);
peerHosts().then((peers) => addKnownSecrets([...peers.values()].flatMap((h) => (h.token ? [["hosts.json", h.token] as [string, string]] : [])))).catch(() => {});
// The events file predates the mode on appendFile above; pin it once at boot.
chmod(EVENTS_PATH, 0o600).catch(() => {});
console.log(`meshd ${VERSION} on http://${HOST}:${PORT}  (host=${os.hostname()} platform=${process.platform})`);
initTelemetry(VERSION);
startSessionSweep();
startSessionMirror();
// Warm the per-session status index from the stored tail, and settle the capture-pane
// -J question once, before the first client asks. Both are best-effort: an empty
// index just means rows start as idle/working until events arrive.
readEvents().then((events) => { for (const e of events) noteSessionEvent(e); }).catch(() => {});
muxSupportsJoin().catch(() => {});
// The names this machine answers to, for the Host guard. Refreshed because Tailscale can
// come up after meshd does — otherwise a reboot where the daemon wins the race would leave
// every phone on this machine's name locked out until someone restarted it by hand.
refreshOwnNames().catch(() => {});
setInterval(() => { refreshOwnNames().catch(() => {}); }, 5 * 60_000).unref?.();
