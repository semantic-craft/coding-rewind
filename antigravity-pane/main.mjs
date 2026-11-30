// SPDX-License-Identifier: MIT

import { realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { startActionQueue } from './lib/action-queue.mjs';
import { startCdpHost } from './lib/cdp-host.mjs';
import { createCliBridge } from './lib/cli-bridge.mjs';
import { parseCliArgs, resolveCliBin, resolveDataDir } from './lib/paths.mjs';
import { startWebUi } from './lib/web-ui.mjs';

export async function startAntigravityPane({
  dataDir,
  cliBin,
  portFile,
  webPort,
  webToken,
  allowUnauthenticated = false,
  version = '0.8.0',
  pollIntervalMs = 3500,
  actionPollIntervalMs = 200,
  enableCdp = true,
  onStatus = (msg) => console.error(`[coding-rewind-pane] ${msg}`),
  env = process.env,
} = {}) {
  const resolvedDataDir = resolveDataDir({ cliDataDir: dataDir, env });
  const resolvedCliBin = resolveCliBin({ cliBin, dataDir: resolvedDataDir, env });

  const cliBridge = createCliBridge({
    dataDir: resolvedDataDir,
    cliBin: resolvedCliBin,
    env,
  });

  const cdpHost = enableCdp
    ? startCdpHost({
        version,
        portFile,
        onStatus,
        pollIntervalMs,
        env,
      })
    : null;

  const actionQueue = startActionQueue({
    dataDir: resolvedDataDir,
    cdpHost,
    pollIntervalMs: actionPollIntervalMs,
  });

  const webUi = await startWebUi({
    port: webPort,
    token: webToken,
    allowUnauthenticated,
    version,
    cliBridge,
    host: cdpHost,
    env,
  });

  let shuttingDown = false;
  const shutdown = async () => {
    if (shuttingDown) return;
    shuttingDown = true;
    await actionQueue.stop();
    if (cdpHost) {
      await cdpHost.stop();
    }
    if (webUi && typeof webUi.close === 'function') {
      await webUi.close();
    }
  };

  return {
    dataDir: resolvedDataDir,
    cliBin: resolvedCliBin,
    cliBridge,
    cdpHost,
    actionQueue,
    webUi,
    shutdown,
  };
}

const isDirectRun = (() => {
  if (!process.argv[1]) return false;
  const normalize = (p) => {
    let resolved = p;
    try {
      resolved = realpathSync(p);
    } catch {
    }
    return process.platform === 'win32' ? resolved.toLowerCase() : resolved;
  };
  return normalize(fileURLToPath(import.meta.url)) === normalize(process.argv[1]);
})();

if (isDirectRun) {
  const parsed = parseCliArgs(process.argv.slice(2), process.env);
  const app = await startAntigravityPane({
    dataDir: parsed.dataDir,
    cliBin: parsed.cliBin,
    portFile: parsed.portFile,
  });

  let signalHandled = false;
  const handleSignal = async () => {
    if (signalHandled) return;
    signalHandled = true;
    try {
      await app.shutdown();
    } finally {
      process.exit(0);
    }
  };

  process.on('SIGINT', handleSignal);
  process.on('SIGTERM', handleSignal);
}
