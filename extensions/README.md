# Browser Extensions (`extensions`)

## Overview
Browser extension implementations that capture web and AI-chat selections, page links, and full-page reading bodies directly to the Memos `/api/memos` backend without invoking desktop custom URL schemes.

## Subdirectories & Boundaries
- `web-clipper`: [`./web-clipper/README.md`](./web-clipper/README.md) — Zero-dependency Manifest V3 Chrome extension providing selection pill/toast capture, context-menu page-link (`save-page-link-to-coding-rewind`) and full-page reading-body (`save-page-reading-to-coding-rewind`) capture, Markdown + conversation/page provenance extraction, W3C text fragments, and `chrome.storage.local` offline outbox replay.
