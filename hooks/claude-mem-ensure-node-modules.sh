#!/bin/zsh
# claude-mem-ensure-node-modules v1 — Plugin node_modules Guard
# =============================================================================
#
# Problem: Some gateway proxy environments (e.g., codefuse engine images) sync
# only plugin scripts/*.cjs bundles but NOT node_modules/. However, the bundles
# mark dependencies like 'zod' as external, requiring runtime require() resolution
# of sub-paths (e.g., zod/v3). Missing node_modules → MODULE_NOT_FOUND on every
# PreToolUse/PostToolUse hook invocation.
#
# This guard runs at SessionStart and ensures node_modules are present for all
# installed plugins that ship .cjs bundles. It creates symlinks from the original
# ~/.claude plugin cache (where node_modules were properly installed) to the
# mirror location under the engine's cache path.
#
# Design:
#   - Read-only: only creates symlinks, never modifies plugin source files
#   - Non-blocking: always exits 0 so the hook chain continues
#   - Borrowing: symlinks node_modules from ~/.claude original cache
#   - Verified: post-repair require.resolve('zod/v3') test confirms fix
#
# Installation:
#   1. Copy this file to ~/.claude/hooks/claude-mem-ensure-node-modules.sh
#   2. chmod +x ~/.claude/hooks/claude-mem-ensure-node-modules.sh
#   3. Register as SessionStart hook (before sync-env hook)
#   Or run: ./tools/install.sh

umask 077
setopt NULL_GLOB 2>/dev/null || set -o nullglob 2>/dev/null || true
ts() { date "+%Y-%m-%d %H:%M:%S"; }
# OS detection
_OS=$(uname -s)
LOG="$HOME/.claude-mem/logs/ensure-node-modules.log"
mkdir -p "$(dirname "$LOG")" 2>/dev/null
# Log rotation: keep last 1000 lines if >1MB
if [ -f "$LOG" ]; then
  _logsize_nm=$(wc -c < "$LOG" 2>/dev/null || echo 0)
  if [ "$_logsize_nm" -gt 1048576 ] 2>/dev/null; then
    tail -1000 "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
  fi
fi

# ---- Configurable: engine cache paths ----
# Add your gateway engine's plugin cache paths here.
ENGINE_CACHE_PATHS=(
  "$HOME/.codefuse/engine/cc/plugins/cache"
  "$HOME/.ccswitch/cache/plugins"
)
CLAUDE_CACHE="$HOME/.claude/plugins/cache"

# Probe: can we require.resolve('zod/v3')? (tests that node_modules sub-paths work)
ZOD_PROBE='try{require.resolve("zod/v3");process.exit(0)}catch(e){process.exit(1)}'

_nm_ok() {
  [ -d "$1/node_modules" ] || return 1
  ( cd "$1" && node -e "$ZOD_PROBE" >/dev/null 2>&1 )
}

fixed=0; skipped=0; failed=0

for engine_cache in "${ENGINE_CACHE_PATHS[@]}"; do
  [ -d "$engine_cache" ] || continue

  # Iterate: <engine_cache>/<owner>/<plugin>/<version>
  for owner_dir in "$engine_cache"/*/* ; do
    [ -d "$owner_dir" ] || continue
    rel="${owner_dir#"$engine_cache/"}"           # e.g. thedotmack/claude-mem
    for ver_dir in "$owner_dir"/* ; do
      [ -d "$ver_dir/scripts" ] || continue
      # Only care about plugins with .cjs bundles
      ls "$ver_dir/scripts"/*.cjs >/dev/null 2>&1 || continue
      # Skip if node_modules already ok
      if _nm_ok "$ver_dir"; then skipped=$((skipped+1)); continue; fi

      ver=$(basename "$ver_dir")
      plugin_src_base="$CLAUDE_CACHE/$rel"
      linked=""

      # Borrow source 1: same plugin + same version (exact match)
      if _nm_ok "$plugin_src_base/$ver"; then
        ln -s "$plugin_src_base/$ver/node_modules" "$ver_dir/node_modules" 2>/dev/null && linked="same-version:$ver"
      fi

      # Borrow source 2: same plugin, cross-version (zod ABI is version-compatible)
      if [ -z "$linked" ] && [ -d "$plugin_src_base" ]; then
        for cand in "$plugin_src_base"/*/ ; do
          [ -d "$cand/node_modules" ] || continue
          _nm_ok "$cand" || continue
          ln -s "${cand}node_modules" "$ver_dir/node_modules" 2>/dev/null && linked="cross-version:$(basename "$cand")" && break
        done
      fi

      # Verify the fix
      if [ -n "$linked" ] && _nm_ok "$ver_dir"; then
        echo "[ensure-nm] [$(ts)] FIX $rel/$ver <- $linked (zod/v3 OK)" >> "$LOG"
        fixed=$((fixed+1))
      else
        # Clean up broken symlink
        [ -L "$ver_dir/node_modules" ] && [ ! -e "$ver_dir/node_modules" ] && rm -f "$ver_dir/node_modules" 2>/dev/null
        echo "[ensure-nm] [$(ts)] FAIL $rel/$ver (no usable source / source damaged)" >> "$LOG"
        failed=$((failed+1))
      fi
    done
  done
done

echo "[ensure-nm] [$(ts)] done: fixed=$fixed skipped=$skipped failed=$failed" >> "$LOG"
exit 0