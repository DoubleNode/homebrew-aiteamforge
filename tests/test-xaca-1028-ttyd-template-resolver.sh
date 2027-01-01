#!/usr/bin/env bash
# test-xaca-1028-ttyd-template-resolver.sh
#
# XACA-1028: kb-ttyd-bridge.sh's _resolve_template() missed on every tap
# install, so update_ttyd_bridge failed, and because `aiteamforge upgrade` runs
# under `set -eo pipefail` that abort killed the SIX phases after it —
# update_imgcat, update_shell_helpers, update_team_personas, update_claude_hooks,
# update_skills, update_launchagents — plus "Upgrade Complete". Measured on both
# live consumers 2026-09-06: .installed-version sat at 0.20.0 while brew had
# advanced to 0.20.5, and kanban-helpers.sh was missing 46 kb-* commands.
#
# The defect: on a tap install _KB_TTYD_SELF_DIR is <libexec>/share/scripts, so
# the candidate "${SELF}/../share/templates/terminal-bridge/..." resolves to
# <libexec>/share/share/templates/ — the "double-share" miss. The real location
# is <libexec>/share/templates/terminal-bridge/, i.e. "${SELF}/../templates/...".
#
# NEGATIVE CONTROL NOTE (XACA-1095 lesson): the pre-fix behaviour is reproduced
# by stripping the new candidate line out of a COPY of the script at run time,
# NOT by extracting an older revision from git. A git-history-based control goes
# permanently inert the moment the fix is committed, and inert again in CI where
# actions/checkout uses a depth-1 shallow clone. This control runs everywhere,
# forever.

# NOTE: deliberately NOT `set -u`. test-runner.sh exports its own test_start/
# test_pass/test_fail into this child process, and those reference runner
# internals (TOTAL_TESTS et al) that are NOT exported alongside them. Under
# `set -u` the first test_start dies with "TOTAL_TESTS: unbound variable",
# the file aborts before recording anything, and the runner reports
# "Total Tests: 0" — passing standalone while failing in CI. Matches the
# house convention (14 of 30 tests use exactly this).
set -o pipefail

_STANDALONE=false
_PASS=0
_FAIL=0
_FAIL_AT_START=0
_CURRENT_TEST=""

if ! declare -F test_start &>/dev/null; then
    _STANDALONE=true
    test_start() { _CURRENT_TEST="$1"; printf "TEST: %s\n" "$1"; }
    test_pass()  { _PASS=$((_PASS + 1)); printf "  PASS: %s\n" "$_CURRENT_TEST"; }
    test_fail()  { _FAIL=$((_FAIL + 1)); printf "  FAIL: %s — %s\n" "$_CURRENT_TEST" "${1:-}" >&2; }
fi

# Case-level gating that works under BOTH the local shim and test-runner.sh's
# exported harness (XACA-1095): assert_* record only on FAILURE, so an
# unconditional trailing test_pass would make a failing case report a PASS too
# and leave the pass total unable to move.
_LOCAL_FAILS=0
_LOCAL_FAILS_AT_START=0
_t_start() { _LOCAL_FAILS_AT_START="$_LOCAL_FAILS"; test_start "$@"; }
_t_fail()  { _LOCAL_FAILS=$((_LOCAL_FAILS + 1)); test_fail "$@"; }
_t_pass()  {
    # MUST call test_pass (the harness function), never _t_pass — a mechanical
    # call-site rewrite once matched this line and made the function recurse
    # into itself (SIGSEGV, exit 139, every run).
    if [ "$_LOCAL_FAILS" -ne "$_LOCAL_FAILS_AT_START" ]; then return 0; fi
    test_pass
}

_TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
_TAP_ROOT="$(cd "$_TEST_DIR/.." && pwd)"
SCRIPT="$_TAP_ROOT/share/scripts/kb-ttyd-bridge.sh"

if [ ! -f "$SCRIPT" ]; then
    echo "FATAL: kb-ttyd-bridge.sh not found at: $SCRIPT" >&2
    exit 1
fi

_OWN_TMP=false
if [ -z "${TEST_TMP_DIR:-}" ]; then
    TEST_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/xaca1028-XXXXXX")"
    _OWN_TMP=true
fi
WORK_ROOT="$(mktemp -d "$TEST_TMP_DIR/xaca1028-XXXXXX")"
PLIST_NAME="ttyd-bridge-launchagent.template.plist"

# Evaluate ONLY _resolve_template from a given script copy, with a controlled
# self-dir and environment. Echoes the resolved path, or nothing on failure.
_probe() {
    local script="$1" self_dir="$2" override="${3:-}" atf_dir="${4:-/nonexistent-atf}"
    /bin/bash -c '
        _KB_TTYD_SELF_DIR="$1"
        KB_TTYD_TEMPLATE="$2"
        AITEAMFORGE_DIR="$3"
        eval "$(awk "/^_resolve_template\(\)/,/^}/" "$4")"
        _resolve_template 2>/dev/null || true
    ' _ "$self_dir" "$override" "$atf_dir" "$script"
}

# ─── Fixtures ────────────────────────────────────────────────────────────────
# Tap layout: script under <root>/share/scripts, template under <root>/share/templates
TAP_FX="$WORK_ROOT/tap"
mkdir -p "$TAP_FX/share/scripts" "$TAP_FX/share/templates/terminal-bridge"
printf '<plist>tap-fixture</plist>\n' > "$TAP_FX/share/templates/terminal-bridge/$PLIST_NAME"

# Dev layout: script under <repo>/scripts, template under <repo>/scripts/templates
DEV_FX="$WORK_ROOT/dev"
mkdir -p "$DEV_FX/scripts/templates"
printf '<plist>dev-fixture</plist>\n' > "$DEV_FX/scripts/templates/$PLIST_NAME"

# Empty layout: nothing anywhere
EMPTY_FX="$WORK_ROOT/empty"
mkdir -p "$EMPTY_FX/share/scripts"

# Pre-fix copy: the shipped script with the XACA-1028 candidate removed.
PREFIX_SCRIPT="$WORK_ROOT/kb-ttyd-bridge.prefix.sh"
grep -v '/\.\./templates/terminal-bridge/' "$SCRIPT" > "$PREFIX_SCRIPT"

# ─── Cases ───────────────────────────────────────────────────────────────────

_t_start "T1: tap layout resolves (the XACA-1028 fix)"
_R1="$(_probe "$SCRIPT" "$TAP_FX/share/scripts")"
if [ -z "$_R1" ]; then
    _t_fail "tap layout did not resolve — the consumer-install case is still broken"
elif [ ! -f "$_R1" ]; then
    _t_fail "resolver returned a path that does not exist: $_R1"
else
    _t_pass
fi

_t_start "T2 (negative control): the SAME tap fixture FAILS without the new candidate"
_R2="$(_probe "$PREFIX_SCRIPT" "$TAP_FX/share/scripts")"
if [ -n "$_R2" ]; then
    _t_fail "pre-fix script resolved '$_R2' — the control does not discriminate, so T1 proves nothing"
else
    _t_pass
fi

_t_start "T3: dev layout still resolves (no regression to the canonical repo)"
_R3="$(_probe "$SCRIPT" "$DEV_FX/scripts")"
if [ -z "$_R3" ] || [ ! -f "$_R3" ]; then
    _t_fail "dev layout stopped resolving — regression"
else
    _t_pass
fi

_t_start "T4: explicit KB_TTYD_TEMPLATE override still wins over discovery"
printf '<plist>override</plist>\n' > "$WORK_ROOT/explicit.plist"
_R4="$(_probe "$SCRIPT" "$EMPTY_FX/share/scripts" "$WORK_ROOT/explicit.plist")"
if [ "$_R4" != "$WORK_ROOT/explicit.plist" ]; then
    _t_fail "override ignored; got '${_R4:-<empty>}'"
else
    _t_pass
fi

_t_start "T5: all candidates missing still fails closed (no phantom path)"
_R5="$(_probe "$SCRIPT" "$EMPTY_FX/share/scripts")"
if [ -n "$_R5" ]; then
    _t_fail "resolver invented a path with nothing on disk: $_R5"
else
    _t_pass
fi

_t_start "T6: the \$AITEAMFORGE_DIR/share/templates candidate resolves when that exact shape exists"
# NOTE (review finding): this exercises candidate 4 as WRITTEN. It is not the
# layout `aiteamforge setup` actually produces — setup copies
# share/templates -> $INSTALL_DIR/templates (no intermediate share/), which is
# what T7-T9 below cover. Kept because candidate 4 is real code that should
# behave predictably, but it is NOT evidence about the field.
ATF_FX="$WORK_ROOT/atf"
mkdir -p "$ATF_FX/share/templates/terminal-bridge"
printf '<plist>atf-fixture</plist>\n' > "$ATF_FX/share/templates/terminal-bridge/$PLIST_NAME"
_R6="$(_probe "$SCRIPT" "$EMPTY_FX/share/scripts" "" "$ATF_FX")"
if [ -z "$_R6" ] || [ ! -f "$_R6" ]; then
    _t_fail "working-dir candidate did not resolve even when the template is present"
else
    _t_pass
fi

# ─── The FIELD layout (XACA-1028 round 2) ────────────────────────────────────
# update_ttyd_bridge invokes ${WORKING_DIR}/scripts/kb-ttyd-bridge.sh, so the
# resolver's self-dir is ~/aiteamforge/scripts and the template must live at
# ~/aiteamforge/templates/terminal-bridge/. Measured on both consumers
# 2026-09-06: templates/ exists (aliases, claude, fleet-monitor, kanban,
# migration) but terminal-bridge is ABSENT, because `aiteamforge setup` seeds
# that tree once and upgrade never refreshes it.
#
# T1 above uses a Cellar-shaped fixture; it is NOT the field case. These three
# are. Written after a review round proved the resolver fix alone still failed
# closed on a real consumer.
UPG_SH="$_TAP_ROOT/libexec/commands/aiteamforge-upgrade.sh"
FIELD_FW="$WORK_ROOT/field-fw"
FIELD_WD="$WORK_ROOT/field-wd"
mkdir -p "$FIELD_FW/share/templates/terminal-bridge" \
         "$FIELD_WD/scripts" "$FIELD_WD/templates/kanban" "$FIELD_WD/templates/aliases"
printf '<plist>field</plist>\n' > "$FIELD_FW/share/templates/terminal-bridge/$PLIST_NAME"
cp "$SCRIPT" "$FIELD_WD/scripts/kb-ttyd-bridge.sh"

_field_resolve() { _probe "$FIELD_WD/scripts/kb-ttyd-bridge.sh" "$FIELD_WD/scripts" "" "$FIELD_WD"; }

_t_start "T7 (field, pre-state): working-dir layout WITHOUT templates/terminal-bridge fails closed"
_R7="$(_field_resolve)"
if [ -n "$_R7" ]; then
    _t_fail "resolved '$_R7' with no terminal-bridge on disk — fixture does not reproduce the consumer state"
else
    _t_pass
fi

_t_start "T8: update_template_dirs materializes the missing template directory"
/bin/bash -c '
    set -eo pipefail
    print_section(){ :; }; print_info(){ :; }; print_success(){ :; }; print_warning(){ :; }
    DRY_RUN=false; FRAMEWORK_DIR="$1"; WORKING_DIR="$2"
    eval "$(awk "/^_xaca1028_mandatory_template_dirs\(\)/,/^}/" "$3")"
    eval "$(awk "/^update_template_dirs\(\)/,/^}/" "$3")"
    update_template_dirs
' _ "$FIELD_FW" "$FIELD_WD" "$UPG_SH" >/dev/null 2>&1
if [ ! -f "$FIELD_WD/templates/terminal-bridge/$PLIST_NAME" ]; then
    _t_fail "update_template_dirs did not create templates/terminal-bridge/$PLIST_NAME"
else
    _t_pass
fi

_t_start "T9 (field, post-state): the SAME layout now resolves — the two halves together fix it"
_R9="$(_field_resolve)"
if [ -z "$_R9" ] || [ ! -f "$_R9" ]; then
    _t_fail "still fails after materialization — resolver and materializer disagree on the path"
else
    _t_pass
fi

_t_start "T10: a local file NOT shipped in the source survives a refresh"
printf 'local-edit\n' > "$FIELD_WD/templates/terminal-bridge/LOCAL_MARKER"
/bin/bash -c '
    set -eo pipefail
    print_section(){ :; }; print_info(){ :; }; print_success(){ :; }; print_warning(){ :; }
    DRY_RUN=false; FRAMEWORK_DIR="$1"; WORKING_DIR="$2"
    eval "$(awk "/^_xaca1028_mandatory_template_dirs\(\)/,/^}/" "$3")"
    eval "$(awk "/^update_template_dirs\(\)/,/^}/" "$3")"
    update_template_dirs
' _ "$FIELD_FW" "$FIELD_WD" "$UPG_SH" >/dev/null 2>&1
if [ ! -f "$FIELD_WD/templates/terminal-bridge/LOCAL_MARKER" ]; then
    _t_fail "a second run clobbered an existing template directory — local edits are not safe"
else
    _t_pass
fi

# ─── Refresh semantics (XACA-1028 round 3) ───────────────────────────────────
# Review finding, correct: the XACA-0673 convention that update_runtime_helpers
# follows is "refresh every existing target AND materialise the mandatory ones
# when absent" — NOT create-once-never-touch. An absent-only directory copy
# would mean a future content fix to a shipped template never reaches a consumer
# that already has the directory: a narrower instance of the very staleness bug
# this ticket fixes. Both gates also flagged that an existence-only check cannot
# self-heal a partial copy. Per-file, content-compared refresh fixes both.

_run_materializer() {
    /bin/bash -c '
        set -eo pipefail
        print_section(){ :; }; print_info(){ :; }; print_success(){ :; }; print_warning(){ :; }
        DRY_RUN=false; FRAMEWORK_DIR="$1"; WORKING_DIR="$2"
        eval "$(awk "/^_xaca1028_mandatory_template_dirs\(\)/,/^}/" "$3")"
        eval "$(awk "/^update_template_dirs\(\)/,/^}/" "$3")"
        update_template_dirs
    ' _ "$1" "$2" "$UPG_SH" >/dev/null 2>&1
}

_t_start "T11: a CHANGED shipped template is refreshed onto a consumer that already has it"
printf '<plist>v2-corrected</plist>\n' > "$FIELD_FW/share/templates/terminal-bridge/$PLIST_NAME"
_run_materializer "$FIELD_FW" "$FIELD_WD"
if ! grep -q 'v2-corrected' "$FIELD_WD/templates/terminal-bridge/$PLIST_NAME" 2>/dev/null; then
    _t_fail "content fix did not reach the installed copy — absent-only staleness has returned"
else
    _t_pass
fi

_t_start "T12: a partially-copied directory self-heals (missing file restored on the next run)"
rm -f "$FIELD_WD/templates/terminal-bridge/$PLIST_NAME"
if [ ! -d "$FIELD_WD/templates/terminal-bridge" ]; then
    _t_fail "fixture error: directory should still exist for this case to mean anything"
else
    _run_materializer "$FIELD_FW" "$FIELD_WD"
    if [ ! -f "$FIELD_WD/templates/terminal-bridge/$PLIST_NAME" ]; then
        _t_fail "a half-populated directory was treated as done — it can never self-heal"
    else
        _t_pass
    fi
fi

_t_start "T13: an up-to-date tree is a genuine no-op (idempotent, no needless rewrite)"
_T13_BEFORE="$(shasum -a 256 "$FIELD_WD/templates/terminal-bridge/$PLIST_NAME" | cut -d" " -f1)"
_run_materializer "$FIELD_FW" "$FIELD_WD"
_T13_AFTER="$(shasum -a 256 "$FIELD_WD/templates/terminal-bridge/$PLIST_NAME" | cut -d" " -f1)"
if [ "$_T13_BEFORE" != "$_T13_AFTER" ]; then
    _t_fail "content changed on a no-op run"
else
    _t_pass
fi

# ─── XACA-1131: doctor reports the degraded state (both doctor copies) ───────
# XACA-1028 made the template resolve; the bridge was still inert wherever ttyd
# was missing, and NOTHING said so. ttyd stays optional (decision XACA-1131-001:
# the bridge is config-gated OFF by default), so `aiteamforge doctor` must FAIL
# when the bridge is ENABLED and ttyd is absent -- and must NOT fail when ttyd is
# present or the bridge is off. A suite that only checked the present case would
# pass against the old silent doctor (which had no ttyd check at all), so every
# "reported" assertion below is paired with a "not reported" one, and T19 runs
# the detector against a run-time mutant whose fail arm is neutered: it MUST be
# flagged, proving the detector can fail.
#
# Functions are extracted from each doctor (the XACA-1599 driver pattern) and
# run under a rebuilt PATH, so the developer's real ttyd cannot decide a case.

_X1131_PY3="$(command -v python3 2>/dev/null || true)"
_X1131_DIR="$WORK_ROOT/x1131"
mkdir -p "$_X1131_DIR/bin-absent" "$_X1131_DIR/bin-present"
if [ -n "$_X1131_PY3" ]; then
    ln -s "$_X1131_PY3" "$_X1131_DIR/bin-absent/python3"
    ln -s "$_X1131_PY3" "$_X1131_DIR/bin-present/python3"
fi
printf '#!/bin/sh\nexit 0\n' > "$_X1131_DIR/bin-present/ttyd"
chmod +x "$_X1131_DIR/bin-present/ttyd"
printf '#!/bin/sh\nexit 0\n' > "$_X1131_DIR/fallback-ttyd"
chmod +x "$_X1131_DIR/fallback-ttyd"
_X1131_ABSENT="$_X1131_DIR/bin-absent:/usr/bin:/bin"
_X1131_PRESENT="$_X1131_DIR/bin-present:/usr/bin:/bin"
printf '{"enabled": true, "teams": {"academy": true}}\n' > "$_X1131_DIR/on.json"
printf '{"enabled": false}\n'                             > "$_X1131_DIR/off.json"
printf '{not json\n'                                      > "$_X1131_DIR/bad.json"

# _x1131_doctor <doctor-file> <PATH> <config-file> <fallback> -> sets _D_OUT, _D_COUNTS
# _D_COUNTS = "total passed failed warned"
_x1131_doctor() {
    local file="$1" path="$2" cfg="$3" fallback="$4" drv="$_X1131_DIR/driver.sh"
    {
        echo 'VERBOSE=true'
        echo 'RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; BOLD=""; NC=""'
        echo 'TOTAL_CHECKS=0; PASSED_CHECKS=0; FAILED_CHECKS=0; WARNING_CHECKS=0'
        echo 'print_success() { echo "OK: $*"; }; print_error() { echo "ERR: $*"; }; print_warning() { echo "WARN: $*"; }'
        echo 'print_section() { echo "== $*"; }; print_info() { echo "INFO: $*"; }'
        awk '/^check_result\(\)/,/^}$/' "$file"
        awk '/^check_ttyd_bridge\(\)/,/^}$/' "$file"
        echo 'check_ttyd_bridge'
        echo 'echo "COUNTS $TOTAL_CHECKS $PASSED_CHECKS $FAILED_CHECKS $WARNING_CHECKS"'
    } > "$drv"
    _D_OUT="$(PATH="$path" KB_TTYD_CONFIG="$cfg" AITF_DOCTOR_TTYD_FALLBACK="$fallback" /bin/bash "$drv" 2>&1)"
    _D_COUNTS="$(printf '%s\n' "$_D_OUT" | sed -n 's/^COUNTS //p')"
}

# The detector: did doctor REPORT the degraded state (one failed check naming the fix)?
_x1131_reported() {
    [ "$_D_COUNTS" = "1 0 1 0" ] && printf '%s\n' "$_D_OUT" | grep -q 'ttyd is not installed.*brew install ttyd'
}

_X1131_NOFALLBACK="$_X1131_DIR/no-such-ttyd"

if [ -z "$_X1131_PY3" ]; then
    _t_start "T14-T22: doctor ttyd-bridge check"
    _t_fail "python3 not on PATH -- cannot exercise the doctor check (python@3 is a formula dependency)"
else
    for _X1131_FLAVOR in libexec bin; do
        case "$_X1131_FLAVOR" in
            libexec) _X1131_DOC="$_TAP_ROOT/libexec/commands/aiteamforge-doctor.sh" ;;
            bin)     _X1131_DOC="$_TAP_ROOT/bin/aiteamforge-doctor.sh" ;;
        esac

        _t_start "T14[$_X1131_FLAVOR]: bridge ENABLED + ttyd ABSENT -> doctor FAILS with the fix"
        if ! grep -q '^check_ttyd_bridge()' "$_X1131_DOC"; then
            _t_fail "no check_ttyd_bridge in $_X1131_DOC -- the degraded state is unreported (pre-XACA-1131 doctor)"
        else
            _x1131_doctor "$_X1131_DOC" "$_X1131_ABSENT" "$_X1131_DIR/on.json" "$_X1131_NOFALLBACK"
            if _x1131_reported; then _t_pass; else _t_fail "not reported (counts='$_D_COUNTS'): $_D_OUT"; fi
        fi

        _t_start "T15[$_X1131_FLAVOR]: bridge ENABLED + ttyd PRESENT -> NOT reported (negative control)"
        _x1131_doctor "$_X1131_DOC" "$_X1131_PRESENT" "$_X1131_DIR/on.json" "$_X1131_NOFALLBACK"
        if _x1131_reported || [ "$_D_COUNTS" != "1 1 0 0" ]; then
            _t_fail "present ttyd misreported (counts='$_D_COUNTS'): $_D_OUT"
        else _t_pass; fi

        _t_start "T16[$_X1131_FLAVOR]: ttyd only at the Homebrew prefix path _render writes -> present"
        _x1131_doctor "$_X1131_DOC" "$_X1131_ABSENT" "$_X1131_DIR/on.json" "$_X1131_DIR/fallback-ttyd"
        if [ "$_D_COUNTS" != "1 1 0 0" ]; then
            _t_fail "fallback path not honoured (counts='$_D_COUNTS'): $_D_OUT"
        else _t_pass; fi

        _t_start "T17[$_X1131_FLAVOR]: bridge DISABLED (absent config, enabled=false) + ttyd ABSENT -> pass, still names ttyd"
        _X1131_OK=true
        for _X1131_CFG in "$_X1131_DIR/absent.json" "$_X1131_DIR/off.json"; do
            _x1131_doctor "$_X1131_DOC" "$_X1131_ABSENT" "$_X1131_CFG" "$_X1131_NOFALLBACK"
            if [ "$_D_COUNTS" != "1 1 0 0" ] \
               || ! printf '%s\n' "$_D_OUT" | grep -q 'Terminal bridge disabled (ttyd not installed; required only if you enable it'; then
                _X1131_OK=false
                _t_fail "$(basename "$_X1131_CFG"): counts='$_D_COUNTS': $_D_OUT"
            fi
        done
        [ "$_X1131_OK" = true ] && _t_pass

        _t_start "T18[$_X1131_FLAVOR]: unparseable config -> WARN (the bridge treats it as off), never silent"
        _x1131_doctor "$_X1131_DOC" "$_X1131_ABSENT" "$_X1131_DIR/bad.json" "$_X1131_NOFALLBACK"
        if [ "$_D_COUNTS" != "1 0 0 1" ]; then
            _t_fail "expected one warning (counts='$_D_COUNTS'): $_D_OUT"
        else _t_pass; fi

        _t_start "T19[$_X1131_FLAVOR]: mutation control -- a doctor whose fail arm passes MUST be caught"
        _X1131_MUT="$_X1131_DIR/doctor-mutant-$_X1131_FLAVOR.sh"
        sed 's/check_result fail "Terminal bridge ENABLED but ttyd/check_result pass "Terminal bridge ENABLED but ttyd/' \
            "$_X1131_DOC" > "$_X1131_MUT"
        if cmp -s "$_X1131_DOC" "$_X1131_MUT"; then
            _t_fail "mutation changed nothing (message reworded?) -- control is inert"
        else
            _x1131_doctor "$_X1131_MUT" "$_X1131_ABSENT" "$_X1131_DIR/on.json" "$_X1131_NOFALLBACK"
            if _x1131_reported; then
                _t_fail "detector accepted the neutered doctor -- it cannot fail: $_D_OUT"
            else _t_pass; fi
        fi

        _t_start "T20[$_X1131_FLAVOR]: wired into --check ttyd-bridge AND the default 'all' run"
        if ! awk '/^  ttyd-bridge\)$/{getline; if ($1 == "check_ttyd_bridge") f=1} END{exit !f}' "$_X1131_DOC"; then
            _t_fail "no 'ttyd-bridge)' dispatch arm calling check_ttyd_bridge"
        elif ! awk '/^  all\)$/{a=1} a && /^    ;;$/{exit !f} a && $1 == "check_ttyd_bridge"{f=1} END{exit !f}' "$_X1131_DOC"; then
            _t_fail "check_ttyd_bridge is not in the 'all' block -- a plain 'aiteamforge doctor' would never report it"
        else _t_pass; fi
    done
fi

# ─── T21 (XACA-1131 round 2): doctor and bridge agree on "enabled" ───────────
# PR #1586 review (blocking): the first doctor cut decided "enabled" with jq
# while the bridge decides it with python json.load, and they disagreed on
# {"enabled": "true"} (bridge ON, doctor "disabled" -> the silent failure this
# check exists to catch) and on a two-document file (bridge OFF, doctor FAIL).
# T14-T20 only used shapes where both agreed, so they could not see it. This
# runs a TABLE of config shapes through BOTH the bridge's real _config_get /
# _feature_enabled (extracted from share/scripts/kb-ttyd-bridge.sh, the shipped
# copy) AND each doctor's check_ttyd_bridge, and fails on any disagreement.
# ttyd is ABSENT throughout, so doctor "on" shows as FAIL (failed=1) and every
# other state shows as failed=0: doctor-on <=> failed count 1.

_x1131_bridge_enabled() { # <cfg-file> -> echoes on|off
    local drv="$_X1131_DIR/bridge-driver.sh"
    {
        echo "KB_TTYD_CONFIG=\"$1\""
        awk '/^_config_get\(\)/,/^}$/' "$SCRIPT"
        grep '^_feature_enabled()' "$SCRIPT"
        echo 'if _feature_enabled; then echo on; else echo off; fi'
    } > "$drv"
    /bin/bash "$drv" 2>/dev/null
}

_t_start "T21: doctor 'enabled' == bridge 'enabled' for every config shape (both doctor copies)"
if [ -z "$_X1131_PY3" ]; then
    _t_fail "python3 not on PATH -- cannot compare"
elif ! grep -q '^_feature_enabled()' "$SCRIPT" || ! grep -q '^_config_get()' "$SCRIPT"; then
    _t_fail "bridge's _config_get/_feature_enabled not found in $SCRIPT -- parity cannot be checked"
else
    _X1131_SHAPES="$_X1131_DIR/shapes"; mkdir -p "$_X1131_SHAPES"
    printf '{"enabled": true}\n'                          > "$_X1131_SHAPES/bool-true.json"
    printf '{"enabled": false}\n'                         > "$_X1131_SHAPES/bool-false.json"
    printf '{"enabled": "true"}\n'                        > "$_X1131_SHAPES/string-true.json"
    printf '{"enabled": "true\\n"}\n'                     > "$_X1131_SHAPES/string-true-newline.json"
    printf '{"enabled": "TRUE"}\n'                        > "$_X1131_SHAPES/string-uppercase.json"
    printf '{"enabled": "yes"}\n'                         > "$_X1131_SHAPES/string-yes.json"
    printf '{"enabled": 1}\n'                             > "$_X1131_SHAPES/int-1.json"
    printf '{"enabled": null}\n'                          > "$_X1131_SHAPES/null.json"
    printf '{}\n'                                         > "$_X1131_SHAPES/empty-object.json"
    printf '{"bridge": {"enabled": true}}\n'              > "$_X1131_SHAPES/nested.json"
    printf '[{"enabled": true}]\n'                        > "$_X1131_SHAPES/array-root.json"
    printf '"true"\n'                                     > "$_X1131_SHAPES/string-root.json"
    printf '{"enabled": false}\n{"enabled": true}\n'      > "$_X1131_SHAPES/two-docs-off-then-on.json"
    printf '{"enabled": true}\n{"enabled": false}\n'      > "$_X1131_SHAPES/two-docs-on-then-off.json"
    printf '{not json\n'                                  > "$_X1131_SHAPES/garbage.json"
    : >                                                     "$_X1131_SHAPES/empty-file.json"
    printf '\357\273\277{"enabled": true}\n'             > "$_X1131_SHAPES/utf8-bom.json"
    printf '{"enabled": true, "enabled": false}\n'        > "$_X1131_SHAPES/dup-key-last-false.json"
    printf '{"enabled": false, "enabled": true}\n'        > "$_X1131_SHAPES/dup-key-last-true.json"

    _X1131_MISMATCH=""
    _X1131_ON_SEEN=0
    for _X1131_SHAPE in "$_X1131_SHAPES"/*.json "$_X1131_SHAPES/absent-file.json"; do
        _X1131_B="$(_x1131_bridge_enabled "$_X1131_SHAPE")"
        [ "$_X1131_B" = on ] && _X1131_ON_SEEN=$((_X1131_ON_SEEN + 1))
        for _X1131_DOCF in "$_TAP_ROOT/libexec/commands/aiteamforge-doctor.sh" "$_TAP_ROOT/bin/aiteamforge-doctor.sh"; do
            _x1131_doctor "$_X1131_DOCF" "$_X1131_ABSENT" "$_X1131_SHAPE" "$_X1131_NOFALLBACK"
            _X1131_FAILED="$(printf '%s\n' "$_D_COUNTS" | awk '{print $3}')"
            if [ "$_X1131_B" = on ]; then _X1131_WANT=1; else _X1131_WANT=0; fi
            if [ "$_X1131_FAILED" != "$_X1131_WANT" ]; then
                _X1131_MISMATCH="${_X1131_MISMATCH}
    $(basename "$_X1131_SHAPE") [$(basename "$(dirname "$_X1131_DOCF")")]: bridge=$_X1131_B doctor_failed=${_X1131_FAILED:-?} (counts='$_D_COUNTS')"
            fi
        done
    done
    # Vacuity guard: the table must contain shapes the bridge calls ON, or
    # "no mismatch" could just mean every run said off.
    if [ "$_X1131_ON_SEEN" -lt 3 ]; then
        _t_fail "only $_X1131_ON_SEEN shape(s) read as ON by the bridge -- the table cannot exercise the ON side (expected >= 3: bool-true, string-true, string-true-newline, dup-key-last-true)"
    elif [ -n "$_X1131_MISMATCH" ]; then
        _t_fail "doctor and bridge disagree:$_X1131_MISMATCH"
    else
        _t_pass
    fi
fi

_t_start "T22: mutation control -- a jq-style doctor (.enabled == true) MUST fail T21's parity"
# Rebuild the ROUND-1 decision (strict boolean) inside a copy of the libexec
# doctor and confirm the string-true shape is flagged. Derived at run time from
# the current file, not from git, so it cannot go inert after merge.
_X1131_MUT2="$_X1131_DIR/doctor-strictbool.sh"
sed 's/print("on" if out.rstrip("\\n") == "true" else "off")/print("on" if val is True else "off")/' \
    "$_TAP_ROOT/libexec/commands/aiteamforge-doctor.sh" > "$_X1131_MUT2"
if cmp -s "$_TAP_ROOT/libexec/commands/aiteamforge-doctor.sh" "$_X1131_MUT2"; then
    _t_fail "mutation changed nothing (decision line reworded?) -- control is inert"
else
    _x1131_doctor "$_X1131_MUT2" "$_X1131_ABSENT" "$_X1131_SHAPES/string-true.json" "$_X1131_NOFALLBACK"
    _X1131_MB="$(_x1131_bridge_enabled "$_X1131_SHAPES/string-true.json")"
    if [ "$_X1131_MB" != on ]; then
        _t_fail "premise: the bridge no longer reads {\"enabled\": \"true\"} as ON -- update this control"
    elif [ "$(printf '%s\n' "$_D_COUNTS" | awk '{print $3}')" = 1 ]; then
        _t_fail "the strict-boolean mutant still reported the string-true shape -- parity check cannot fail"
    else
        _t_pass
    fi
fi

if [ "$_OWN_TMP" = true ] && [ -n "${TEST_TMP_DIR:-}" ]; then
    rm -rf "$TEST_TMP_DIR"
fi

if [ "$_STANDALONE" = true ]; then
    echo ""
    echo "──────────────────────────────────────────────"
    echo "  ttyd template resolver test:  PASS=$_PASS  FAIL=$_FAIL"
    echo "──────────────────────────────────────────────"
    [ "$_FAIL" -eq 0 ] || exit 1
fi
exit 0
