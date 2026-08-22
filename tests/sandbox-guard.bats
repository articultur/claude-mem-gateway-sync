#!/usr/bin/env bats
# sandbox guard — mutating helpers must refuse to run without an active sandbox.
# Regression for the 2026-08-21 incident: a debug .bats without setup_sandbox
# wrote FAKE_* into the real ~/.claude and ~/.claude-mem.

load test_helpers

setup() { setup_sandbox; }
teardown() { teardown_sandbox; }

@test "write_cc_settings refuses when SANDBOX is unset" {
  rm -f "$HOME/.claude/settings.json"
  local saved="$SANDBOX"
  unset SANDBOX
  run write_cc_settings "$(ENV_TRIPLE_JSON)"
  SANDBOX="$saved"
  [ "$status" -ne 0 ]
  [[ "$output" == *"sandbox not active"* ]]
  [ ! -e "$HOME/.claude/settings.json" ]
}

@test "write_mem_env refuses when HOME diverges from SANDBOX" {
  local saved="$HOME"
  HOME="$SANDBOX/stray-home"
  mkdir -p "$HOME/.claude-mem"
  run write_mem_env "$FAKE_URL" "$FAKE_TOKEN"
  HOME="$saved"
  [ "$status" -ne 0 ]
  [[ "$output" == *"sandbox not active"* ]]
  [ ! -e "$SANDBOX/stray-home/.claude-mem/.env" ]
  [ ! -e "$SANDBOX/.claude-mem/.env" ]
}

@test "write_mem_settings refuses when SANDBOX is unset" {
  rm -f "$HOME/.claude-mem/settings.json"
  local saved="$SANDBOX"
  unset SANDBOX
  run write_mem_settings
  SANDBOX="$saved"
  [ "$status" -ne 0 ]
  [ ! -e "$HOME/.claude-mem/settings.json" ]
}

@test "run_sync_hook refuses when SANDBOX is unset" {
  local saved="$SANDBOX"
  unset SANDBOX
  run run_sync_hook
  SANDBOX="$saved"
  [ "$status" -ne 0 ]
  [[ "$output" == *"sandbox not active"* ]]
}
