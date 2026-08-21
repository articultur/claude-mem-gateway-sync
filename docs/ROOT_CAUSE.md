# Root Cause Analysis: claude-mem Silent Observation Failures

## Summary

**Symptom**: claude-mem silently stops storing observations. No errors are surfaced to the user,
no STORED notifications appear, and the database grows stale.

**Root Cause**: A static configuration contract (`~/.claude-mem/.env`) breaks when the upstream
API gateway port or token rotates between sessions.

**Impact**: All extraction is silently lost until the gateway configuration is manually repaired.
This is a **design mismatch**, not a transient bug — the failure is guaranteed to recur
whenever the gateway proxy restarts.

---

## The Architecture Mismatch

### How claude-mem Gets Its Credentials

```
┌──────────────────────────────────────────────────────────────┐
│  Claude Code Main Process                                     │
│  $ ./claude --settings '{"env":{"ANTHROPIC_BASE_URL":        │
│          "http://127.0.0.1:51923","ANTHROPIC_AUTH_TOKEN":    │
│          "sk-..."}}'                                          │
│                                                               │
│  ┌──────────────────┐    ┌──────────────────────────────┐    │
│  │ SessionStart Hook │    │ claude-mem Worker (subprocess)│   │
│  │ env: INHERITED?   │    │ env: reads ~/.claude-mem/.env │   │
│  │ ANTHROPIC_BASE_URL│    │      (STATIC FILE ON DISK)    │   │
│  └──────────────────┘    └──────────────────────────────┘    │
└──────────────────────────────────────────────────────────────┘
```

The SessionStart hook subprocess may or may not inherit `ANTHROPIC_*` from the main process
— this is a **race condition** that depends on how the hook subprocess is spawned.

### How Gateway Proxies Work

```
Session 1: gateway starts → port 51923 → --settings env={BASE_URL: http://127.0.0.1:51923}
Session 2: gateway starts → port 59421 → --settings env={BASE_URL: http://127.0.0.1:59421}
Session 3: gateway starts → port 60102 → --settings env={BASE_URL: http://127.0.0.1:60102}
```

Ports are dynamic. Each new engine/gateway session gets a new port. The old port dies
when the old process exits.

### The Silent Failure Mode

```
Session N:
  1. Hook writes BASE_URL=http://127.0.0.1:51923 to .env
  2. Worker reads .env → connects to port 51923 → WORKS

Engine restarts (user closes terminal, reopens):
  old port 51923 DIES, new port 59421 assigned

Session N+1:
  1. Hook runs → but ANTHROPIC_* not inherited from main process → SKIP
  2. Worker reads .env → tries http://127.0.0.1:51923 → DEAD PORT
  3. SDK HTTP client gets connection refused → no callback fires
  4. No STORED notification → user assumes everything is fine
  5. claude-mem appears to work (most tool calls succeed, just no extraction)
```

The failure is **silent** because:
- The SDK's HTTP client handles the error internally without surfacing it
- No crash or exception propagates to the user's session
- The worker stays alive, just fails every API call
- Tool calls succeed (extraction happens in-process, only storage fails)

---

## Why This Affects ALL Dynamic Gateways

This is not specific to any one proxy implementation. The pattern is universal:

| Gateway | How it injects ANTHROPIC_* | Port behavior |
|---------|---------------------------|---------------|
| codefuse | `--settings env` at engine start | New port per engine instance |
| ccSwitch | `--settings env` at CLI start | New port per process |
| LiteLLM Proxy | `export` in shell profile or wrapper script | Varies (static or dynamic) |
| Custom proxy | `--settings env` or env export | Varies |

Any proxy that:
1. Uses dynamic ports (most do, to avoid port conflicts)
2. Injects credentials via process environment (not persistent config)

...creates the same mismatch: the worker's static `.env` falls out of sync.

---

## The Fix Architecture

### Three-Source Resolution Chain

The sync hook (`claude-mem-sync-env.sh`) discovers credentials from multiple independent
sources, in priority order:

```
Source 0:  ~/.claude/settings.json env block (new in v3.2)
           └─ TRUSTED truth source: GUI switchers (CC Switch.app) and manual
              configs persist ANTHROPIC_* here, often with REMOTE base URLs.
              Trusted regardless of host — this file IS the credential
              destination, not attacker-writable input. Also bypasses the
              hook subprocess env-inheritance race condition.
Source 1:  Process environment (ANTHROPIC_* env vars) — fallback
           └─ Token sourced from process memory, never from untrusted files
Source 1.5: ps --settings fallback (new in v3)
           └─ Bypasses hook subprocess env-inheritance race condition
Source 2:  Login shell ($SHELL -lc 'echo $ANTHROPIC_BASE_URL')
           └─ Catches env exports from shell profiles (~/.zshrc, ~/.bashrc)
Source 3:  Gateway log files (BASE_URL + MODEL only, NEVER token)
           └─ Dynamic port probing of historical gateway ports
```

### Security Constraints

- **Token NEVER from log files**: Source 3 (gateway logs) only reads BASE_URL and MODEL.
  Token is accepted only from Source 0 (settings.json env block) or Source 1 (process memory).
- **localhost whitelist for untrusted sources**: BASE_URL discovered via Sources 1–3
  must match `http://127.0.0.1:*`, `http://localhost:*`, or `http://[::1]:*` — non-local
  URLs are rejected to prevent MITM via log tampering. Source 0 URLs are exempt:
  `~/.claude/settings.json` is the user's own credential destination.
- **Token never logged**: Log entries use `<set>` / `<EMPTY>` status markers, never the
  raw token value.

### Lifecycle Management

- **Atomic writes**: `.env` written via `tmp+mv` (prevents partial writes from crashes)
- **mkdir-based locking**: macOS-compatible (no `flock` dependency on BSD)
- **Restart debounce**: 10s minimum interval between worker restarts (prevents kill-storms)
- **Chroma orphan cleanup**: Pre-cleans zombie `chroma-mcp` processes before restart

---

## Diagnostic Checklist

When claude-mem stops storing observations:

| Check | Command | Expected |
|-------|---------|----------|
| 1. Worker alive? | `ps aux \| grep 'claude-mem.*worker'` | Running process |
| 2. .env current? | `cat ~/.claude-mem/.env` | BASE_URL matches current gateway port |
| 3. Port alive? | `curl http://127.0.0.1:<port>/` | Returns HTTP response |
| 4. Auth valid? | `curl -H "x-api-key: <token>" http://127.0.0.1:<port>/v1/messages` | Returns JSON |
| 5. Hook running? | `tail ~/.claude-mem/logs/claude-mem-env-sync.log` | Recent entries with "no change" or "env updated" |
| 6. Settings sync? | `python3 -c "import json; print(json.load(open('$HOME/.claude-mem/settings.json')).get('CLAUDE_MEM_CLAUDE_AUTH_METHOD'))"` | Should be "gateway" |
| 7. Observer health? | `cat ~/.claude-mem/observer-health.json` | consecutiveFailures should be 0 |

Or run the one-command diagnostic: `zsh tools/diagnose.sh`

---

## Lessons Learned

1. **Static config + dynamic infrastructure = guaranteed drift**. Any component that reads
   configuration from a file will fall out of sync with infrastructure that injects config
   at runtime. The fix is a synchronization bridge, not a one-time repair.

2. **Silent failures are the worst failures**. The SDK's error handling swallowed HTTP
   failures without surfacing them. The fix includes health-check warnings and logging
   that makes failures visible.

3. **Token isolation matters**. v2 read tokens from a world-readable log file (0644).
   Any process on the machine could read `engine.log` and extract the API token. v3
   restricts token sourcing to process memory only — tokens pass from the gateway
   process to the hook subprocess via env vars (which are only readable by the same
   user), and are never written to disk.

4. **macOS compatibility is non-trivial**. Standard Linux tools (`flock` for file locking,
   `/proc` for process info) are not available on macOS. The fix uses `mkdir` for atomic
   locking and `ps` for process inspection, both portable across macOS and Linux.