import { existsSync, readFileSync } from "node:fs";
import type { MemosBridge } from "./memos-bridge.js";
import type { ProjectCatalogEntry } from "./types.js";

const REPO_ROW_RE = /^\|\s*`~\/Projects\/((?:plugins\/)?([A-Za-z0-9][A-Za-z0-9._-]*))`\s*\|\s*(.*?)\s*\|$/;

interface RepoRow {
  name: string;
  ref: string;
  description: string;
}

function parseRepoRows(markdown: string): Map<string, RepoRow> {
  const map = new Map<string, RepoRow>();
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
    map.set(slug, { name: m[2]!, ref: `~/Projects/${path}`, description: m[3]!.trim() });
  }
  return map;
}

export function parseRepoDescriptionsFromMarkdown(markdown: string): Map<string, string> {
  const result = new Map<string, string>();
  for (const [slug, row] of parseRepoRows(markdown)) {
    if (row.description) result.set(slug, row.description);
  }
  return result;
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

    const repos = this.readRepos();
    const places = this.memos.isConfigured() ? await this.memos.listActivePlaces() : [];
    const merged = places.map((entry): ProjectCatalogEntry => {
      if (entry.kind !== "project") return entry;
      const row = repos.get(entry.slug.toLowerCase());
      if (!row) return entry;
      // Refresh only references emitted by the sync tool. Keep custom links
      // and the original stored Place unchanged, including on rollback.
      const matches = entry.ref === `~/Projects/${row.name}` || entry.ref === `~/Projects/plugins/${row.name}`;
      return {
        ...entry,
        ...(matches ? { ref: row.ref } : {}),
        ...(row.description ? { description: row.description } : {}),
      };
    });

    this.cache = { expiresAt: now + this.ttlMs, entries: merged };
    return merged;
  }

  private readRepos(): Map<string, RepoRow> {
    if (!this.reposCatalogPath || !existsSync(this.reposCatalogPath)) {
      return new Map();
    }
    try {
      const text = readFileSync(this.reposCatalogPath, "utf8");
      return parseRepoRows(text);
    } catch {
      return new Map();
    }
  }
}
