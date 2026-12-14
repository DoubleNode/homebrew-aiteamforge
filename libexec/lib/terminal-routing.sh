#!/bin/bash
# terminal-routing.sh
# DoubleNode Dev-Team Infrastructure (AITeamForge)
#
# XACA-1865-009: can the release orchestrator actually route work on this
# machine's boards?
#
# WHY THIS EXISTS: the orchestrator (XACA-1542/1543) only dispatches to a
# terminal whose board.terminals.<t>.roles is a non-empty list, and coordinator
# mode needs a terminal that is never routed to (coordinatorOnly:true, or empty
# roles). Boards created before XACA-1865 had no roles at all, so consumer teams
# had zero worker seats and nobody noticed until an orchestrated release stalled
# (fleet audit 2026-11-17). `aiteamforge upgrade` back-fills defaults
# (update_terminal_role_defaults) but leaves any board with a partial map alone,
# and a template with no AGENT_ROLES_* keys (command) seeds nothing, so the
# doctor has to say so.
#
# ONE IMPLEMENTATION: the verdicts come from terminal_roles.py `check --json`
# (team_warnings: no-dispatchable / no-coordinator), the same module that seeds
# and back-fills. This file only renders its JSON as doctor rows.
#
# CALLERS: bin/aiteamforge-doctor.sh and libexec/commands/aiteamforge-doctor.sh
# (`--check terminal-routing`). TWO doctors on purpose (XACA-0807: both are
# live, reached by different entrypoints); both render THIS module's output so
# they cannot drift, the same discipline as vault-readiness.sh.
#
# OUTPUT CONTRACT: aitf_terminal_routing_report prints TSV rows
#   <pass|warn|fail|info>\t<message>\t<detail>
# Messages carry team NAMES only, never board contents. Everything that stops
# the check from running (no terminal_roles.py yet, no python3, an unreadable
# registry) is a WARN, never a FAIL and never a silent PASS: a pre-XACA-1865
# tap simply has not shipped the module yet.
#
# STRICTNESS: callers run `set -eo pipefail`. Every function returns 0
# explicitly. bash 3.2 safe.

# Function definitions only (no top-level side effects), so sourcing it twice
# is harmless and it needs no include guard.

# aitf_terminal_roles_script <candidate>... -> first existing file on stdout
# (empty when none). Always returns 0.
aitf_terminal_roles_script() {
  local _c
  for _c in "$@"; do
    if [ -n "$_c" ] && [ -f "$_c" ]; then
      printf '%s\n' "$_c"
      return 0
    fi
  done
  return 0
}

# aitf_terminal_routing_report <terminal_roles.py path or ""> <team-paths.json>
aitf_terminal_routing_report() {
  local roles_py="$1"
  local reg="$2"
  local tab
  tab="$(printf '\t')"

  if [ -z "$roles_py" ] || [ ! -f "$roles_py" ]; then
    printf 'warn%sterminal_roles.py not installed yet — terminal routing not checked (it will arrive with the next aiteamforge upgrade)%sExpected: <working_dir>/kanban-hooks/terminal_roles.py (XACA-1865)\n' "$tab" "$tab"
    return 0
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    printf 'warn%spython3 not available — terminal routing not checked%sXACA-1865\n' "$tab" "$tab"
    return 0
  fi
  if [ ! -f "$reg" ]; then
    printf 'info%sNo team registry (%s) — no boards to check for terminal routing%s\n' "$tab" "$reg" "$tab"
    return 0
  fi

  local json="" rc=0
  json="$(python3 "$roles_py" check --team-paths "$reg" --json 2>/dev/null)" || rc=$?
  # rc 1 = at least one unreadable board (still reported per board in the JSON);
  # anything else non-zero, or no JSON, means the check itself did not run.
  if { [ "$rc" -ne 0 ] && [ "$rc" -ne 1 ]; } || [ -z "$json" ]; then
    printf 'warn%sCould not check terminal routing (terminal_roles.py check rc=%s)%sRun: python3 %s check --team-paths %s\n' \
      "$tab" "$rc" "$tab" "$roles_py" "$reg"
    return 0
  fi

  local rows="" prc=0
  rows="$(printf '%s' "$json" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    boards = data["boards"]
    assert isinstance(boards, list)
except Exception:
    sys.exit(3)
ok = 0
out = []
KNOWN = ("no-dispatchable", "no-coordinator")
for b in boards:
    if not isinstance(b, dict):
        out.append(("warn", "Malformed board entry in terminal_roles.py check output — terminal routing not checked for it",
                    "Re-run: aiteamforge upgrade (terminal_roles.py and this doctor may be out of step)"))
        continue
    team = str(b.get("team") or "?").replace("\t", " ").replace("\n", " ")
    if "error" in b:
        out.append(("warn", "Team \x27%s\x27: board unreadable — terminal routing not checked" % team,
                    "Inspect the board JSON (kb-* commands refuse to write an unparseable board)"))
        continue
    w = b.get("warnings")
    if w is None:
        w = []
    elif not isinstance(w, list):
        w = [w]  # any non-list, falsy ones included, is reported, never read as healthy
    if "no-dispatchable" in w:
        out.append(("warn", "Team \x27%s\x27 has no dispatchable terminal — the release orchestrator has no worker seats" % team,
                    "Fix: kb-terminals set <terminal> --roles code --team %s  (or run: aiteamforge upgrade, which back-fills role-less boards)" % team))
    if "no-coordinator" in w:
        out.append(("warn", "Team \x27%s\x27 has no coordinator-capable terminal (none is coordinatorOnly or role-less)" % team,
                    "Fix: kb-terminals set <terminal> --coordinator-only --team %s" % team))
    unknown = sorted(set((c if isinstance(c, str) and c else repr(c)) for c in w) - set(KNOWN))
    if unknown:
        out.append(("warn", "Team \x27%s\x27 has unrecognised terminal routing warning(s): %s" % (team, ", ".join(unknown).replace("\t", " ").replace("\n", " ")),
                    "Re-run: aiteamforge upgrade (terminal_roles.py is newer than this doctor), then: python3 terminal_roles.py check"))
    if not w:
        ok += 1
if not boards:
    out.append(("info", "No registered team boards to check for terminal routing", ""))
elif ok == len(boards):
    out.append(("pass", "Terminal routing configured on all %d board(s) (dispatchable + coordinator-capable terminals)" % ok, ""))
for r in out:
    print("\t".join(r))
')" || prc=$?
  if [ "$prc" -ne 0 ]; then
    printf 'warn%sCould not parse terminal_roles.py check output%sXACA-1865\n' "$tab" "$tab"
    return 0
  fi
  if [ -n "$rows" ]; then
    printf '%s\n' "$rows"
  fi
  return 0
}
