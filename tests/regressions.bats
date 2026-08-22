#!/usr/bin/env bats
# Regression tests pinned to review findings — each case names the finding ID.
# Sandboxed HOME; debounce pre-armed by setup_sandbox (kill path off by default).

load test_helpers

setup() { setup_sandbox; }
teardown() { stop_mock_gateway; teardown_sandbox; }

# ---- Review C1: corrupted ~/.claude-mem/settings.json must not loop-kill ----

@test "C1: corrupted claude-mem settings.json → ERR logged, NO kill, no crash" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  write_mem_env "$FAKE_URL" "$FAKE_TOKEN"           # .env already matches → no env change
  printf '{"CLAUDE_MEM_MODEL": "test-model-pro", TRUNCATED' > "$HOME/.claude-mem/settings.json"
  run_sync_hook
  sync_log | grep -q "ERR: .*unparseable"
  ! sync_log | grep -q "terminated to reload"
  # The corrupt file is left in place (recovery is the user's call, not ours)
  grep -q "TRUNCATED" "$HOME/.claude-mem/settings.json"
}

@test "C1: corrupted settings.json does not block .env updates" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  write_mem_env "" ""
  printf 'NOT JSON AT ALL' > "$HOME/.claude-mem/settings.json"
  run_sync_hook
  [ "$(mem_env_field ANTHROPIC_BASE_URL)" = "$FAKE_URL" ]
  sync_log | grep -q "ERR: .*unparseable"
}

# ---- Review H3/H4: probe auth and error-classification behavior ----

@test "H3: probe sends BOTH x-api-key and Authorization Bearer headers" {
  start_mock_gateway ok
  write_cc_settings "{\"ANTHROPIC_BASE_URL\": \"$MOCK_URL\", \"ANTHROPIC_AUTH_TOKEN\": \"$FAKE_TOKEN\", \"ANTHROPIC_MODEL\": \"$FAKE_MODEL\"}"
  write_mem_settings
  write_mem_env "" ""
  run_sync_hook
  sync_log | grep -q "model probe OK"
  grep -q "auth=Bearer $FAKE_TOKEN" "$SANDBOX/mock_gw.headers"
  grep -q "xapikey=$FAKE_TOKEN" "$SANDBOX/mock_gw.headers"
}

@test "H4: authentication_error response does NOT block sync (inconclusive, not BAD)" {
  start_mock_gateway auth
  write_cc_settings "{\"ANTHROPIC_BASE_URL\": \"$MOCK_URL\", \"ANTHROPIC_AUTH_TOKEN\": \"$FAKE_TOKEN\", \"ANTHROPIC_MODEL\": \"$FAKE_MODEL\"}"
  write_mem_settings
  write_mem_env "" ""
  run_sync_hook
  # Auth errors are upstream of model validation — the triple must still sync
  sync_log | grep -q "model probe inconclusive"
  ! sync_log | grep -q "REJECT: model probe failed"
  [ "$(mem_env_field ANTHROPIC_BASE_URL)" = "$MOCK_URL" ]
}

@test "H4: model-class error (1214) still refuses sync" {
  start_mock_gateway error
  write_cc_settings "{\"ANTHROPIC_BASE_URL\": \"$MOCK_URL\", \"ANTHROPIC_AUTH_TOKEN\": \"$FAKE_TOKEN\", \"ANTHROPIC_MODEL\": \"$FAKE_MODEL\"}"
  write_mem_settings
  write_mem_env "" ""
  run_sync_hook
  sync_log | grep -q "REJECT: model probe failed"
  [ "$(mem_env_field ANTHROPIC_BASE_URL)" = "" ]
}

# ---- Review L1: IPv6 localhost whitelist actually matches ----

@test "L1: http://[::1] URL passes the whitelist as an untrusted source" {
  write_cc_settings ""
  export ANTHROPIC_BASE_URL="http://[::1]:51923" ANTHROPIC_AUTH_TOKEN="sk-env-token" ANTHROPIC_MODEL="m1"
  run_sync_hook
  ! sync_log | grep -q "REJECT"
}

# ---- Review M2: worker port cached before PIDFILE removal ----

@test "M2: kill path uses the port recorded in worker.pid (not the default)" {
  rm -f "$HOME/.claude-mem/.last-restart"          # arm the kill path (sandbox: no real worker)
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  write_mem_settings
  write_mem_env "" ""
  printf '{"pid": 999999, "port": 39999}\n' > "$HOME/.claude-mem/worker.pid"
  run_sync_hook
  sync_log | grep -q "respawn pending (port 39999)"
}
