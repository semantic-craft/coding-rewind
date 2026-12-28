import { strict as assert } from "node:assert";
import { it } from "node:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { MemosBridge } from "./memos-bridge.js";
import { parseRepoDescriptionsFromMarkdown, ProjectCatalogService } from "./project-catalog.js";

it("matches plugin rows to their original Place slugs without conflating roots", () => {
  const rows = [
    "| `~/Projects/plugins/AGY-Demo` | Read |",
    "| `~/Projects/tool_kit` | Tools |",
    "| `~/Projects/plugins` | Container |",
    "| `~/Projects/plugins/../escape` | Invalid |",
    "| `~/Projects/plugins/.private` | Hidden |",
    "| `~/Projects/plugins/foo/ui` | Too deep |",
    "| `~/Projects/plugins/note-demo` | Writing |",
    "| `~/Projects/note-demo` | Collision |",
  ];
  assert.deepEqual([...parseRepoDescriptionsFromMarkdown(rows.join("\n"))], [
    ["agy-demo", "Read"],
    ["tool-kit", "Tools"],
  ]);
});

it("shows the live path only for matching project references and follows rollback", async t => {
  const dir = mkdtempSync(join(tmpdir(), "catalog-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const file = join(dir, "REPOS.md");
  const flat = "~/Projects/Editor";
  const grouped = "~/Projects/plugins/Editor";
  const custom = "https://example.org/work";
  let stored = flat;
  const bridge = new MemosBridge({
    baseUrl: "http://127.0.0.1",
    token: "fixture",
    fetchFn: async () => Response.json({ memos: ["project/editor", "person/editor", "topic/editor", "project/another"].map(
      place => ({ content: "#rewind/place #" + place + "\n> **Ref:** " + (place === "project/another" ? custom : stored) })
    ) }),
  });
  const catalog = new ProjectCatalogService(bridge, file);
  const row = (path: string) => "| `" + path + "` | Editor details |";
  for (const target of [grouped, flat]) {
    writeFileSync(file, [row(target), row("~/Projects/plugins/another")].join("\n"));
    const records = await catalog.listProjects(true);
    const project = records.find(entry => entry.place === "project/editor");
    assert.equal(project?.ref, target);
    assert.equal(project?.description, "Editor details");
    assert.equal(records.find(entry => entry.place === "project/another")?.ref, custom);
    for (const entry of records.filter(item => item.kind !== "project")) {
      assert.equal(entry.ref, stored);
      assert.equal(entry.description, undefined);
    }
    stored = target;
  }
  writeFileSync(file, [row(flat), row(grouped)].join("\n"));
  const ambiguous = (await catalog.listProjects(true)).find(entry => entry.place === "project/editor");
  assert.equal(ambiguous?.ref, stored);
  assert.equal(ambiguous?.description, undefined);
});
