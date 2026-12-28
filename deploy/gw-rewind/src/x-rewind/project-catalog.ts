import { existsSync, readFileSync } from "node:fs";
import type { MemosBridge } from "./memos-bridge.js";
import type { ProjectCatalogEntry } from "./types.js";

const REPO_ROW_RE = /^\|\s*`~\/Projects\/((?:plugins\/)?([A-Za-z0-9][A-Za-z0-9._-]*))`\s*\|\s*(.*?)\s*\|$/;

export function parseRepoDescriptionsFromMarkdown(markdown: string): Map<string, string> {
  const map = new Map<string, string>();
  const paths = new Map<string, string>();
  for (const line of markdown.split(/\r?\n/)) {
    const m = line.trim().match(REPO_ROW_RE);
    if (!m) continue;
    // Use the same leaf slug and collision rules as sync-repo-places.py.
    const path = m[1]!;
    const leaf = m[2]!.toLowerCase();
    const slug = leaf.replace(/[^a-z0-9]+/g, "-").replace(/-$/, "");
    if (leaf === "plugins" || slug.length > 28) continue;
    if (paths.has(slug) && paths.get(slug) !== path) {
      paths.set(slug, "");
      map.delete(slug);
      continue;
    }
    paths.set(slug, path);
    const desc = m[3]!.trim();
    if (desc) map.set(slug, desc);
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
