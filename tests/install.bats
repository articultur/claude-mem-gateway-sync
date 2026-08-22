#!/usr/bin/env bats
# install.sh — install/dry-run/uninstall lifecycle + version-file contract.
# Sandboxed HOME; exercises the exact file the hook's self-update check reads.

load test_helpers

setup() { setup_sandbox; }
teardown() { teardown_sandbox; }

@test "fresh install: hooks copied, registered, and version file deployed" {
  printf '{"env": {}}\n' > "$HOME/.claude/settings.json"
  run zsh "$CADROOT/tools/install.sh"
  [ "$status" -eq 0 ]
  [ -x "$HOME/.claude/hooks/claude-mem-sync-env.sh" ]
  [ -x "$HOME/.claude/hooks/claude-mem-ensure-node-modules.sh" ]
  # The sync hook's version self-check reads this file; install MUST deploy it.
  [ -f "$HOME/.claude/hooks/.claude-mem-gateway-sync.version" ]
  grep -q "claude-mem-sync-env.sh" "$HOME/.claude/settings.json"
}

@test "dry-run: no files created, no settings modified" {
  printf '{"env": {}}\n' > "$HOME/.claude/settings.json"
  run zsh "$CADROOT/tools/install.sh" --dry-run
  [ "$status" -eq 0 ]
  [ ! -d "$HOME/.claude/hooks" ]
  ! grep -q "SessionStart" "$HOME/.claude/settings.json"
}

@test "uninstall: removes hooks and deregisters cleanly" {
  printf '{"env": {}}\n' > "$HOME/.claude/settings.json"
  zsh "$CADROOT/tools/install.sh" >/dev/null
  run zsh "$CADROOT/tools/install.sh" --uninstall
  [ "$status" -eq 0 ]
  [ ! -f "$HOME/.claude/hooks/claude-mem-sync-env.sh" ]
  ! grep -q "claude-mem-sync-env.sh" "$HOME/.claude/settings.json"
}

@test "reinstall is idempotent (no duplicate registrations)" {
  printf '{"env": {}}\n' > "$HOME/.claude/settings.json"
  zsh "$CADROOT/tools/install.sh" >/dev/null
  run zsh "$CADROOT/tools/install.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c "claude-mem-sync-env.sh" "$HOME/.claude/settings.json")" -eq 1 ]
}
