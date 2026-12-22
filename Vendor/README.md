# Vendored Dependencies (`Vendor`)

## Overview
In-tree vendored Swift package dependencies pinned and patched locally for Coding Rewind's macOS desktop application.

## Subdirectories & Boundaries
- `KeyboardShortcuts`: [`./KeyboardShortcuts/README.md`](./KeyboardShortcuts/README.md) — Pinned `sindresorhus/KeyboardShortcuts 3.1.0` package with local exclusive Carbon registration (`kEventHotKeyExclusive`), registration state reporting, and injectable `UserDefaults` preferences.
