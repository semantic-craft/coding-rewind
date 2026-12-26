import { execFile } from "node:child_process";
import type { Server as HttpServer } from "node:http";
import { promisify } from "node:util";
import type express from "express";

const execFileAsync = promisify(execFile);

const DEFAULT_TAILSCALE_CANDIDATES = [
  "/opt/homebrew/bin/tailscale",
  "/usr/local/bin/tailscale",
  "tailscale",
] as const;

export interface ResolveTailscaleOptions {
  retrySeconds?: number;
  candidates?: readonly string[];
  exec?: (bin: string, args: readonly string[]) => Promise<string>;
}

export interface BindHostConfig {
  host: string;
  bindTailscale: boolean;
  alsoBindLoopback: boolean;
  bindRetrySeconds: number;
  allowWildcardBind: boolean;
}

export function isWildcardHost(host: string): boolean {
  const normalized = host.trim().toLowerCase();
  return normalized === "0.0.0.0" || normalized === "::" || normalized === "[::]" || normalized === "*";
}

function isValidIpv4(value: string): boolean {
  const parts = value.split(".");
  if (parts.length !== 4) return false;
  return parts.every((part) => {
    if (!/^\d{1,3}$/.test(part)) return false;
    const n = Number(part);
    return n >= 0 && n <= 255;
  });
}

async function defaultExecTailscale(bin: string, args: readonly string[]): Promise<string> {
  const { stdout } = await execFileAsync(bin, [...args], {
    encoding: "utf8",
    timeout: 3_000,
  });
  return stdout;
}

export async function resolveTailscaleIpv4(
  options: ResolveTailscaleOptions = {},
): Promise<string> {
  const retrySeconds = Math.max(0, options.retrySeconds ?? 30);
  const candidates = options.candidates ?? DEFAULT_TAILSCALE_CANDIDATES;
  const runExec = options.exec ?? defaultExecTailscale;
  const deadline = Date.now() + retrySeconds * 1_000;
  let backoffMs = 500;
  let lastError = "tailscale CLI not found or no IPv4 assigned";

  while (true) {
    for (const bin of candidates) {
      try {
        const stdout = await runExec(bin, ["ip", "-4"]);
        const firstLine = stdout
          .split(/\r?\n/)
          .map((line) => line.trim())
          .find((line) => isValidIpv4(line));
        if (firstLine) {
          return firstLine;
        }
        lastError = `${bin} ip -4 returned no valid IPv4 address`;
      } catch (error) {
        lastError = `${bin}: ${error instanceof Error ? error.message : String(error)}`;
      }
    }

    const remainingMs = deadline - Date.now();
    if (remainingMs <= 0) {
      throw new Error(
        `Failed to resolve Tailscale IPv4 within ${retrySeconds}s: ${lastError}`,
      );
    }

    const sleepMs = Math.min(backoffMs, remainingMs);
    await new Promise((resolve) => setTimeout(resolve, sleepMs));
    backoffMs = Math.min(backoffMs * 2, 2_000);
  }
}

export async function resolveBindHosts(
  config: BindHostConfig,
  resolveTs: (opts: ResolveTailscaleOptions) => Promise<string> = resolveTailscaleIpv4,
): Promise<string[]> {
  if (!config.allowWildcardBind && isWildcardHost(config.host)) {
    throw new Error(
      `Refusing to bind wildcard host "${config.host}". Set server.allowWildcardBind=true to override.`,
    );
  }

  if (!config.bindTailscale) {
    return [config.host];
  }

  const tsIpv4 = await resolveTs({ retrySeconds: config.bindRetrySeconds });
  const hosts = [tsIpv4];
  if (config.alsoBindLoopback && !hosts.includes("127.0.0.1")) {
    hosts.push("127.0.0.1");
  }
  return hosts;
}

export async function listenOnHosts(
  app: express.Express,
  hosts: readonly string[],
  port: number,
): Promise<HttpServer[]> {
  const started: HttpServer[] = [];

  try {
    for (const host of hosts) {
      const server = await new Promise<HttpServer>((resolveServer, rejectServer) => {
        const srv = app.listen(port, host);
        const onError = (err: Error) => {
          srv.off("listening", onListening);
          rejectServer(err);
        };
        const onListening = () => {
          srv.off("error", onError);
          resolveServer(srv);
        };
        srv.once("error", onError);
        srv.once("listening", onListening);
      });
      started.push(server);
    }
    return started;
  } catch (error) {
    await Promise.allSettled(
      started.map(
        (srv) =>
          new Promise<void>((resolveClose) => {
            srv.close(() => resolveClose());
          }),
      ),
    );
    throw error;
  }
}
