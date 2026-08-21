# Known Issues & Upstream Bug Tracking

This document tracks known issues in the upstream claude-mem plugin source code
that are **outside the scope of this gateway-sync project**. These bugs exist in
the claude-mem worker/plugin itself and require upstream fixes.

---

## Active Issues

### #646 — Bun stdin crash on Linux
- **Severity**: High
- **Platform**: Linux only
- **Symptom**: Worker crashes with Bun runtime error on stdin read under certain Linux kernel versions
- **Workaround**: Use `--node` flag when starting the worker to bypass Bun
- **Status**: Reported upstream, awaiting fix

### #623 — Crash-recovery loop
- **Severity**: Medium
- **Symptom**: Worker crashes on startup, supervisor respawns it, immediate crash → infinite loop
- **Impact**: Log spam + CPU cycles; no data loss (extraction never starts)
- **Trigger**: Corrupted `chroma_data/` or incompatible ChromaDB version
- **Workaround**: Delete `~/.claude-mem/chroma_data/` to force clean Chroma start
- **Status**: Reported upstream

### #617 — Observer health false-positive
- **Severity**: Low
- **Symptom**: `consecutiveFailures` counter increments even when worker is healthy,
  due to a race condition in the observer's health check timing
- **Impact**: False alerts; no functional impact
- **Workaround**: Check `claude-mem.db` observation timestamps for ground truth

### #602 — 180s idle timeout hardcoded
- **Severity**: Medium
- **Symptom**: Worker terminates after 180 seconds of inactivity, requiring
  a cold start on the next tool call
- **Impact**: ~500ms-2s latency spike on first extraction after idle period
- **Workaround**: None (configurable timeout requires upstream change)
- **Note**: This is a deliberate design choice, not a bug per se — but the hardcoded
  value is not suitable for all environments

### #595 — ChromaDB multi-writer corruption
- **Severity**: High
- **Symptom**: Multiple Claude Code windows each spawning independent chroma-mcp
  processes, all writing to the same `chroma_data/` directory → persistence layer corruption
- **Impact**: Lost or garbled vector embeddings; requires database rebuild
- **Mitigation**: The gateway-sync v3 hook now pre-cleans orphaned chroma processes
  before worker restart, reducing but not eliminating the risk
- **Root cause**: Upstream design — no process-level coordination for chroma data directory
- **Workaround**: Never run multiple Claude Code sessions simultaneously with
  chroma enabled, or configure separate `chroma_data/` directories per session

### #587 — Model name validation too strict
- **Severity**: Low
- **Symptom**: Some gateway proxy model names (e.g., `antchat/DeepSeek-V4-Pro[1m]`)
  fail the worker's internal model name validation regex
- **Impact**: Worker starts but refuses to make API calls
- **Workaround**: Set `CLAUDE_MEM_MODEL` to a simpler name in settings.json

### #578 — SQLite WAL checkpoint stall
- **Severity**: Low
- **Symptom**: Under heavy extraction load (>10 sessions/day), the SQLite WAL
  file grows unbounded, never triggering a checkpoint
- **Impact**: Gradually increasing disk usage; query performance degrades
- **Workaround**: `sqlite3 ~/.claude-mem/claude-mem.db "PRAGMA wal_checkpoint(TRUNCATE);"`

### #565 — Pending message extraction stall
- **Severity**: Medium
- **Symptom**: `pending_messages` table accumulates entries with status `queued`,
  but worker never processes them
- **Impact**: Gaps in observation history; old messages are eventually purged
- **Trigger**: Unclear — possibly related to worker crash during extraction
- **Workaround**: Restart the worker (`kill $(cat ~/.claude-mem/worker.pid)`)

### #552 — Cross-session conversation ID collision
- **Severity**: Low
- **Symptom**: When two Claude Code sessions share the same conversation ID
  (rare, but possible with gateway proxy session reuse), observations from
  one session appear in the other's timeline
- **Impact**: Minor timeline pollution; no data loss
- **Workaround**: This gateway-sync project's session-aware ps fallback
  (Source 1.5) mitigates by preferring the session whose BASE_URL matches
  the existing .env

### #544 — Memory exhaustion on large conversations
- **Severity**: Medium
- **Symptom**: Worker OOM-killed when extracting from conversations with
  very large context windows (>500K tokens)
- **Impact**: Lost extraction for that session; worker restarts cleanly
- **Workaround**: Configure memory limits at the OS level or use
  `CLAUDE_MEM_EXTRACTION_MAX_TOKENS` to cap per-extraction token usage

---

## Reporting New Issues

When reporting upstream claude-mem bugs, include:
1. claude-mem version (`~/.claude/plugins/cache/thedotmack/claude-mem/<version>/`)
2. Claude Code version
3. Gateway proxy type and version (if applicable)
4. Worker logs: `~/.claude-mem/logs/`
5. Database state: `sqlite3 ~/.claude-mem/claude-mem.db ".schema"`
6. Steps to reproduce
7. Whether the gateway-sync hooks are installed and their log output

Upstream issue tracker: https://github.com/thedotmack/claude-mem/issues

---

## Gateway-Sync Project Scope

This project addresses **environment synchronization** (config drift between
gateway and claude-mem), not plugin internals. Bugs in the claude-mem worker,
observer, supervisor, or chroma integration are upstream concerns.

**What we fix**:
- Silent observation failures caused by stale `.env` configuration
- Missing `node_modules` in engine-cached plugin mirrors
- Worker restart coordination and orphan process cleanup
- Configuration discovery across multiple gateway proxy types

**What we don't fix (upstream)**:
- Worker crash bugs (Bun runtime, OOM)
- ChromaDB multi-writer design issues
- SQLite WAL management
- Hardcoded timeout values
- Model name validation