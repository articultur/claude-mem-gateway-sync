#!/usr/bin/env bats
# sync-env hook behavior — Source 0 trust, whitelist scoping, quote stripping,
# model normalization, auth-method preservation. Sandboxed HOME throughout.

load test_helpers

setup() { setup_sandbox; }
teardown() { teardown_sandbox; }

@test "source0: remote URL from settings.json env block is trusted and synced" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  write_mem_env "" ""
  run_sync_hook
  [ "$(mem_env_field ANTHROPIC_BASE_URL)" = "$FAKE_URL" ]
  [ "$(mem_env_field ANTHROPIC_AUTH_TOKEN)" = "$FAKE_TOKEN" ]
  sync_log | grep -q "source0(settings.json env)"
  ! sync_log | grep -q "REJECT"
}

@test "whitelist: remote URL from process env (untrusted) is still REJECTed" {
  write_cc_settings ""   # no settings.json env block -> Source 0 misses
  write_mem_env "http://127.0.0.1:51923" "old-token"
  export ANTHROPIC_BASE_URL="$FAKE_URL2" ANTHROPIC_AUTH_TOKEN="sk-env-token" ANTHROPIC_MODEL="m1"
  run_sync_hook
  sync_log | grep -q "REJECT: BASE_URL=$FAKE_URL2"
  # .env untouched (triple incomplete after REJECT)
  [ "$(mem_env_field ANTHROPIC_BASE_URL)" = "http://127.0.0.1:51923" ]
}

@test "source1: local URL from process env still allowed by whitelist" {
  write_cc_settings ""
  export ANTHROPIC_BASE_URL="http://127.0.0.1:51923" ANTHROPIC_AUTH_TOKEN="sk-env-token" ANTHROPIC_MODEL="m1"
  run_sync_hook
  [ "$(mem_env_field ANTHROPIC_BASE_URL)" = "http://127.0.0.1:51923" ]
  sync_log | grep -q "env updated (atomic)"
}

@test "no-change: quoted existing .env values compare equal (no rewrite, no kill)" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  write_mem_settings
  write_mem_env "\"$FAKE_URL\"" "\"$FAKE_TOKEN\""   # hand-written quoted format
  run_sync_hook
  sync_log | grep -q "no change"
  ! sync_log | grep -q "env updated"
  ! sync_log | grep -q "terminated to reload"
}

@test "model: [1M]-suffixed settings.json model does NOT churn hand-configured base name" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"   # ANTHROPIC_MODEL=test-model-pro[1M]
  printf '{"CLAUDE_MEM_MODEL": "test-model-pro"}\n' > "$HOME/.claude-mem/settings.json"
  write_mem_env "$FAKE_URL" "$FAKE_TOKEN"
  run_sync_hook
  grep -q '"CLAUDE_MEM_MODEL": "test-model-pro"' "$HOME/.claude-mem/settings.json"
  ! sync_log | grep -q "settings CLAUDE_MEM_MODEL CHANGED"
}

@test "model: genuinely different provider model IS synced (normalized)" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  printf '{"CLAUDE_MEM_MODEL": "old-model-x"}\n' > "$HOME/.claude-mem/settings.json"
  write_mem_env "$FAKE_URL" "$FAKE_TOKEN"
  run_sync_hook
  grep -q '"CLAUDE_MEM_MODEL": "test-model-pro"' "$HOME/.claude-mem/settings.json"   # suffix stripped
}

@test "auth method: CLAUDE_MEM_CLAUDE_AUTH_METHOD is never written or overwritten" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  printf '{"CLAUDE_MEM_MODEL": "test-model-pro", "CLAUDE_MEM_CLAUDE_AUTH_METHOD": "api-key"}\n' \
    > "$HOME/.claude-mem/settings.json"
  write_mem_env "" ""
  run_sync_hook
  grep -q '"CLAUDE_MEM_CLAUDE_AUTH_METHOD": "api-key"' "$HOME/.claude-mem/settings.json"
}

@test "skip: incomplete triple leaves existing .env untouched" {
  write_cc_settings '{"ANTHROPIC_BASE_URL": "https://only-url.example.invalid"}'  # no token
  write_mem_env "http://127.0.0.1:51923" "keep-me"
  run_sync_hook
  sync_log | grep -q "SKIP: gateway triple incomplete"
  [ "$(mem_env_field ANTHROPIC_AUTH_TOKEN)" = "keep-me" ]
}

@test "bash variant: source0 trust parity with zsh variant" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  write_mem_env "" ""
  run_sync_hook_bash
  [ "$(mem_env_field ANTHROPIC_BASE_URL)" = "$FAKE_URL" ]
  ! sync_log | grep -q "REJECT"
}

@test "env file: written atomically with 600 permissions and no quotes" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  write_mem_env "" ""
  run_sync_hook
  local perm
  perm=$(stat -c%a "$HOME/.claude-mem/.env" 2>/dev/null || stat -f%Lp "$HOME/.claude-mem/.env")
  [ "$perm" = "600" ]
  grep -q "^ANTHROPIC_BASE_URL=$FAKE_URL$" "$HOME/.claude-mem/.env"
}

@test "model probe: explicit API error (1214) blocks sync of bad config" {
  start_mock_gateway "error"
  printf '{"env": {"ANTHROPIC_BASE_URL": "%s", "ANTHROPIC_AUTH_TOKEN": "%s", "ANTHROPIC_MODEL": "%s"}}\n' \
    "$MOCK_URL" "$FAKE_TOKEN" "$FAKE_MODEL" > "$HOME/.claude/settings.json"
  write_mem_env "$FAKE_URL2" "sk-old-token"   # differs from source0 -> probe fires
  write_mem_settings
  run_sync_hook
  stop_mock_gateway
  # bad config must NOT be persisted; existing .env untouched
  [ "$(mem_env_field ANTHROPIC_BASE_URL)" = "$FAKE_URL2" ]
  [ "$(mem_env_field ANTHROPIC_AUTH_TOKEN)" = "sk-old-token" ]
  sync_log | grep -q "model probe failed"
}

@test "model probe: healthy gateway allows sync" {
  start_mock_gateway "ok"
  printf '{"env": {"ANTHROPIC_BASE_URL": "%s", "ANTHROPIC_AUTH_TOKEN": "%s", "ANTHROPIC_MODEL": "%s"}}\n' \
    "$MOCK_URL" "$FAKE_TOKEN" "$FAKE_MODEL" > "$HOME/.claude/settings.json"
  write_mem_env "$FAKE_URL2" "sk-old-token"
  write_mem_settings
  run_sync_hook
  stop_mock_gateway
  [ "$(mem_env_field ANTHROPIC_BASE_URL)" = "$MOCK_URL" ]
  sync_log | grep -q "model probe OK"
}

@test "model probe: network failure does not block sync (offline tolerance)" {
  # nothing listens on 127.0.0.1:1 -> curl connection refused -> proceed
  printf '{"env": {"ANTHROPIC_BASE_URL": "http://127.0.0.1:1", "ANTHROPIC_AUTH_TOKEN": "%s", "ANTHROPIC_MODEL": "%s"}}\n' \
    "$FAKE_TOKEN" "$FAKE_MODEL" > "$HOME/.claude/settings.json"
  write_mem_env "$FAKE_URL2" "sk-old-token"
  write_mem_settings
  run_sync_hook
  [ "$(mem_env_field ANTHROPIC_BASE_URL)" = "http://127.0.0.1:1" ]
  sync_log | grep -q "model probe inconclusive"
}

@test "model probe: unchanged config skips the probe entirely (fast path)" {
  write_cc_settings "$(ENV_TRIPLE_JSON)"
  write_mem_settings
  write_mem_env "$FAKE_URL" "$FAKE_TOKEN"
  run_sync_hook
  sync_log | grep -q "no change"
  ! sync_log | grep -q "model probe"
}
