// SPDX-License-Identifier: MIT

import fs from 'node:fs';
import path from 'node:path';
import { normalizeSnippetColor, VALID_COLORS } from './cli-bridge.mjs';
import { ensureRootDataDir, getCurrentUid, writePrivateJsonAtomic } from './private-fs.mjs';

export const SETTINGS_FILENAME = 'antigravity-pane-settings.json';
export const MAX_SETTINGS_BYTES = 65536;

export const DEFAULT_PANE_SETTINGS = Object.freeze({
  canvasButtonsEnabled: false,
  showOnUser: true,
  showOnAssistant: true,
  defaultColor: 'amber',
});

export { VALID_COLORS };

function makeValidationError(message) {
  const err = new Error(message);
  err.statusCode = 400;
  return err;
}

function readPrivateSettingsFile(filePath) {
  let st;
  try {
    st = fs.lstatSync(filePath);
  } catch {
    return null;
  }

  const uid = getCurrentUid();
  if (
    st.isSymbolicLink() ||
    !st.isFile() ||
    st.uid !== uid ||
    st.nlink > 1 ||
    st.size > MAX_SETTINGS_BYTES
  ) {
    return null;
  }

  let fd;
  try {
    const flags =
      fs.constants.O_RDONLY |
      (fs.constants.O_NOFOLLOW || 0) |
      (fs.constants.O_NONBLOCK || 0);
    fd = fs.openSync(filePath, flags);
    const fst = fs.fstatSync(fd);
    if (
      !fst.isFile() ||
      fst.uid !== uid ||
      fst.nlink > 1 ||
      fst.size > MAX_SETTINGS_BYTES
    ) {
      return null;
    }

    const buf = Buffer.alloc(fst.size);
    let offset = 0;
    while (offset < fst.size) {
      const n = fs.readSync(fd, buf, offset, fst.size - offset, offset);
      if (n <= 0) break;
      offset += n;
    }
    const text = buf.subarray(0, offset).toString('utf8');
    const parsed = JSON.parse(text);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return null;
    }
    return parsed;
  } catch {
    return null;
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
      }
    }
  }
}

export function normalizePaneSettings(raw, fallback = DEFAULT_PANE_SETTINGS) {
  const baseSource =
    fallback && typeof fallback === 'object' && !Array.isArray(fallback)
      ? fallback
      : DEFAULT_PANE_SETTINGS;
  const baseColor = normalizeSnippetColor(baseSource.defaultColor) || DEFAULT_PANE_SETTINGS.defaultColor;
  const base = {
    canvasButtonsEnabled:
      typeof baseSource.canvasButtonsEnabled === 'boolean'
        ? baseSource.canvasButtonsEnabled
        : false,
    showOnUser:
      typeof baseSource.showOnUser === 'boolean'
        ? baseSource.showOnUser
        : DEFAULT_PANE_SETTINGS.showOnUser,
    showOnAssistant:
      typeof baseSource.showOnAssistant === 'boolean'
        ? baseSource.showOnAssistant
        : DEFAULT_PANE_SETTINGS.showOnAssistant,
    defaultColor: baseColor,
  };

  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    return base;
  }

  const nextColor =
    typeof raw.defaultColor === 'string'
      ? normalizeSnippetColor(raw.defaultColor) || base.defaultColor
      : base.defaultColor;

  return {
    canvasButtonsEnabled:
      typeof raw.canvasButtonsEnabled === 'boolean'
        ? raw.canvasButtonsEnabled
        : base.canvasButtonsEnabled,
    showOnUser:
      typeof raw.showOnUser === 'boolean'
        ? raw.showOnUser
        : base.showOnUser,
    showOnAssistant:
      typeof raw.showOnAssistant === 'boolean'
        ? raw.showOnAssistant
        : base.showOnAssistant,
    defaultColor: nextColor,
  };
}

export function createPaneSettingsStore({ dataDir } = {}) {
  if (!dataDir || typeof dataDir !== 'string' || !dataDir.trim()) {
    throw new Error('createPaneSettingsStore requires dataDir');
  }
  const resolvedDir = path.resolve(dataDir);
  const filePath = path.join(resolvedDir, SETTINGS_FILENAME);

  const get = () => {
    const parsed = readPrivateSettingsFile(filePath);
    return normalizePaneSettings(parsed, DEFAULT_PANE_SETTINGS);
  };

  const update = (patch) => {
    if (!patch || typeof patch !== 'object' || Array.isArray(patch)) {
      throw makeValidationError('Settings update must be a JSON object');
    }
    const current = get();
    const next = normalizePaneSettings(patch, current);
    const rootDir = ensureRootDataDir(resolvedDir, { chmodOnCreate: true });
    writePrivateJsonAtomic(path.join(rootDir, SETTINGS_FILENAME), next, {
      maxBytes: MAX_SETTINGS_BYTES,
      pretty: true,
      sizeError: 'Pane settings payload exceeds size limit',
    });
    return next;
  };

  return {
    filePath,
    get,
    update,
  };
}
