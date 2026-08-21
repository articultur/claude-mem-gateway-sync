# Architecture: claude-mem Gateway Sync

## System Overview

```
┌─────────────────────────────────────────────────────────────────────┐
│                        GATEWAY PROXY LAYER                            │
│  (codefuse / ccSwitch / LiteLLM / custom)                            │
│                                                                      │
│  Starts on dynamic port (e.g., 127.0.0.1:51923)                     │
│  Passes ANTHROPIC_BASE_URL + ANTHROPIC_AUTH_TOKEN + ANTHROPIC_MODEL   │
│  via --settings '{"env": {...}}' to Claude Code main process          │
└──────────────────────┬──────────────────────────────────────────────┘
                       │
                       ▼
┌─────────────────────────────────────────────────────────────────────┐
│                    CLAUDE CODE MAIN PROCESS                           │
│                                                                      │
│  ┌────────────────────────────────────────────────────────────┐     │
│  │ SessionStart Hook Chain                                     │     │
│  │                                                             │     │
│  │  [1] claude-mem-ensure-node-modules.sh (node_modules guard) │     │
│  │  [2] claude-mem-sync-env.sh        (credential sync)        │     │
│  └────────────────────────────────────────────────────────────┘     │
└─────────────────────────────────────────────────────────────────────┘
                       │
                       ▼
┌─────────────────────────────────────────────────────────────────────┐
│                    CLAUDE-MEM RUNTIME                                 │
│                                                                      │
│  ┌──────────────────┐  ┌──────────────────┐  ┌──────────────────┐  │
│  │   .env (static)  │  │ settings.json    │  │ claude-mem.db    │  │
│  │                  │  │                  │  │                  │  │
│  │ ANTHROPIC_BASE_  │  │ CLAUDE_MEM_MODEL │  │ observations     │  │
│  │   URL=127.0.0.1  │  │ CLAUDE_MEM_      │  │ pending_msgs     │  │
│  │   :51923         │  │   CLAUDE_AUTH_   │  │ sessions         │  │
│  │ ANTHROPIC_AUTH_  │  │   METHOD=gateway │  │                  │  │
│  │   TOKEN=sk-...   │  │                  │  │                  │  │
│  └──────────────────┘  └──────────────────┘  └──────┬───────────┘  │
│                                                     │              │
│  ┌──────────────────┐  ┌────────────────────────────┘              │
│  │ Observer Process │  │                                           │
│  │ (health monitor) │  │  ┌──────────────────────────────────┐     │
│  └──────────────────┘  └──┤ Worker Process                   │     │
│                           │                                  │     │
│  ┌──────────────────┐     │  Reads .env → SDK client →       │     │
│  │ Supervisor       │     │  API calls to gateway →          │     │
│  │ (process mgr)    │     │  stores observations in DB        │     │
│  └──────────────────┘     └──────────────┬───────────────────┘     │
│                                          │                          │
│  ┌───────────────────────────────────────┘                          │
│  │                                                                  │
│  │  ┌──────────────────┐                                           │
│  └──┤ Chroma Process   │  (persistent vector store)                │
│     └──────────────────┘                                           │
└─────────────────────────────────────────────────────────────────────┘
```

---

## Component Details

### 1. `claude-mem-sync-env.sh` — Credential Synchronization Hook

**Purpose**: Bridge the gap between the gateway's dynamic runtime configuration and
claude-mem's static file-based configuration.

**Runtime**: SessionStart hook, runs once per Claude Code session.

**Data Flow**:

```
SESSION START
     │
     ├─ Source 0: ~/.claude/settings.json env block (TRUSTED truth source)
     │           GUI switchers (CC Switch.app) and manual configs persist
     │           ANTHROPIC_* here. Remote URLs trusted (user's own file).
     │           Highest priority; bypasses hook env-inheritance race.
     │
     ├─ Source 1: Direct env vars (ANTHROPIC_BASE_URL, etc.) — fallback
     │           TOKEN sourced from process memory only
     │
     ├─ Source 1.5: ps --settings fallback
     │              Scans live Claude Code processes for --settings JSON
     │              Extracts env.ANTHROPIC_* fields
     │              Preference: session whose BASE_URL matches existing .env
     │
     ├─ Source 2: Login shell (zsh -lc) fallback
     │           Checks for exported ANTHROPIC_* in shell profiles
     │
     ├─ Source 3: Gateway log files (non-secret fields only)
     │           Parses historical gateway log lines for BASE_URL + MODEL
     │           NEVER reads TOKEN from log files
     │           Dynamic port probing: tests historical ports for liveness
     │
     ├─ SECURITY: localhost whitelist (untrusted sources only)
     │           BASE_URL from Sources 1–3 must be 127.0.0.1 / localhost / [::1]
     │           Source 0 URLs exempt (settings.json is the credential destination)
     │
     ├─ If MODEL changed (tier-suffix-normalized) → update settings.json (CLAUDE_MEM_MODEL)
     │           CLAUDE_MEM_CLAUDE_AUTH_METHOD intentionally untouched
     │
     ├─ If BASE_URL or TOKEN changed → atomic write .env (tmp+mv)
     │
     ├─ Connectivity check → warn if dead
     │
     └─ If config changed → restart worker (with 10s debounce)
         └─ Pre-clean chroma orphans; respawn verified on discovered port
```

**Security invariants**:
- Token NEVER read from untrusted files (only process env or settings.json env block)
- Token NEVER appears in log output (`<set>` / `<EMPTY>` markers)
- BASE_URL from untrusted sources validated against localhost whitelist;
  settings.json-sourced URLs exempt (user's own credential destination)
- `.env` permissions forced to `600` (owner read/write only)
- Atomic writes prevent partial-file reads

**Concurrency invariants**:
- `mkdir`-based lock prevents simultaneous writes
- Stale lock (>60s) auto-broken (crashed process recovery)
- 10s restart debounce prevents kill-storms from MODEL flips

### 2. `claude-mem-ensure-node-modules.sh` — Plugin Node Modules Guard

**Purpose**: Fix MODULE_NOT_FOUND errors caused by engine images that sync plugin
bundles but not their node_modules dependencies.

**Runtime**: SessionStart hook, runs before the sync hook.

**Data Flow**:

```
SESSION START
     │
     ├─ For each engine cache path (configured):
     │    │
     │    ├─ Scan: <engine_cache>/<owner>/<plugin>/<version>/
     │    │        Look for directories with scripts/*.cjs bundles
     │    │
     │    ├─ Test: require.resolve('zod/v3') in plugin dir
     │    │         Skip if already working
     │    │
     │    ├─ Borrow source 1: Same plugin + same version
     │    │                  Symlink from ~/.claude/plugins/cache/<owner>/<plugin>/<ver>/node_modules
     │    │
     │    ├─ Borrow source 2: Same plugin + cross-version
     │    │                  Symlink from any version of same plugin with working node_modules
     │    │                  (zod ABI is version-compatible)
     │    │
     │    └─ Verify: require.resolve('zod/v3') post-fix
     │
     └─ Always exits 0 (non-blocking)
```

**Design decisions**:
- Read-only: only creates symlinks, never modifies plugin source files
- Cross-version borrowing: zod's ABI rarely breaks between minor versions,
  so borrowing node_modules from a different version is safe and pragmatic
- Non-blocking: always returns success (0) so the hook chain never stalls

### 3. `tools/install.sh` — Automated Installer

**Purpose**: One-command setup that copies hooks to the correct location and
registers them in Claude Code's settings.json.

**Operations**:
1. Create `~/.claude/hooks/` and `~/.claude-mem/logs/` directories
2. Copy hook scripts, `chmod +x`
3. Register both hooks in `~/.claude/settings.json` as SessionStart hooks
4. Verify: syntax check, executable check, JSON validity

### 4. `tools/diagnose.sh` — Health Check Diagnostic

**Purpose**: One-command health check covering all layers of the system.

**Checks** (7 categories):
1. **Configuration Files** — presence of settings.json, .env, worker.pid
2. **Configuration Consistency** — MODEL, BASE_URL, TOKEN all present
3. **Gateway Connectivity** — port reachable, /v1/messages responds
4. **Worker Health** — process alive, health endpoint responding
5. **Database** — file exists, observation count, pending message backlog
6. **Log Health** — sync log active, node_modules log active
7. **Hook Registration** — hooks present in SessionStart

Options: `--quick` (skip slow probes), `--json` (machine-readable output)

---

## File Layout

```
~/.claude-mem/
├── .env                          # ANTHROPIC_BASE_URL + AUTH_TOKEN (managed by sync hook)
├── .env.bak-sync-latest          # Pre-update backup
├── .env.lock.d/                  # mkdir-based write lock
├── settings.json                 # CLAUDE_MEM_MODEL + auth_method (managed by sync hook)
├── worker.pid                    # Worker process PID (JSON)
├── supervisor.json               # Supervisor state
├── observer-health.json          # Consecutive failure counter
├── .last-restart                 # Unix timestamp of last worker restart
├── claude-mem.db                 # SQLite observations database
├── chroma_data/                  # Chroma vector store (persistent)
├── logs/
│   ├── claude-mem-env-sync.log   # Sync hook output
│   └── ensure-node-modules.log   # Node modules guard output
└── ...

~/.claude/
├── settings.json                 # Claude Code settings (hooked by install.sh)
└── hooks/
    ├── claude-mem-sync-env.sh    # Gateway credential bridge (managed by install.sh)
    └── claude-mem-ensure-node-modules.sh  # Plugin dependency guard (managed by install.sh)
```

---

## Version Evolution

| Version | Key Changes | Issues |
|---------|-------------|--------|
| v1 | Basic env sync, login shell fallback | Unreliable env inheritance, silent exit |
| v2 | Three-source resolution, curl self-heal | Token in logs, fragile JSON parsing, no locking |
| v3 | Token isolation, localhost whitelist, atomic writes, chroma cleanup, debounce | Current stable |

See [CHANGELOG.md](../CHANGELOG.md) for full details.