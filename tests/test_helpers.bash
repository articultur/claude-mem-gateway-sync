# Shared test helpers — sandboxed HOME for every test.
# NEVER touches the real ~/.claude or ~/.claude-mem.

CADROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Deterministic fake credentials — never real ones.
FAKE_URL="https://provider.example.invalid/api/anthropic"
FAKE_URL2="https://other-gw.example.invalid"
FAKE_TOKEN="sk-test-fake-token-000000"
FAKE_MODEL="test-model-pro[1M]"

setup_sandbox() {
  SANDBOX="$(mktemp -d)"
  export HOME="$SANDBOX"
  mkdir -p "$SANDBOX/.claude" "$SANDBOX/.claude-mem/logs"
  # Default the debounce window ON: .last-restart = now means changed=1 cases
  # take the skip_kill path, so the suite NEVER runs the real process-kill /
  # chroma-sweep / respawn-probe machinery against the host (review M6).
  # Tests that specifically exercise the kill path delete this file first.
  date +%s > "$SANDBOX/.claude-mem/.last-restart"
  # Never inherit the real session's ANTHROPIC_* into the hook under test.
  unset ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_MODEL ANTHROPIC_API_KEY || true
}

teardown_sandbox() {
  [ -n "${SANDBOX:-}" ] && rm -rf "$SANDBOX"
  SANDBOX=""
}

# Sandbox guard — every mutating helper calls this first.
# Lesson from the 2026-08-21 incident: a debug .bats that loaded helpers but
# skipped setup_sandbox wrote FAKE_* into the REAL ~/.claude and ~/.claude-mem.
# Refusing loudly beats polluting silently.
_assert_sandbox() {
  if [ -z "${SANDBOX:-}" ] || [ "${HOME:-}" != "$SANDBOX" ]; then
    echo "FATAL: sandbox not active (call setup_sandbox first; SANDBOX='${SANDBOX:-unset}' HOME='${HOME:-unset}') — refusing to touch real config" >&2
    return 1
  fi
}

# Write ~/.claude/settings.json with the given env JSON object (no env -> pass "").
write_cc_settings() {
  _assert_sandbox || return 1
  local env_json="$1"
  if [ -n "$env_json" ]; then
    printf '{"env": %s}\n' "$env_json" > "$HOME/.claude/settings.json"
  else
    printf '{}\n' > "$HOME/.claude/settings.json"
  fi
}

# Write the claude-mem .env (values written verbatim — pass quotes explicitly to test them).
write_mem_env() {
  _assert_sandbox || return 1
  printf 'ANTHROPIC_BASE_URL=%s\nANTHROPIC_AUTH_TOKEN=%s\n' "$1" "$2" > "$HOME/.claude-mem/.env"
}

# Read a field from the claude-mem .env.
mem_env_field() {
  sed -nE "s/^$1=//p" "$HOME/.claude-mem/.env" 2>/dev/null
}

# Write a minimal ~/.claude-mem/settings.json (defaults matching FAKE_MODEL, normalized).
write_mem_settings() {
  _assert_sandbox || return 1
  printf '{"CLAUDE_MEM_MODEL": "test-model-pro"}\n' > "$HOME/.claude-mem/settings.json"
}

# Full settings env triple for Source 0.
ENV_TRIPLE_JSON() {
  printf '{"ANTHROPIC_BASE_URL": "%s", "ANTHROPIC_AUTH_TOKEN": "%s", "ANTHROPIC_MODEL": "%s"}' \
    "$FAKE_URL" "$FAKE_TOKEN" "$FAKE_MODEL"
}

sync_log() { cat "$HOME/.claude-mem/logs/claude-mem-env-sync.log" 2>/dev/null; }

run_sync_hook() { _assert_sandbox || return 1; zsh "$CADROOT/hooks/claude-mem-sync-env.sh"; }
run_sync_hook_bash() { _assert_sandbox || return 1; bash "$CADROOT/hooks/claude-mem-sync-env.bash"; }

# Start a minimal mock Anthropic gateway on 127.0.0.1 (ephemeral port).
# $1 = "ok"    (valid message JSON)
#    | "error" (model error body, e.g. z.ai 1214)
#    | "auth"  (authentication_error — probe must treat as inconclusive, not BAD)
# Sets MOCK_URL and MOCK_PID; received auth headers are appended to
# $SANDBOX/mock_gw.headers so tests can assert BOTH x-api-key and Bearer were sent.
# Always pair with stop_mock_gateway.
start_mock_gateway() {
  _assert_sandbox || return 1
  local mode="$1"
  cat > "$SANDBOX/mock_gw.py" <<PY
import http.server, json, sys
mode, portfile, hdrfile = sys.argv[1], sys.argv[2], sys.argv[3]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("content-length") or 0); self.rfile.read(n)
        with open(hdrfile, "a") as f:
            f.write("auth=%s\nxapikey=%s\n" % (self.headers.get("Authorization") or "-", self.headers.get("x-api-key") or "-"))
        if mode == "error":
            body = json.dumps({"type": "error", "error": {"type": "invalid_request_error", "code": "1214", "message": "modelCode does not exist"}}).encode()
        elif mode == "auth":
            body = json.dumps({"type": "error", "error": {"type": "authentication_error", "message": "invalid x-api-key"}}).encode()
        else:
            body = json.dumps({"id": "msg_mock", "type": "message", "role": "assistant", "model": "mock", "content": [{"type": "text", "text": "ok"}], "stop_reason": "max_tokens", "usage": {"input_tokens": 1, "output_tokens": 1}}).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(portfile, "w").write(str(srv.server_address[1]))
srv.serve_forever()
PY
  : > "$SANDBOX/mock_gw.headers"
  python3 "$SANDBOX/mock_gw.py" "$mode" "$SANDBOX/mock_gw.port" "$SANDBOX/mock_gw.headers" &
  MOCK_PID=$!
  local _i
  for _i in $(seq 1 50); do
    [ -s "$SANDBOX/mock_gw.port" ] && break
    sleep 0.1
  done
  MOCK_URL="http://127.0.0.1:$(cat "$SANDBOX/mock_gw.port")"
}

stop_mock_gateway() { [ -n "${MOCK_PID:-}" ] && kill "$MOCK_PID" 2>/dev/null; MOCK_PID=""; }
