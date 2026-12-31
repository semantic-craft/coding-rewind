export const KILL_SWITCH_NAMES = [
  "CODING_REWIND_NO_GW_REARVIEW",
  "CODING_REWIND_NO_GW_INDEXES",
  "CODING_REWIND_NO_GW_REPLAY",
  "CODING_REWIND_NO_GW_IMAGES",
  "CODING_REWIND_NO_GW_IMAGE_VISION",
  "CODING_REWIND_NO_GW_WEB_INGEST",
] as const;

export type KillSwitchName = (typeof KILL_SWITCH_NAMES)[number];

/** Dynamically reads the kill-switch env var on every call (never cached). */
export function isKillSwitchActive(name: KillSwitchName): boolean {
  return process.env[name] === "1";
}

/** Dynamically enumerates all currently active registered kill switches. */
export function getActiveKillSwitches(): KillSwitchName[] {
  return KILL_SWITCH_NAMES.filter((name) => isKillSwitchActive(name));
}

export function isRearviewEnabled(): boolean {
  return !isKillSwitchActive("CODING_REWIND_NO_GW_REARVIEW");
}

export function isRewindIndexesEnabled(): boolean {
  return !isKillSwitchActive("CODING_REWIND_NO_GW_INDEXES");
}

export function isGwImagesEnabled(): boolean {
  return !isKillSwitchActive("CODING_REWIND_NO_GW_IMAGES");
}

export function isGwImageVisionEnabled(): boolean {
  return !isKillSwitchActive("CODING_REWIND_NO_GW_IMAGE_VISION");
}

export function isGwWebIngestEnabled(): boolean {
  return !isKillSwitchActive("CODING_REWIND_NO_GW_WEB_INGEST");
}
