#!/usr/bin/env bash
#
#  kb-agent-wait-state.sh
#  DoubleNode Dev-Team Infrastructure (AITeamForge)
#
# Launcher for kanban-hooks/agent-wait-state.py, which records whether the agent
# in this tmux pane is working, waiting, idle or stopped (XACA-2156, DR-003).
#
# WHY A LAUNCHER: `aiteamforge upgrade` only adds hooks to an existing
# settings.json when the command is a bare {{AITEAMFORGE_DIR}}/scripts/<name>
# path (_xaca1753_refresh_settings_hooks). `python3 .../agent-wait-state.py`
# would reach fresh installs and never an upgraded Mac.
#
# CONTRACT (runs inside every Claude session): ALWAYS exits 0 and prints nothing
# on stdout. Exit 2 from a hook would block the user's prompt or tool call. Like
# kb-where-refresh.sh, it reports a missing implementation on stderr only.

trap 'exit 0' EXIT

[ -n "${TMUX:-}" ] && [ -n "${TMUX_PANE:-}" ] || exit 0

_SELF="${BASH_SOURCE[0]:-$0}"
_SELF="$(readlink -f "$_SELF" 2>/dev/null || printf '%s' "$_SELF")"
_LIB="${_SELF%/*}/aitf-root.sh"
if [ ! -f "$_LIB" ]; then
    echo "kb-agent-wait-state: cannot record agent state: $_LIB missing" >&2
    exit 0
fi
. "$_LIB"
aitf_init "$_SELF"
if ! aitf_locate kanban-hooks/agent-wait-state.py; then
    echo "kb-agent-wait-state: cannot record agent state: agent-wait-state.py not found (looked in $AITF_LOOKED)" >&2
    exit 0
fi

PY="$(command -v python3 2>/dev/null || true)"
"${PY:-/usr/bin/python3}" "$AITF_FOUND" >/dev/null 2>&1

exit 0
