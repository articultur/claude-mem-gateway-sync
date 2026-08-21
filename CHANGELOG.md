# Changelog

All notable changes to the claude-mem gateway sync fix project.

---

## v3.1.0 (2026-08-21) — Cross-Platform & Operability

### Platform Support
- **Linux compatibility**: OS detection for `stat` format (`-f%m` vs `-c%Y`), lsof fallback
  to `/proc/net/tcp`, and nullglob handling across zsh/bash
- **Bash version**: `hooks/claude-mem-sync-env.bash` for Linux users without zsh

### Operability
- **diagnose.sh --repair**: Auto-repair 6 common issues (stale locks, .env permissions,
  chroma orphans, broken symlinks, old backups, WAL checkpoint)
- **install.sh --uninstall**: Clean removal of hooks and settings.json registrations
- **Log rotation**: Sync and node_modules logs auto-truncate at 1MB

### Robustness Fixes
- **settings.json creation**: Hook now creates settings.json if missing (previously
  failed silently and triggered spurious worker restarts)
- **Worker respawn verification**: After killing the worker for config reload, the hook
  now polls the health endpoint to confirm the supervisor respawned it
- **Debounce no longer skips writes**: MODEL-flip debounce still prevents worker kill-storms,
  but now applies .env and settings.json updates instead of exiting
- **Precise chroma cleanup**: Orphan cleanup no longer uses broad `pkill` patterns;
  only kills processes traceable to the claude-mem supervisor

### Security
- **Backup permission hardening**: Explicit `chmod 600` on `.env.bak-sync-latest`

### Developer Experience
- **GitHub Actions CI**: shellcheck + syntax validation on push/PR
- **.shellcheckrc**: Curated disable list for hook-specific patterns
- **Version self-check**: Hook logs a non-blocking WARN when a newer GitHub release exists

---

## v3.0.0 (2026-07-10) — Current Stable

### Security Fixes
- **Token isolation**: ANTHROPIC_AUTH_TOKEN now sourced ONLY from process environment (never from world-readable log files).
  Previously v2 read plaintext tokens from `engine.log` (0644 permissions), expanding the exposure surface.
- **localhost whitelist**: BASE_URL is validated against a localhost-only allowlist (`127.0.0.1`, `localhost`, `[::1]`).
  Even if an attacker appends a malicious URL to the log file, it is rejected — preventing MITM token exfiltration.
- **Log safety**: Token state is logged only as `<set>` or `<EMPTY>` — the raw token value never appears in any log file.
- **Atomic .env writes**: Uses `tmp+mv` with `mkdir`-based atomic locking (macOS-compatible, no `flock` dependency).
  Prevents multi-window concurrent writes from corrupting the `.env` file.

### Robustness Fixes
- **Dead-code removal**: The v2 "self-heal" branch that was never reachable (gated on a condition that could not be true) has been removed.
- **Health check semantics**: Connectivity check now treats `2xx` and `4xx` as healthy (port alive, gateway responding).
  Previously only `http=000` was treated as dead — missing `401`/`502`/`503` failures.
- **Dynamic port probing**: When the existing `.env` port is dead, probes ALL historical gateway ports from logs
  (newest first) to find a live one, rather than blindly trusting the last-seen static snapshot.
- **Chroma orphan cleanup**: Before worker restart, pre-clears residual `chroma-mcp` processes from previous generations.
  Without this, 16+ zombie processes can pile up holding the same chroma data directory, corrupting the persistence layer.
- **Restart debounce**: 10-second minimum interval between worker restarts prevents kill-storms when MODEL flips
  between multiple resolution sources.

### New Features
- **Source 1.5 — ps fallback**: Extracts `ANTHROPIC_*` from the Claude Code main process `--settings` JSON
  (via `ps`), bypassing the SessionStart hook subprocess env-inheritance race condition.
  Session-aware: prefers the session whose BASE_URL matches the existing `.env` to avoid stealing other sessions' config.
- **Three-source resolution chain**: Process env → ps --settings fallback → login shell → log file (non-secret fields only).
- **Graceful degradation**: When the triple (MODEL, BASE_URL, TOKEN) is incomplete, logs the gap with diagnostic detail
  instead of silently exiting.

---

## v2.0.0 (2026-07-10)

### Added
- Three-source value resolution: process env → engine.log parse → login shell
- Curl-based connectivity self-heal on `http=000`
- All-branch logging (no more silent exits)
- `chmod 600` on `.env` writes
- Per-rewrite `.env` backup (`$ENVFILE.bak-sync-$$`)

### Known Issues (fixed in v3)
- Self-heal branch was dead code (never executed)
- Connectivity check only recognized `http=000` as dead (missed 401/502/503)
- Plaintext token read from world-readable `engine.log` (0644)
- `sed`-based JSON parsing was fragile
- No concurrency protection for `.env` writes

---

## v1.0.0 (2026-07-08) — Original

### Initial Implementation
- Basic env sync from SessionStart hook subprocess
- Login shell fallback (`zsh -lic`)
- Worker restart on config change
- Silent exit when triple incomplete

### Root Cause (discovered post-deploy)
- SessionStart hook subprocess does not reliably inherit `ANTHROPIC_*` from the main process
- `.zshrc` / `.zprofile` never export `ANTHROPIC_*` variables
- Gateway port rotation (dynamic per engine start) left `.env` pinned to dead ports
- Worker SDK queries failed silently — no STORED, no error, no visibility

---

## Companion: node_modules Guard (2026-07-10)

### Added
- `claude-mem-ensure-node-modules.sh` — SessionStart guard that ensures plugin `node_modules` are present
- Fixes `MODULE_NOT_FOUND zod/v3` errors caused by engine images syncing only `scripts/*.cjs` bundles
- Symlink-based repair: borrows `node_modules` from `~/.claude` original plugin cache
- Non-blocking: always exits 0 so hooks chain continues

---

## Upstream Bug Backlog

See [docs/BUG_TRACKING.md](docs/BUG_TRACKING.md) for the 10+ known issues in claude-mem plugin source
that are outside the scope of this gateway-sync project.