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
#   zsh diagnose.sh --repair     # Auto-repair common issues

set -euo pipefail

QUICK=false
JSON_OUT=false
REPAIR=false
for arg in "$@"; do
  case "$arg" in
    --quick) QUICK=true ;;
    --json) JSON_OUT=true ;;
    --repair) REPAIR=true ;;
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
# Discover worker port: worker.pid "port" → settings CLAUDE_MEM_WORKER_PORT → default
WORKER_PORT=$(python3 -c "import json;print(json.load(open('$PIDFILE')).get('port',''))" 2>/dev/null || echo "")
[ -z "$WORKER_PORT" ] && WORKER_PORT=$(python3 -c "import json;print(json.load(open('$SETTINGS')).get('CLAUDE_MEM_WORKER_PORT',''))" 2>/dev/null || echo "")
[ -z "$WORKER_PORT" ] && WORKER_PORT=37777
HEALTH_URL="http://127.0.0.1:${WORKER_PORT}/health"

header() { echo -e "\n${CYAN}━━━ $1 ━━━${NC}"; }

check() {
  # NB: "status" is a read-only special parameter in zsh — use _st
  local label="$1" _st="$2" detail="${3:-}"
  case "$_st" in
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

# ---- Repair functions ----
repair() { echo -e "  ${CYAN}🔧${NC} $1"; }

do_repair() {
  local label="$1" result="$2" detail="${3:-}"
  case "$result" in
    OK) echo -e "    ${GREEN}✓${NC} $label${detail:+ — $detail}" ;;
    SKIP) echo -e "    ${YELLOW}−${NC} $label${detail:+ — $detail}" ;;
    FAIL) echo -e "    ${RED}✗${NC} $label${detail:+ — $detail}" ;;
  esac
}

run_repairs() {
  echo -e "\n${CYAN}━━━ Auto-Repair ━━━${NC}"

  # 1. Clean stale lock dir
  LOCKDIR="$HOME/.claude-mem/.env.lock.d"
  if [ -d "$LOCKDIR" ]; then
    _lock_age=$(( $(date +%s) - $(stat -f%m "$LOCKDIR" 2>/dev/null || stat -c%Y "$LOCKDIR" 2>/dev/null || echo 0) ))
    if [ "$_lock_age" -gt 60 ] 2>/dev/null; then
      rm -rf "$LOCKDIR" 2>/dev/null && do_repair "Stale lock dir" OK "removed ($_lock_age s old)" || do_repair "Stale lock dir" FAIL "could not remove"
    else
      do_repair "Stale lock dir" SKIP "active ($_lock_age s old)"
    fi
  else
    do_repair "Stale lock dir" SKIP "not present"
  fi

  # 2. Fix .env permissions
  ENVFILE="$HOME/.claude-mem/.env"
  if [ -f "$ENVFILE" ]; then
    _perms=$(stat -f%p "$ENVFILE" 2>/dev/null | tail -c 4 || stat -c%a "$ENVFILE" 2>/dev/null)
    if [ "$_perms" != "600" ]; then
      chmod 600 "$ENVFILE" 2>/dev/null && do_repair ".env permissions" OK "600 (was $_perms)" || do_repair ".env permissions" FAIL "chmod failed"
    else
      do_repair ".env permissions" SKIP "already 600"
    fi
    # Also fix backup files
    for _bak in "$HOME/.claude-mem/.env.bak"*; do
      [ -f "$_bak" ] || continue
      _bperms=$(stat -f%p "$_bak" 2>/dev/null | tail -c 4 || stat -c%a "$_bak" 2>/dev/null)
      [ "$_bperms" = "600" ] && continue
      chmod 600 "$_bak" 2>/dev/null
    done
  else
    do_repair ".env permissions" SKIP ".env not found"
  fi

  # 3. Clean chroma orphans
  _orphans=$(pgrep -f "chroma-mcp --client-type persistent" 2>/dev/null)
  if [ -n "$_orphans" ]; then
    _killed=0
    for _cp in $_orphans; do
      _cpp=$(ps -o ppid= -p "$_cp" 2>/dev/null | tr -d ' ')
      kill -TERM "$_cp" 2>/dev/null && _killed=$((_killed+1))
      [ -n "$_cpp" ] && [ "$_cpp" != "1" ] && kill -TERM "$_cpp" 2>/dev/null
    done
    sleep 1
    for _cp in $(pgrep -f "chroma-mcp --client-type persistent" 2>/dev/null); do
      kill -KILL "$_cp" 2>/dev/null
    done
    do_repair "Chroma orphans" OK "cleaned $_killed process(es)"
  else
    do_repair "Chroma orphans" SKIP "none found"
  fi

  # 4. Fix broken node_modules symlinks
  _fixed_nm=0
  for _engine_cache in "$HOME/.codefuse/engine/cc/plugins/cache" "$HOME/.ccswitch/cache/plugins"; do
    [ -d "$_engine_cache" ] || continue
    for _owner_dir in "$_engine_cache"/*/* ; do
      [ -d "$_owner_dir" ] || continue
      for _ver_dir in "$_owner_dir"/* ; do
        [ -L "$_ver_dir/node_modules" ] && [ ! -e "$_ver_dir/node_modules" ] || continue
        rm -f "$_ver_dir/node_modules" 2>/dev/null
        # Try to re-borrow from ~/.claude cache
        _rel="${_owner_dir#"$_engine_cache/"}"
        _src="$HOME/.claude/plugins/cache/$_rel/$(basename "$_ver_dir")/node_modules"
        if [ -d "$_src" ]; then
          ln -s "$_src" "$_ver_dir/node_modules" 2>/dev/null && _fixed_nm=$((_fixed_nm+1))
        fi
      done
    done
  done
  [ "$_fixed_nm" -gt 0 ] && do_repair "node_modules symlinks" OK "fixed $_fixed_nm" || do_repair "node_modules symlinks" SKIP "none broken"

  # 5. Clean old backups
  _old_baks=$(find "$HOME/.claude-mem" -maxdepth 1 -name '.env.bak-*' ! -name '.env.bak-sync-latest' -mtime +7 2>/dev/null | wc -l | tr -d ' ')
  find "$HOME/.claude-mem" -maxdepth 1 -name '.env.bak-*' ! -name '.env.bak-sync-latest' -mtime +7 -delete 2>/dev/null
  [ "$_old_baks" -gt 0 ] 2>/dev/null && do_repair "Old backups" OK "removed $_old_baks" || do_repair "Old backups" SKIP "none to remove"

  # 6. SQLite WAL checkpoint
  DB="$HOME/.claude-mem/claude-mem.db"
  if [ -f "$DB" ] && command -v sqlite3 >/dev/null 2>&1; then
    _wal_size=$(wc -c < "${DB}-wal" 2>/dev/null || echo 0)
    if [ "$_wal_size" -gt 1048576 ] 2>/dev/null; then
      sqlite3 "$DB" "PRAGMA wal_checkpoint(TRUNCATE);" >/dev/null 2>&1 && do_repair "SQLite WAL" OK "checkpointed ($_wal_size bytes)" || do_repair "SQLite WAL" FAIL "checkpoint failed"
    else
      do_repair "SQLite WAL" SKIP "wal size OK"
    fi
  else
    do_repair "SQLite WAL" SKIP "sqlite3 not available or no DB"
  fi

  echo ""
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

  # Check BASE_URL trust: PASS if it matches the settings.json env block (the
  # user's own credential destination — CC Switch / manual config), or if localhost.
  # Non-local URLs that match NO trusted source are flagged (possible MITM).
  if [ -n "$BASE_ENV" ]; then
    _settings_base=$(python3 -c "import json;print(json.load(open('$HOME/.claude/settings.json')).get('env',{}).get('ANTHROPIC_BASE_URL',''))" 2>/dev/null || echo "")
    case "$BASE_ENV" in
      http://127.0.0.1:*|http://localhost:*|http://\[::1\]:*)
        check "BASE_URL trusted" PASS "localhost"
        ;;
      *)
        if [ -n "$_settings_base" ] && [ "$_settings_base" = "$BASE_ENV" ]; then
          check "BASE_URL trusted" PASS "matches ~/.claude/settings.json env (settings-managed provider)"
        else
          check "BASE_URL trusted" FAIL "$BASE_ENV — non-localhost and not in settings.json, possible MITM risk!"
        fi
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
        -H "Authorization: Bearer $TOK_ENV" \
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
  echo "  4. Manually verify: curl ${BASE_ENV:-<BASE_URL unknown>}/"
fi

# Run repairs if requested
if [ "$REPAIR" = true ]; then
  run_repairs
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