#!/bin/zsh
# install.sh — claude-mem-gateway-sync Installer
# =============================================================================
# One-command setup: installs both hooks and registers them in Claude Code settings.
#
# Usage:
#   zsh install.sh              # Interactive (asks before modifying settings)
#   zsh install.sh --force       # Non-interactive, overwrites existing hooks
#   zsh install.sh --dry-run     # Show what would be done, don't do it
#
# What this does:
#   1. Copies hooks to ~/.claude/hooks/
#   2. Registers them as SessionStart hooks in ~/.claude/settings.json
#   3. Creates ~/.claude-mem/logs/ directory if needed
#   4. Verifies the installation

set -euo pipefail

FORCE=false
DRY_RUN=false
UNINSTALL=false
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=true ;;
    --dry-run) DRY_RUN=true ;;
    --uninstall) UNINSTALL=true ;;
    --help|-h)
      echo "Usage: zsh install.sh [--force] [--dry-run] [--uninstall]"
      echo ""
      echo "Installs claude-mem-gateway-sync hooks for dynamic gateway environments."
      echo ""
      echo "  --force      Skip confirmation prompts, overwrite existing hooks"
      echo "  --dry-run    Show what would be installed without making changes"
      echo "  --uninstall  Remove hooks and unregister from settings.json"
      exit 0
      ;;
  esac
done

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

HOOKS_DIR="$HOME/.claude/hooks"
SETTINGS_FILE="$HOME/.claude/settings.json"
MEM_DIR="$HOME/.claude-mem"
LOGS_DIR="$MEM_DIR/logs"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

say() { echo -e "${GREEN}[install]${NC} $1"; }
warn() { echo -e "${YELLOW}[install]${NC} $1"; }
err() { echo -e "${RED}[install]${NC} $1"; }
dry() { [ "$DRY_RUN" = true ] && echo -e "${YELLOW}[dry-run]${NC} $1" || true; }

HOOK_SYNC="$PROJECT_DIR/hooks/claude-mem-sync-env.sh"
HOOK_SYNC_BASH="$PROJECT_DIR/hooks/claude-mem-sync-env.bash"
HOOK_NM="$PROJECT_DIR/hooks/claude-mem-ensure-node-modules.sh"

# ---- Pre-flight checks ----
say "claude-mem-gateway-sync installer"
say "================================"

if [ "$DRY_RUN" = true ]; then
  warn "DRY RUN mode — no changes will be made"
fi

# ---- Uninstall mode ----
if [ "${UNINSTALL:-false}" = true ]; then
  say "Uninstalling claude-mem-gateway-sync hooks..."
  say "============================================="

  UNINSTALLED=0
  for hook in "claude-mem-sync-env.sh" "claude-mem-sync-env.bash" "claude-mem-ensure-node-modules.sh"; do
    if [ -f "$HOOKS_DIR/$hook" ]; then
      dry "  → rm $HOOKS_DIR/$hook"
      [ "$DRY_RUN" = false ] && rm -f "$HOOKS_DIR/$hook"
      say "  ✓ removed $hook"
      UNINSTALLED=$((UNINSTALLED+1))
    else
      say "  − $hook not found (skip)"
    fi
  done

  # Remove the version file (owned by this installer)
  if [ -f "$HOOKS_DIR/.claude-mem-gateway-sync.version" ]; then
    dry "  → rm $HOOKS_DIR/.claude-mem-gateway-sync.version"
    [ "$DRY_RUN" = false ] && rm -f "$HOOKS_DIR/.claude-mem-gateway-sync.version"
    say "  ✓ removed version file"
  fi

  # Remove from settings.json SessionStart
  _unreg_result=$(python3 - "$SETTINGS_FILE" "$DRY_RUN" <<'PY'
import json, sys
path, dry = sys.argv[1], sys.argv[2] == "true"
try:
    s = json.load(open(path))
    old = s.get("hooks", {}).get("SessionStart", [])
    new = [h for h in old if not (isinstance(h, dict) and "claude-mem-" in h.get("command", ""))]
    if len(new) < len(old):
        if not dry:
            s["hooks"]["SessionStart"] = new
            with open(path, "w") as f:
                json.dump(s, f, indent=2, ensure_ascii=False)
                f.write("\n")
        print(f"removed {len(old)-len(new)} registration(s)")
    else:
        print("none registered")
except Exception as e:
    print(f"error: {e}")
PY
  )
  say "  ✓ settings.json: $_unreg_result"

  echo ""
  say "Uninstallation complete. Logs preserved at ~/.claude-mem/logs/"
  exit 0
fi

# Check source files exist
for f in "$HOOK_SYNC" "$HOOK_NM"; do
  if [ ! -f "$f" ]; then
    err "Missing: $f"
    err "Make sure you run install.sh from the project root or tools/ directory."
    exit 1
  fi
done

# ---- Step 1: Create directories ----
say "Step 1/4: Creating directories..."
for d in "$HOOKS_DIR" "$LOGS_DIR"; do
  if [ -d "$d" ]; then
    say "  ✓ $d (exists)"
  else
    dry "  → mkdir -p $d"
    [ "$DRY_RUN" = false ] && mkdir -p "$d"
    say "  ✓ $d (created)"
  fi
done

# ---- Step 2: Install hooks ----
say "Step 2/4: Installing hooks..."
install_hook() {
  local src="$1" dst="$2" name="$3"
  if [ -f "$dst" ] && [ "$FORCE" != true ]; then
    warn "  $name already exists at $dst (keeping existing; use --force to overwrite)"
    return 0
  fi
  if [ -f "$dst" ] && [ "$FORCE" = true ]; then
    cp "$dst" "$dst.bak-$(date +%Y%m%d-%H%M%S)" 2>/dev/null
    say "  → backed up existing $name"
  fi
  dry "  → cp $src → $dst"
  if [ "$DRY_RUN" = false ]; then
    cp "$src" "$dst"
    chmod +x "$dst"
    COPIED=$((COPIED+1))
  fi
  say "  ✓ $name installed"
  return 0
}
COPIED=0

install_hook "$HOOK_SYNC" "$HOOKS_DIR/claude-mem-sync-env.sh" "sync-env hook"
install_hook "$HOOK_SYNC_BASH" "$HOOKS_DIR/claude-mem-sync-env.bash" "sync-env hook (bash)"
install_hook "$HOOK_NM" "$HOOKS_DIR/claude-mem-ensure-node-modules.sh" "ensure-node-modules hook"

# ---- Step 3: Register hooks in settings.json ----
say "Step 3/4: Registering SessionStart hooks..."

register_hooks() {
  python3 - "$SETTINGS_FILE" "$DRY_RUN" <<'PY'
import json, sys

settings_path = sys.argv[1]
dry_run = sys.argv[2] == "true"

# Load or create settings; back up a corrupt file before starting fresh so the
# user's recoverable content is never silently discarded
try:
    settings = json.load(open(settings_path))
except FileNotFoundError:
    settings = {}
except json.JSONDecodeError:
    import os, time
    try:
        os.replace(settings_path, settings_path + ".bak-corrupt-" + str(int(time.time())))
    except Exception:
        pass
    settings = {}

hooks = settings.setdefault("hooks", {})
session_start = hooks.setdefault("SessionStart", [])

# Define the hooks we want to register
desired = [
    {
        "type": "command",
        "command": "zsh ~/.claude/hooks/claude-mem-ensure-node-modules.sh"
    },
    {
        "type": "command",
        "command": "zsh ~/.claude/hooks/claude-mem-sync-env.sh"
    }
]

# Check what's already registered (by command string)
existing_commands = set()
for h in session_start:
    if isinstance(h, dict) and h.get("command"):
        existing_commands.add(h["command"])

added = 0
for d in desired:
    if d["command"] not in existing_commands:
        session_start.append(d)
        existing_commands.add(d["command"])
        added += 1

if added == 0:
    print("hooks already registered")
else:
    if dry_run:
        print(f"would register {added} hook(s)")
    else:
        with open(settings_path, "w") as f:
            json.dump(settings, f, indent=2, ensure_ascii=False)
            f.write("\n")
        print(f"registered {added} hook(s)")

# Verify settings.json is valid JSON
json.loads(json.dumps(settings))
PY
}

result=$(register_hooks 2>&1) || {
  err "Failed to register hooks: $result"
  warn "You can register them manually in $SETTINGS_FILE"
  warn 'Add to "hooks"."SessionStart":'
  warn '  {"type": "command", "command": "zsh ~/.claude/hooks/claude-mem-ensure-node-modules.sh"}'
  warn '  {"type": "command", "command": "zsh ~/.claude/hooks/claude-mem-sync-env.sh"}'
  exit 1
}
say "  ✓ $result"

# Deploy the version file read by the sync hook's self-update check
# (hooks/claude-mem-sync-env.sh reads ~/.claude/hooks/.claude-mem-gateway-sync.version).
# ONLY when hooks were actually copied (or already identical) — deploying a new
# version file over stale hooks would permanently silence the update hint
# (review M3).
if [ -f "$PROJECT_DIR/.version" ]; then
  _hooks_current=false
  if [ "$COPIED" -gt 0 ]; then
    _hooks_current=true
  elif cmp -s "$HOOK_SYNC" "$HOOKS_DIR/claude-mem-sync-env.sh" 2>/dev/null; then
    _hooks_current=true
  fi
  if [ "$_hooks_current" = true ]; then
    dry "  → cp $PROJECT_DIR/.version → $HOOKS_DIR/.claude-mem-gateway-sync.version"
    if [ "$DRY_RUN" = false ]; then
      cp "$PROJECT_DIR/.version" "$HOOKS_DIR/.claude-mem-gateway-sync.version"
    fi
    say "  ✓ version file deployed ($(cat "$PROJECT_DIR/.version"))"
  else
    warn "  version file NOT deployed — hooks on disk are stale (use --force to update them)"
  fi
fi

# ---- Step 4: Verify ----
say "Step 4/4: Verification..."

VERIFY_OK=true

# Check hook files are executable
for hook in "claude-mem-sync-env.sh" "claude-mem-ensure-node-modules.sh"; do
  if [ -x "$HOOKS_DIR/$hook" ]; then
    say "  ✓ $hook (executable)"
  else
    err "  ✗ $hook (not executable)"
    VERIFY_OK=false
  fi
done

# Check syntax
for hook in "claude-mem-sync-env.sh" "claude-mem-ensure-node-modules.sh"; do
  if zsh -n "$HOOKS_DIR/$hook" 2>/dev/null; then
    say "  ✓ $hook (syntax OK)"
  else
    err "  ✗ $hook (syntax error)"
    VERIFY_OK=false
  fi
done

# Check settings.json is valid JSON
if python3 -c "import json; json.load(open('$SETTINGS_FILE'))" 2>/dev/null; then
  say "  ✓ $SETTINGS_FILE (valid JSON)"
else
  err "  ✗ $SETTINGS_FILE (invalid JSON — fix manually)"
  VERIFY_OK=false
fi

echo ""
if [ "$VERIFY_OK" = true ]; then
  say "Installation complete! ✓"
  echo ""
  say "The hooks will activate on your next Claude Code session start."
  say "To verify they're working, check the logs after your next session:"
  say "  tail -f ~/.claude-mem/logs/claude-mem-env-sync.log"
  say "  tail -f ~/.claude-mem/logs/ensure-node-modules.log"
else
  err "Installation completed with warnings. Review the issues above."
fi