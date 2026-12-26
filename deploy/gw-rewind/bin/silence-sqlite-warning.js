// node:sqlite is a release candidate that still emits an ExperimentalWarning when loaded.
// Preload this filter via `--import` before any application modules resolve `node:sqlite`.
const emitWarning = process.emitWarning;

process.emitWarning = function (warning, ...args) {
  const type = args[0]?.type ?? args[0];
  const message = String(warning?.message ?? warning);

  if (type === "ExperimentalWarning" && message.startsWith("SQLite")) return;

  return emitWarning.call(process, warning, ...args);
};
