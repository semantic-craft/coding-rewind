// SPDX-License-Identifier: MIT

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { normalizeSnippetColor, VALID_COLORS } from './cli-bridge.mjs';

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

function getCurrentUid() {
  return typeof process.getuid === 'function' ? process.getuid() : 0;
}

function ensureRootDataDir(dataDir) {
  const resolved = path.resolve(dataDir);
  try {
    const existing = fs.lstatSync(resolved);
    if (existing.isSymbolicLink() || !existing.isDirectory()) {
      throw new Error(`Unsafe data directory: ${resolved}`);
    }
    if (existing.uid !== getCurrentUid()) {
      throw new Error(`Data directory owner mismatch: ${resolved}`);
    }
    return fs.realpathSync(resolved);
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error;
  }

  fs.mkdirSync(resolved, { recursive: true, mode: 0o700 });
  const created = fs.lstatSync(resolved);
  if (created.isSymbolicLink() || !created.isDirectory()) {
    throw new Error(`Unsafe data directory: ${resolved}`);
  }
  if (created.uid !== getCurrentUid()) {
    throw new Error(`Data directory owner mismatch: ${resolved}`);
  }
  try {
    fs.chmodSync(resolved, 0o700);
  } catch {
  }
  return fs.realpathSync(resolved);
}

function fsyncDirectoryBestEffort(dirPath) {
  let fd;
  try {
    const flags =
      fs.constants.O_RDONLY |
      (fs.constants.O_DIRECTORY || 0) |
      (fs.constants.O_NOFOLLOW || 0);
    fd = fs.openSync(dirPath, flags);
    fs.fsyncSync(fd);
  } catch {
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
      }
    }
  }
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

function writePrivateJsonAtomic(filePath, value) {
  const dir = path.dirname(filePath);
  const uid = getCurrentUid();
  try {
    const existing = fs.lstatSync(filePath);
    if (
      existing.isSymbolicLink() ||
      !existing.isFile() ||
      existing.uid !== uid ||
      existing.nlink > 1
    ) {
      throw new Error(`Refusing to overwrite unsafe target: ${filePath}`);
    }
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error;
  }

  const tempPath = path.join(dir, `.write-${crypto.randomUUID()}.tmp`);
  const flags =
    fs.constants.O_WRONLY |
    fs.constants.O_CREAT |
    fs.constants.O_EXCL |
    (fs.constants.O_NOFOLLOW || 0);
  const payload = Buffer.from(`${JSON.stringify(value, null, 2)}\n`, 'utf8');
  if (payload.length > MAX_SETTINGS_BYTES) {
    throw new Error('Pane settings payload exceeds size limit');
  }

  let fd;
  let renamed = false;
  try {
    fd = fs.openSync(tempPath, flags, 0o600);
    try {
      fs.fchmodSync(fd, 0o600);
    } catch {
    }
    let written = 0;
    while (written < payload.length) {
      written += fs.writeSync(fd, payload, written, payload.length - written);
    }
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tempPath, filePath);
    renamed = true;
    fsyncDirectoryBestEffort(dir);
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
      }
    }
    if (!renamed) {
      try {
        fs.unlinkSync(tempPath);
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
    const rootDir = ensureRootDataDir(resolvedDir);
    writePrivateJsonAtomic(path.join(rootDir, SETTINGS_FILENAME), next);
    return next;
  };

  return {
    filePath,
    get,
    update,
  };
}
