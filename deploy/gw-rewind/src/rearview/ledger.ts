/**
 * Zero-privacy async buffered Rearview trajectory ledger.
 *
 * Design invariants:
 * - Zero synchronous disk I/O on request hot paths (`begin`, `step`, `finish`, `recordIdlePoll`).
 * - Bounded 2-generation storage (`ledger.jsonl` + `ledger.1.jsonl`), never unbounded scans.
 * - Atomic `inflight.json` checkpointing for crash recovery (`<root>[>...]>crash?`).
 * - Fail-closed validation on both ingestion and replay so unknown strings never leak.
 * - Dynamic kill switch (`CODING_REWIND_NO_GW_REARVIEW=1`) evaluated live without restart.
 */

import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  MAX_CHAIN_LENGTH,
  MARK_RANK,
  WAYPOINTS,
  createEmptyWaypointCounts,
  formatChain,
  formatFreezeText,
  formatUtcMinute,
  isPlainObject,
  isValidTraceId,
  isValidUtcMinute,
  parseChainSegments,
  parseMark,
  parseRecord,
  parseRoot,
  parseWaypoint,
  worseMark,
  type AnomalyCount,
  type ChainStep,
  type Mark,
  type RearviewRecord,
  type RearviewStats,
  type Root,
  type Waypoint,
  type WaypointCounts,
} from "./vocab.js";

export const DEFAULT_MAX_BYTES = 2 * 1024 * 1024;
export const DEFAULT_MAX_LINES = 16_384;
export const DEFAULT_FLUSH_INTERVAL_MS = 500;
export const DEFAULT_RING_SIZE = 512;
export const DEFAULT_MAX_LINE_BYTES = 4096;

const LEDGER_FILE = "ledger.jsonl";
const LEDGER_ROTATED_FILE = "ledger.1.jsonl";
const INFLIGHT_FILE = "inflight.json";
const MAX_INFLIGHT_FILE_BYTES = 512 * 1024;
const MAX_INFLIGHT_STEPS = 16;
const INFLIGHT_KEYS = new Set(["version", "slots"]);
const SLOT_KEYS = new Set(["id", "time", "root", "steps", "mark"]);
const STEP_KEYS = new Set(["waypoint", "mark"]);

export interface RearviewLedgerOptions {
  dir: string;
  service?: string;
  host?: string;
  maxBytes?: number;
  maxLines?: number;
  flushIntervalMs?: number;
  ringSize?: number;
  maxLineBytes?: number;
  /** When true, never creates directories/files, starts timers, or mutates `inflight.json`. */
  readOnly?: boolean;
  isEnabled?: () => boolean;
  getActiveKillSwitches?: () => string[];
  now?: () => Date;
}

export interface RearviewTrace {
  readonly id: string;
  step(waypoint: Waypoint, mark?: Mark): void;
  finish(mark?: Mark): void;
}

export interface CloseOptions {
  /** Finish still-open traces with `"?"` before flushing. Defaults to `true`. */
  markUnfinished?: boolean;
}

interface InflightEntry {
  id: string;
  time: string;
  root: Root;
  steps: ChainStep[];
  stepIndex: Map<Waypoint, number>;
  mark: Mark;
  finished: boolean;
}

interface SerializedInflightSlot {
  id: string;
  time: string;
  root: Root;
  steps: ChainStep[];
  mark: Mark;
}

interface SerializedInflightFile {
  version: 1;
  slots: SerializedInflightSlot[];
}

interface LoadedLedgerFile {
  exists: boolean;
  records: RearviewRecord[];
  byteCount: number;
  lineCount: number;
}

interface LoadedInflightFile {
  exists: boolean;
  slots: SerializedInflightSlot[];
  hadInvalid: boolean;
}

const NOOP_TRACE: RearviewTrace = {
  id: "",
  step(): void {
    // Intentional fail-closed or disabled no-op.
  },
  finish(): void {
    // Intentional fail-closed or disabled no-op.
  },
};

function isEnoent(err: unknown): boolean {
  return (
    typeof err === "object" &&
    err !== null &&
    "code" in err &&
    (err as { code?: unknown }).code === "ENOENT"
  );
}

function defaultIsEnabled(): boolean {
  return process.env.CODING_REWIND_NO_GW_REARVIEW !== "1";
}

function defaultKillSwitches(): string[] {
  return process.env.CODING_REWIND_NO_GW_REARVIEW === "1" ? ["CODING_REWIND_NO_GW_REARVIEW"] : [];
}

function hasExactKeys(obj: Record<string, unknown>, allowed: ReadonlySet<string>): boolean {
  const keys = Object.keys(obj);
  if (keys.length !== allowed.size) return false;
  for (const key of keys) {
    if (!allowed.has(key)) return false;
  }
  return true;
}

function parseInflightSlot(raw: unknown): SerializedInflightSlot | null {
  if (!isPlainObject(raw) || !hasExactKeys(raw, SLOT_KEYS)) return null;
  if (!isValidTraceId(raw.id)) return null;
  if (!isValidUtcMinute(raw.time)) return null;
  const root = parseRoot(raw.root);
  if (!root) return null;
  const mark = parseMark(raw.mark);
  if (mark === null) return null;
  if (!Array.isArray(raw.steps) || raw.steps.length > MAX_INFLIGHT_STEPS) return null;

  const steps: ChainStep[] = [];
  for (const rawStep of raw.steps) {
    if (!isPlainObject(rawStep) || !hasExactKeys(rawStep, STEP_KEYS)) return null;
    const waypoint = parseWaypoint(rawStep.waypoint);
    const stepMark = parseMark(rawStep.mark);
    if (!waypoint || stepMark === null) return null;
    steps.push({ waypoint, mark: stepMark });
  }

  return { id: raw.id, time: raw.time, root, steps, mark };
}

function parseInflightFile(raw: unknown): { slots: SerializedInflightSlot[]; hadInvalid: boolean } {
  if (!isPlainObject(raw) || !hasExactKeys(raw, INFLIGHT_KEYS)) {
    return { slots: [], hadInvalid: true };
  }
  if (raw.version !== 1 || !Array.isArray(raw.slots)) {
    return { slots: [], hadInvalid: true };
  }

  const slots: SerializedInflightSlot[] = [];
  let hadInvalid = false;
  for (const rawSlot of raw.slots) {
    const slot = parseInflightSlot(rawSlot);
    if (!slot) {
      hadInvalid = true;
      continue;
    }
    slots.push(slot);
  }
  return { slots, hadInvalid };
}

/**
 * Process-local Rearview trajectory ledger backed by bounded JSONL files and
 * atomic `inflight.json` checkpointing.
 */
export class RearviewLedger {
  private readonly dir: string;
  private readonly service: string;
  private readonly host: string;
  private readonly maxBytes: number;
  private readonly maxLines: number;
  private readonly flushIntervalMs: number;
  private readonly ringSize: number;
  private readonly maxLineBytes: number;
  private readonly readOnly: boolean;
  private readonly isEnabled: () => boolean;
  private readonly getActiveKillSwitches: () => string[];
  private readonly now: () => Date;

  private readonly ring: Array<RearviewRecord | undefined>;
  private ringWriteIdx = 0;
  private ringCount = 0;

  private total = 0;
  private readonly byMark: { "✓": number; "?": number; "!": number } = { "✓": 0, "?": 0, "!": 0 };
  private readonly byWaypoint: Record<Waypoint, WaypointCounts> = createEmptyWaypointCounts();
  private readonly anomalyCounts = new Map<string, AnomalyCount>();

  private crashRecovered = 0;
  private idlePollsSuppressed = 0;
  private bytesActive = 0;
  private linesActive = 0;
  private hasRotated = false;

  private readonly inflight = new Map<string, InflightEntry>();
  private inflightDirty = false;
  private pending: RearviewRecord[] = [];
  private flushTimer: NodeJS.Timeout | null = null;
  private flushChain: Promise<void> = Promise.resolve();
  private opened = false;
  private closed = false;

  constructor(options: RearviewLedgerOptions) {
    this.dir = options.dir;
    this.service = options.service ?? "gw-rewind";
    this.host = options.host ?? os.hostname();
    this.maxBytes = Math.max(1, options.maxBytes ?? DEFAULT_MAX_BYTES);
    this.maxLines = Math.max(1, options.maxLines ?? DEFAULT_MAX_LINES);
    this.flushIntervalMs = Math.max(10, options.flushIntervalMs ?? DEFAULT_FLUSH_INTERVAL_MS);
    this.ringSize = Math.max(1, options.ringSize ?? DEFAULT_RING_SIZE);
    this.maxLineBytes = Math.max(64, options.maxLineBytes ?? DEFAULT_MAX_LINE_BYTES);
    this.readOnly = options.readOnly ?? false;
    this.isEnabled = options.isEnabled ?? defaultIsEnabled;
    this.getActiveKillSwitches = options.getActiveKillSwitches ?? defaultKillSwitches;
    this.now = options.now ?? (() => new Date());
    this.ring = new Array<RearviewRecord | undefined>(this.ringSize);
  }

  /** Construct and open a `RearviewLedger`. */
  static async open(options: RearviewLedgerOptions): Promise<RearviewLedger> {
    const ledger = new RearviewLedger(options);
    return ledger.open();
  }

  /** Open a read-only offline snapshot without mutating files or starting timers. */
  static async readOfflineSnapshot(
    options: Omit<RearviewLedgerOptions, "readOnly">,
  ): Promise<RearviewLedger> {
    return RearviewLedger.open({ ...options, readOnly: true });
  }

  /**
   * Load bounded 2-generation ledger history, recover residual `inflight.json`
   * slots (when writable and enabled), and start the periodic async flush timer.
   */
  async open(): Promise<this> {
    if (this.opened) return this;
    this.opened = true;

    if (!this.readOnly) {
      await fs.promises.mkdir(this.dir, { recursive: true, mode: 0o700 });
    }

    const rotated = await this.readLedgerFile(path.join(this.dir, LEDGER_ROTATED_FILE));
    if (rotated.exists) {
      this.hasRotated = true;
      for (const record of rotated.records) {
        this.ingestRecord(record);
      }
    }

    const active = await this.readLedgerFile(path.join(this.dir, LEDGER_FILE));
    if (active.exists) {
      this.bytesActive = active.byteCount;
      this.linesActive = active.lineCount;
      for (const record of active.records) {
        this.ingestRecord(record);
      }
    }

    const loadedInflight = await this.readInflightFile();
    if (this.readOnly) {
      for (const slot of loadedInflight.slots) {
        this.inflight.set(slot.id, this.entryFromSlot(slot));
      }
      return this;
    }

    if (loadedInflight.exists && this.isEnabled()) {
      for (const slot of loadedInflight.slots) {
        let slotMark = worseMark(slot.mark, "?");
        for (const step of slot.steps) {
          slotMark = worseMark(slotMark, step.mark);
        }
        const crashSteps: ChainStep[] = [...slot.steps, { waypoint: "crash", mark: "?" }];
        const chain = formatChain(slot.root, crashSteps);
        const candidate: RearviewRecord = {
          time: slot.time,
          id: slot.id,
          chain,
          mark: slotMark,
        };
        const valid = parseRecord(candidate);
        if (!valid) continue;
        this.crashRecovered += 1;
        this.enqueueRecord(valid);
      }
      if (loadedInflight.slots.length > 0 || loadedInflight.hadInvalid) {
        this.inflightDirty = true;
      }
    }

    this.flushTimer = setInterval(() => {
      void this.flush().catch(() => {
        // Keep background timer free of unhandled rejections; explicit flush callers still see errors.
      });
    }, this.flushIntervalMs);
    this.flushTimer.unref();

    return this;
  }

  /**
   * Begin a new in-flight trace for a closed `Root`.
   * Unknown roots, disabled kill switches, closed ledgers, and read-only mode
   * all fail closed by returning a no-op trace handle.
   */
  begin(root: Root): RearviewTrace {
    if (this.readOnly || this.closed || !this.isEnabled()) {
      return NOOP_TRACE;
    }
    const validRoot = parseRoot(root);
    if (!validRoot) {
      return NOOP_TRACE;
    }

    let id = crypto.randomBytes(6).toString("hex");
    while (this.inflight.has(id)) {
      id = crypto.randomBytes(6).toString("hex");
    }

    const entry: InflightEntry = {
      id,
      time: formatUtcMinute(this.now()),
      root: validRoot,
      steps: [],
      stepIndex: new Map<Waypoint, number>(),
      mark: "✓",
      finished: false,
    };

    this.inflight.set(id, entry);
    this.inflightDirty = true;

    return {
      id,
      step: (waypoint: Waypoint, mark: Mark = "✓"): void => {
        this.recordStep(entry, waypoint, mark);
      },
      finish: (mark?: Mark): void => {
        if (entry.finished) return;
        if (!this.isEnabled()) {
          entry.finished = true;
          this.inflight.delete(entry.id);
          this.inflightDirty = true;
          return;
        }
        this.finishEntry(entry, mark);
      },
    };
  }

  /** Increment `idle_polls_suppressed` in memory without writing any ledger rows. */
  recordIdlePoll(_root?: Root): void {
    if (this.readOnly || this.closed || !this.isEnabled()) return;
    this.idlePollsSuppressed += 1;
  }

  /**
   * Serialize and perform an async flush of pending ledger rows and dirty
   * `inflight.json` checkpoints. Concurrent callers never interleave.
   */
  flush(): Promise<void> {
    if (this.readOnly) return Promise.resolve();
    const next = this.flushChain.then(() => this.performFlush());
    this.flushChain = next.catch(() => {
      // Keep subsequent flushes runnable after a transient failure.
    });
    return next;
  }

  /** Deterministic alias awaiting `flush()`. */
  flushNow(): Promise<void> {
    return this.flush();
  }

  /**
   * Stop the periodic flush timer, optionally finish all still-open traces as
   * `"?"` (default `true`), and await the final flush.
   */
  async close(opts?: CloseOptions): Promise<void> {
    if (this.flushTimer !== null) {
      clearInterval(this.flushTimer);
      this.flushTimer = null;
    }
    if (this.readOnly) {
      this.closed = true;
      return;
    }

    const markUnfinished = opts?.markUnfinished ?? true;
    if (markUnfinished && this.isEnabled()) {
      for (const entry of Array.from(this.inflight.values())) {
        if (!entry.finished) {
          this.finishEntry(entry, "?");
        }
      }
    }

    this.closed = true;
    await this.flush();
  }

  /** Return the cross-repo `snake_case` summary snapshot. */
  stats(): RearviewStats {
    const byWaypoint = createEmptyWaypointCounts();
    for (const wp of WAYPOINTS) {
      const src = this.byWaypoint[wp];
      byWaypoint[wp] = { ok: src.ok, unknown: src.unknown, fail: src.fail };
    }

    const topAnomalies = Array.from(this.anomalyCounts.values())
      .sort((a, b) => {
        if (b.count !== a.count) return b.count - a.count;
        const rankDiff = MARK_RANK[b.mark] - MARK_RANK[a.mark];
        if (rankDiff !== 0) return rankDiff;
        return a.chain < b.chain ? -1 : a.chain > b.chain ? 1 : 0;
      })
      .slice(0, 10)
      .map((item) => ({ chain: item.chain, mark: item.mark, count: item.count }));

    const total = this.total;
    const unresolved = this.byMark["?"] + this.byMark["!"];

    return {
      service: this.service,
      host: this.host,
      enabled: this.isEnabled(),
      total,
      by_mark: {
        "✓": this.byMark["✓"],
        "?": this.byMark["?"],
        "!": this.byMark["!"],
      },
      unresolved_rate: total === 0 ? 0 : unresolved / total,
      by_waypoint: byWaypoint,
      top_anomalies: topAnomalies,
      active_kill_switches: [...this.getActiveKillSwitches()],
      crash_recovered: this.crashRecovered,
      idle_polls_suppressed: this.idlePollsSuppressed,
      active_inflight: this.inflight.size,
      bytes_active: this.bytesActive,
      lines_active: this.linesActive,
      has_rotated: this.hasRotated,
    };
  }

  /**
   * Return the most recent records in newest-first order for quick inspection.
   * `limit` is clamped to `[1, ringSize]`.
   */
  show(limit = 50): RearviewRecord[] {
    const cap = this.clampLimit(limit);
    const take = Math.min(cap, this.ringCount);
    const out: RearviewRecord[] = [];
    for (let i = 0; i < take; i += 1) {
      const idx = (this.ringWriteIdx - 1 - i + this.ringSize) % this.ringSize;
      const rec = this.ring[idx];
      if (rec) out.push({ ...rec });
    }
    return out;
  }

  /**
   * Return a strictly local public 4-column TSV export of the most recent
   * records in chronological (oldest-to-newest) order. `limit` is clamped to `[1, ringSize]`.
   */
  freeze(limit: number = this.ringSize): string {
    const cap = this.clampLimit(limit);
    const take = Math.min(cap, this.ringCount);
    const start = (this.ringWriteIdx - take + this.ringSize) % this.ringSize;
    const records: RearviewRecord[] = [];
    for (let i = 0; i < take; i += 1) {
      const idx = (start + i) % this.ringSize;
      const rec = this.ring[idx];
      if (rec) records.push(rec);
    }
    return formatFreezeText(records);
  }

  private clampLimit(limit: number): number {
    if (!Number.isFinite(limit)) return this.ringSize;
    return Math.min(this.ringSize, Math.max(1, Math.floor(limit)));
  }

  private entryFromSlot(slot: SerializedInflightSlot): InflightEntry {
    const stepIndex = new Map<Waypoint, number>();
    const steps: ChainStep[] = [];
    for (const step of slot.steps) {
      const existing = stepIndex.get(step.waypoint);
      if (existing !== undefined) {
        steps[existing]!.mark = worseMark(steps[existing]!.mark, step.mark);
      } else {
        stepIndex.set(step.waypoint, steps.length);
        steps.push({ waypoint: step.waypoint, mark: step.mark });
      }
    }
    return {
      id: slot.id,
      time: slot.time,
      root: slot.root,
      steps,
      stepIndex,
      mark: slot.mark,
      finished: false,
    };
  }

  private recordStep(entry: InflightEntry, waypoint: Waypoint, rawMark: Mark): void {
    if (entry.finished) return;
    if (!this.isEnabled()) return;

    const mark = parseMark(rawMark) ?? "?";
    const validWaypoint = parseWaypoint(waypoint);
    if (!validWaypoint) {
      entry.mark = worseMark(entry.mark, "?");
      this.inflightDirty = true;
      return;
    }

    const existingIdx = entry.stepIndex.get(validWaypoint);
    if (existingIdx !== undefined) {
      entry.steps[existingIdx]!.mark = worseMark(entry.steps[existingIdx]!.mark, mark);
    } else {
      entry.stepIndex.set(validWaypoint, entry.steps.length);
      entry.steps.push({ waypoint: validWaypoint, mark });
    }
    entry.mark = worseMark(entry.mark, mark);
    this.inflightDirty = true;
  }

  private finishEntry(entry: InflightEntry, explicitMark?: Mark): void {
    if (entry.finished) return;
    entry.finished = true;
    this.inflight.delete(entry.id);
    this.inflightDirty = true;

    let finalMark = entry.mark;
    for (const step of entry.steps) {
      finalMark = worseMark(finalMark, step.mark);
    }
    if (explicitMark !== undefined) {
      finalMark = worseMark(finalMark, parseMark(explicitMark) ?? "?");
    } else if (entry.steps.length === 0) {
      finalMark = worseMark(finalMark, "?");
    }

    const chain = formatChain(entry.root, entry.steps);
    if (chain.length > MAX_CHAIN_LENGTH) {
      return;
    }
    const record = parseRecord({
      time: entry.time,
      id: entry.id,
      chain,
      mark: finalMark,
    });
    if (!record) return;
    this.enqueueRecord(record);
  }

  private enqueueRecord(record: RearviewRecord): void {
    this.ingestRecord(record);
    this.pending.push(record);
  }

  private ingestRecord(record: RearviewRecord): void {
    const parsedChain = parseChainSegments(record.chain);
    if (!parsedChain) return;

    this.total += 1;
    this.byMark[record.mark] += 1;

    for (const step of parsedChain.steps) {
      const bucket = this.byWaypoint[step.waypoint];
      if (step.mark === "✓") bucket.ok += 1;
      else if (step.mark === "?") bucket.unknown += 1;
      else bucket.fail += 1;
    }

    if (record.mark === "?" || record.mark === "!") {
      const key = `${record.mark}\0${record.chain}`;
      const existing = this.anomalyCounts.get(key);
      if (existing) {
        existing.count += 1;
      } else {
        this.anomalyCounts.set(key, { chain: record.chain, mark: record.mark, count: 1 });
      }
    }

    this.ring[this.ringWriteIdx] = record;
    this.ringWriteIdx = (this.ringWriteIdx + 1) % this.ringSize;
    if (this.ringCount < this.ringSize) {
      this.ringCount += 1;
    }
  }

  private async performFlush(): Promise<void> {
    if (!this.isEnabled()) return;

    if (this.pending.length > 0) {
      const batch = this.pending.splice(0);
      let writtenCount = 0;
      try {
        writtenCount = await this.appendBatchWithRotation(batch);
      } catch (err) {
        if (writtenCount < batch.length) {
          this.pending.unshift(...batch.slice(writtenCount));
        }
        throw err;
      }
    }

    if (this.inflightDirty) {
      await this.writeInflightAtomic();
    }
  }

  private async appendBatchWithRotation(batch: RearviewRecord[]): Promise<number> {
    const activePath = path.join(this.dir, LEDGER_FILE);
    let chunkLines: string[] = [];
    let chunkBytes = 0;
    let projectedBytes = this.bytesActive;
    let projectedLines = this.linesActive;
    let writtenCount = 0;

    const flushChunk = async (): Promise<void> => {
      if (chunkLines.length === 0) return;
      const payload = chunkLines.join("");
      await fs.promises.appendFile(activePath, payload, { encoding: "utf8", mode: 0o600 });
      this.bytesActive += chunkBytes;
      this.linesActive += chunkLines.length;
      writtenCount += chunkLines.length;
      projectedBytes = this.bytesActive;
      projectedLines = this.linesActive;
      chunkLines = [];
      chunkBytes = 0;
    };

    for (const record of batch) {
      const line = `${JSON.stringify(record)}\n`;
      const lineBytes = Buffer.byteLength(line, "utf8");
      if (
        projectedLines > 0 &&
        (projectedBytes + lineBytes > this.maxBytes || projectedLines + 1 > this.maxLines)
      ) {
        await flushChunk();
        await this.rotateLocked();
        projectedBytes = 0;
        projectedLines = 0;
      }
      chunkLines.push(line);
      chunkBytes += lineBytes;
      projectedBytes += lineBytes;
      projectedLines += 1;
    }

    await flushChunk();
    return writtenCount;
  }

  private async rotateLocked(): Promise<void> {
    const activePath = path.join(this.dir, LEDGER_FILE);
    const rotatedPath = path.join(this.dir, LEDGER_ROTATED_FILE);
    try {
      await fs.promises.rename(activePath, rotatedPath);
      this.hasRotated = true;
    } catch (err) {
      if (!isEnoent(err)) throw err;
    }
    this.bytesActive = 0;
    this.linesActive = 0;
  }

  private async writeInflightAtomic(): Promise<void> {
    const targetPath = path.join(this.dir, INFLIGHT_FILE);
    const tmpPath = path.join(this.dir, `${INFLIGHT_FILE}.tmp.${process.pid}`);
    const payload: SerializedInflightFile = {
      version: 1,
      slots: Array.from(this.inflight.values()).map((entry) => ({
        id: entry.id,
        time: entry.time,
        root: entry.root,
        steps: entry.steps.map((step) => ({ waypoint: step.waypoint, mark: step.mark })),
        mark: entry.mark,
      })),
    };

    this.inflightDirty = false;
    try {
      await fs.promises.writeFile(tmpPath, JSON.stringify(payload), {
        encoding: "utf8",
        mode: 0o600,
      });
      await fs.promises.rename(tmpPath, targetPath);
    } catch (err) {
      this.inflightDirty = true;
      await fs.promises.unlink(tmpPath).catch(() => {});
      throw err;
    }
  }

  private async readLedgerFile(filePath: string): Promise<LoadedLedgerFile> {
    let exists = false;
    try {
      const stat = await fs.promises.stat(filePath);
      if (!stat.isFile()) {
        return { exists: false, records: [], byteCount: 0, lineCount: 0 };
      }
      exists = true;
    } catch (err) {
      if (isEnoent(err)) {
        return { exists: false, records: [], byteCount: 0, lineCount: 0 };
      }
      throw err;
    }

    const records: RearviewRecord[] = [];
    let byteCount = 0;
    let lineCount = 0;
    let dropping = false;
    let lineChunks: Buffer[] = [];
    let lineBytes = 0;

    const consumeLine = (): void => {
      if (dropping) {
        lineCount += 1;
        dropping = false;
        return;
      }
      if (lineBytes === 0) return;
      let buf = lineChunks.length === 1 ? lineChunks[0]! : Buffer.concat(lineChunks, lineBytes);
      lineChunks = [];
      lineBytes = 0;
      if (buf.length > 0 && buf[buf.length - 1] === 0x0d) {
        buf = buf.subarray(0, buf.length - 1);
      }
      if (buf.length === 0) return;
      lineCount += 1;
      if (buf.length > this.maxLineBytes) return;

      try {
        const parsed: unknown = JSON.parse(buf.toString("utf8"));
        const record = parseRecord(parsed);
        if (record) records.push(record);
      } catch {
        // Fail closed: skip malformed lines silently.
      }
    };

    const stream = fs.createReadStream(filePath);
    for await (const rawChunk of stream) {
      const chunk = Buffer.isBuffer(rawChunk) ? rawChunk : Buffer.from(rawChunk);
      byteCount += chunk.length;
      let offset = 0;
      while (offset < chunk.length) {
        const nl = chunk.indexOf(0x0a, offset);
        const end = nl === -1 ? chunk.length : nl;
        const segment = chunk.subarray(offset, end);

        if (!dropping && segment.length > 0) {
          if (lineBytes + segment.length > this.maxLineBytes) {
            lineChunks = [];
            lineBytes = 0;
            dropping = true;
          } else {
            lineChunks.push(segment);
            lineBytes += segment.length;
          }
        }

        if (nl === -1) break;
        consumeLine();
        offset = nl + 1;
      }
    }

    if (dropping || lineBytes > 0) {
      consumeLine();
    }

    return { exists, records, byteCount, lineCount };
  }

  private async readInflightFile(): Promise<LoadedInflightFile> {
    const filePath = path.join(this.dir, INFLIGHT_FILE);
    let stat: fs.Stats;
    try {
      stat = await fs.promises.stat(filePath);
    } catch (err) {
      if (isEnoent(err)) {
        return { exists: false, slots: [], hadInvalid: false };
      }
      throw err;
    }

    if (!stat.isFile()) {
      return { exists: false, slots: [], hadInvalid: false };
    }
    if (stat.size > MAX_INFLIGHT_FILE_BYTES) {
      return { exists: true, slots: [], hadInvalid: true };
    }

    try {
      const text = await fs.promises.readFile(filePath, "utf8");
      const parsed: unknown = JSON.parse(text);
      const result = parseInflightFile(parsed);
      return { exists: true, slots: result.slots, hadInvalid: result.hadInvalid };
    } catch {
      return { exists: true, slots: [], hadInvalid: true };
    }
  }
}
