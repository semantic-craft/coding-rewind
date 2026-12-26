import { existsSync, readFileSync } from "node:fs";
import type { MemosBridge } from "./memos-bridge.js";
import type { ProjectCatalogEntry } from "./types.js";

const REPO_ROW_RE = /^\|\s*`~\/Projects\/([A-Za-z0-9._-]+)`\s*\|\s*(.*?)\s*\|$/;

export function parseRepoDescriptionsFromMarkdown(markdown: string): Map<string, string> {
  const map = new Map<string, string>();
  for (const line of markdown.split(/\r?\n/)) {
    const m = line.trim().match(REPO_ROW_RE);
    if (!m) continue;
    const repo = m[1]!.trim().toLowerCase();
    const desc = m[2]!.trim();
    if (repo && desc) map.set(repo, desc);
  }
  return map;
}

export class ProjectCatalogService {
  private cache: { expiresAt: number; entries: ProjectCatalogEntry[] } | null = null;

  constructor(
    private readonly memos: MemosBridge,
    private readonly reposCatalogPath: string,
    private readonly ttlMs = 300_000,
  ) {}

  invalidate(): void {
    this.cache = null;
  }

  async listProjects(forceRefresh = false): Promise<ProjectCatalogEntry[]> {
    const now = Date.now();
    if (!forceRefresh && this.cache && now < this.cache.expiresAt) {
      return this.cache.entries;
    }

    const repoDescriptions = this.readRepoDescriptions();
    const places = this.memos.isConfigured() ? await this.memos.listActivePlaces() : [];
    const merged = places.map((entry): ProjectCatalogEntry => {
      const desc = repoDescriptions.get(entry.slug.toLowerCase());
      return desc ? { ...entry, description: desc } : entry;
    });

    this.cache = { expiresAt: now + this.ttlMs, entries: merged };
    return merged;
  }

  private readRepoDescriptions(): Map<string, string> {
    if (!this.reposCatalogPath || !existsSync(this.reposCatalogPath)) {
      return new Map();
    }
    try {
      const text = readFileSync(this.reposCatalogPath, "utf8");
      return parseRepoDescriptionsFromMarkdown(text);
    } catch {
      return new Map();
    }
  }
}
