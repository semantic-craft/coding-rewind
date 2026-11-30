// SPDX-License-Identifier: MIT

import os from 'node:os';
import path from 'node:path';
import fs from 'node:fs';

export function expandTilde(rawPath, home = os.homedir()) {
  if (typeof rawPath !== 'string') return '';
  const trimmed = rawPath.trim();
  if (!trimmed) return '';
  if (trimmed === '~') return home;
  if (trimmed.startsWith('~/') || trimmed.startsWith('~\\')) {
    return path.join(home, trimmed.slice(2));
  }
  return trimmed;
}

export function resolveDataDir({
  cliDataDir,
  env = process.env,
  home = os.homedir(),
} = {}) {
  const candidates = [cliDataDir, env?.CODING_REWIND_DATA_DIR];
  for (const raw of candidates) {
    const expanded = expandTilde(raw, home);
    if (expanded) {
      return path.resolve(expanded);
    }
  }
  return path.join(home, 'Library', 'Application Support', 'CodingRewind');
}

export function resolveCliBin({
  cliBin,
  dataDir,
  env = process.env,
  home = os.homedir(),
} = {}) {
  const candidates = [cliBin, env?.CODING_REWIND_CLI_BIN];
  for (const raw of candidates) {
    const expanded = expandTilde(raw, home);
    if (expanded) {
      return path.resolve(expanded);
    }
  }
  const resolvedDataDir = dataDir
    ? path.resolve(expandTilde(dataDir, home))
    : resolveDataDir({ env, home });
  return path.join(resolvedDataDir, 'bin', 'coding-rewind');
}

export function antigravityUserDataDir({
  platform = process.platform,
  env = process.env,
  home = os.homedir(),
} = {}) {
  const override = env?.ANTIGRAVITY_USER_DATA_DIR;
  if (typeof override === 'string' && override.trim()) {
    return override.trim();
  }
  const pathLib = platform === 'win32' ? path.win32 : path.posix;
  if (platform === 'darwin') {
    return pathLib.join(home, 'Library', 'Application Support', 'Antigravity');
  }
  if (platform === 'win32') {
    const appData = env?.APPDATA || pathLib.join(home, 'AppData', 'Roaming');
    return pathLib.join(appData, 'Antigravity');
  }
  const xdgConfig = env?.XDG_CONFIG_HOME || pathLib.join(home, '.config');
  return pathLib.join(xdgConfig, 'Antigravity');
}

export function devToolsPortFile(options = {}) {
  const env = options.env || process.env;
  const explicit =
    options.portFile ||
    env?.ANTIGRAVITY_CDP_PORT_FILE ||
    env?.AGY_BROWSER_ACTIVE_PORT_FILE;
  if (typeof explicit === 'string' && explicit.trim()) {
    return explicit.trim();
  }
  const platform = options.platform || process.platform;
  const pathLib = platform === 'win32' ? path.win32 : path.posix;
  return pathLib.join(antigravityUserDataDir(options), 'DevToolsActivePort');
}

export function findPreloadJs(env = process.env, home = os.homedir()) {
  const candidates = [];
  if (typeof env?.ANTIGRAVITY_SIDECAR_PRELOAD_JS === 'string' && env.ANTIGRAVITY_SIDECAR_PRELOAD_JS.trim()) {
    candidates.push(env.ANTIGRAVITY_SIDECAR_PRELOAD_JS.trim());
  }
  if (typeof env?.ANTIGRAVITY_APP_DATA_DIR === 'string' && env.ANTIGRAVITY_APP_DATA_DIR.trim()) {
    candidates.push(
      path.join(env.ANTIGRAVITY_APP_DATA_DIR.trim(), 'lib', 'node_modules', 'sidecar_sdk', 'preload.js')
    );
  }
  candidates.push(path.join(home, '.gemini', 'antigravity', 'lib', 'node_modules', 'sidecar_sdk', 'preload.js'));

  for (const candidate of candidates) {
    try {
      if (candidate && fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
        return candidate;
      }
    } catch {
    }
  }
  return null;
}

export function manualLaunchCommand({ platform = process.platform } = {}) {
  if (platform === 'darwin') {
    return 'open -a Antigravity --args --remote-debugging-port=0';
  }
  if (platform === 'win32') {
    return '"%LOCALAPPDATA%\\Programs\\Antigravity\\Antigravity.exe" --remote-debugging-port=0';
  }
  return 'antigravity --remote-debugging-port=0';
}

export function parseCliArgs(argv = process.argv.slice(2), env = process.env) {
  let cliDataDir = '';
  let cliBin = '';
  let portFile = '';

  for (let i = 0; i < argv.length; i += 1) {
    const token = argv[i];
    if (token === '--data-dir' && i + 1 < argv.length) {
      cliDataDir = argv[i + 1];
      i += 1;
    } else if (token.startsWith('--data-dir=')) {
      cliDataDir = token.slice('--data-dir='.length);
    } else if (token === '--cli-bin' && i + 1 < argv.length) {
      cliBin = argv[i + 1];
      i += 1;
    } else if (token.startsWith('--cli-bin=')) {
      cliBin = token.slice('--cli-bin='.length);
    } else if (token === '--port-file' && i + 1 < argv.length) {
      portFile = argv[i + 1];
      i += 1;
    } else if (token.startsWith('--port-file=')) {
      portFile = token.slice('--port-file='.length);
    }
  }

  const dataDir = resolveDataDir({ cliDataDir, env });
  return {
    dataDir,
    cliBin: resolveCliBin({ cliBin, dataDir, env }),
    portFile: portFile.trim() || undefined,
  };
}
