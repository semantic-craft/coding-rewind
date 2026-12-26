import assert from "node:assert/strict";
import test from "node:test";
import { shutdownHttpServer } from "./server-shutdown.js";

test("application cleanup starts while the HTTP server is draining", async () => {
  let finishHttpClose: (() => void) | undefined;
  let applicationCloseStarted = false;

  const drainingHttpServer = {
    close(callback: (error?: Error) => void) {
      finishHttpClose = () => callback();
    },
  };

  const drainingShutdown = shutdownHttpServer(drainingHttpServer, async () => {
    applicationCloseStarted = true;
    assert.ok(finishHttpClose, "HTTP draining must start before application cleanup");
    finishHttpClose();
  });

  await Promise.resolve();
  assert.equal(applicationCloseStarted, true);
  await drainingShutdown;
});

test("idle connections close at drain start and remaining connections after cleanup", async () => {
  let idleCloseCalls = 0;
  let allCloseCalls = 0;
  let finishIdleAwareHttpClose: (() => void) | undefined;

  const idleAwareShutdown = shutdownHttpServer(
    {
      close(callback: (error?: Error) => void) {
        finishIdleAwareHttpClose = () => callback();
      },
      closeIdleConnections() {
        idleCloseCalls += 1;
      },
      closeAllConnections() {
        allCloseCalls += 1;
      },
    },
    async () => {
      assert.equal(idleCloseCalls, 1);
      finishIdleAwareHttpClose?.();
    },
  );

  await idleAwareShutdown;
  assert.equal(idleCloseCalls, 2);
  assert.equal(allCloseCalls, 1);
});

test("an HTTP close error rejects shutdown", async () => {
  const httpCloseError = new Error("http close failed");
  await assert.rejects(
    shutdownHttpServer(
      {
        close(callback: (error?: Error) => void) {
          callback(httpCloseError);
        },
      },
      async () => {},
    ),
    httpCloseError,
  );
});
