// SPDX-License-Identifier: MIT

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

export function getCurrentUid() {
  return typeof process.getuid === 'function' ? process.getuid() : 0;
}

export function isPrivateMode(mode) {
  return (mode & 0o077) === 0;
}

export function ensurePrivateDir(dirPath) {
  try {
    fs.mkdirSync(dirPath, { mode: 0o700 });
  } catch (error) {
    if (error?.code !== 'EEXIST') throw error;
  }
  return validatePrivateDir(dirPath);
}

export function validatePrivateDir(dirPath, invalidType = 'Expected private directory') {
  const st = fs.lstatSync(dirPath);
  if (st.isSymbolicLink() || !st.isDirectory()) {
    throw new Error(`${invalidType}: ${dirPath}`);
  }
  if (st.uid !== getCurrentUid()) {
    throw new Error(`Directory owner mismatch: ${dirPath}`);
  }
  if (!isPrivateMode(st.mode)) {
    throw new Error(`Directory permissions too open: ${dirPath}`);
  }
  return st;
}

export function ensureRootDataDir(dataDir, { chmodOnCreate = false } = {}) {
  const resolved = path.resolve(dataDir);
  let st;
  let created = false;
  try {
    st = fs.lstatSync(resolved);
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error;
    fs.mkdirSync(resolved, { recursive: true, mode: 0o700 });
    st = fs.lstatSync(resolved);
    created = true;
  }
  if (st.isSymbolicLink() || !st.isDirectory()) {
    throw new Error(`Unsafe data directory: ${resolved}`);
  }
  if (st.uid !== getCurrentUid()) {
    throw new Error(`Data directory owner mismatch: ${resolved}`);
  }
  if (created && chmodOnCreate) {
    try {
      fs.chmodSync(resolved, 0o700);
    } catch {
    }
  }
  return fs.realpathSync(resolved);
}

export function fsyncDirectoryBestEffort(dirPath) {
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

export function writePrivateJsonAtomic(filePath, value, { maxBytes = 262144, pretty = false, sizeError = `Payload exceeds ${maxBytes} bytes` } = {}) {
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
  const json = pretty ? `${JSON.stringify(value, null, 2)}\n` : JSON.stringify(value);
  const payload = Buffer.from(json, 'utf8');
  if (payload.length > maxBytes) {
    throw new Error(sizeError);
  }

  let fd;
  let needsCleanup = false;
  try {
    fd = fs.openSync(tempPath, flags, 0o600);
    needsCleanup = true;
    if (pretty) {
      try {
        fs.fchmodSync(fd, 0o600);
      } catch {
      }
    }
    fs.writeFileSync(fd, payload);
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tempPath, filePath);
    needsCleanup = false;
    fsyncDirectoryBestEffort(dir);
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
      }
    }
    if (needsCleanup) {
      try {
        fs.unlinkSync(tempPath);
      } catch {
      }
    }
  }
}
