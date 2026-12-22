# Progress Page Generator & Validator (`progress`)

## Overview
Self-contained Python CLI (`progress.py`) that initializes, refreshes from GitHub state, renders deterministically, validates, and publishes the repository's static progress dashboard (`progress/progress.json` and `progress/index.html`) without runtime network fetches or external asset dependencies.

## Interface
- Module constants: `ROOT` (repository root), `CONFIG` (`progress/progress.json`), and `STATUSES` (`{'done', 'in_progress', 'blocked', 'planned', 'unverified'}`) (`[progress.py:ROOT,CONFIG,STATUSES]`).
- CLI entrypoint `main` supporting subcommands `init`, `refresh`, `render`, `check`, and `publish`, with flags `--repository`, `--title`, `--live`, `--publication`, `--adapter`, and `--receipt` (`[progress.py:main]`).
- GitHub inspection helpers: `github`, `github_files`, `outside_progress`, `progress_pull`, `progress_ancestry`, `live`, and `live_matches` (`[progress.py:github,github_files,outside_progress,progress_pull,progress_ancestry,live,live_matches]`).
- Schema and file helpers: `schema`, `safe_path`, `paths`, `require`, `write_json`, and `run` (`[progress.py:schema,safe_path,paths,require,write_json,run]`).
- Static HTML/SVG/CSS/JS scanners: `HTML` (`HTMLParser`), `normalized_css`, `css_urls`, `srcset_urls`, `html_files`, `relative_target`, `resource_document`, `resources`, `links`, `contained`, `texts`, `forbidden`, and `repo_links` (`[progress.py:HTML,normalized_css,css_urls,srcset_urls,html_files,relative_target,resource_document,resources,links,contained,texts,forbidden,repo_links]`).
- Rendering and verification pipeline: `builtin`, `generate`, `regenerate`, `publication`, and `check` (`[progress.py:builtin,generate,regenerate,publication,check]`).

## Invariants
- Config validation requires `schema_version == 1`, `owner/repo` syntax for `repository` and `related_repositories`, unique `inputs`/`outputs` containing `page`, unique positive integer `tracked.pulls`/`issues`, globally unique `[a-z0-9-]+` section/item IDs, `status` in `STATUSES`, and typed evidence references (`pull`, `issue`, `release`, `commit`, `file`, `note`) matching tracked/open items or known releases (`[progress.py:schema,STATUSES]`).
- All configured paths must be non-empty relative POSIX paths without backslashes, `..`, or drive prefixes resolving inside `ROOT` (or output destination), and relative HTML/CSS/JS targets must resolve to existing files inside `ROOT` (`[progress.py:safe_path,paths,relative_target]`).
- Rendered HTML/SVG/CSS/JS outputs must stay self-contained: no `//` or `http(s)` URLs, backslashes, CSS `image-set()`/`src()` strings, duplicate HTML attributes, `on*`/`ping` attributes, `base[href]`, invalid meta refresh, runtime network/worker/local-path patterns (`fetch`, `XMLHttpRequest`, dynamic `import`, `WebSocket`, `EventSource`, `sendBeacon`, `importScripts`, `Worker`, `SharedWorker`, local home/drive paths), or external `@import`/`script[src]`/non-metadata `link[href]` (`[progress.py:HTML,contained]`).
- Non-binary texts must not contain prohibited regex terms or `github.com/<owner>/<repo>` references outside `repository` and `related_repositories` (`[progress.py:forbidden,repo_links]`).
- Generated outputs must match `set(c['outputs'])` exactly and regenerate byte-for-byte identically to committed outputs; the built-in renderer requires `outputs == [page]` (`[progress.py:generate,regenerate,builtin]`).
- Online `--live` checks require `PUBLIC` visibility, non-truncated GitHub pagination (`< 3000` files total, `< 100` in final page), `facts.main` as a 40-char lowercase hex SHA equal to or ancestor of the default branch with intermediate commits limited to `progress/`, and snapshot parity excluding progress-only open PRs (`[progress.py:live_matches,progress_ancestry,progress_pull,github_files,check]`).
- `init` requires `--repository`, `--title`, and an absent `progress/` directory; `publish` requires `--adapter artifact`, `--publication`, `--receipt` outside `ROOT`, a passing online check, clean git `HEAD` matching `source.commit_sha`, an `https://` publish URL, positive integer `version`, matching `version_id`, valid `readback.dir`, exact reachable file SHA-256 digests, substring containment (`raw in readback.read_bytes()`) against `readback.dir/index.html` for `c['page']`, and exact byte equality (`raw == readback.read_bytes()`) for all other reachable files (`[progress.py:publication,main]`).

## Side Effects
- Spawns subprocesses: `gh api` / `gh repo view` for live GitHub state, `sys.executable -B <renderer> --out <dest>` for custom renderers, and `git rev-parse HEAD` / `git status --porcelain --untracked-files=all` during `publish` (`[progress.py:run,github,live,check,generate,main]`).
- Writes `progress/progress.json`, copies `progress/progress.py`, and renders `c['page']` on `init`; overwrites `progress/progress.json` on `refresh` when facts change (`[progress.py:main,write_json]`).
- Creates temporary directories via `tempfile.TemporaryDirectory()` during `render` and `regenerate`, copying outputs into `ROOT` on `render` (`[progress.py:main,regenerate,generate]`).
- Creates parent directories and writes the publication receipt JSON to `--receipt` outside `ROOT` on `publish`, and writes status/diagnostics to stdout/stderr before exiting (`[progress.py:main,write_json,check]`).

## Verification
- Run: `python3 -B progress/progress.py check`
