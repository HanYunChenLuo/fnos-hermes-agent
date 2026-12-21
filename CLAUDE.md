# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

fnOS (飞牛 NAS) `.fpk` packaging of the upstream [NousResearch/hermes-agent](https://github.com/NousResearch/hermes-agent), maintained as a fork by HanYunChenLuo (GitHub: `HanYunChenLuo/fnos-hermes-agent`, also the release/update source — all repo links and the auto-updater point there). The repo contains **the fnOS integration layer only** — the Hermes core Python source lives in `app/hermes-src/`, which is **cloned from upstream at build time** (not committed; see `config/bootstrap/hermes-version.env` for `HERMES_VERSION` / `HERMES_TAG` / `HERMES_PYTHON_VERSION`).

Repo docs, comments, and changelogs are written in Chinese — keep that convention.

## Build

```bash
bash build-fpk.sh          # 本地打包验证；产出 pkg/fnos-hermes-agent_v<manifest版本>.fpk
```

- `build-fpk.sh` is the canonical cross-platform build (also used by CI). It: clones `app/hermes-src` at `HERMES_TAG` if missing → prebuilds upstream web/TUI frontends (stamp-cached) → rsyncs a slim copy → injects real version into `hermes-src/pyproject.toml` (upstream ships `version = "0.0.0"` placeholder) and patches `av==18.1.0` → `18.1.1` → normalizes modes (dir 777 / file 666) → runs `fnpack build`.
- Official releases are built by GitHub Actions (`.github/workflows/Build_fnos-hermes-agent.yml`, `workflow_dispatch` with optional version input). Feature-branch pushes only build + upload artifacts, no Release.
- `build-slim.sh` is the legacy Windows/robocopy path with hardcoded `C:\Users\veenyi` paths — do not use on Linux.
- There are no tests or linters in this repo; the build script's runtime-resource assertions are the only automated verification.

### Version rules (enforced by build-fpk.sh)

The `manifest` version is **strictly bound** to `HERMES_VERSION`: it must equal it (when Hermes core is upgraded) or be `HERMES_VERSION.N` (package-only rebuild; fnOS refuses to install an fpk with an unchanged version, hence the build-number increment). Every released version must get an entry at the top of `UPDATE-LOG.md` (single ongoing record, newest first).

### Privacy guard

The build scrubs files matching `Ferr0li|紫寒` or `C:\Users\veenyi` from the package copy. Never add personal information to files that ship in the fpk.

## Architecture

```
fnOS 桌面 → cmd/main start → Monitor (app/server/monitor.js, Node.js ESM, ~11k lines)
                                   ├─ Unix socket /var/apps/hermes-agent/hermes-agent.sock
                                   │    └─ serves 控制面板 (app/ui/index.html, single-file ~15k lines)
                                   └─ HTTP 代理 → Hermes Gateway (:8742, GATEWAY_PORT) → 模型 API / WS
```

- **`cmd/`** — fnOS lifecycle shell scripts, driven by fnOS-injected `TRIM_*` env vars (`TRIM_APPDEST`, `TRIM_PKGHOME`, `TRIM_PKGVAR`). `main` = start/stop/status of the monitor; `install_callback` creates the uv venv and runs `uv pip install -e "hermes-src[all,voice]"` (editable install bypasses upstream's PyPI build guard); `upgrade_callback` preserves data/venv; `uninstall_callback` keeps everything unless the user opted into data deletion.
- **`app/server/`** — the Monitor. `monitor.js` is the monolithic entry: socket listener with self-healing (fnOS resets can drop the socket), token auth, process management of gateway/dashboard, Cloudflare tunnel management. `custom_routes.js` (`handleCustomRoute`) intercepts panel-specific routes (personas / channels / skills / app-update) **before** the generic proxy handler. `provider-config.js` holds provider presets; `connectors.js` the connector catalog; `experts-data.js` the expert personas; `whatsapp-bridge/` is the Baileys bridge; `pty_bridge.py` bridges chat PTY sessions.
- **`app/ui/index.html`** — the entire control panel in one file (no bundler; vendored libs in `app/ui/scripts/`).
- **Auth model**: `monitor.token` is regenerated at each app start; the UI fetches it from `/api/health` (so it is a CSRF-ish guard, not a real auth boundary). `handleFetch` gates a whitelist of write paths (`writePaths`); custom routes are gated by namespace prefix in `customRouteNeedsToken` (monitor.js) — **before adding a new custom route, add its path prefix to `CUSTOM_ROUTE_WRITE_PREFIXES`**. File APIs are confined to DATA_DIR + KB vault (`_confineFilePath`, symlink-resolved; DELETE also refuses the root). Don't add custom auth headers on `/proxy/dashboard/*` requests — they trigger CORS preflight that fails on fnOS's app center (a past 401 root cause).
- **Internal self-calls**: code in `custom_routes.js` that POSTs back to the monitor itself (e.g. `/api/eval/smoke`) must attach the token from `DATA_DIR/.monitor_token`, or the prefix gate will 401 it.
- **Ports**: gateway 8742, dashboard 9219 (loopback). Both overridable via `GATEWAY_PORT` / `DASHBOARD_PORT`. Chosen specifically to avoid hermes-studio's 8642 gateway conflict — don't move them back.
- **Runtime paths on the NAS**: app at `/var/apps/hermes-agent`, persistent data at `APP_DIR/home/data` (venv, config.yaml, .env, sessions, skills, SOUL.md), runtime state in `var/` (pids, logs, token), backup/persisted data at `/vol1/@appdata/hermes-agent`.

## Key gotchas

- `app/hermes-src` may exist locally (cloned by a prior build) but is gitignored; never edit it to fix issues — changes belong in the fnOS layer or must be upstreamed.
- The UI is a single HTML file with inline JS; functions referenced by inline `onclick` must be attached to `window`, a recurring source of "button does nothing" bugs.
- Signals must use full names (`SIGTERM`/`SIGKILL`) — shorthand (`TERM`/`KILL`) silently fails with `process.kill` in this codebase.
- Frontend BASE path is derived from the injected `<base href>`; monitor strips it when routing static files. Keep both sides in sync when touching asset paths.
