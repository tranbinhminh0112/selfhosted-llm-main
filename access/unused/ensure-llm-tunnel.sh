#!/usr/bin/env bash
#
# ensure-llm-tunnel.sh - idempotently guarantee the SSM tunnel is up.
# Invoked from the SessionStart hook of Claude Code and Codex.
#
# Contract: exit 0 fast, ALWAYS. A non-zero exit or a hang here degrades or
# blocks session start (see anthropics/claude-code#43123: background processes
# in SessionStart block the session unless fully detached).
#
set -uo pipefail

PORT="${LLM_LOCAL_PORT:-8000}"
TUNNEL_BIN="${LLM_TUNNEL_BIN:-$HOME/bin/llm-tunnel}"
LOG="${LLM_TUNNEL_LOG:-$HOME/.cache/llm-tunnel.log}"
READY_TIMEOUT="${LLM_READY_TIMEOUT:-12}"

ready() { curl -sf -m 2 -o /dev/null "http://localhost:${PORT}/health" 2>/dev/null; }

# Already serving -> nothing to do. This is the common case on resume/clear.
ready && exit 0

# A process may be holding the port without serving yet (mid-connect). Don't
# stack a second tunnel on top of it; just wait for it.
if pgrep -f "llm-tunnel" >/dev/null 2>&1; then
  for _ in $(seq 1 "$READY_TIMEOUT"); do ready && exit 0; sleep 1; done
  exit 0
fi

[[ -x "$TUNNEL_BIN" ]] || { echo "ensure-llm-tunnel: $TUNNEL_BIN not executable" >&2; exit 0; }

mkdir -p "$(dirname "$LOG")"
# Full detachment: new session, no controlling tty, no inherited stdio.
setsid nohup "$TUNNEL_BIN" </dev/null >>"$LOG" 2>&1 &
disown 2>/dev/null || true

# Wait briefly so the first prompt does not race the tunnel. Bounded, so a
# broken cert never stalls session start beyond READY_TIMEOUT.
for _ in $(seq 1 "$READY_TIMEOUT"); do ready && exit 0; sleep 1; done

echo "ensure-llm-tunnel: tunnel not ready after ${READY_TIMEOUT}s; see $LOG" >&2
exit 0
