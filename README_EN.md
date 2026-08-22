# claude-mem-gateway-sync

> 🔧 Fix claude-mem's silent failures in dynamic gateway environments — gateway-agnostic, no proxy lock-in

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
![Platform: macOS Linux](https://img.shields.io/badge/platform-macOS%20%7C%20Linux-lightgrey)

[中文](README.md) | English

---

## The Problem

**claude-mem's worker reads a static `~/.claude-mem/.env` file**, but gateway proxies
(codefuse, ccSwitch, LiteLLM, etc.) allocate dynamic ports on each startup and inject
`ANTHROPIC_BASE_URL`/`ANTHROPIC_AUTH_TOKEN` via `--settings env`.

When the next session gets a new gateway port, `.env` still points to the old port →
worker fails silently:
- ❌ No observations stored
- ❌ No error surfaced to the user
- ❌ Database goes stale with no visible indication

**This is a design mismatch, not a transient bug — the failure is guaranteed to recur
whenever the gateway proxy restarts.**

## The Solution

A **gateway-agnostic** fix toolkit that keeps claude-mem working reliably in any
dynamic gateway environment:

```
┌─────────────────────────────────────────────────────┐
│  Gateway Proxy (codefuse / ccSwitch / LiteLLM / custom) │
│  Dynamic port + ANTHROPIC_* env vars                     │
└─────────────────┬───────────────────────────────────┘
                  │
                  ▼
┌─────────────────────────────────────────────────────┐
│  SessionStart Hooks                                 │
│                                                     │
│  ① claude-mem-ensure-node-modules.sh ─ dependency   │
│  ② claude-mem-sync-env.sh           ─ credential    │
│     ├─ Source 0:   settings.json env block (trusted  │
│     │              truth source for GUI switchers    │
│     │              like CC Switch.app; remote OK)    │
│     ├─ Source 1:   Process env (fallback)            │
│     ├─ Source 1.5: ps --settings fallback            │
│     ├─ Source 2:   Login shell fallback              │
│     └─ Source 3:   Gateway log port probing          │
│                                                     │
│     Security: No token logging | localhost-only for  │
│     untrusted sources, settings.json exempt          │
│     Atomic writes | mkdir lock | 10s debounce         │
└─────────────────┬───────────────────────────────────┘
                  │
                  ▼
┌─────────────────────────────────────────────────────┐
│  ~/.claude-mem/                                     │
│  ├── .env           ← Synced port + token (atomic)   │
│  ├── settings.json  ← Synced MODEL                   │
│  └── claude-mem.db  ← Continuous observation store   │
└─────────────────────────────────────────────────────┘
```

## Quick Start

```bash
# 1. Clone
git clone https://github.com/articultur/claude-mem-gateway-sync.git
cd claude-mem-gateway-sync

# 2. One-command install
zsh tools/install.sh

# 3. Verify
zsh tools/diagnose.sh

# 4. Start a new Claude Code session — hooks activate automatically
```

> 💡 No configuration changes needed after install. Hooks run automatically on every
> SessionStart, keeping `.env` in sync with the gateway in the background.

## What's Included

| File | Purpose |
|------|---------|
| `hooks/claude-mem-sync-env.sh` | **Core**: multi-source credential discovery (Source 0–3) + security + model validity probe + worker lifecycle |
| `hooks/claude-mem-sync-env.bash` | bash port (Linux), kept in semantic lockstep with the zsh variant |
| `hooks/claude-mem-ensure-node-modules.sh` | Fix MODULE_NOT_FOUND from missing `node_modules` in engine mirrors |
| `tools/install.sh` | One-command installer (`--dry-run` / `--force` / `--uninstall`), deploys the version file |
| `tools/diagnose.sh` | Health check tool (7 categories, `--quick` / `--json` / `--repair`) |
| `tests/` | BATS test suite (sandboxed HOME + enforced guard + mock-gateway probe cases) |
| `docs/ROOT_CAUSE.md` | Root cause analysis: why ALL dynamic gateways have this problem |
| `docs/ARCHITECTURE.md` | Architecture: data flow, components, security model |
| `docs/BUG_TRACKING.md` | Known upstream bug tracking (10+ issues) |
| `CHANGELOG.md` | Version history: v1 → v2 → v3 |
| `CONTRIBUTING.md` | Contributing: dual-variant sync rules, shell trap checklist, security invariants |
| `SECURITY.md` | Security policy: token lifecycle, threat model, vulnerability reporting |
| `.claude/skills/claude-mem-gateway-sync.md` | Claude Code skill definition |

## Supported Gateways

✅ **CC Switch (GUI mode)** — persists `ANTHROPIC_*` directly into the
`~/.claude/settings.json` env block (remote URLs). Source 0 reads that file
directly, so claude-mem catches up on the next session after every provider
switch. `CLAUDE_MEM_MODEL` is compared with context-tier suffixes (`[1M]`)
normalized, so hand-configured names are not churned  
✅ **codefuse** — `--settings env` injected at engine start, dynamic ports  
✅ **ccSwitch (CLI mode)** — `--settings env` injected at CLI start, dynamic ports  
✅ **LiteLLM Proxy** — `export` in shell profile or wrapper script  
✅ **Custom proxy** — Any proxy that injects `ANTHROPIC_*` via env, `--settings`,
or the settings.json env block  

The project does not bind to any specific proxy implementation. Extend by
configuring `GATEWAY_LOG_PATHS` and `ENGINE_CACHE_PATHS`.

## Design Principles

### 🔒 Token Security
- Token sourced **only** from process environment (memory), never from log files
- Token status logged as `<set>` / `<EMPTY>` — raw value never appears on disk
- `.env` file permissions forced to `600`

### 🛡️ MITM Resistance
- `BASE_URL` from **untrusted sources** (process env, ps, logs) must match the
  localhost whitelist (`127.0.0.1` / `localhost` / `[::1]`)
- **Source 0 exemption**: URLs read from `~/.claude/settings.json`'s env block —
  the user's own credential destination — are trusted regardless of host
- Non-local URLs are rejected — even if an attacker appends a malicious URL to a
  world-readable log file

### 🔄 Graceful Degradation
- When the triple (MODEL, BASE_URL, TOKEN) is incomplete, logs diagnostic detail
  and exits cleanly — no silent skipping
- Warns when the existing `.env` URL is dead

### 🧵 Concurrency Safety
- `mkdir`-based atomic locking (macOS compatible, no `flock` dependency)
- Stale locks from crashed processes auto-broken after 60s
- `.env` written atomically via `tmp+mv`

## Version Evolution

| Version | Key Changes |
|---------|-------------|
| v1 | Basic env sync + login shell fallback |
| v2 | Three-source resolution + curl self-heal |
| **v3** | **Token isolation + localhost whitelist + atomic lock + Chroma cleanup + debounce** ← Current Stable |

See [CHANGELOG.md](CHANGELOG.md) for full details.

## Maintainers

The claude-mem user community. Contributions and feedback welcome.

## License

MIT — see [LICENSE](LICENSE)