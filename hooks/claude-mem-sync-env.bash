#!/bin/bash
# claude-mem-gateway-sync v3.1 — Bash-compatible version (for Linux)
# =============================================================================
#
# Problem: claude-mem worker reads static ~/.claude-mem/.env, but gateway proxies
# (codefuse, ccSwitch, LiteLLM, custom proxies) inject ANTHROPIC_* dynamically
# via --settings env at process startup. When the gateway port or token rotates,
# the worker's .env becomes stale → SDK queries fail silently (no STORED, no error).
#
# This hook bridges the gap: it discovers the current gateway configuration from
# multiple sources, syncs it to ~/.claude-mem/.env and settings.json, and manages
# worker lifecycle (restart on config change, orphan cleanup, debounce).
#
# Design principles:
#   - Gateway-agnostic: works with ANY proxy that injects ANTHROPIC_* via env/args,
#     AND with GUI switchers (e.g. CC Switch.app) that persist credentials directly
#     into ~/.claude/settings.json's env block (Source 0, trusted even when remote)
#   - Token safety: token NEVER read from world-readable files, NEVER logged
#   - MITM resistance: BASE_URL from untrusted sources must be localhost (whitelist);
#     URLs read from the user's own settings.json are trusted regardless of host
#   - Graceful degradation: logs gaps instead of silently failing
#   - Concurrency-safe: atomic writes with mkdir-based locking
#
# Version history: see CHANGELOG.md
#
# Installation:
#   1. Copy this file to ~/.claude/hooks/claude-mem-sync-env.bash
#   2. chmod +x ~/.claude/hooks/claude-mem-sync-env.bash
#   3. Register as SessionStart hook in ~/.claude/settings.json:
#      "hooks": { "SessionStart": [{ "type": "command", "command": "bash ~/.claude/hooks/claude-mem-sync-env.bash" }] }
#   Or run: ./tools/install.sh

# NB: no `set -e` here — expected-failure commands are routine in this hook
# (curl probes on dead ports/DNS return non-zero by design, grep may not match).
# Deliberately aligned with the zsh variant, which also runs without -e.
set -uo pipefail
shopt -s nullglob 2>/dev/null || true

# OS detection for cross-platform compatibility
_OS=$(uname -s)
case "$_OS" in
  Darwin) _stat_fmt="-f%m" ;;
  Linux)  _stat_fmt="-c%Y" ;;
  *)      _stat_fmt="-f%m" ;;  # fallback to BSD
esac

MEM_DIR="$HOME/.claude-mem"
SETTINGS="$MEM_DIR/settings.json"
ENVFILE="$MEM_DIR/.env"
PIDFILE="$MEM_DIR/worker.pid"
LOG="$MEM_DIR/logs/claude-mem-env-sync.log"
# Log rotation: keep last 2000 lines if >1MB ($$ suffix so concurrent
# sessions can't interleave writes into each other's rotation temp file)
if [ -f "$LOG" ]; then
  _logsize=$(wc -c < "$LOG" 2>/dev/null || echo 0)
  if [ "$_logsize" -gt 1048576 ] 2>/dev/null; then
    tail -2000 "$LOG" > "$LOG.tmp.$$" 2>/dev/null && mv "$LOG.tmp.$$" "$LOG"
  fi
fi
LOCKDIR="$ENVFILE.lock.d"

# ---- Configurable: gateway log file paths ----
# Add your gateway's log file here for source3 fallback (non-secret fields only).
# Format: one path per gateway, separated by newline. First readable file wins.
# Example for codefuse: "$HOME/.codefuse/fuse/logs/engine.log"
# Example for ccSwitch:  "$HOME/.ccswitch/logs/proxy.log"
GATEWAY_LOG_PATHS=(
  "$HOME/.codefuse/fuse/logs/engine.log"
  "$HOME/.ccswitch/logs/proxy.log"
)

umask 077
ts() { date "+%Y-%m-%d %H:%M:%S"; }

_is_local() { case "$1" in http://127.0.0.1:*|http://localhost:*|http://\[::1\]:*) return 0;; *) return 1;; esac; }

# _worker_port: discover the claude-mem worker port. Preference order:
# worker.pid's "port" field → settings.json CLAUDE_MEM_WORKER_PORT → default 37777.
_worker_port() {
  _wp=$(python3 -c "import json;print(json.load(open('$PIDFILE')).get('port',''))" 2>/dev/null)
  [ -n "$_wp" ] && { echo "$_wp"; return; }
  _wp=$(python3 -c "import json;print(json.load(open('$SETTINGS')).get('CLAUDE_MEM_WORKER_PORT',''))" 2>/dev/null)
  [ -n "$_wp" ] && { echo "$_wp"; return; }
  echo 37777
}

# _probe_alive_gateway: Scan all historical gateway ports from log files,
# probe each, return the first live one that responds to /v1/messages.
# $1=LOG_FILE  $2=TOKEN (for auth probe, never logged/stored)
_probe_alive_gateway() {
  local _log="$1" _tok="${2:-}" _line _ports _p _code _guess _url
  [ -f "$_log" ] || return 1
  # Extract all historical ports (dedup, newest first via reverse scan)
  _ports=$(grep -aE '(spawnClaudeCode|proxy_start|gateway_start|ANTHROPIC_BASE_URL)' "$_log" 2>/dev/null | \
    grep -aoE 'ANTHROPIC_BASE_URL[": ]+http://127\.0\.0\.1:[0-9]+' | \
    grep -aoE '[0-9]+$' | awk '!seen[$0]++')
  [ -z "$_ports" ] && return 1
  while read -r _p; do
    [ -z "$_p" ] && continue
    _url="http://127.0.0.1:$_p"
    _code=$(curl -s -m 2 -o /dev/null -w '%{http_code}' "$_url/" 2>/dev/null)
    case "$_code" in 2*|4*) ;; *) continue;; esac   # 000/5xx = dead, skip
    # Verify /v1/messages responds (any JSON = gateway is alive)
    if [ -n "$_tok" ]; then
      _guess=$(curl -s -m 6 -X POST "$_url/v1/messages" -H "content-type: application/json" \
        -H "x-api-key: $_tok" -H "anthropic-version: 2023-06-01" \
        -d '{"model":"probe","max_tokens":8,"messages":[{"role":"user","content":"1"}]}' 2>/dev/null | head -c 40)
      case "$_guess" in "{"*) echo "$_url"; return 0;; *) continue;; esac
    else
      echo "$_url"; return 0   # No token for probe: accept if port is alive
    fi
  done <<< "$_ports"
  return 1
}

# ---------- Source 0: ~/.claude/settings.json env block (trusted truth source) ----------
# GUI switchers (CC Switch.app, provider-switcher menus) and manual setups persist
# ANTHROPIC_* directly in the settings.json env block. That file IS the authoritative
# credential destination — written by the user or their switcher, never by untrusted
# logs — so URLs discovered here are TRUSTED even when remote (non-localhost).
# It also bypasses the hook subprocess env-inheritance race (see Source 1.5).
URL_TRUSTED=0
MODEL=""; BASE_URL=""; TOKEN=""
if [ -f "$HOME/.claude/settings.json" ]; then
  _s0=$(python3 -c '
import json, sys
try:
    e = json.load(open(sys.argv[1])).get("env", {})
    b, t, m = e.get("ANTHROPIC_BASE_URL",""), e.get("ANTHROPIC_AUTH_TOKEN",""), e.get("ANTHROPIC_MODEL","")
    if b and t: print(f"{b}|{t}|{m}")
except Exception:
    pass' "$HOME/.claude/settings.json" 2>/dev/null)
  if [ -n "$_s0" ]; then
    BASE_URL=$(printf '%s' "$_s0" | cut -d'|' -f1)
    TOKEN=$(printf '%s' "$_s0" | cut -d'|' -f2)
    MODEL=$(printf '%s' "$_s0" | cut -d'|' -f3)
    URL_TRUSTED=1
    echo "[sync] [$(ts)] source0(settings.json env): base=<set:${BASE_URL##*://}> token=<set> model=${MODEL:+set} (trusted)" >> "$LOG"
  else
    echo "[sync] [$(ts)] source0: settings.json env block incomplete (need BASE_URL+TOKEN), falling through" >> "$LOG"
  fi
fi

# ---------- Source 1: Hook process environment (fallback) ----------
# Token may also come from hook process memory (never logged/stored to disk).
# Subject to the localhost whitelist unless Source 0 already supplied the URL.
[ -z "$MODEL" ]    && MODEL="${ANTHROPIC_MODEL:-}"
[ -z "$BASE_URL" ] && BASE_URL="${ANTHROPIC_BASE_URL:-}"
[ -z "$TOKEN" ]    && TOKEN="${ANTHROPIC_AUTH_TOKEN:-}"

# ---------- Source 1.5: ps --settings fallback ----------
# Bypasses the SessionStart hook subprocess env-inheritance race condition.
# Claude Code main process --settings JSON is globally readable via ps,
# independent of the hook's env contract. Session-aware: prefers the session
# whose BASE_URL matches the existing .env to avoid cross-session config theft.
if [ -z "$TOKEN" ] || [ -z "$MODEL" ] || [ -z "$BASE_URL" ]; then
  _cur_env_url=$(grep -E '^ANTHROPIC_BASE_URL=' "$ENVFILE" 2>/dev/null | sed -E 's/^ANTHROPIC_BASE_URL=//')
  # Is the existing .env port still alive?
  _cur_live=0
  if [ -n "$_cur_env_url" ] && _is_local "$_cur_env_url"; then
    _cc=$(curl -s -m 2 -o /dev/null -w '%{http_code}' "$_cur_env_url/" 2>/dev/null)
    case "$_cc" in 2*|4*) _cur_live=1 ;; esac
  fi
  # Collect all live Claude Code main processes with their --settings env
  _cands=""
  while IFS= read -r _ln; do
    [ -z "$_ln" ] && continue
    _cp=$(printf '%s' "$_ln" | awk '{print $1}')
    _cs=$(ps -o command= -p "$_cp" 2>/dev/null | sed -nE 's/.*--settings[[:space:]]*(\{.*\}).*/\1/p')
    [ -z "$_cs" ] && continue
    _cp_parsed=$(printf '%s' "$_cs" | python3 -c '
import sys,json
try:
    e=json.loads(sys.stdin.read().strip()).get("env",{})
    b=e.get("ANTHROPIC_BASE_URL","");t=e.get("ANTHROPIC_AUTH_TOKEN","");m=e.get("ANTHROPIC_MODEL","")
    if b and t and m: print(f"{b}|{t}|{m}")
except: pass' 2>/dev/null)
    [ -z "$_cp_parsed" ] && continue
    _cb=$(printf '%s' "$_cp_parsed" | cut -d'|' -f1)
    case "$_cb" in http://127.0.0.1:*|http://localhost:*) ;; *) continue ;; esac
    _cbport=$(printf '%s' "$_cb" | grep -oE '[0-9]+$')
    # Only include ports that are actually listening
    if command -v lsof >/dev/null 2>&1; then
      lsof -nP -iTCP:"$_cbport" -sTCP:LISTEN >/dev/null 2>&1 || continue
    elif [ "$_OS" = "Linux" ] && [ -f /proc/net/tcp ]; then
      # Best-effort /proc/net/tcp check (hex port, may need root)
      _hexport=$(printf '%04X' "$_cbport")
      grep -qE "^\s*[0-9]+:\s+[0-9A-F]+:[0-9A-F]+\s+[0-9A-F]+:${_hexport}\s+0A" /proc/net/tcp 2>/dev/null || continue
    fi
    # If neither lsof nor /proc/net/tcp is available, skip the port check (don't block)
    _cands="${_cands}${_cp}|${_cp_parsed}
"
  done < <(ps -axo pid,lstart,command 2>/dev/null | grep 'engine/bin/claude\|claude-code\|ccsw' | grep 'ANTHROPIC_BASE_URL' | grep -v grep)

  # (a) Prefer session whose BASE_URL matches existing .env (maintains status quo)
  _pick=""
  if [ -n "$_cur_env_url" ]; then
    _pick=$(printf '%s' "$_cands" | awk -F'|' -v u="$_cur_env_url" '$2==u{print; exit}')
  fi
  # (b) If existing .env port is dead, pick the newest live session (allow rebinding)
  if [ -z "$_pick" ] && [ "$_cur_live" = "0" ]; then
    _pick=$(printf '%s' "$_cands" | sort -t'|' -k1 -n | tail -1)
  fi

  if [ -n "$_pick" ]; then
    [ -z "$BASE_URL" ] && BASE_URL=$(printf '%s' "$_pick" | cut -d'|' -f2)
    [ -z "$TOKEN" ]    && TOKEN=$(printf    '%s' "$_pick" | cut -d'|' -f3)
    [ -z "$MODEL" ]    && MODEL=$(printf    '%s' "$_pick" | cut -d'|' -f4)
    echo "[sync] [$(ts)] source1.5(ps --settings) filled: base=${BASE_URL:+set} token=${TOKEN:+set} model=${MODEL:+set} (cur_env_live=$_cur_live)" >> "$LOG"
  else
    echo "[sync] [$(ts)] source1.5 no matching live session (cur_env_live=$_cur_live)" >> "$LOG"
  fi
fi

# ---------- Source 2: Login shell fallback ----------
# Non-interactive; less reliable but may catch env exports from shell profiles
if [ -z "$MODEL" ] || [ -z "$BASE_URL" ] || [ -z "$TOKEN" ]; then
  _exp=$(bash -c 'printf "%s\n%s\n%s" "$ANTHROPIC_MODEL" "$ANTHROPIC_BASE_URL" "$ANTHROPIC_AUTH_TOKEN"' 2>/dev/null)
  [ -z "$MODEL" ]    && MODEL=$(printf '%s\n' "$_exp" | sed -n '1p')
  [ -z "$BASE_URL" ] && BASE_URL=$(printf '%s\n' "$_exp" | sed -n '2p')
  [ -z "$TOKEN" ]    && TOKEN=$(printf '%s\n' "$_exp" | sed -n '3p')
fi

# ---------- Source 3: Gateway log files ----------
# ONLY for non-secret fields (BASE_URL, MODEL). Token NEVER read from logs.
# Supports multiple gateway log paths (codefuse, ccSwitch, etc.) — first readable wins.
if [ -z "$BASE_URL" ] || [ -z "$MODEL" ]; then
  for _gw_log in "${GATEWAY_LOG_PATHS[@]}"; do
    [ -f "$_gw_log" ] || continue

    # Try to parse MODEL from the gateway log (non-secret field)
    if [ -z "$MODEL" ]; then
      _line=$(grep -aE '(spawnClaudeCode|proxy_start|gateway_start)' "$_gw_log" 2>/dev/null | \
        grep -a "ANTHROPIC_BASE_URL" | tail -1)
      if [ -n "$_line" ]; then
        _parsed_model=$(printf '%s' "$_line" | python3 -c '
import sys, json, re
line = sys.stdin.read()
m = re.search(r"--settings\s+(\{.*\})", line)
if not m: sys.exit(1)
try:
    env = json.loads(m.group(1)).get("env", {})
    print(env.get("ANTHROPIC_MODEL",""))
except Exception:
    sys.exit(1)
' 2>/dev/null)
        [ -n "$_parsed_model" ] && MODEL="$_parsed_model"
      fi
    fi

    # Dynamic port probing (gateway ports rotate, don't trust static snapshot)
    if [ -z "$BASE_URL" ]; then
      _cur_url=$(grep -E '^ANTHROPIC_BASE_URL=' "$ENVFILE" 2>/dev/null | sed -E 's/^ANTHROPIC_BASE_URL=//')
      # If existing .env URL is still alive, keep it (minimize churn)
      if [ -n "$_cur_url" ] && _is_local "$_cur_url"; then
        _cur_code=$(curl -s -m 2 -o /dev/null -w '%{http_code}' "$_cur_url/" 2>/dev/null)
        case "$_cur_code" in
          2*|4*) BASE_URL="$_cur_url"
                 echo "[sync] [$(ts)] source3 skipped probe: existing BASE_URL=$_cur_url healthy (http=$_cur_code)" >> "$LOG"
                 break;;
        esac
      fi
      # Existing .env is dead — probe for the active gateway port
      _cur_tok=$(grep -E '^ANTHROPIC_AUTH_TOKEN=' "$ENVFILE" 2>/dev/null | sed -E 's/^ANTHROPIC_AUTH_TOKEN=//')
      _alive=$(_probe_alive_gateway "$_gw_log" "$_cur_tok" 2>/dev/null)
      if [ -n "$_alive" ]; then
        BASE_URL="$_alive"
        echo "[sync] [$(ts)] source3(gateway log) dynamic probe hit: BASE_URL=$BASE_URL [token NOT from log]" >> "$LOG"
        break
      fi
    fi
  done

  if [ -z "$BASE_URL" ]; then
    echo "[sync] [$(ts)] source3 all gateway log probes failed, BASE_URL left empty (preserving existing .env)" >> "$LOG"
  fi
fi

# ---------- Security: localhost whitelist (untrusted sources only) ----------
# Even if an untrusted source yields a non-local URL (log tampering, misconfig),
# reject it. This prevents MITM attacks where an attacker appends a malicious
# BASE_URL to a world-readable log file, hoping claude-mem will send real tokens
# there. URLs from Source 0 (~/.claude/settings.json env block) are exempt: that
# file is the user's own credential destination, not attacker-writable input.
if [ -n "$BASE_URL" ] && [ "$URL_TRUSTED" != "1" ] && ! _is_local "$BASE_URL"; then
  echo "[sync] [$(ts)] REJECT: BASE_URL=$BASE_URL not in localhost whitelist — dropped to prevent MITM" >> "$LOG"
  BASE_URL=""
fi

_probed="url_trusted=${URL_TRUSTED} env_model=${ANTHROPIC_MODEL:+set}${ANTHROPIC_MODEL:-empty}"

# ---------- Triple check: all three required ----------
if [ -z "$MODEL" ] || [ -z "$BASE_URL" ] || [ -z "$TOKEN" ]; then
  _tok_state="<EMPTY>"; [ -n "$TOKEN" ] && _tok_state="<set>"
  echo "[sync] [$(ts)] SKIP: gateway triple incomplete (model=${MODEL:-EMPTY} base=${BASE_URL:-EMPTY} token=$_tok_state probed[$_probed])" >> "$LOG"
  # Warn if existing .env is dead (covers 401/502/503, not just 000)
  _cu=$(grep -E '^ANTHROPIC_BASE_URL=' "$ENVFILE" 2>/dev/null | sed -E 's/^ANTHROPIC_BASE_URL=//')
  if [ -n "$_cu" ]; then
    _cc=$(curl -s -m 2 -o /dev/null -w '%{http_code}' "$_cu" 2>/dev/null)
    case "$_cc" in 2*|4*) ;; *) echo "[sync] [$(ts)] WARN: existing .env BASE_URL=$_cu unhealthy (http=$_cc) — claude-mem extraction will fail" >> "$LOG";; esac
  fi
  exit 0
fi

# ---------- Concurrency lock: mkdir-based (macOS compatible, no flock dependency) ----------
if ! mkdir "$LOCKDIR" 2>/dev/null; then
  # Lock may be stale from a crashed process — steal if >60s old
  if [ -d "$LOCKDIR" ]; then
    _age=$(( $(date +%s) - $(stat $_stat_fmt "$LOCKDIR" 2>/dev/null || echo 0) ))
    [ "$_age" -lt 60 ] && { echo "[sync] [$(ts)] SKIP: lock held (concurrent session or unexpired), first session handles it" >> "$LOG"; exit 0; }
    rm -rf "$LOCKDIR"; mkdir "$LOCKDIR" 2>/dev/null || { echo "[sync] [$(ts)] SKIP: lock steal failed" >> "$LOG"; exit 0; }
  else
    exit 0
  fi
fi
trap 'rm -rf "$LOCKDIR" 2>/dev/null' EXIT INT TERM

changed=0

# ---------- Pre-write guard: model validity probe (only when config would change) ----------
# A bad model (deprecated, renamed, or polluted config — e.g. z.ai error 1214)
# fails 100% of SDK calls. Before persisting NEW values, probe the model with a
# minimal /v1/messages call:
#   - explicit MODEL error (message/type/code mentions the model) → refuse to sync
#   - other API errors (429/quota/auth/5xx passthrough)          → proceed (not model's fault)
#   - network failure (timeout/DNS/refused)                       → proceed (offline tolerance)
# The unchanged fast path skips the probe entirely — zero per-session cost.
# Auth headers are passed via `curl -K -` (stdin) so the token never appears in
# the process argv (ps-visible). Both x-api-key and Bearer are sent, matching
# the ANTHROPIC_AUTH_TOKEN auth path used in production.
_strip_q() { printf '%s' "$1" | sed -E 's/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/'; }
_norm_model=$(printf '%s' "$MODEL" | sed -E 's/^[[:space:]]*//; s/\[[^]]*\]$//; s/[[:space:]]*$//')
_pw_url=""; _pw_tok=""
if [ -f "$ENVFILE" ]; then
  _pw_url=$(_strip_q "$(grep -E '^ANTHROPIC_BASE_URL=' "$ENVFILE" | sed -E 's/^ANTHROPIC_BASE_URL=//')")
  _pw_tok=$(_strip_q "$(grep -E '^ANTHROPIC_AUTH_TOKEN=' "$ENVFILE" | sed -E 's/^ANTHROPIC_AUTH_TOKEN=//')")
fi
_pw_model=$(python3 -c "import json;print(json.load(open('$SETTINGS')).get('CLAUDE_MEM_MODEL',''))" 2>/dev/null)
if [ "$_pw_url" != "$BASE_URL" ] || [ "$_pw_tok" != "$TOKEN" ] || [ "$_pw_model" != "$_norm_model" ]; then
  _mj=$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$_norm_model" 2>/dev/null)
  [ -z "$_mj" ] && _mj="\"$_norm_model\""
  _probe_resp=$(printf 'header = "Authorization: Bearer %s"\nheader = "x-api-key: %s"\n' "$TOKEN" "$TOKEN" | \
    curl -s -m 6 -X POST "$BASE_URL/v1/messages" -K - \
    -H "content-type: application/json" -H "anthropic-version: 2023-06-01" \
    -d "{\"model\":$_mj,\"max_tokens\":8,\"messages\":[{\"role\":\"user\",\"content\":\"1\"}]}" 2>/dev/null)
  _probe_rc=$?
  _probe_verdict=UNKNOWN
  if [ "$_probe_rc" = "0" ] && [ -n "$_probe_resp" ]; then
    _probe_verdict=$(printf '%s' "$_probe_resp" | python3 -c '
import sys, json
try:
    d = json.loads(sys.stdin.read())
    if not (isinstance(d, dict) and d.get("type") == "error"):
        print("OK"); raise SystemExit
    err = d.get("error") or {}
    etype = str(err.get("type", "")).lower()
    msg = str(err.get("message", "")).lower()
    ecode = str(err.get("code", "")).lower()
    modelish = "model" in msg or "model" in etype or "model" in ecode or ecode == "1214"
    # Only a confirmed MODEL error vetoes the sync. Auth (401/403), rate-limit
    # (429), quota and upstream 5xx passthroughs are NOT the model'"'"'s fault —
    # blocking the whole triple on them would starve claude-mem silently.
    print("BAD" if modelish else "INCONCLUSIVE")
except SystemExit:
    pass
except Exception:
    print("UNKNOWN")
' 2>/dev/null)
    [ -z "$_probe_verdict" ] && _probe_verdict=UNKNOWN
  fi
  case "$_probe_verdict" in
    BAD)
      _perr=$(printf '%s' "$_probe_resp" | python3 -c '
import sys, json
try: print(str(json.loads(sys.stdin.read()).get("error", {}).get("message", ""))[:120])
except Exception: print("")
' 2>/dev/null)
      echo "[sync] [$(ts)] REJECT: model probe failed for '${_norm_model}' (${_perr:-API error}) — refusing to sync bad config" >> "$LOG"
      exit 0
      ;;
    OK) echo "[sync] [$(ts)] model probe OK: ${_norm_model}" >> "$LOG" ;;
    *)  echo "[sync] [$(ts)] model probe inconclusive (curl rc=$_probe_rc, verdict=$_probe_verdict) — proceeding (offline tolerance / non-model error)" >> "$LOG" ;;
  esac
fi

# ---------- 1) Sync settings.json: CLAUDE_MEM_MODEL ----------
# Model names are normalized by stripping context-tier suffixes like "[1M]" —
# those are Claude Code tier markers, not part of the provider model id, and
# comparing normalized names avoids pointless churn between e.g. "glm-5.3"
# (hand-configured) and "glm-5.3[1M]" (settings.json env). CLAUDE_MEM_CLAUDE_AUTH_METHOD
# is intentionally NOT touched: the user may have hand-configured it (e.g. "api-key").
# Writes are ATOMIC (tmp + os.replace) — this file has 90+ keys owned by
# claude-mem; a torn write would corrupt it and starve every later sync.
# An unparseable file is reported as PARSE_ERROR and left alone — it must NOT
# be treated as "changed" (that would kill the worker every session on a file
# that never heals; see review C1).
NEW_SETTINGS=$(python3 - "$SETTINGS" "$MODEL" <<'PY' 2>/dev/null
import json, sys, os, re, tempfile
path, model = sys.argv[1], sys.argv[2]
norm = lambda m: re.sub(r"\[[^\]]*\]$", "", m or "").strip()
n_model = norm(model)

def atomic_write(p, obj):
    d = os.path.dirname(p) or "."
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".settings.tmp.")
    try:
        with os.fdopen(fd, "w") as f:
            json.dump(obj, f, indent=2, ensure_ascii=False)
            f.write("\n")
        os.replace(tmp, p)
    except Exception:
        try: os.unlink(tmp)
        except Exception: pass
        raise

if not os.path.exists(path):
    atomic_write(path, {"CLAUDE_MEM_MODEL": n_model})
    print(f"CHANGED None -> {n_model!r} (created)")
else:
    try:
        d = json.load(open(path))
    except Exception:
        print("PARSE_ERROR")
        raise SystemExit(0)
    old = d.get("CLAUDE_MEM_MODEL")
    if norm(old) == n_model:
        print("UNCHANGED")
    else:
        d["CLAUDE_MEM_MODEL"] = n_model
        atomic_write(path, d)
        print(f"CHANGED {old!r} -> {n_model!r}")
PY
)

# ---------- 2) Sync .env: BASE_URL + TOKEN (atomic write) ----------
need_env=0
if [ -f "$ENVFILE" ]; then
  cur_url=$(_strip_q "$(grep -E '^ANTHROPIC_BASE_URL=' "$ENVFILE" | sed -E 's/^ANTHROPIC_BASE_URL=//')")
  cur_tok=$(_strip_q "$(grep -E '^ANTHROPIC_AUTH_TOKEN=' "$ENVFILE" | sed -E 's/^ANTHROPIC_AUTH_TOKEN=//')")
else
  cur_url=""; cur_tok=""
fi
if [ "$cur_url" != "$BASE_URL" ] || [ "$cur_tok" != "$TOKEN" ] || [ ! -f "$ENVFILE" ]; then
  [ -f "$ENVFILE" ] && cp "$ENVFILE" "$ENVFILE.bak-sync-latest" 2>/dev/null
  [ -f "$ENVFILE.bak-sync-latest" ] && chmod 600 "$ENVFILE.bak-sync-latest" 2>/dev/null
  # Clean old backups (>1 day), keep only latest
  find "$MEM_DIR" -maxdepth 1 -name '.env.bak-*' ! -name '.env.bak-sync-latest' -mtime +1 -delete 2>/dev/null
  _tmp="$ENVFILE.tmp.$$"
  cat > "$_tmp" <<EOF
# claude-mem credentials — atomically maintained by gateway-sync.sh v3.3
# Token sourced ONLY from trusted origins (settings.json env block / process env).
# Endpoint may be a local dynamic-port gateway or a remote settings-managed provider.
ANTHROPIC_BASE_URL=$BASE_URL
ANTHROPIC_AUTH_TOKEN=$TOKEN
EOF
  chmod 600 "$_tmp"
  mv "$_tmp" "$ENVFILE"
  changed=1
  echo "[sync] [$(ts)] env updated (atomic): $cur_url → $BASE_URL" >> "$LOG"
fi

case "$NEW_SETTINGS" in
  PARSE_ERROR)
    # Corrupted settings.json must NOT be treated as a change — that path
    # kills the worker every session on a file that never heals (review C1).
    echo "[sync] [$(ts)] ERR: $SETTINGS is unparseable — skipping model sync this run; repair it manually (tools/diagnose.sh --repair) or restore from a backup" >> "$LOG"
    ;;
  "")
    # Empty result = python3 missing or crashed mid-heredoc. Not "changed".
    echo "[sync] [$(ts)] ERR: settings sync produced no result (python3 missing or failed) — treating as no-change" >> "$LOG"
    ;;
  UNCHANGED) ;;
  *)
    changed=1
    echo "[sync] [$(ts)] settings CLAUDE_MEM_MODEL $NEW_SETTINGS" >> "$LOG"
    ;;
esac

# ---------- 3) Connectivity check ----------
_ck=$(grep -E '^ANTHROPIC_BASE_URL=' "$ENVFILE" | sed -E 's/^ANTHROPIC_BASE_URL=//')
_code=$(curl -s -m 2 -o /dev/null -w '%{http_code}' "$_ck" 2>/dev/null)
case "$_code" in
  2*|4*) ;;
  *) echo "[sync] [$(ts)] WARN: post-write BASE_URL=$_ck unhealthy (http=$_code)" >> "$LOG" ;;
esac

# ---------- 4) Worker restart on config change (with debounce) ----------
if [ "$changed" = "1" ]; then
  # Cache the worker port BEFORE any kill removes the PIDFILE — its "port"
  # field is the primary discovery source (review M2).
  _wport=$(_worker_port)
  wpid=""
  skip_kill=0
  _now=$(date +%s)
  if [ -f "$MEM_DIR/.last-restart" ]; then
    _last=$(cat "$MEM_DIR/.last-restart" 2>/dev/null)
    if [ -n "$_last" ] && [ $((_now - _last)) -lt 10 ]; then
      skip_kill=1
      echo "[sync] [$(ts)] DEBOUNCE: last restart <$((_now-_last))s ago, skipping kill (will still sync env)" >> "$LOG"
    fi
  fi
  if [ "$skip_kill" = "0" ]; then
    echo "$_now" > "$MEM_DIR/.last-restart"
  fi
  if [ "$skip_kill" = "0" ]; then
    [ -f "$PIDFILE" ] && wpid=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('pid',''))" "$PIDFILE" 2>/dev/null)
    if [ -n "$wpid" ] && kill -0 "$wpid" 2>/dev/null; then
      kill -TERM "$wpid" 2>/dev/null
      for _ in 1 2 3 4 5 6 7 8; do
        kill -0 "$wpid" 2>/dev/null || break
        kill -TERM "$wpid" 2>/dev/null
        sleep 0.5
      done
      kill -0 "$wpid" 2>/dev/null && kill -KILL "$wpid" 2>/dev/null
    fi
    rm -f "$PIDFILE"

    # Pre-clean residual chroma orphans before worker respawn.
    # Ownership-checked: only kill chroma processes that are true orphans
    # (ppid == 1) or whose parent belongs to claude-mem — never the user's own
    # chroma instances from other projects (review M1).
    _orphans=$(pgrep -f "chroma-mcp --client-type persistent" 2>/dev/null)
    if [ -n "$_orphans" ]; then
      for _cp in $_orphans; do
        _cpp=$(ps -o ppid= -p "$_cp" 2>/dev/null | tr -d ' ')
        _own=0
        [ -z "$_cpp" ] || [ "$_cpp" = "1" ] && _own=1
        if [ "$_own" = "0" ]; then
          _ppcmd=$(ps -o command= -p "$_cpp" 2>/dev/null)
          case "$_ppcmd" in *claude-mem*|*worker-service*|*mcp-server*) _own=1 ;; esac
        fi
        [ "$_own" = "1" ] || continue
        kill -TERM "$_cp" 2>/dev/null
        if [ "$_own" = "1" ] && [ -n "$_cpp" ] && [ "$_cpp" != "1" ]; then
          kill -TERM "$_cpp" 2>/dev/null
        fi
      done
      sleep 1
      for _cp in $(pgrep -f "chroma-mcp --client-type persistent" 2>/dev/null); do
        _cpp=$(ps -o ppid= -p "$_cp" 2>/dev/null | tr -d ' ')
        _own=0
        [ -z "$_cpp" ] || [ "$_cpp" = "1" ] && _own=1
        if [ "$_own" = "0" ]; then
          _ppcmd=$(ps -o command= -p "$_cpp" 2>/dev/null)
          case "$_ppcmd" in *claude-mem*|*worker-service*|*mcp-server*) _own=1 ;; esac
        fi
        [ "$_own" = "1" ] && kill -KILL "$_cp" 2>/dev/null
      done
      echo "[sync] [$(ts)] cleared claude-mem-owned chroma processes before worker respawn" >> "$LOG"
    fi

    # Verify worker respawns after restart (port cached above, pre-kill).
    # Short probe window only — respawn can take ~10s+ (observed), and the
    # supervisor/lazy-spawn mechanism is the real safety net either way.
    sleep 2
    _respawned=0
    for _i in $(seq 1 3); do
      _hresp=$(curl -s -m 2 "http://127.0.0.1:${_wport}/health" 2>/dev/null)
      if [ -n "$_hresp" ]; then
        _respawned=1
        break
      fi
      sleep 1
    done
    if [ "$_respawned" = "1" ]; then
      echo "[sync] [$(ts)] worker respawn confirmed (attempt $_i)" >> "$LOG"
    else
      echo "[sync] [$(ts)] worker respawn pending (port $_wport) — supervisor/lazy-spawn will bring it up on next use" >> "$LOG"
    fi

    echo "[sync] [$(ts)] worker (pid=$wpid) terminated to reload (http=$_code); next tool call respawns" >> "$LOG"
  fi   # end of skip_kill conditional
else
  echo "[sync] [$(ts)] no change (BASE_URL=$BASE_URL http=$_code, probed[$_probed])" >> "$LOG"
fi

# ---- Version self-check (non-blocking) ----
_version_file="$HOME/.claude/hooks/.claude-mem-gateway-sync.version"
if [ -f "$_version_file" ]; then
  _local_ver=$(cat "$_version_file" 2>/dev/null)
  # Cache check result for 24h
  _cache_file="$MEM_DIR/.version-check-cache"
  _check_needed=1
  if [ -f "$_cache_file" ]; then
    _cache_age=$(( $(date +%s) - $(stat $_stat_fmt "$_cache_file" 2>/dev/null || echo 0) ))
    [ "$_cache_age" -lt 86400 ] 2>/dev/null && _check_needed=0
  fi
  if [ "$_check_needed" = "1" ]; then
    _remote_ver=$(curl -s -m 3 "https://api.github.com/repos/articultur/claude-mem-gateway-sync/releases/latest" 2>/dev/null | python3 -c "import json,sys;print(json.load(sys.stdin).get('tag_name',''))" 2>/dev/null)
    if [ -n "$_remote_ver" ] && [ "$_remote_ver" != "$_local_ver" ]; then
      echo "[sync] [$(ts)] UPDATE: local=$_local_ver remote=$_remote_ver — run 'git pull && bash tools/install.sh --force' to upgrade" >> "$LOG"
    fi
    touch "$_cache_file" 2>/dev/null
  fi
fi

exit 0