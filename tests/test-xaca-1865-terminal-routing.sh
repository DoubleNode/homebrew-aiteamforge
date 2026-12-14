#!/bin/bash
# test-xaca-1865-terminal-routing.sh  (XACA-1865-007 / -008 / -009, tap side)
#
# Boards created before XACA-1865 had no board.terminals.<t>.roles, so the
# release orchestrator had no worker seats on any consumer team. The tap side:
#   007 install-kanban.sh populate_board_terminals MERGES persona fields into an
#       "Unknown"/"" developer entry (it used to REPLACE the entry, dropping
#       roles/coordinatorOnly), then seeds roles via terminal_roles.py seed.
#   008 aiteamforge-upgrade.sh update_terminal_role_defaults back-fills role-less
#       boards via terminal_roles.py backfill --team-paths (fail-soft, DRY_RUN).
#   009 both doctors: check_terminal_routing (libexec/lib/terminal-routing.sh)
#       WARNs per board with no dispatchable / no coordinator-capable terminal.
#
#   I1  "Unknown" developer entry: persona refreshed, roles/coordinatorOnly/agent kept
#   I2  fresh board: terminals registered AND roles seeded from the template
#   I3  terminal_roles.py absent: fail-soft under set -euo pipefail, board registered
#   I4  CONTROL: I1 against the PRISTINE (pre-1865) installer -> roles DROPPED
#   U1  upgrade: role-less board seeded; partial + fully-set boards byte-identical
#   U2  upgrade DRY_RUN: every board byte-identical, "would seed" reported
#   U3  upgrade: terminal_roles.py absent everywhere -> warning, rc 0, nothing written
#   U4  upgrade: Cellar copy absent -> falls back to the working-dir copy
#   U5  upgrade: an unreadable board -> warning, other boards still seeded, garbage untouched
#   U6  upgrade: second run is a no-op (byte-identical)
#   U7  upgrade wiring: called after update_kanban_hooks AND update_mandatory_teams
#   D1  both doctors: WARN rows name role-less teams, no board contents leak, no FAIL
#   D2  both doctors: all boards fine -> one PASS row
#   D3  both doctors: every terminal routed -> "no coordinator-capable" WARN
#   D4  both doctors: terminal_roles.py absent -> WARN "next aiteamforge upgrade", no FAIL
#   D5  doctor wiring: in the default (all) run, next to check_board_resolution /
#       check_mandatory_teams, and a --check terminal-routing component; the bin
#       doctor's routing source block does not split the XACA-1624-003 block (025)
#   D6  both doctors: unknown warning code / non-list (incl. falsy {}) warnings / non-dict board
#       entry -> one WARN row each, never silently dropped, no PASS row
#   M1-M4 in-suite MUTATION SENTINELS: the I1 / U2 / D3 / D6 assertions go RED on
#       a mutant (merge reverted to replace; --dry-run dropped; no-coordinator row
#       dropped; unknown-code row dropped) - proves those rows discriminate.
#
# PREREQUISITES (until the next release sync ships them into this tap):
#   XACA1865_TERMINAL_ROLES  terminal_roles.py (default share/kanban-hooks/terminal_roles.py)
#   XACA1865_TEAMS_DIR       team templates WITH AGENT_ROLES_* keys (default share/teams)
# Neither found -> exit 2 "cannot run". Never a vacuous pass.
#
# Mutation seams (unset in CI):
#   XACA1865_INSTALLER / XACA1865_UPGRADE / XACA1865_LIB  run against a mutated
#   install-kanban.sh / aiteamforge-upgrade.sh / lib/terminal-routing.sh
#
# Sandboxed: HOME, AITEAMFORGE_DIR, AITEAMFORGE_HOME, TMPDIR all live under
# TEST_TMP_DIR. Never touches the real $HOME or any real board.
# Bash 3.2 compatible.

# shellcheck disable=SC2034  # variables are read by sourced/extracted functions
# shellcheck disable=SC2030,SC2031  # HOME/AITEAMFORGE_DIR are exported inside $(...) sandboxes ON PURPOSE
# shellcheck disable=SC2329  # print_* stubs are called by the extracted upgrade function
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALLER="${XACA1865_INSTALLER:-$TAP_ROOT/libexec/installers/install-kanban.sh}"
UPGRADE_SH="${XACA1865_UPGRADE:-$TAP_ROOT/libexec/commands/aiteamforge-upgrade.sh}"
ROUTING_LIB="${XACA1865_LIB:-$TAP_ROOT/libexec/lib/terminal-routing.sh}"
ROLES_PY_SRC="${XACA1865_TERMINAL_ROLES:-$TAP_ROOT/share/kanban-hooks/terminal_roles.py}"
TEAMS_SRC="${XACA1865_TEAMS_DIR:-$TAP_ROOT/share/teams}"

unset GIT_DIR GIT_WORK_TREE TMUX AITEAMFORGE_CONFIG
export GIT_CONFIG_GLOBAL=/dev/null

for _need in "$INSTALLER" "$UPGRADE_SH" "$ROUTING_LIB"; do
    [ -f "$_need" ] || { echo "FATAL: required file not found: $_need" >&2; exit 1; }
done
command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "FATAL: python3 required" >&2; exit 1; }
if [ ! -f "$ROLES_PY_SRC" ]; then
    echo "CANNOT RUN: terminal_roles.py not found at $ROLES_PY_SRC (set XACA1865_TERMINAL_ROLES until the release sync ships it)" >&2
    exit 2
fi
if ! grep -l '^AGENT_COORDINATOR=' "$TEAMS_SRC"/*.conf >/dev/null 2>&1; then
    echo "CANNOT RUN: no team template under $TEAMS_SRC carries AGENT_COORDINATOR/AGENT_ROLES_* keys (set XACA1865_TEAMS_DIR)" >&2
    exit 2
fi

if ! type -t test_start >/dev/null 2>&1; then
    _PASS_COUNT=0
    _FAIL_COUNT=0
    _SKIP_COUNT=0
    _CURRENT_TEST=""
    test_start() { _CURRENT_TEST="$1"; echo "  >> $1"; }
    test_pass()  { _PASS_COUNT=$((_PASS_COUNT + 1)); echo "     PASS: $_CURRENT_TEST"; }
    test_fail()  { _FAIL_COUNT=$((_FAIL_COUNT + 1)); echo "     FAIL: $_CURRENT_TEST - $1" >&2; }
fi
: "${_SKIP_COUNT:=0}"
test_skip_loud() { _SKIP_COUNT=$((_SKIP_COUNT + 1)); echo "     SKIPPED (LOUD): $_CURRENT_TEST - $1"; }

if [ -z "${TEST_TMP_DIR:-}" ] || [ ! -d "${TEST_TMP_DIR:-}" ]; then
    TEST_TMP_DIR="$(mktemp -d -t xaca1865-routing.XXXXXX)"
    _OWN_TMP=true
else
    _OWN_TMP=false
fi
cleanup() {
    if [ "${_OWN_TMP:-false}" = true ] && [ -n "${TEST_TMP_DIR:-}" ] && [ -d "${TEST_TMP_DIR:-}" ]; then
        find "$TEST_TMP_DIR" -depth -delete 2>/dev/null || true
    fi
}
trap cleanup EXIT

_REAL_HOME="${HOME:-}"
export TMPDIR="$TEST_TMP_DIR/tmp"
mkdir -p "$TMPDIR"
export USER="${USER:-xaca1865}"

# A marker that must never appear in doctor output (board contents stay private).
LEAK="XACA1865-LEAK-MARKER"

_extract_fn() {
    awk -v fn="$2" '
      $0 ~ ("^" fn "\\(\\) \\{") { capture=1 }
      capture { print }
      capture && /^}$/ { exit }
    ' "$1"
}

# agents <team> -> TEAM_AGENTS one per line, from the template under test
agents() {
    ( unset TEAM_AGENTS; # shellcheck source=/dev/null
      source "$TEAMS_SRC/$1.conf" >/dev/null 2>&1; for a in "${TEAM_AGENTS[@]}"; do printf '%s\n' "$a"; done )
}
coordinator_of() {
    ( unset AGENT_COORDINATOR; # shellcheck source=/dev/null
      source "$TEAMS_SRC/$1.conf" >/dev/null 2>&1; printf '%s' "${AGENT_COORDINATOR:-}" )
}

# mk_board <file> <team> <mode>
#   roleless  every template terminal, no routing keys
#   partial   first non-coordinator terminal has roles:[code], the rest none
#   full      coordinator coordinatorOnly:true roles:[]; the rest roles:[code]
#   allroles  every terminal roles:[code] (no coordinator-capable seat)
#   garbage   not JSON
mk_board() {
    local file="$1" team="$2" mode="$3"
    mkdir -p "$(dirname "$file")"
    if [ "$mode" = garbage ]; then
        printf '{"team": "%s", "terminals": {not json\n' "$team" > "$file"
        return 0
    fi
    agents "$team" | python3 -c '
import json, sys
team, mode, coord, leak = sys.argv[1:5]
names = [l.strip() for l in sys.stdin if l.strip()]
terms = {}
first = True
for n in names:
    e = {"developer": n.title() + " " + leak, "avatar": n, "role": "Team Agent", "color": "operations"}
    if mode == "partial" and n != coord and first:
        e["roles"] = ["code"]; first = False
    elif mode == "full":
        if n == coord:
            e["coordinatorOnly"] = True; e["roles"] = []
        else:
            e["roles"] = ["code"]
    elif mode == "allroles":
        e["roles"] = ["code"]
    terms[n] = e
print(json.dumps({"team": team, "teamName": team.upper(), "terminals": terms, "backlog": []}, indent=2))
' "$team" "$mode" "$(coordinator_of "$team")" "$LEAK" > "$file"
}

_sb_n=0
# new_sandbox: SB with home, framework (share/teams + share/kanban-hooks + libexec
# symlink), working dir. Sets REG (team-paths.json path).
new_sandbox() {
    _sb_n=$((_sb_n + 1))
    SB="$TEST_TMP_DIR/sb$_sb_n"
    mkdir -p "$SB/home/.aiteamforge" "$SB/work/kanban-hooks" "$SB/fw/share/teams" "$SB/fw/share/kanban-hooks" "$SB/boards"
    cp "$TEAMS_SRC"/*.conf "$SB/fw/share/teams/"
    cp "$ROLES_PY_SRC" "$SB/fw/share/kanban-hooks/terminal_roles.py"
    ln -s "$TAP_ROOT/libexec" "$SB/fw/libexec"
    REG="$SB/home/.aiteamforge/team-paths.json"
    return 0
}
# register <team>...: team-paths.json with kanban_dir = $SB/boards/<team>
register() {
    python3 -c '
import json, sys
sb = sys.argv[1]
print(json.dumps({"teams": {t: {"kanban_dir": "%s/boards/%s" % (sb, t), "working_dir": "%s/w/%s" % (sb, t)} for t in sys.argv[2:]}}, indent=2))
' "$SB" "$@" > "$REG"
}
board() { printf '%s/boards/%s/%s-board.json' "$SB" "$1" "$1"; }
sum_of() { cksum < "$1" | awk '{print $1 $2}'; }

# ===========================================================================
# I - install-kanban.sh populate_board_terminals
# ===========================================================================
# run_populate <installer> <team> <board>: output -> $POUT, rc -> $PRC
run_populate() {
    local inst="$1" team="$2" bf="$3"
    POUT="$(
        export HOME="$SB/home" AITEAMFORGE_DIR="$SB/work" INSTALL_ROOT="$SB/fw"
        # shellcheck source=/dev/null
        source "$inst" >/dev/null 2>&1 || { echo "::source-failed"; exit 0; }
        set -euo pipefail
        populate_board_terminals "$team" "$bf" 2>&1
        echo "::rc=$?"
    )"
    PRC="${POUT##*::rc=}"
    case "$POUT" in *"::rc="*) POUT="${POUT%::rc=*}" ;; *) PRC="aborted" ;; esac
}

# assert_i1 <installer>: 0 when the merge kept routing keys on an "Unknown" entry
I1_WHY=""
assert_i1() {
    local inst="$1" bf
    new_sandbox
    bf="$SB/boards/academy/academy-board.json"
    mkdir -p "$(dirname "$bf")"
    cat > "$bf" <<'EOF'
{"team": "academy", "terminals": {
  "engineering": {"developer": "Unknown", "avatar": "engineering", "role": "x", "color": "operations",
                  "roles": ["test"], "coordinatorOnly": false, "agent": "reno", "customKey": 7},
  "chancellor":  {"developer": "Nahla Ake", "avatar": "chancellor", "role": "Chancellor", "color": "command",
                  "coordinatorOnly": true, "roles": []}
}}
EOF
    run_populate "$inst" academy "$bf"
    local eng
    eng="$(jq -c '.terminals.engineering' "$bf" 2>/dev/null)"
    if [ "$PRC" != "0" ]; then I1_WHY="rc=$PRC out=$POUT"; return 1; fi
    if [ "$(jq -r '.terminals.engineering.developer' "$bf")" = "Unknown" ]; then I1_WHY="developer not refreshed: $eng"; return 1; fi
    if [ "$(jq -c '.terminals.engineering.roles' "$bf")" != '["test"]' ]; then I1_WHY="roles dropped/changed: $eng"; return 1; fi
    if [ "$(jq -c '.terminals.engineering.coordinatorOnly' "$bf")" != 'false' ]; then I1_WHY="coordinatorOnly dropped: $eng"; return 1; fi
    if [ "$(jq -r '.terminals.engineering.agent' "$bf")" != 'reno' ] || [ "$(jq -r '.terminals.engineering.customKey' "$bf")" != '7' ]; then
        I1_WHY="other keys dropped: $eng"; return 1; fi
    if [ "$(jq -r '.terminals.chancellor.developer' "$bf")" != 'Nahla Ake' ]; then I1_WHY="named developer overwritten"; return 1; fi
    # Configured board (roles keys present) -> terminal_roles.py must NOT have seeded the others
    if [ "$(jq -r '.terminals.training | has("roles")' "$bf")" != "false" ]; then I1_WHY="configured board was seeded"; return 1; fi
    return 0
}

test_start "I1: \"Unknown\" developer entry - persona refreshed, roles/coordinatorOnly/agent/custom keys kept, configured board not seeded"
if assert_i1 "$INSTALLER"; then test_pass; else test_fail "$I1_WHY"; fi

test_start "I2: fresh board - terminals registered AND roles + coordinator seeded from the template"
new_sandbox
BF="$SB/boards/academy/academy-board.json"
mkdir -p "$(dirname "$BF")"
printf '{"team": "academy", "terminals": {}}\n' > "$BF"
run_populate "$INSTALLER" academy "$BF"
_coord="$(coordinator_of academy)"
_n_terms="$(jq '.terminals | length' "$BF")"
_want_terms="$(agents academy | grep -c .)"
_n_roles="$(jq '[.terminals[] | select((.roles // []) | length > 0)] | length' "$BF")"
_want_roles="$(grep -c '^AGENT_ROLES_' "$TEAMS_SRC/academy.conf")"
if [ "$PRC" != "0" ]; then
    test_fail "rc=$PRC out=$POUT"
elif [ "$_n_terms" != "$_want_terms" ]; then
    test_fail "terminals registered=$_n_terms want $_want_terms"
elif [ "$(jq -r --arg c "$_coord" '.terminals[$c].coordinatorOnly' "$BF")" != "true" ]; then
    test_fail "coordinator $_coord not seeded coordinatorOnly: $(jq -c .terminals "$BF")"
elif [ "$_n_roles" != "$_want_roles" ]; then
    test_fail "terminals with roles=$_n_roles want $_want_roles: $(jq -c .terminals "$BF")"
elif [[ "$POUT" != *"seeded academy"* ]]; then
    test_fail "seed line not reported: $POUT"
else
    test_pass
fi

test_start "I3: terminal_roles.py absent - fail-soft under set -euo pipefail (rc 0, warning, terminals registered, no roles)"
new_sandbox
find "$SB/fw/share/kanban-hooks" -name terminal_roles.py -delete
BF="$SB/boards/academy/academy-board.json"
mkdir -p "$(dirname "$BF")"
printf '{"team": "academy", "terminals": {}}\n' > "$BF"
run_populate "$INSTALLER" academy "$BF"
if [ "$PRC" != "0" ]; then
    test_fail "aborted/non-zero (rc=$PRC): $POUT"
elif [ "$(jq '.terminals | length' "$BF")" = "0" ]; then
    test_fail "terminals not registered"
elif [ "$(jq '[.terminals[] | select(has("roles") or has("coordinatorOnly"))] | length' "$BF")" != "0" ]; then
    test_fail "roles appeared without terminal_roles.py"
elif [[ "$POUT" != *"terminal_roles.py not found"* ]]; then
    test_fail "no warning: $POUT"
else
    test_pass
fi

# Pristine (pre-1865) installer for the CONTROL: newest tap commit of the file
# that lacks the XACA-1865 seed helper. Same lib layout so its sources resolve.
pristine_blob() {  # <relpath> <marker-that-must-be-absent> -> stdout / rc 1
    local rel="$1" marker="$2" sha
    command -v git >/dev/null 2>&1 || return 1
    for sha in $(git -C "$TAP_ROOT" rev-list -n 60 HEAD -- "$rel" 2>/dev/null); do
        if git -C "$TAP_ROOT" show "$sha:$rel" 2>/dev/null | grep -q '^populate_board_terminals() {' \
           && ! git -C "$TAP_ROOT" show "$sha:$rel" 2>/dev/null | grep -q "$marker"; then
            git -C "$TAP_ROOT" show "$sha:$rel" 2>/dev/null
            return 0
        fi
    done
    return 1
}
CTRL="$TEST_TMP_DIR/pristine"
mkdir -p "$CTRL/installers"
ln -s "$TAP_ROOT/libexec/lib" "$CTRL/lib"
CTRL_OK=true
{ pristine_blob libexec/installers/install-kanban.sh _seed_board_terminal_roles \
    > "$CTRL/installers/install-kanban.sh" && [ -s "$CTRL/installers/install-kanban.sh" ]; } || CTRL_OK=false

test_start "I4 CONTROL: I1's assertion FAILS on the pristine installer (roles DROPPED) - proves I1 discriminates"
if [ "$CTRL_OK" != true ]; then
    test_skip_loud "pristine pre-1865 install-kanban.sh not obtainable from tap git history; control NOT exercised"
elif assert_i1 "$CTRL/installers/install-kanban.sh"; then
    test_fail "pristine installer KEPT roles - I1 would be vacuous"
else
    echo "     CONTROL OK: pristine installer -> $I1_WHY"
    test_pass
fi

# ===========================================================================
# U - aiteamforge-upgrade.sh update_terminal_role_defaults
# ===========================================================================
# run_upgrade <upgrade.sh> [dry]: output -> $UOUT, rc -> $URC
run_upgrade() {
    local up="$1" dry="${2:-false}" src="$TEST_TMP_DIR/upd.$_sb_n.sh"
    _extract_fn "$up" update_terminal_role_defaults > "$src"
    if [ ! -s "$src" ]; then UOUT="::not-defined"; URC=99; return 0; fi
    if [ "$SB/home" = "$_REAL_HOME" ]; then echo "FATAL: sandbox escaped" >&2; exit 99; fi
    UOUT="$(
        exec 2>&1
        export HOME="$SB/home" AITEAMFORGE_DIR="$SB/work"
        FRAMEWORK_DIR="$SB/fw"
        WORKING_DIR="$SB/work"
        DRY_RUN="$dry"
        print_section() { :; }
        print_info() { echo "INFO: $*"; }
        print_success() { echo "OK: $*"; }
        print_warning() { echo "WARN: $*"; }
        set -eo pipefail
        # shellcheck source=/dev/null
        source "$src"
        update_terminal_role_defaults
        echo "::rc=$?"
    )"
    URC="${UOUT##*::rc=}"
    case "$UOUT" in *"::rc="*) UOUT="${UOUT%::rc=*}" ;; *) URC="aborted" ;; esac
}

# three_boards: academy role-less, dns partial, medical fully set (all registered)
three_boards() {
    new_sandbox
    mk_board "$(board academy)" academy roleless
    mk_board "$(board dns)" dns partial
    mk_board "$(board medical)" medical full
    register academy dns medical
    S_ACA="$(sum_of "$(board academy)")"
    S_DNS="$(sum_of "$(board dns)")"
    S_MED="$(sum_of "$(board medical)")"
}

test_start "U1: role-less board seeded; partial + fully-set boards byte-identical"
three_boards
run_upgrade "$UPGRADE_SH"
_aco="$(coordinator_of academy)"
if [ "$URC" != "0" ]; then
    test_fail "rc=$URC out=$UOUT"
elif [ "$(sum_of "$(board academy)")" = "$S_ACA" ]; then
    test_fail "role-less board NOT seeded: $UOUT"
elif [ "$(jq -r --arg c "$_aco" '.terminals[$c].coordinatorOnly' "$(board academy)")" != "true" ]; then
    test_fail "academy coordinator not seeded"
elif [ "$(sum_of "$(board dns)")" != "$S_DNS" ] || [ "$(sum_of "$(board medical)")" != "$S_MED" ]; then
    test_fail "partial or fully-set board was modified"
elif [[ "$UOUT" != *"OK: seeded academy:"* ]] || [[ "$UOUT" != *"skipped dns: already-configured"* ]]; then
    test_fail "per-board lines missing: $UOUT"
else
    test_pass
fi

# assert_u2 <upgrade.sh>: 0 when DRY_RUN wrote nothing and reported the plan
U2_WHY=""
assert_u2() {
    three_boards
    run_upgrade "$1" true
    if [ "$URC" != "0" ]; then U2_WHY="rc=$URC out=$UOUT"; return 1; fi
    if [ "$(sum_of "$(board academy)")" != "$S_ACA" ] || [ "$(sum_of "$(board dns)")" != "$S_DNS" ] \
       || [ "$(sum_of "$(board medical)")" != "$S_MED" ]; then U2_WHY="DRY_RUN modified a board"; return 1; fi
    if [[ "$UOUT" != *"Would: seed academy:"* ]]; then U2_WHY="no would-seed line: $UOUT"; return 1; fi
    return 0
}
test_start "U2: DRY_RUN=true - every board byte-identical, \"would seed\" reported"
if assert_u2 "$UPGRADE_SH"; then test_pass; else test_fail "$U2_WHY"; fi

test_start "U3: terminal_roles.py absent (Cellar AND working dir) - warning, rc 0 under set -eo pipefail, nothing written"
three_boards
find "$SB/fw/share/kanban-hooks" -name terminal_roles.py -delete
run_upgrade "$UPGRADE_SH"
if [ "$URC" != "0" ]; then
    test_fail "rc=$URC out=$UOUT"
elif [ "$(sum_of "$(board academy)")" != "$S_ACA" ]; then
    test_fail "board written without terminal_roles.py"
elif [[ "$UOUT" != *"WARN: terminal_roles.py not found"* ]]; then
    test_fail "no warning: $UOUT"
else
    test_pass
fi

test_start "U4: Cellar copy absent - falls back to the working-dir copy and seeds"
three_boards
mv "$SB/fw/share/kanban-hooks/terminal_roles.py" "$SB/work/kanban-hooks/terminal_roles.py"
run_upgrade "$UPGRADE_SH"
if [ "$URC" = "0" ] && [[ "$UOUT" == *"OK: seeded academy:"* ]] && [ "$(sum_of "$(board dns)")" = "$S_DNS" ]; then
    test_pass
else
    test_fail "rc=$URC out=$UOUT"
fi

test_start "U5: unreadable board - warning + rc 0, the role-less board still seeded, garbage byte-identical"
new_sandbox
mk_board "$(board academy)" academy roleless
mk_board "$(board dns)" dns garbage
register academy dns
S_ACA="$(sum_of "$(board academy)")"
S_GRB="$(sum_of "$(board dns)")"
run_upgrade "$UPGRADE_SH"
if [ "$URC" != "0" ]; then
    test_fail "rc=$URC out=$UOUT"
elif [ "$(sum_of "$(board dns)")" != "$S_GRB" ]; then
    test_fail "unreadable board was modified"
elif [ "$(sum_of "$(board academy)")" = "$S_ACA" ]; then
    test_fail "readable role-less board not seeded: $UOUT"
elif [[ "$UOUT" != *"WARN: error dns:"* ]] || [[ "$UOUT" != *"finished with errors"* ]]; then
    test_fail "error not surfaced as warning: $UOUT"
else
    test_pass
fi

test_start "U6: second run is a no-op (every board byte-identical)"
three_boards
run_upgrade "$UPGRADE_SH"
S_ACA2="$(sum_of "$(board academy)")"
run_upgrade "$UPGRADE_SH"
if [ "$URC" = "0" ] && [ "$(sum_of "$(board academy)")" = "$S_ACA2" ] && [[ "$UOUT" == *"skipped academy: already-configured"* ]]; then
    test_pass
else
    test_fail "rc=$URC out=$UOUT"
fi

test_start "U7: wiring - update_terminal_role_defaults called once at top level, after update_kanban_hooks and update_mandatory_teams"
_ln() { grep -n "^$1\$" "$UPGRADE_SH" | head -1 | cut -d: -f1; }
_l_hooks="$(_ln update_kanban_hooks)"; _l_mand="$(_ln update_mandatory_teams)"; _l_tr="$(_ln update_terminal_role_defaults)"
_n_tr="$(grep -c '^update_terminal_role_defaults$' "$UPGRADE_SH")"
if [ -n "$_l_tr" ] && [ -n "$_l_hooks" ] && [ -n "$_l_mand" ] && [ "$_n_tr" = "1" ] \
   && [ "$_l_tr" -gt "$_l_hooks" ] && [ "$_l_tr" -gt "$_l_mand" ]; then
    test_pass
else
    test_fail "hooks=$_l_hooks mandatory=$_l_mand terminal_roles=$_l_tr count=$_n_tr"
fi

# ===========================================================================
# D - both doctors, --check terminal-routing
# ===========================================================================
LIBEXEC_DOCTOR="$TAP_ROOT/libexec/commands/aiteamforge-doctor.sh"
BIN_DOCTOR="$TAP_ROOT/bin/aiteamforge-doctor.sh"
# run_doctor <libexec|bin>: output (colour-stripped) -> $DOUT, rc -> $DRC
run_doctor() {
    local which="$1" script
    if [ "$which" = bin ]; then script="$BIN_DOCTOR"; else script="$LIBEXEC_DOCTOR"; fi
    if [ "$SB/home" = "$_REAL_HOME" ]; then echo "FATAL: sandbox escaped" >&2; exit 99; fi
    DOUT="$(
        export HOME="$SB/home" AITEAMFORGE_DIR="$SB/work" AITEAMFORGE_HOME="$SB/fw"
        unset AITEAMFORGE_CONFIG
        bash "$script" --check terminal-routing 2>&1
    )"
    DRC=$?
    DOUT="$(printf '%s' "$DOUT" | sed 's/\x1b\[[0-9;]*m//g')"
}
failed_count() { printf '%s\n' "$DOUT" | sed -n 's/^Failed: *\([0-9][0-9]*\).*/\1/p' | head -1; }
warn_count()   { printf '%s\n' "$DOUT" | sed -n 's/^Warnings: *\([0-9][0-9]*\).*/\1/p' | head -1; }

# The doctors source the lib from AITEAMFORGE_HOME/libexec (bin) or their own
# LIBEXEC_DIR (libexec). For the lib mutation seam, the sandbox framework gets a
# private libexec copy carrying the mutant lib (bin doctor only; see M3).
use_lib() {  # <lib file>: give $SB/fw a private libexec whose lib/terminal-routing.sh is <lib file>
    find "$SB/fw" -maxdepth 1 -name libexec -type l -delete
    mkdir -p "$SB/fw/libexec"
    cp -R "$TAP_ROOT/libexec/lib" "$SB/fw/libexec/lib"
    cp "$1" "$SB/fw/libexec/lib/terminal-routing.sh"
}
[ "$ROUTING_LIB" != "$TAP_ROOT/libexec/lib/terminal-routing.sh" ] && echo "  (XACA1865_LIB seam active: bin doctor runs against $ROUTING_LIB)"
d_setup() { new_sandbox; [ "$ROUTING_LIB" = "$TAP_ROOT/libexec/lib/terminal-routing.sh" ] || use_lib "$ROUTING_LIB"; }

for _doc in libexec bin; do
    test_start "D1[$_doc]: WARN rows name the role-less teams only, no board contents, no FAIL"
    d_setup
    mk_board "$(board academy)" academy roleless
    mk_board "$(board command)" command roleless
    mk_board "$(board dns)" dns partial
    mk_board "$(board medical)" medical full
    register academy command dns medical
    run_doctor "$_doc"
    if [[ "$DOUT" != *"Team 'academy' has no dispatchable terminal"* ]] || [[ "$DOUT" != *"Team 'command' has no dispatchable terminal"* ]]; then
        test_fail "missing WARN rows: $DOUT"
    elif [[ "$DOUT" == *"Team 'dns'"* ]] || [[ "$DOUT" == *"Team 'medical'"* ]]; then
        test_fail "healthy team warned: $DOUT"
    elif [[ "$DOUT" == *"$LEAK"* ]]; then
        test_fail "board contents leaked into doctor output"
    elif [[ "$DOUT" != *"kb-terminals set <terminal> --roles code --team academy"* ]]; then
        test_fail "fix hint missing: $DOUT"
    elif [ "$(failed_count)" != "0" ] || [ "$(warn_count)" != "2" ]; then
        test_fail "want Failed 0 / Warnings 2, got $(failed_count)/$(warn_count): $DOUT"
    elif [[ "$DOUT" == *"Terminal routing configured on all"* ]]; then
        test_fail "PASS row emitted with warnings present"
    else
        test_pass
    fi

    test_start "D2[$_doc]: every board fine -> one PASS row, no WARN"
    d_setup
    mk_board "$(board dns)" dns partial
    mk_board "$(board medical)" medical full
    register dns medical
    run_doctor "$_doc"
    if [[ "$DOUT" == *"Terminal routing configured on all 2 board(s)"* ]] && [ "$(warn_count)" = "0" ] && [ "$(failed_count)" = "0" ]; then
        test_pass
    else
        test_fail "$DOUT"
    fi

    test_start "D4[$_doc]: terminal_roles.py absent -> WARN \"next aiteamforge upgrade\", no FAIL"
    d_setup
    find "$SB/fw/share/kanban-hooks" -name terminal_roles.py -delete
    mk_board "$(board academy)" academy roleless
    register academy
    run_doctor "$_doc"
    if [[ "$DOUT" == *"will arrive with the next aiteamforge upgrade"* ]] && [ "$(failed_count)" = "0" ] && [ "$(warn_count)" = "1" ]; then
        test_pass
    else
        test_fail "$DOUT"
    fi
done

# assert_d3 <doctor>: 0 when an all-roles board WARNs "no coordinator-capable"
D3_WHY=""
assert_d3() {
    mk_board "$(board medical)" medical allroles
    register medical
    run_doctor "$1"
    if [[ "$DOUT" == *"Team 'medical' has no coordinator-capable terminal"* ]] \
       && [[ "$DOUT" == *"kb-terminals set <terminal> --coordinator-only --team medical"* ]] \
       && [ "$(failed_count)" = "0" ]; then
        return 0
    fi
    D3_WHY="$DOUT"
    return 1
}
for _doc in libexec bin; do
    test_start "D3[$_doc]: every terminal routed -> WARN no coordinator-capable terminal + fix hint"
    d_setup
    if assert_d3 "$_doc"; then test_pass; else test_fail "$D3_WHY"; fi
done

# assert_d6 <doctor>: 0 when a terminal_roles.py emitting an UNKNOWN warning code,
# a non-list warnings value (a FALSY one too: {}; XACA-1865-026) and a non-dict
# board entry yields a WARN row for each
# (never silently dropped) and no PASS row (XACA-1865 PR2 TEST-gate note).
D6_WHY=""
assert_d6() {
    cat > "$SB/fw/share/kanban-hooks/terminal_roles.py" <<'STUB'
import json
print(json.dumps({"boards": [
    {"team": "academy", "warnings": ["no-seats-future-code"]},
    {"team": "command", "warnings": "no-dispatchable"},
    {"team": "dns", "warnings": {}},
    "not-a-board",
]}))
STUB
    register academy
    run_doctor "$1"
    if [[ "$DOUT" == *"Team 'academy' has unrecognised terminal routing warning(s): no-seats-future-code"* ]] \
       && [[ "$DOUT" == *"Team 'command' has no dispatchable terminal"* ]] \
       && [[ "$DOUT" == *"Malformed board entry in terminal_roles.py check output"* ]] \
       && [[ "$DOUT" == *"Team 'dns' has unrecognised terminal routing warning(s): {}"* ]] \
       && [[ "$DOUT" != *"Terminal routing configured on all"* ]] \
       && [ "$(failed_count)" = "0" ] && [ "$(warn_count)" = "4" ]; then
        return 0
    fi
    D6_WHY="$DOUT"
    return 1
}
for _doc in libexec bin; do
    test_start "D6[$_doc]: unknown warning code / non-list warnings / non-dict entry -> WARN each, never dropped"
    d_setup
    if assert_d6 "$_doc"; then test_pass; else test_fail "$D6_WHY"; fi
done

test_start "D5: wiring - both doctors run check_terminal_routing in the default run and expose --check terminal-routing"
_ok=true
_all_block() { awk '/^  all\)$/{f=1} f{print} f&&/;;/{exit}' "$1"; }
_lib_all="$(_all_block "$LIBEXEC_DOCTOR")"
_bin_all="$(_all_block "$BIN_DOCTOR")"
printf '%s\n' "$_lib_all" | grep -A1 '^    check_board_resolution$' | grep -q '^    check_terminal_routing$' || _ok=false
printf '%s\n' "$_bin_all" | grep -A1 '^    check_mandatory_teams$' | grep -q '^    check_terminal_routing$' || _ok=false
grep -q '^  terminal-routing)$' "$LIBEXEC_DOCTOR" || _ok=false
grep -q '^  terminal-routing)$' "$BIN_DOCTOR" || _ok=false
# XACA-1865-025: the routing source block must not split the XACA-1624-003
# managed-policy comment from its code (comment's 2nd line -> _MANAGED_POLICY_LIB_OK).
grep -A1 '^# source, so none of them can disagree. Defensive like the libs above' "$BIN_DOCTOR" \
    | grep -q '^_MANAGED_POLICY_LIB_OK=false$' || _ok=false
if [ "$_ok" = true ]; then test_pass; else test_fail "check_terminal_routing not wired in one of the doctors (or XACA-1865-025 placement regressed)"; fi

# ===========================================================================
# M - in-suite mutation sentinels (each assertion above must go RED on a mutant)
# ===========================================================================
MUT="$TEST_TMP_DIR/mutants"
mkdir -p "$MUT/installers"
ln -s "$TAP_ROOT/libexec/lib" "$MUT/lib"

test_start "M1 SENTINEL: install-kanban merge reverted to replace -> I1 RED"
# shellcheck disable=SC2016  # $entry is jq, matched literally on purpose
sed 's/\.\[\$entry\.key\] = ((\.\[\$entry\.key\] \/\/ {}) + \$entry\.value)/.[$entry.key] = $entry.value/' \
    "$INSTALLER" > "$MUT/installers/install-kanban.sh"
if cmp -s "$INSTALLER" "$MUT/installers/install-kanban.sh"; then
    test_fail "mutation did not apply (merge expression not found)"
elif assert_i1 "$MUT/installers/install-kanban.sh"; then
    test_fail "I1 stayed GREEN on the replace mutant"
else
    echo "     SENTINEL OK: $I1_WHY"
    test_pass
fi

test_start "M2 SENTINEL: upgrade --dry-run flag dropped -> U2 RED"
sed 's/dry_flag="--dry-run"/dry_flag=""/' "$UPGRADE_SH" > "$MUT/upgrade.sh"
if cmp -s "$UPGRADE_SH" "$MUT/upgrade.sh"; then
    test_fail "mutation did not apply"
elif assert_u2 "$MUT/upgrade.sh"; then
    test_fail "U2 stayed GREEN on the mutant"
else
    echo "     SENTINEL OK: $U2_WHY"
    test_pass
fi

test_start "M3 SENTINEL: no-coordinator row dropped from terminal-routing.sh -> D3[bin] RED"
sed 's/if "no-coordinator" in w:/if False:/' "$ROUTING_LIB" > "$MUT/terminal-routing.sh"
if cmp -s "$ROUTING_LIB" "$MUT/terminal-routing.sh"; then
    test_fail "mutation did not apply"
else
    new_sandbox
    use_lib "$MUT/terminal-routing.sh"
    if assert_d3 bin; then
        test_fail "D3 stayed GREEN on the mutant"
    else
        echo "     SENTINEL OK: no-coordinator WARN absent on the mutant"
        test_pass
    fi
fi

test_start "M4 SENTINEL: unknown-code row dropped from terminal-routing.sh -> D6[bin] RED"
sed 's/    if unknown:/    if False:/' "$ROUTING_LIB" > "$MUT/terminal-routing-m4.sh"
if cmp -s "$ROUTING_LIB" "$MUT/terminal-routing-m4.sh"; then
    test_fail "mutation did not apply"
else
    new_sandbox
    use_lib "$MUT/terminal-routing-m4.sh"
    if assert_d6 bin; then
        test_fail "D6 stayed GREEN on the mutant"
    else
        echo "     SENTINEL OK: unknown-code WARN absent on the mutant"
        test_pass
    fi
fi

# ---------------------------------------------------------------------------
if [ -n "${_PASS_COUNT+x}" ]; then
    _TOTAL=$((_PASS_COUNT + _FAIL_COUNT))
    echo ""
    echo "XACA-1865 terminal routing tests: ${_PASS_COUNT} passed, ${_FAIL_COUNT} failed, ${_SKIP_COUNT} skipped-loud (${_TOTAL} assertions executed)"
    if [ "$_TOTAL" -eq 0 ]; then
        echo "FATAL: zero assertions executed - vacuous pass, not a real result" >&2
        exit 1
    fi
    [ "${_FAIL_COUNT:-0}" -eq 0 ] || exit 1
fi
exit 0
