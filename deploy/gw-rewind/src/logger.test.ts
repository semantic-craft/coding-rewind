import assert from "node:assert/strict";
import type { AddressInfo } from "node:net";
import test from "node:test";
import express from "express";
import { requestIp, requestPath, type TrustProxyMode } from "./logger.js";

const DOC_CF_IP = [192, 0, 2, 99].join(".");
const DOC_LEFT_IP = [198, 51, 100, 66].join(".");
const DOC_RIGHT_IP = [203, 0, 113, 7].join(".");

async function observedIps(trustProxy: TrustProxyMode): Promise<{ reqIp: string; logged: string }> {
  const app = express();

  if (trustProxy) app.set("trust proxy", trustProxy);
  app.get("/", (req, res) => {
    res.json({ reqIp: req.ip, logged: requestIp(req, trustProxy) });
  });

  const server = app.listen(0, "127.0.0.1");
  await new Promise<void>((resolve) => server.once("listening", resolve));

  try {
    const { port } = server.address() as AddressInfo;

    const response = await fetch(`http://127.0.0.1:${port}/`, {
      headers: {
        "cf-connecting-ip": DOC_CF_IP,
        "x-forwarded-for": `${DOC_LEFT_IP}, ${DOC_RIGHT_IP}`,
      },
    });

    return (await response.json()) as { reqIp: string; logged: string };
  } finally {
    server.close();
  }
}

test("disabled trust proxy ignores forwarding headers", async () => {
  assert.deepEqual(await observedIps(false), { reqIp: "127.0.0.1", logged: "127.0.0.1" });
});

test("loopback trust proxy uses the hop appended by the local proxy", async () => {
  assert.deepEqual(await observedIps("loopback"), { reqIp: DOC_RIGHT_IP, logged: DOC_RIGHT_IP });
});

test("full trust proxy accepts client-supplied forwarding headers", async () => {
  assert.deepEqual(await observedIps(true), { reqIp: DOC_LEFT_IP, logged: DOC_CF_IP });
});

test("requestPath preserves full mount path on res.finish for nested routers and strips query", async (t) => {
  const app = express();
  const loggedPaths: string[] = [];

  app.use((req, res, next) => {
    res.on("finish", () => {
      loggedPaths.push(requestPath(req));
    });
    next();
  });

  const tokenRouter = express.Router();
  tokenRouter.post("/", (_req, res) => {
    res.status(200).json({ ok: true });
  });
  app.use("/token", tokenRouter);

  const server = app.listen(0, "127.0.0.1");
  await new Promise<void>((resolve) => server.once("listening", resolve));
  t.after(() => new Promise<void>((resolve) => server.close(() => resolve())));

  const { port } = server.address() as AddressInfo;
  const response = await fetch(`http://127.0.0.1:${port}/token?debug=1`, { method: "POST" });
  assert.equal(response.status, 200);
  assert.deepEqual(loggedPaths, ["/token"]);
});
