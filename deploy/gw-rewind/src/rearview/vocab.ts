/**
 * Zero-privacy closed-vocabulary schema, parsers, and formatters for Rearview.
 *
 * Every persisted token (root, waypoint, mark) is constrained to a compile-time
 * closed set so arbitrary strings (prompts, URLs, tokens, paths, tweet text) can
 * never enter the ledger or exports.
 */

export const ROOTS = ["mcp", "rewind_sync", "mobile_api", "auth"] as const;
export const WAYPOINTS = [
  "auth",
  "rate_limit",
  "sqlite",
  "tool_route",
  "x_fetch",
  "analyze",
  "memos_push",
  "dedup",
  "crash",
] as const;
export const MARKS = ["✓", "?", "!"] as const;

export type Root = (typeof ROOTS)[number];
export type Waypoint = (typeof WAYPOINTS)[number];
export type Mark = (typeof MARKS)[number];

export const MARK_RANK: Record<Mark, number> = {
  "✓": 0,
  "?": 1,
  "!": 2,
};

/** Hard upper bound on a serialized chain string to prevent oversized inputs. */
export const MAX_CHAIN_LENGTH = 512;

const ROOT_MAP: ReadonlyMap<string, Root> = new Map(ROOTS.map((r) => [r, r]));
const WAYPOINT_MAP: ReadonlyMap<string, Waypoint> = new Map(WAYPOINTS.map((w) => [w, w]));
const MARK_MAP: ReadonlyMap<string, Mark> = new Map(MARKS.map((m) => [m, m]));

const UTC_MINUTE_RE = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}Z$/;
const HEX_ID_RE = /^[0-9a-f]{1,16}$/;
const RECORD_KEYS = new Set(["time", "id", "chain", "mark"]);

export interface ChainStep {
  waypoint: Waypoint;
  mark: Mark;
}

export interface ParsedChain {
  root: Root;
  steps: ChainStep[];
}

export interface RearviewRecord {
  time: string;
  id: string;
  chain: string;
  mark: Mark;
}

export interface WaypointCounts {
  ok: number;
  unknown: number;
  fail: number;
}

export interface AnomalyCount {
  chain: string;
  mark: "?" | "!";
  count: number;
}

/**
 * Cross-repo snake_case summary schema emitted by `stats()`.
 */
export interface RearviewStats {
  service: string;
  host: string;
  enabled: boolean;
  total: number;
  by_mark: { "✓": number; "?": number; "!": number };
  unresolved_rate: number;
  by_waypoint: Record<Waypoint, WaypointCounts>;
  top_anomalies: AnomalyCount[];
  active_kill_switches: string[];
  crash_recovered: number;
  idle_polls_suppressed: number;
  active_inflight: number;
  bytes_active: number;
  lines_active: number;
  has_rotated: boolean;
}

/** Monotonic severity combiner: only degrades (`✓ -> ? -> !`), never upgrades. */
export function worseMark(a: Mark, b: Mark): Mark {
  return MARK_RANK[a] >= MARK_RANK[b] ? a : b;
}

/** Format a Date as UTC minute precision (`YYYY-MM-DDTHH:MMZ`). */
export function formatUtcMinute(date: Date = new Date()): string {
  return `${date.toISOString().slice(0, 16)}Z`;
}

/** Validate a UTC minute string strictly against format and calendar validity. */
export function isValidUtcMinute(value: unknown): value is string {
  if (typeof value !== "string" || value.length !== 17 || !UTC_MINUTE_RE.test(value)) {
    return false;
  }
  const ms = Date.parse(value);
  if (!Number.isFinite(ms)) return false;
  return formatUtcMinute(new Date(ms)) === value;
}

/** Validate a compact lowercase hexadecimal trace identifier (1-16 chars). */
export function isValidTraceId(value: unknown): value is string {
  return typeof value === "string" && value.length >= 1 && value.length <= 16 && HEX_ID_RE.test(value);
}

/** Format a closed-vocabulary trajectory chain joined by `>`. */
export function formatChain(root: Root, steps: ReadonlyArray<ChainStep>): string {
  if (steps.length === 0) return root;
  const parts: string[] = [root];
  for (const step of steps) {
    parts.push(step.mark === "✓" ? step.waypoint : `${step.waypoint}${step.mark}`);
  }
  return parts.join(">");
}

/** Fail-closed parser for `Root`. */
export function parseRoot(v: unknown): Root | null {
  return typeof v === "string" ? (ROOT_MAP.get(v) ?? null) : null;
}

/** Fail-closed parser for `Waypoint`. */
export function parseWaypoint(v: unknown): Waypoint | null {
  return typeof v === "string" ? (WAYPOINT_MAP.get(v) ?? null) : null;
}

/** Fail-closed parser for `Mark`. */
export function parseMark(v: unknown): Mark | null {
  return typeof v === "string" ? (MARK_MAP.get(v) ?? null) : null;
}

/**
 * Fail-closed parser for a serialized trajectory chain.
 * Index 0 must strictly match `ROOTS`; indices >= 1 must strictly match
 * `WAYPOINTS` with an optional trailing `?` or `!` suffix.
 */
export function parseChainSegments(chain: string): ParsedChain | null {
  if (typeof chain !== "string" || chain.length === 0 || chain.length > MAX_CHAIN_LENGTH) {
    return null;
  }
  const segments = chain.split(">");
  const root = parseRoot(segments[0]);
  if (!root) return null;

  const steps: ChainStep[] = [];
  for (let i = 1; i < segments.length; i += 1) {
    const seg = segments[i]!;
    if (seg.length === 0) return null;
    const lastChar = seg[seg.length - 1];
    let waypointName = seg;
    let mark: Mark = "✓";
    if (lastChar === "?" || lastChar === "!") {
      waypointName = seg.slice(0, -1);
      mark = lastChar;
    }
    const waypoint = parseWaypoint(waypointName);
    if (!waypoint) return null;
    steps.push({ waypoint, mark });
  }
  return { root, steps };
}

export function isPlainObject(value: unknown): value is Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    return false;
  }
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

/**
 * Fail-closed parser for a persisted `RearviewRecord`.
 * Rejects extra unknown fields, oversized strings, bad timestamps, invalid ids,
 * unknown marks, and any chain segment outside the closed vocabularies.
 */
export function parseRecord(raw: unknown): RearviewRecord | null {
  if (!isPlainObject(raw)) return null;
  const keys = Object.keys(raw);
  if (keys.length !== RECORD_KEYS.size) return null;
  for (const key of keys) {
    if (!RECORD_KEYS.has(key)) return null;
  }

  const time = raw.time;
  const id = raw.id;
  const chain = raw.chain;
  const mark = parseMark(raw.mark);

  if (!isValidUtcMinute(time)) return null;
  if (!isValidTraceId(id)) return null;
  if (mark === null) return null;
  if (typeof chain !== "string" || parseChainSegments(chain) === null) return null;

  return { time, id, chain, mark };
}

/** Create a zero-initialized `by_waypoint` map containing every closed Waypoint. */
export function createEmptyWaypointCounts(): Record<Waypoint, WaypointCounts> {
  const counts = {} as Record<Waypoint, WaypointCounts>;
  for (const wp of WAYPOINTS) {
    counts[wp] = { ok: 0, unknown: 0, fail: 0 };
  }
  return counts;
}

/**
 * Format records as strictly local public 4-column TSV:
 * `<time>\t<id>\t<chain>\t<mark>\n` (no headers, no extra columns).
 */
export function formatFreezeText(records: ReadonlyArray<RearviewRecord>): string {
  let out = "";
  for (const record of records) {
    const valid = parseRecord(record);
    if (!valid) continue;
    out += `${valid.time}\t${valid.id}\t${valid.chain}\t${valid.mark}\n`;
  }
  return out;
}
