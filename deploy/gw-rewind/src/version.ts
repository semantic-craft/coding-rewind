import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const parsed: { version?: unknown } = require("../package.json");

if (typeof parsed.version !== "string" || !parsed.version) {
  throw new Error("gw-rewind package version is missing.");
}

export const GW_REWIND_VERSION = parsed.version;
