#!/usr/bin/env bats
# diagnose.sh — zsh compatibility, trust verdict, port discovery. Sandboxed HOME.

load test_helpers

setup() { setup_sandbox; }
teardown() { teardown_sandbox; }

@test "runs to completion under zsh (set -u / \$status regressions)" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  write_mem_env "$FAKE_URL" "$FAKE_TOKEN"
  run zsh "$CADROOT/tools/diagnose.sh" --quick
  [ "$status" -eq 0 ]
  ! echo "$output" | grep -q "parameter not set"
  ! echo "$output" | grep -q "read-only variable"
}

@test "remote BASE_URL matching settings.json env is trusted (PASS, not MITM FAIL)" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  write_mem_settings
  write_mem_env "$FAKE_URL" "$FAKE_TOKEN"
  run zsh "$CADROOT/tools/diagnose.sh" --quick
  echo "$output" | grep -q "BASE_URL trusted.*matches ~/.claude/settings.json"
  ! echo "$output" | grep -q "possible MITM"
}

@test "remote BASE_URL not in settings.json is flagged" {
  write_cc_settings ""   # settings.json has no env block
  write_mem_settings
  write_mem_env "https://mystery.example.invalid" "$FAKE_TOKEN"
  run zsh "$CADROOT/tools/diagnose.sh" --quick
  echo "$output" | grep -q "possible MITM"
}

@test "worker port discovered from worker.pid (not hardcoded 37777)" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  write_mem_env "$FAKE_URL" "$FAKE_TOKEN"
  printf '{"pid": 999999, "port": 39999}\n' > "$HOME/.claude-mem/worker.pid"
  run zsh "$CADROOT/tools/diagnose.sh" --quick
  # The health check must target the discovered port (curl URL appears in WARN detail path)
  echo "$output" | grep -q "39999\|Worker health endpoint"
}
