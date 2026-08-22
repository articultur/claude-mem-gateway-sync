# Changelog

All notable changes to the claude-mem gateway sync fix project.

---

## v3.3.0 (2026-08-22) — Pre-write Model Validity Probe + Review Hardening

### Hook: refuse to sync a bad model (both .sh/.bash variants)
- New pre-write guard: when the resolved config would CHANGE on disk, the hook
  probes the model with a minimal `POST /v1/messages` (max_tokens=8) before
  persisting anything.
  - Explicit **model-class** API error (message/type/code mentions the model,
    e.g. z.ai 1214 "modelCode 不存在") → sync refused, WARN logged, config untouched
  - Other API errors (authentication_error / 429 rate limit / quota / upstream
    5xx passthrough) → sync proceeds — they are not the model's fault, and
    blocking the whole triple on them would starve claude-mem silently
  - Network-level failure (offline / DNS / gateway down) → sync proceeds
    (offline tolerance — graceful degradation beats false positives)
  - Unchanged fast path skips the probe entirely (zero per-session cost)
  - Probe sends BOTH `x-api-key` and `Authorization: Bearer` (via `curl -K -`
    stdin config, so the token never enters the process argv / ps output)
- Motivation: 2026-08-21 incident — a polluted `ANTHROPIC_MODEL` propagated to
  claude-mem and failed 100% of SDK calls silently.

### Review hardening (full independent code review, all findings fixed)
- **C1 (critical)**: a corrupted `~/.claude-mem/settings.json` used to yield an
  empty `NEW_SETTINGS` that compared as "changed" → kill-worker loop every
  session on a file that never heals. Now reported as `PARSE_ERROR`/empty and
  explicitly NOT treated as a change; loud ERR log names the file and remedy.
  Regression-tested (`tests/regressions.bats`).
- **M5**: `settings.json` writes are now atomic (`tempfile` + `os.replace`) —
  the torn-write window that could create the C1 corruption is closed.
- **H1**: bash variant crashed (`wpid: unbound variable`) on the debounce path
  under `set -u`; `wpid` is now initialized unconditionally.
- **H2**: bash variant's chroma sweep + respawn probe ran OUTSIDE the debounce
  guard (kill could happen despite "skipping kill"); block restructured to
  match the zsh variant.
- **M1**: chroma sweep is ownership-checked — only true orphans (ppid 1) or
  processes whose parent belongs to claude-mem are killed; the user's own
  chroma instances from other projects are never touched.
- **M2**: worker port is cached BEFORE the PIDFILE is removed; respawn
  verification no longer falls back to the wrong default port.
- **M3**: `install.sh` only deploys the version file when hooks were actually
  copied (or are already identical) — a stale-hook + new-version-file state no
  longer permanently silences the update hint.
- **M4**: probe auth headers moved to `curl -K -` (token no longer ps-visible);
  SECURITY.md's macOS `ps` visibility statement corrected.
- **L1**: the IPv6 localhost pattern `http://[::1]:*` was an unescaped
  character class and never matched — now escaped and regression-tested.
- **L3/L4/L6**: model normalization strips leading whitespace; log rotation
  temp files are `$$`-suffixed; `.env` header comment version bumped.
- **L8**: `install.sh` backs up a corrupt `~/.claude/settings.json` before
  rebuilding it from `{}`.

### Tests: sandbox guard (root-cause fix for the 2026-08-21 incident)
- `tests/test_helpers.bash`: all mutating helpers (`write_cc_settings`,
  `write_mem_env`, `write_mem_settings`, `run_sync_hook*`) now refuse to run
  unless `HOME == SANDBOX` (i.e. `setup_sandbox` is active). A missing
  `setup_sandbox` call now fails the test loudly instead of writing the real
  `~/.claude` — which is exactly how the incident's fake triple leaked.
- Suite-wide debounce pre-arming: `setup_sandbox` writes `.last-restart=now`
  so changed=1 cases never run the real kill/chroma/respawn machinery against
  the host; kill-path tests opt in explicitly (review M6).
- Mock gateway records received auth headers; new `tests/regressions.bats`
  (7 cases) pins C1/H3/H4/L1/M2 behaviors. 33 tests total, all green.
- New `tests/sandbox-guard.bats` (4 cases) pinning the guard behavior.

### Fix: diagnose.sh `set -u` crash
- `tools/diagnose.sh` referenced `$BASE_ENV` unguarded; when
  `~/.claude-mem/settings.json` is missing the variable is never assigned and
  zsh `set -u` aborted the script right at the summary (the red test left over
  from v3.2.0). Now uses `${BASE_ENV:-<BASE_URL unknown>}`.

---

## v3.2.0 (2026-08-21) — CC Switch GUI Mode (settings.json-Persisted Credentials)

### New: Source 0 — settings.json env block (trusted truth source)
- **Problem**: GUI switchers (CC Switch.app) persist `ANTHROPIC_*` directly into
  `~/.claude/settings.json`'s env block with **remote** base URLs. The localhost
  whitelist rejected those URLs, so the hook always SKIPped — `.env` stayed stale
  and claude-mem failed silently after every provider switch.
- **Fix**: New Source 0 reads the settings.json env block directly (highest
  priority, ahead of process env). URLs from that file are trusted regardless of
  host: it is the user's own credential destination, not attacker-writable input.
  Also bypasses the hook subprocess env-inheritance race entirely.
- `.bash` variant updated in lockstep.

### Changed
- **localhost whitelist scoped to untrusted sources**: process-env / ps / log
  URLs still must be localhost; settings.json-sourced URLs are exempt.
- **`CLAUDE_MEM_CLAUDE_AUTH_METHOD` no longer written**: the sync hook used to
  force `"gateway"`, silently overriding hand-configured values (e.g. `"api-key"`).
- **Model name normalization**: `CLAUDE_MEM_MODEL` comparison strips context-tier
  suffixes (`[1M]` etc.), so `glm-5.3` (hand-configured) is not churned to
  `glm-5.3[1M]` (settings.json env). Written values use the normalized name.
- **Worker health port discovery**: respawn verification and diagnose.sh now
  discover the worker port (`worker.pid` "port" → `CLAUDE_MEM_WORKER_PORT` →
  37777) instead of hardcoding 37777, fixing false "worker not responding"
  warnings on non-default ports.
- **diagnose.sh trust check**: "BASE_URL is localhost" replaced by "BASE_URL
  trusted" — PASS when the URL matches the settings.json env block or is
  localhost; FAIL only for non-local URLs matching no trusted source.
- **diagnose.sh probe auth**: `/v1/messages` probe now sends both `x-api-key`
  and `Authorization: Bearer` (gateway-style endpoints accept the latter).

### Fixed
- **diagnose.sh crashed under `zsh`/`set -u`** (upstream bugs, script never ran
  past its first check): `local detail="$3"` on two-argument calls raised
  "parameter not set" → `${3:-}`; `local status=` collided with zsh's read-only
  special parameter `$status` ("read-only variable") → renamed to `_st`.
- **Spurious `.env` rewrites**: values in the existing `.env` wrapped in quotes
  (`KEY="value"` — common in hand-written files) never compared equal to
  unquoted discovered values, forcing a rewrite + worker kill every session.
  Comparison now strips surrounding quotes before diffing.
- **install.sh aborted on fresh machines**: `dry()` returned non-zero when
  `DRY_RUN=false` (`[ ... ] && echo` short-circuit) and `set -e` killed the
  installer the first time it needed to create `~/.claude/hooks/`. Now `|| true`.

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