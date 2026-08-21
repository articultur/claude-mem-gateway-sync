---
name: claude-mem-gateway-sync
description: |
  Setup skill for claude-mem-gateway-sync: installs the credential synchronization
  hooks that keep claude-mem working in dynamic gateway environments (codefuse,
  ccSwitch, LiteLLM, custom proxies). Run this after cloning the repo or when
  moving to a new machine.
metadata:
  type: setup
  trigger_keywords:
    - claude-mem sync
    - claude-mem fix
    - claude-mem gateway
    - mem sync setup
    - setup claude-mem hooks
    - 修复 claude-mem
    - 安装 claude-mem hooks
---

# claude-mem-gateway-sync

## Overview

Installs and configures the gateway-agnostic credential synchronization hooks for
claude-mem. These hooks bridge the gap between dynamic gateway proxies (which rotate
ports/tokens each session) and claude-mem's static `.env`-based configuration.

**This skill should be run:**
- After cloning the `claude-mem-gateway-sync` repository
- When setting up a new machine with claude-mem + a gateway proxy
- When claude-mem silently stops storing observations

## Prerequisites

- claude-mem plugin installed and running
- A gateway proxy (codefuse, ccSwitch, LiteLLM, or custom)
- `zsh` shell (macOS default; Linux compatible)

## Installation

### Step 1: Locate the project

If you cloned the repo:
```bash
cd /path/to/claude-mem-gateway-sync
```

If you're installing from scratch:
```bash
git clone https://github.com/articultur/claude-mem-gateway-sync.git
cd claude-mem-gateway-sync
```

### Step 2: Run the installer

```bash
zsh tools/install.sh
```

The installer will:
1. Create `~/.claude/hooks/` and `~/.claude-mem/logs/` directories
2. Copy both hook scripts and make them executable
3. Register them as SessionStart hooks in `~/.claude/settings.json`
4. Verify syntax, permissions, and JSON validity

**Options:**
- `--force` — overwrite existing hooks without prompting
- `--dry-run` — preview what would be done without making changes
- `--help` — show usage

### Step 3: Verify the installation

```bash
zsh tools/diagnose.sh
```

This runs a 7-category health check covering:
1. Configuration file presence
2. Configuration consistency (MODEL, BASE_URL, TOKEN)
3. Gateway connectivity
4. Worker health
5. Database state
6. Log health
7. Hook registration

**Options:**
- `--quick` — skip slow connectivity probes
- `--json` — machine-readable output

### Step 4: Start a new session

The hooks activate on the **next** Claude Code session start. After starting a new
session, check the sync log:

```bash
tail -f ~/.claude-mem/logs/claude-mem-env-sync.log
```

You should see entries like:
```
[sync] [2026-08-21 14:30:01] no change (BASE_URL=http://127.0.0.1:51923 http=404, probed[...])
```

Or if a change was detected:
```
[sync] [2026-08-21 14:30:05] env updated (atomic): http://127.0.0.1:51923 → http://127.0.0.1:60102
[sync] [2026-08-21 14:30:05] settings CLAUDE_MEM_MODEL UPDATE 'old' → 'new'
[sync] [2026-08-21 14:30:05] worker (pid=82714) terminated to reload (http=200); next tool call respawns
```

## Gateway-Specific Configuration

### Adding a new gateway

If you use a gateway not in the default list, add its log path to the hook:

1. Open `~/.claude/hooks/claude-mem-sync-env.sh`
2. Add your gateway's log path to the `GATEWAY_LOG_PATHS` array:
   ```bash
   GATEWAY_LOG_PATHS=(
     "$HOME/.codefuse/fuse/logs/engine.log"
     "$HOME/.ccswitch/logs/proxy.log"
     "$HOME/.my-custom-gateway/logs/gateway.log"  # ← add here
   )
   ```

### Adding engine cache paths for node_modules guard

1. Open `~/.claude/hooks/claude-mem-ensure-node-modules.sh`
2. Add your engine's plugin cache path to the `ENGINE_CACHE_PATHS` array:
   ```bash
   ENGINE_CACHE_PATHS=(
     "$HOME/.codefuse/engine/cc/plugins/cache"
     "$HOME/.ccswitch/cache/plugins"
     "$HOME/.my-custom-engine/plugins/cache"  # ← add here
   )
   ```

## Troubleshooting

### claude-mem still not storing observations

```bash
# Run the full diagnostic
zsh tools/diagnose.sh

# Check the sync hook output
tail -20 ~/.claude-mem/logs/claude-mem-env-sync.log

# Check if the gateway is alive
curl $(grep ANTHROPIC_BASE_URL ~/.claude-mem/.env | cut -d= -f2)/
```

### "SKIP: gateway triple incomplete" in logs

This means the hook couldn't discover one of the three required values (MODEL,
BASE_URL, TOKEN). Check:
- Is your gateway proxy running?
- Is the gateway passing `ANTHROPIC_*` via `--settings env`?
- Can you see the env vars in the process list?
  ```bash
  ps aux | grep -E 'claude-code|engine/bin/claude|ccsw' | grep ANTHROPIC
  ```

### Worker keeps restarting

Check the debounce log:
```bash
grep DEBOUNCE ~/.claude-mem/logs/claude-mem-env-sync.log
```

If you see frequent debounce entries, the MODEL field may be flipping between
sources. This is typically harmless — the debounce prevents kill-storms.

### MODULE_NOT_FOUND errors

Check the node_modules guard log:
```bash
tail ~/.claude-mem/logs/ensure-node-modules.log
```

If you see FAIL entries, the guard couldn't find a working node_modules source.
Try manually installing dependencies in the plugin cache directory:
```bash
cd ~/.claude/plugins/cache/thedotmack/claude-mem/<version>/
npm install --production
```

## Uninstalling

To remove the hooks:

```bash
# Remove hook scripts
rm ~/.claude/hooks/claude-mem-sync-env.sh
rm ~/.claude/hooks/claude-mem-ensure-node-modules.sh

# Edit ~/.claude/settings.json and remove the SessionStart entries
# for claude-mem-sync-env.sh and claude-mem-ensure-node-modules.sh
```

The hooks are self-contained — they don't install daemons, cron jobs, or system-level
components.

## Security Notes

- **Token never touches disk**: The hook receives the token from the parent process
  environment and writes it directly to the `.env` file (permissions `600`). It
  never reads the token from world-readable log files.
- **localhost only**: The hook rejects any `BASE_URL` that is not a localhost address,
  preventing token exfiltration via log tampering.
- **Auditable**: All configuration changes are logged with timestamps. Token values
  are never logged — only `<set>` or `<EMPTY>` status.