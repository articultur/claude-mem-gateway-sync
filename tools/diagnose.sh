#!/bin/zsh
# diagnose.sh — claude-mem Gateway Sync Health Check
# =============================================================================
# One-command diagnostic for claude-mem + dynamic gateway environments.
# Checks configuration consistency, worker health, connectivity, and log health.
#
# Usage:
#   zsh diagnose.sh              # Full diagnostic
#   zsh diagnose.sh --quick      # Quick check (skip slow probes)
#   zsh diagnose.sh --json       # Machine-readable JSON output

set -euo pipefail

QUICK=false
JSON_OUT=false
for arg in "$@"; do
  case "$arg" in
    --quick) QUICK=true ;;
    --json) JSON_OUT=true ;;
  esac
done

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

PASS=0; WARN=0; FAIL=0
MEM_DIR="$HOME/.claude-mem"
SETTINGS="$MEM_DIR/settings.json"
ENVFILE="$MEM_DIR/.env"
PIDFILE="$MEM_DIR/worker.pid"
HEALTH_URL="http://127.0.0.1:37777/health"

header() { echo -e "\n${CYAN}━━━ $1 ━━━${NC}"; }

check() {
  local label="$1" status="$2" detail="$3"
  case "$status" in
    PASS)
      echo -e "  ${GREEN}✓${NC} $label${detail:+ — $detail}"
      PASS=$((PASS+1))
      ;;
    WARN)
      echo -e "  ${YELLOW}⚠${NC} $label${detail:+ — $detail}"
      WARN=$((WARN+1))
      ;;
    FAIL)
      echo -e "  ${RED}✗${NC} $label${detail:+ — $detail}"
      FAIL=$((FAIL+1))
      ;;
  esac
}

# ---- 1. File presence ----
header "1. Configuration Files"

[ -f "$SETTINGS" ] && check "settings.json exists" PASS || check "settings.json exists" FAIL "missing: $SETTINGS"
[ -f "$ENVFILE" ] && check ".env exists" PASS || check ".env exists" FAIL "missing: $ENVFILE"
[ -f "$PIDFILE" ] && check "worker.pid exists" PASS || check "worker.pid exists" WARN "worker may not be running"

# ---- 2. Configuration consistency ----
header "2. Configuration Consistency"

if [ -f "$SETTINGS" ] && [ -f "$ENVFILE" ]; then
  MODEL_SETTINGS=$(python3 -c "import json; print(json.load(open('$SETTINGS')).get('CLAUDE_MEM_MODEL',''))" 2>/dev/null || echo "")
  BASE_ENV=$(grep -E '^ANTHROPIC_BASE_URL=' "$ENVFILE" 2>/dev/null | sed -E 's/^ANTHROPIC_BASE_URL=//')
  TOK_ENV=$(grep -E '^ANTHROPIC_AUTH_TOKEN=' "$ENVFILE" 2>/dev/null | sed -E 's/^ANTHROPIC_AUTH_TOKEN=//')

  [ -n "$MODEL_SETTINGS" ] && check "CLAUDE_MEM_MODEL configured" PASS "$MODEL_SETTINGS" || check "CLAUDE_MEM_MODEL configured" FAIL "empty"
  [ -n "$BASE_ENV" ] && check "ANTHROPIC_BASE_URL configured" PASS "$BASE_ENV" || check "ANTHROPIC_BASE_URL configured" FAIL "empty"
  [ -n "$TOK_ENV" ] && check "ANTHROPIC_AUTH_TOKEN configured" PASS "len=${#TOK_ENV}" || check "ANTHROPIC_AUTH_TOKEN configured" FAIL "empty"

  # Check if BASE_URL is localhost
  if [ -n "$BASE_ENV" ]; then
    case "$BASE_ENV" in
      http://127.0.0.1:*|http://localhost:*|http://[::1]:*)
        check "BASE_URL is localhost" PASS
        ;;
      *)
        check "BASE_URL is localhost" FAIL "$BASE_ENV — non-localhost, possible MITM risk!"
        ;;
    esac
  fi
fi

# ---- 3. Connectivity ----
if [ "$QUICK" != true ]; then
  header "3. Gateway Connectivity"

  if [ -n "${BASE_ENV:-}" ]; then
    HTTP_CODE=$(curl -s -m 3 -o /dev/null -w '%{http_code}' "$BASE_ENV/" 2>/dev/null || echo "000")
    case "$HTTP_CODE" in
      2*|4*) check "Gateway port reachable" PASS "http=$HTTP_CODE" ;;
      000)    check "Gateway port reachable" FAIL "http=000 — port dead or gateway not running" ;;
      5*)     check "Gateway port reachable" WARN "http=$HTTP_CODE — gateway responding with errors" ;;
      *)      check "Gateway port reachable" WARN "http=$HTTP_CODE" ;;
    esac

    # Probe /v1/messages if we have a token
    if [ -n "${TOK_ENV:-}" ]; then
      MSG_RESP=$(curl -s -m 6 -X POST "$BASE_ENV/v1/messages" \
        -H "content-type: application/json" \
        -H "x-api-key: $TOK_ENV" \
        -H "anthropic-version: 2023-06-01" \
        -d '{"model":"probe","max_tokens":4,"messages":[{"role":"user","content":"1"}]}' 2>/dev/null | head -c 100)
      case "$MSG_RESP" in
        "{"*) check "/v1/messages responds" PASS "gateway API is alive" ;;
        *)     check "/v1/messages responds" WARN "unexpected response: ${MSG_RESP:0:60}" ;;
      esac
    fi
  fi
fi

# ---- 4. Worker health ----
header "4. Worker Health"

WORKER_PID=""
if [ -f "$PIDFILE" ]; then
  WORKER_PID=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('pid',''))" "$PIDFILE" 2>/dev/null || echo "")
fi

if [ -n "$WORKER_PID" ] && kill -0 "$WORKER_PID" 2>/dev/null; then
  check "Worker process alive" PASS "pid=$WORKER_PID"
else
  check "Worker process alive" WARN "not running (will respawn on next tool call)"
  WORKER_PID=""
fi

# Health endpoint
HEALTH_RESP=$(curl -s -m 3 "$HEALTH_URL" 2>/dev/null || echo "")
if [ -n "$HEALTH_RESP" ]; then
  HEALTH_STATUS=$(echo "$HEALTH_RESP" | python3 -c "import json,sys;print(json.load(sys.stdin).get('status','unknown'))" 2>/dev/null || echo "parse_error")
  ACTIVE_SESSIONS=$(echo "$HEALTH_RESP" | python3 -c "import json,sys;print(json.load(sys.stdin).get('activeSessions',-1))" 2>/dev/null || echo "?")
  [ "$HEALTH_STATUS" = "ok" ] && check "Worker health endpoint" PASS "status=$HEALTH_STATUS, activeSessions=$ACTIVE_SESSIONS" || check "Worker health endpoint" WARN "status=$HEALTH_STATUS"
else
  check "Worker health endpoint" WARN "not responding (worker may be starting)"
fi

# ---- 5. Database ----
header "5. Database"

DB="$MEM_DIR/claude-mem.db"
if [ -f "$DB" ]; then
  DB_SIZE=$(ls -lh "$DB" | awk '{print $5}')
  check "Database exists" PASS "size=$DB_SIZE"

  OBS_COUNT=$(sqlite3 "$DB" "SELECT COUNT(*) FROM observations;" 2>/dev/null || echo "?")
  LAST_OBS=$(sqlite3 "$DB" "SELECT MAX(created_at) FROM observations;" 2>/dev/null || echo "never")
  check "Observations" PASS "count=$OBS_COUNT, last=$LAST_OBS"

  # Check for stuck pending messages
  if [ "$QUICK" != true ]; then
    PENDING_COUNT=$(sqlite3 "$DB" "SELECT COUNT(*) FROM pending_messages WHERE status!='completed';" 2>/dev/null || echo "0")
    if [ "$PENDING_COUNT" -gt 10 ] 2>/dev/null; then
      check "Pending messages" WARN "$PENDING_COUNT stuck — possible extraction backlog"
    else
      check "Pending messages" PASS "$PENDING_COUNT"
    fi
  fi
else
  check "Database exists" FAIL "missing: $DB"
fi

# ---- 6. Log health ----
header "6. Log Health"

SYNC_LOG="$MEM_DIR/logs/claude-mem-env-sync.log"
NM_LOG="$MEM_DIR/logs/ensure-node-modules.log"

if [ -f "$SYNC_LOG" ]; then
  LAST_SYNC=$(tail -1 "$SYNC_LOG" 2>/dev/null || echo "")
  [ -n "$LAST_SYNC" ] && check "Sync log active" PASS "last: ${LAST_SYNC:0:100}" || check "Sync log active" WARN "empty"
else
  check "Sync log exists" WARN "not yet created (hook hasn't run)"
fi

if [ -f "$NM_LOG" ]; then
  LAST_NM=$(tail -1 "$NM_LOG" 2>/dev/null || echo "")
  [ -n "$LAST_NM" ] && check "node_modules log active" PASS "last: ${LAST_NM:0:100}" || check "node_modules log active" WARN "empty"
else
  check "node_modules log exists" PASS "not needed (no engine cache mirroring issues detected)"
fi

# ---- 7. Hook registration ----
header "7. Hook Registration"

CLAUDE_SETTINGS="$HOME/.claude/settings.json"
if [ -f "$CLAUDE_SETTINGS" ]; then
  SYNC_REGISTERED=$(python3 -c "
import json
s=json.load(open('$CLAUDE_SETTINGS'))
hooks=s.get('hooks',{}).get('SessionStart',[])
cmds=[h.get('command','') for h in hooks if isinstance(h,dict)]
print('yes' if any('claude-mem-sync-env.sh' in c for c in cmds) else 'no')
" 2>/dev/null || echo "error")
  NM_REGISTERED=$(python3 -c "
import json
s=json.load(open('$CLAUDE_SETTINGS'))
hooks=s.get('hooks',{}).get('SessionStart',[])
cmds=[h.get('command','') for h in hooks if isinstance(h,dict)]
print('yes' if any('ensure-node-modules' in c for c in cmds) else 'no')
" 2>/dev/null || echo "error")

  [ "$SYNC_REGISTERED" = "yes" ] && check "sync-env hook registered" PASS || check "sync-env hook registered" WARN "not found in SessionStart"
  [ "$NM_REGISTERED" = "yes" ] && check "ensure-node-modules hook registered" PASS || check "ensure-node-modules hook registered" WARN "not found in SessionStart"
else
  check "Claude Code settings" WARN "missing: $CLAUDE_SETTINGS"
fi

# ---- Summary ----
echo ""
echo -e "${CYAN}═══════════════════════════════════════${NC}"
echo -e "${CYAN}  Results: ${GREEN}$PASS passed${NC}  ${YELLOW}$WARN warnings${NC}  ${RED}$FAIL failed${NC}"
echo -e "${CYAN}═══════════════════════════════════════${NC}"

if [ "$FAIL" -gt 0 ]; then
  echo ""
  echo "Some checks failed. Common fixes:"
  echo "  1. Ensure your gateway proxy is running"
  echo "  2. Run install.sh to reinstall the hooks"
  echo "  3. Check ~/.claude-mem/logs/claude-mem-env-sync.log for sync errors"
  echo "  4. Manually verify: curl $BASE_ENV/"
fi

# JSON output (machine-readable)
if [ "$JSON_OUT" = true ]; then
  python3 -c "
import json
print(json.dumps({
    'passed': $PASS,
    'warnings': $WARN,
    'failed': $FAIL,
    'healthy': $([ "$FAIL" -eq 0 ] && echo 'true' || echo 'false')
}))
" 2>/dev/null
fi