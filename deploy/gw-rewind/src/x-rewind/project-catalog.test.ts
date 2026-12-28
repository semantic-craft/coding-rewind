import { strict as assert } from "node:assert";
import { it } from "node:test";
import { parseRepoDescriptionsFromMarkdown } from "./project-catalog.js";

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
