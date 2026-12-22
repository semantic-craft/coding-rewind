# ConversationSidecar

## Overview
Thin macOS executable (`coding-rewind-sidecar`) run by the Antigravity host to poll the private handoff queue in `--data-dir`, execute pending conversation-creation prompts through `SidecarAgentAPI`, and exit cleanly when its on-disk executable identity changes during an in-place upgrade.

## Interface
- CLI entrypoint requiring exact flags `<argv[0]> --data-dir <absolute_path>` (`[main.swift:arguments]`).
- `executableIdentity(at:) -> String?` formatting `st_dev:st_ino:st_size:st_mtimespec.tv_sec:st_mtimespec.tv_nsec` via `stat` (`[main.swift:executableIdentity]`).
- Queue worker wiring constructing `ConversationHandoffStore(dataDirectoryURL:)`, `ConversationSidecarWorker(store:)`, and dispatching pending prompts via `SidecarAgentAPI.invoke(prompt:environment:)` (`[main.swift:store]`, `[main.swift:worker]`).

## Invariants
- Invocation fails with exit code `64` unless `arguments.count == 3`, `arguments[1] == "--data-dir"`, and `arguments[2].hasPrefix("/")` (`[main.swift:arguments]`).
- Resolves `arguments[0]` symlinks on startup and exits `1` if `executableIdentity(at:)` returns `nil` (`[main.swift:executableIdentity]`).
- Re-checks `executableIdentity(at: executable) == identity` on each poll iteration and calls `exit(0)` when the binary on disk changes (`[main.swift:executableIdentity]`).
- Polls every `0.25` seconds and runs `store.recover()` on a `3600`-second schedule (`[main.swift:nextRecovery]`).

## Side Effects
- Initializes `ConversationHandoffStore` and `ConversationSidecarWorker` at `--data-dir` (`[main.swift:store]`, `[main.swift:worker]`).
- Dispatches pending handoff prompts via `SidecarAgentAPI.invoke(prompt:environment:)` with `ProcessInfo.processInfo.environment` (`[main.swift:worker]`, `[main.swift:environment]`).
- Periodically invokes `store.recover()` when `Date() >= nextRecovery` (`[main.swift:nextRecovery]`).
- Writes `"Coding Rewind sidecar could not access its private queue.\n"` to `FileHandle.standardError` and exits `1` on thrown errors (`[main.swift:store]`).

## Verification
- Run: `swift test --filter ConversationHandoffTests`
- Run (full gate): `./scripts/check`
