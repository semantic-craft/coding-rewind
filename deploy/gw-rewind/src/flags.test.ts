import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  getActiveKillSwitches,
  isGwImagesEnabled,
  isGwImageVisionEnabled,
  isGwWebIngestEnabled,
  isKillSwitchActive,
  isRearviewEnabled,
  isRewindIndexesEnabled,
  KILL_SWITCH_NAMES,
  type KillSwitchName,
} from "./flags.js";

function withEnv(
  updates: Partial<Record<KillSwitchName, string | undefined>>,
  run: () => void,
): void {
  const saved = new Map<KillSwitchName, string | undefined>();
  for (const name of Object.keys(updates) as KillSwitchName[]) {
    saved.set(name, process.env[name]);
    const next = updates[name];
    if (next === undefined) {
      delete process.env[name];
    } else {
      process.env[name] = next;
    }
  }
  try {
    run();
  } finally {
    for (const [name, prev] of saved.entries()) {
      if (prev === undefined) {
        delete process.env[name];
      } else {
        process.env[name] = prev;
      }
    }
  }
}

describe("flags kill-switch registry", () => {
  it("registers the expected kill-switch names and defaults to inactive", () => {
    assert.deepEqual(KILL_SWITCH_NAMES, [
      "CODING_REWIND_NO_GW_REARVIEW",
      "CODING_REWIND_NO_GW_INDEXES",
      "CODING_REWIND_NO_GW_REPLAY",
      "CODING_REWIND_NO_GW_IMAGES",
      "CODING_REWIND_NO_GW_IMAGE_VISION",
      "CODING_REWIND_NO_GW_WEB_INGEST",
    ]);

    withEnv(
      {
        CODING_REWIND_NO_GW_REARVIEW: undefined,
        CODING_REWIND_NO_GW_INDEXES: undefined,
        CODING_REWIND_NO_GW_REPLAY: undefined,
        CODING_REWIND_NO_GW_IMAGES: undefined,
        CODING_REWIND_NO_GW_IMAGE_VISION: undefined,
        CODING_REWIND_NO_GW_WEB_INGEST: undefined,
      },
      () => {
        assert.equal(isKillSwitchActive("CODING_REWIND_NO_GW_REARVIEW"), false);
        assert.equal(isKillSwitchActive("CODING_REWIND_NO_GW_INDEXES"), false);
        assert.equal(isKillSwitchActive("CODING_REWIND_NO_GW_IMAGES"), false);
        assert.equal(isKillSwitchActive("CODING_REWIND_NO_GW_IMAGE_VISION"), false);
        assert.equal(isKillSwitchActive("CODING_REWIND_NO_GW_WEB_INGEST"), false);
        assert.equal(isRearviewEnabled(), true);
        assert.equal(isRewindIndexesEnabled(), true);
        assert.equal(isGwImagesEnabled(), true);
        assert.equal(isGwImageVisionEnabled(), true);
        assert.equal(isGwWebIngestEnabled(), true);
        assert.deepEqual(getActiveKillSwitches(), []);
      },
    );
  });

  it("reads process.env dynamically on every call without caching", () => {
    withEnv(
      {
        CODING_REWIND_NO_GW_REARVIEW: undefined,
        CODING_REWIND_NO_GW_INDEXES: undefined,
        CODING_REWIND_NO_GW_REPLAY: undefined,
        CODING_REWIND_NO_GW_IMAGES: undefined,
        CODING_REWIND_NO_GW_IMAGE_VISION: undefined,
        CODING_REWIND_NO_GW_WEB_INGEST: undefined,
      },
      () => {
        assert.equal(isRearviewEnabled(), true);
        assert.equal(isRewindIndexesEnabled(), true);
        assert.equal(isGwImagesEnabled(), true);
        assert.equal(isGwImageVisionEnabled(), true);
        assert.equal(isGwWebIngestEnabled(), true);
        assert.deepEqual(getActiveKillSwitches(), []);

        process.env.CODING_REWIND_NO_GW_REARVIEW = "1";
        assert.equal(isKillSwitchActive("CODING_REWIND_NO_GW_REARVIEW"), true);
        assert.equal(isRearviewEnabled(), false);
        assert.equal(isRewindIndexesEnabled(), true);
        assert.equal(isGwImagesEnabled(), true);
        assert.equal(isGwImageVisionEnabled(), true);
        assert.deepEqual(getActiveKillSwitches(), ["CODING_REWIND_NO_GW_REARVIEW"]);

        process.env.CODING_REWIND_NO_GW_INDEXES = "1";
        assert.equal(isKillSwitchActive("CODING_REWIND_NO_GW_INDEXES"), true);
        assert.equal(isRearviewEnabled(), false);
        assert.equal(isRewindIndexesEnabled(), false);
        assert.equal(isGwImagesEnabled(), true);
        assert.equal(isGwImageVisionEnabled(), true);
        assert.deepEqual(getActiveKillSwitches(), [
          "CODING_REWIND_NO_GW_REARVIEW",
          "CODING_REWIND_NO_GW_INDEXES",
        ]);

        process.env.CODING_REWIND_NO_GW_IMAGES = "1";
        assert.equal(isKillSwitchActive("CODING_REWIND_NO_GW_IMAGES"), true);
        assert.equal(isGwImagesEnabled(), false);
        assert.equal(isGwImageVisionEnabled(), true);
        assert.deepEqual(getActiveKillSwitches(), [
          "CODING_REWIND_NO_GW_REARVIEW",
          "CODING_REWIND_NO_GW_INDEXES",
          "CODING_REWIND_NO_GW_IMAGES",
        ]);

        process.env.CODING_REWIND_NO_GW_IMAGE_VISION = "1";
        assert.equal(isKillSwitchActive("CODING_REWIND_NO_GW_IMAGE_VISION"), true);
        assert.equal(isGwImageVisionEnabled(), false);
        assert.deepEqual(getActiveKillSwitches(), [
          "CODING_REWIND_NO_GW_REARVIEW",
          "CODING_REWIND_NO_GW_INDEXES",
          "CODING_REWIND_NO_GW_IMAGES",
          "CODING_REWIND_NO_GW_IMAGE_VISION",
        ]);

        delete process.env.CODING_REWIND_NO_GW_REARVIEW;
        assert.equal(isRearviewEnabled(), true);
        assert.equal(isRewindIndexesEnabled(), false);
        assert.equal(isGwImagesEnabled(), false);
        assert.equal(isGwImageVisionEnabled(), false);
        assert.deepEqual(getActiveKillSwitches(), [
          "CODING_REWIND_NO_GW_INDEXES",
          "CODING_REWIND_NO_GW_IMAGES",
          "CODING_REWIND_NO_GW_IMAGE_VISION",
        ]);

        delete process.env.CODING_REWIND_NO_GW_INDEXES;
        assert.equal(isRearviewEnabled(), true);
        assert.equal(isRewindIndexesEnabled(), true);
        assert.equal(isGwImagesEnabled(), false);
        assert.equal(isGwImageVisionEnabled(), false);
        assert.deepEqual(getActiveKillSwitches(), [
          "CODING_REWIND_NO_GW_IMAGES",
          "CODING_REWIND_NO_GW_IMAGE_VISION",
        ]);

        delete process.env.CODING_REWIND_NO_GW_IMAGES;
        assert.equal(isRearviewEnabled(), true);
        assert.equal(isRewindIndexesEnabled(), true);
        assert.equal(isGwImagesEnabled(), true);
        assert.equal(isGwImageVisionEnabled(), false);
        assert.deepEqual(getActiveKillSwitches(), ["CODING_REWIND_NO_GW_IMAGE_VISION"]);

        delete process.env.CODING_REWIND_NO_GW_IMAGE_VISION;
        assert.equal(isRearviewEnabled(), true);
        assert.equal(isRewindIndexesEnabled(), true);
        assert.equal(isGwImagesEnabled(), true);
        assert.equal(isGwImageVisionEnabled(), true);
        assert.equal(isGwWebIngestEnabled(), true);
        assert.deepEqual(getActiveKillSwitches(), []);

        process.env.CODING_REWIND_NO_GW_WEB_INGEST = "1";
        assert.equal(isGwWebIngestEnabled(), false);
        assert.deepEqual(getActiveKillSwitches(), ["CODING_REWIND_NO_GW_WEB_INGEST"]);
        delete process.env.CODING_REWIND_NO_GW_WEB_INGEST;
        assert.equal(isGwWebIngestEnabled(), true);
        assert.deepEqual(getActiveKillSwitches(), []);
      },
    );
  });

  it("treats non-'1' values as inactive", () => {
    for (const value of ["0", "true", "TRUE", "yes", "", " 1", "1 ", "2"]) {
      withEnv(
        {
          CODING_REWIND_NO_GW_REARVIEW: value,
          CODING_REWIND_NO_GW_INDEXES: value,
          CODING_REWIND_NO_GW_REPLAY: value,
          CODING_REWIND_NO_GW_IMAGES: value,
          CODING_REWIND_NO_GW_IMAGE_VISION: value,
          CODING_REWIND_NO_GW_WEB_INGEST: value,
        },
        () => {
          assert.equal(
            isKillSwitchActive("CODING_REWIND_NO_GW_REARVIEW"),
            false,
            `Expected CODING_REWIND_NO_GW_REARVIEW=${JSON.stringify(value)} to be inactive`,
          );
          assert.equal(
            isKillSwitchActive("CODING_REWIND_NO_GW_INDEXES"),
            false,
            `Expected CODING_REWIND_NO_GW_INDEXES=${JSON.stringify(value)} to be inactive`,
          );
          assert.equal(
            isKillSwitchActive("CODING_REWIND_NO_GW_IMAGES"),
            false,
            `Expected CODING_REWIND_NO_GW_IMAGES=${JSON.stringify(value)} to be inactive`,
          );
          assert.equal(
            isKillSwitchActive("CODING_REWIND_NO_GW_IMAGE_VISION"),
            false,
            `Expected CODING_REWIND_NO_GW_IMAGE_VISION=${JSON.stringify(value)} to be inactive`,
          );
          assert.equal(isRearviewEnabled(), true);
          assert.equal(isRewindIndexesEnabled(), true);
          assert.equal(isGwImagesEnabled(), true);
          assert.equal(isGwImageVisionEnabled(), true);
          assert.equal(isGwWebIngestEnabled(), true);
          assert.deepEqual(getActiveKillSwitches(), []);
        },
      );
    }
  });
});
