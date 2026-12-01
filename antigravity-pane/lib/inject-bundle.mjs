// SPDX-License-Identifier: MIT

import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const INJECT_DIR = join(dirname(fileURLToPath(import.meta.url)), 'inject');

export const DEFAULT_INJECT_PARTS = Object.freeze([
  join(INJECT_DIR, 'core.js'),
  join(INJECT_DIR, 'canvas-overlay.js'),
]);

export function loadInjectScriptSource(parts = DEFAULT_INJECT_PARTS) {
  if (!Array.isArray(parts) || parts.length === 0) {
    throw new Error('Inject script parts must be a non-empty array');
  }
  return parts.map((partPath) => readFileSync(partPath, 'utf8')).join('\n');
}
