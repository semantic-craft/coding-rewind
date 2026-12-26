import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtemp, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test, { type TestContext } from "node:test";
import { AccessDeniedError, InvalidGrantError } from "@modelcontextprotocol/sdk/server/auth/errors.js";
import { SingleUserOAuthProvider, type OAuthConfig } from "./oauth-provider.js";
import { SqliteOAuthStore } from "./oauth-store.js";

const baseConfig: OAuthConfig = {
  ownerToken: "test-owner-token-that-is-long-enough",
  accessTokenTtlSeconds: 3600,
  refreshTokenTtlSeconds: 2592000,
  rotateRefreshTokens: true,
  scopes: ["coding-rewind", "read"],
  allowedResourceUrls: ["https://tunnel.example.com/v1/mcp/tunnel_123"],
  allowedRedirectHosts: ["chatgpt.com"],
};

const serverUrl = new URL("https://rewind.example.com/mcp");
const resource = new URL(baseConfig.allowedResourceUrls[0]!);
const otherResource = new URL("https://other.example.com/mcp");
const redirectUri = "https://chatgpt.com/connector_platform_oauth_redirect";
const realDateNow = Date.now;

test("without a grace period a rotated refresh token cannot be reused", async (t) => {
  await testDefaultAndZeroGrace(await fixture(t));
});

test("a rotated refresh token is reusable concurrently and across restarts until its grace expires", async (t) => {
  await testConcurrentReuseAndRestartPersistence(await fixture(t));
});

test("when rotateRefreshTokens is false the same refresh token survives long delays, slides TTL, enforces policy, and revokes cleanly", async (t) => {
  const stateDir = join(await fixture(t), "non-rotating");
  const config: OAuthConfig = {
    ...baseConfig,
    rotateRefreshTokens: false,
    refreshTokenGraceSeconds: 300,
    refreshTokenTtlSeconds: 86_400,
  };
  const baseSeconds = 2_000_100_000;
  setNowSeconds(baseSeconds);

  const provider = new SingleUserOAuthProvider(config, serverUrl, stateDir);
  try {
    const { client, tokens } = await issueInitialTokens(provider);
    const otherClient = await provider.clientsStore.registerClient?.({ redirect_uris: [redirectUri] });
    assert.ok(otherClient);
    assert.equal(readRefreshExpiry(stateDir, tokens.refresh_token), baseSeconds + 86_400);

    setNowSeconds(baseSeconds + 3600);
    const firstRefresh = await provider.exchangeRefreshToken(client, tokens.refresh_token);
    assert.equal(firstRefresh.refresh_token, tokens.refresh_token);
    assert.notEqual(firstRefresh.access_token, tokens.access_token);
    assert.equal(readRefreshExpiry(stateDir, tokens.refresh_token), baseSeconds + 3600 + 86_400);
    assert.equal(provider.getHealthStats().oauthRefreshTokens, 1);

    setNowSeconds(baseSeconds + 9 * 3600);
    const secondRefresh = await provider.exchangeRefreshToken(client, tokens.refresh_token);
    assert.equal(secondRefresh.refresh_token, tokens.refresh_token);
    assert.notEqual(secondRefresh.access_token, firstRefresh.access_token);
    assert.equal(readRefreshExpiry(stateDir, tokens.refresh_token), baseSeconds + 9 * 3600 + 86_400);
    assert.equal(provider.getHealthStats().oauthRefreshTokens, 1);

    await assert.rejects(provider.exchangeRefreshToken(otherClient, tokens.refresh_token), InvalidGrantError);
    await assert.rejects(provider.exchangeRefreshToken(client, tokens.refresh_token, ["write"]), AccessDeniedError);
    await assert.rejects(
      provider.exchangeRefreshToken(client, tokens.refresh_token, undefined, otherResource),
      InvalidGrantError,
    );

    await provider.revokeToken(client, { token: tokens.refresh_token });
    await assert.rejects(provider.exchangeRefreshToken(client, tokens.refresh_token), InvalidGrantError);
    assert.equal(provider.getHealthStats().oauthRefreshTokens, 0);
  } finally {
    provider.close();
  }
});

async function fixture(t: TestContext): Promise<string> {
  const root = await mkdtemp(join(tmpdir(), "gw-rewind-oauth-grace-test-"));
  t.after(async () => {
    Date.now = realDateNow;
    await rm(root, { recursive: true, force: true });
  });
  return root;
}

async function testDefaultAndZeroGrace(root: string): Promise<void> {
  const defaultDir = join(root, "default");
  const zeroDir = join(root, "zero");

  for (const [stateDir, config] of [[defaultDir, baseConfig], [zeroDir, { ...baseConfig, refreshTokenGraceSeconds: 0 }]] as const) {
    const provider = new SingleUserOAuthProvider(config, serverUrl, stateDir);
    try {
      const { client, tokens } = await issueInitialTokens(provider);
      const rotated = await provider.exchangeRefreshToken(client, tokens.refresh_token);
      await assert.rejects(provider.exchangeRefreshToken(client, tokens.refresh_token), InvalidGrantError);
      assert.ok(rotated.refresh_token);
    } finally {
      provider.close();
    }
  }
}

async function testConcurrentReuseAndRestartPersistence(root: string): Promise<void> {
  const stateDir = join(root, "concurrent-restart");
  const config = { ...baseConfig, refreshTokenGraceSeconds: 600 };
  const baseSeconds = 2_000_000_500;
  setNowSeconds(baseSeconds);

  try {
    const first = new SingleUserOAuthProvider(config, serverUrl, stateDir);
    const { client, tokens } = await issueInitialTokens(first);
    first.close();

    setNowSeconds(baseSeconds + 20);
    const left = new SingleUserOAuthProvider(config, serverUrl, stateDir);
    const right = new SingleUserOAuthProvider(config, serverUrl, stateDir);

    try {
      const [leftTokens, rightTokens] = await Promise.all([
        left.exchangeRefreshToken(client, tokens.refresh_token),
        right.exchangeRefreshToken(client, tokens.refresh_token),
      ]);

      assert.ok(leftTokens.refresh_token);
      assert.ok(rightTokens.refresh_token);
      assert.notEqual(leftTokens.refresh_token, rightTokens.refresh_token);
    } finally {
      left.close();
      right.close();
    }

    const reopened = new SingleUserOAuthProvider(config, serverUrl, stateDir);
    try {
      assert.equal(readRefreshExpiry(stateDir, tokens.refresh_token), baseSeconds + 20 + 600);
      setNowSeconds(baseSeconds + 20 + 600);
      const atBoundary = await reopened.exchangeRefreshToken(client, tokens.refresh_token);
      assert.ok(atBoundary.refresh_token);
      setNowSeconds(baseSeconds + 20 + 601);
      await assert.rejects(reopened.exchangeRefreshToken(client, tokens.refresh_token), InvalidGrantError);
    } finally {
      reopened.close();
    }
  } finally {
    Date.now = realDateNow;
  }
}

test("canonicalizes legacy gemini-workspace scope for migrated tokens and refresh", async () => {
  const stateDir = await mkdtemp(join(tmpdir(), "gw-rewind-legacy-scope-"));
  const provider = new SingleUserOAuthProvider(baseConfig, serverUrl, stateDir);
  try {
    const { client, tokens } = await issueInitialTokens(provider, ["gemini-workspace"]);
    const verified = await provider.verifyAccessToken(tokens.access_token);
    assert.deepEqual(verified.scopes, ["coding-rewind"]);

    const refreshed = await provider.exchangeRefreshToken(client, tokens.refresh_token, ["gemini-workspace"]);
    const verifiedRefreshed = await provider.verifyAccessToken(refreshed.access_token);
    assert.deepEqual(verifiedRefreshed.scopes, ["coding-rewind"]);
  } finally {
    provider.close();
    await rm(stateDir, { recursive: true, force: true });
  }
});

async function issueInitialTokens(provider: SingleUserOAuthProvider, scopes = ["coding-rewind"]) {
  const client = await provider.clientsStore.registerClient?.({
    redirect_uris: [redirectUri],
    client_name: "Test client",
  });

  assert.ok(client);
  const code = `test-code-${Math.random()}`;
  provider["codes"].set(code, {
    clientId: client.client_id,
    params: {
      redirectUri,
      codeChallenge: "challenge",
      scopes,
      resource,
    },
    expiresAtMs: Date.now() + 60_000,
  });
  const tokens = await provider.exchangeAuthorizationCode(client, code, undefined, redirectUri, resource);
  assert.ok(tokens.refresh_token);

  return { client, tokens: { ...tokens, refresh_token: tokens.refresh_token } };
}

function readRefreshExpiry(stateDir: string, token: string): number | undefined {
  const store = new SqliteOAuthStore(stateDir);
  try {
    return store.getRefreshToken(hashToken(token))?.expiresAt;
  } finally {
    store.close();
  }
}

function hashToken(token: string): string {
  return createHash("sha256").update(token).digest("base64url");
}

function setNowSeconds(seconds: number): void {
  Date.now = () => seconds * 1000;
}
