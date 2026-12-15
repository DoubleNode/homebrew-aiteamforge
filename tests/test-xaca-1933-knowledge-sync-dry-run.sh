#!/bin/bash

# test-xaca-1933-knowledge-sync-dry-run.sh
#
# XACA-1933: `aiteamforge upgrade --dry-run` printed "Installing knowledge-sync
# LaunchAgent... installed (every 30 minutes)" and really did rewrite
# ~/Library/LaunchAgents/com.aiteamforge.knowledge-sync.plist and
# $AITEAMFORGE_DIR/scripts/kb-knowledge-sync.sh, then unload+load'ed the job
# (RunAtLoad=true, so it also ran once). update_knowledge_sync only changed its
# OWN banner under DRY_RUN; install_knowledge_sync_launchagent (install-kanban.sh)
# never consulted _knowledge_dry_run. The real upgrade also re-rendered and
# reloaded the agent on EVERY run, even when nothing had changed.
#
# This suite proves the fix BY FILESYSTEM DIFF and by a launchctl CALL LOG,
# never by grepping for a "[dry-run]" banner (the buggy code already printed a
# "Would materialize" banner right above the writes).
#
# Dry-run cases (DRY_RUN=true): zero filesystem changes under the sandbox HOME
# and zero mutating launchctl calls (load/unload/bootstrap/bootout/kickstart),
# whether the agent is absent, current, or stale.
#
# Real-run content gate (DRY_RUN=false):
#   - agent current (plist + script byte-identical, label loaded) → no write,
#     no reload;
#   - plist stale → plist rewritten, job reloaded;
#   - only the script stale → script refreshed, NO reload (launchd re-execs the
#     script every StartInterval, so the plist/job need not be bounced);
#   - plist current but label not loaded → job loaded;
#   - loaded check is an EXACT label match (a "…knowledge-sync-old" label in
#     `launchctl list` must not count as loaded).
#
# Self-tests prove the detectors can fail: the snapshot diff catches a real
# install, and the call log records a real install's load.
#
# Every case runs under TEST_TMP_DIR — no real ~/knowledge, no real
# ~/Library/LaunchAgents, no real launchctl (bash-function stub, plus
# AITEAMFORGE_SKIP_LAUNCHCTL is deliberately NOT set so _aitf_launchctl routes
# mutating calls into the stub's log where we can see them).
#
# Runs standalone or under tests/test-runner.sh. Exit 0 = all pass.
# Requires: bash, git, cksum.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/git-env-hermetic.sh
. "$SCRIPT_DIR/lib/git-env-hermetic.sh" || { echo "FATAL: cannot source lib/git-env-hermetic.sh" >&2; exit 1; }
INSTALLER="$TAP_ROOT/libexec/installers/install-kanban.sh"
[ -f "$INSTALLER" ] || { echo "FATAL: required file not found: $INSTALLER" >&2; exit 1; }

if ! type -t test_start >/dev/null 2>&1; then
    _PASS_COUNT=0
    _FAIL_COUNT=0
    _CURRENT_TEST=""
    test_start() { _CURRENT_TEST="$1"; echo "  >> $1"; }
    test_pass()  { _PASS_COUNT=$((_PASS_COUNT + 1)); echo "     PASS: $_CURRENT_TEST"; }
    test_fail()  { _FAIL_COUNT=$((_FAIL_COUNT + 1)); echo "     FAIL: $_CURRENT_TEST — $1" >&2; }
fi

if [ -z "${TEST_TMP_DIR:-}" ] || [ ! -d "${TEST_TMP_DIR:-}" ]; then
    TEST_TMP_DIR="$(mktemp -d -t xaca1933-knowledge-dry-run.XXXXXX)"
    _OWN_TMP=true
else
    _OWN_TMP=false
fi
TEST_TMP_DIR="$(cd "$TEST_TMP_DIR" && pwd -P)"
WORK_DIR="$TEST_TMP_DIR/xaca1933-knowledge-dry-run"
mkdir -p "$WORK_DIR"

cleanup() {
    if [ "${_OWN_TMP:-false}" = true ] && [ -n "${TEST_TMP_DIR:-}" ]; then
        rm -rf "$TEST_TMP_DIR"
    fi
}
trap cleanup EXIT

LABEL="com.aiteamforge.knowledge-sync"
R_STDOUT="$WORK_DIR/r-stdout.txt"
R_STDERR="$WORK_DIR/r-stderr.txt"

# A sandbox HOME with a real ~/knowledge git clone (the installer's gate).
_new_home() {
    local h
    h="$(mktemp -d "$WORK_DIR/home-XXXXXX")"
    mkdir -p "$h/knowledge" "$h/aiteamforge" "$h/Library/LaunchAgents"
    (
        cd "$h/knowledge" || exit 1
        git init -q
        git config user.email test@example.com
        git config user.name "Sandbox"
        echo "fixture" > INDEX.md
        git add -A
        git commit -q -m fixture
    ) >/dev/null 2>&1
    echo "$h"
}

_plist_of()  { echo "$1/Library/LaunchAgents/$LABEL.plist"; }
_script_of() { echo "$1/aiteamforge/scripts/kb-knowledge-sync.sh"; }
_calls_of()  { echo "$1.launchctl-calls"; }   # outside HOME: not in the snapshot

# Run install_knowledge_sync_launchagent in a sandboxed subshell.
# Usage: _run <home> <dry_run true|false> <list_mode loaded|absent|decoy>
# Echoes the exit code. Every launchctl call is appended to _calls_of <home>.
_run() {
    local home_dir="$1" dry="$2" list_mode="$3"
    local calls
    calls="$(_calls_of "$home_dir")"
    (
        set -uo pipefail
        export INSTALL_ROOT="$TAP_ROOT"
        export AITEAMFORGE_HOME="$TAP_ROOT"
        export AITEAMFORGE_DIR="$home_dir/aiteamforge"
        export HOME="$home_dir"
        export KB_KNOWLEDGE_GLOBAL_ROOT="$home_dir/knowledge"
        export DRY_RUN="$dry"
        unset AITEAMFORGE_SKIP_LAUNCHCTL
        export _STUB_CALLS="$calls" _STUB_LIST_MODE="$list_mode"
        launchctl() {
            printf '%s\n' "$*" >> "$_STUB_CALLS"
            if [ "${1:-}" = "list" ]; then
                printf 'PID\tStatus\tLabel\n'
                printf -- '-\t0\tcom.apple.unrelated\n'
                case "$_STUB_LIST_MODE" in
                    loaded) printf -- '-\t0\tcom.aiteamforge.knowledge-sync\n' ;;
                    decoy)  printf -- '-\t0\tcom.aiteamforge.knowledge-sync-old\n' ;;
                esac
            fi
            return 0
        }
        export -f launchctl
        # shellcheck source=../libexec/installers/install-kanban.sh
        source "$INSTALLER" >"$R_STDOUT" 2>"$R_STDERR"
        install_knowledge_sync_launchagent >>"$R_STDOUT" 2>>"$R_STDERR"
    )
    echo $?
}

_mtime() { stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null; }

# Snapshot every path under HOME (excluding the fixture clone's .git, which
# git itself may touch) with type, mtime and content checksum.
_snapshot() {
    local root="$1" p
    find "$root" -path "$root/knowledge/.git" -prune -o -print 2>/dev/null | LC_ALL=C sort | while IFS= read -r p; do
        if [ -f "$p" ]; then
            printf 'f %s %s %s\n' "$p" "$(_mtime "$p")" "$(cksum < "$p")"
        else
            printf 'd %s\n' "$p"
        fi
    done
}

# Backdate everything so any rewrite, even in the same second, changes mtime.
_backdate() { find "$1" -path "$1/knowledge/.git" -prune -o -exec touch -t 202001010000 {} + 2>/dev/null; }

_mutating_calls() { grep -E '^(load|unload|bootstrap|bootout|kickstart|enable|disable)( |$)' "$1" 2>/dev/null; }
_reset_calls() { : > "$(_calls_of "$1")"; }

# Install once for real, then backdate; returns the home dir.
_installed_home() {
    local h
    h="$(_new_home)"
    _run "$h" false absent >/dev/null
    _backdate "$h"
    _reset_calls "$h"
    echo "$h"
}

# ═══════════════════════════════════════════════════════════════════════════
# SELF-TESTS — the detectors can actually catch a write and a reload.
# ═══════════════════════════════════════════════════════════════════════════
test_start "SELFTEST — snapshot diff + call log detect a real (non-dry) install"
S_HOME="$(_new_home)"; _reset_calls "$S_HOME"
S_BEFORE="$(_snapshot "$S_HOME")"
S_RC="$(_run "$S_HOME" false absent)"
S_AFTER="$(_snapshot "$S_HOME")"
if [ "$S_RC" = 0 ] && [ "$S_BEFORE" != "$S_AFTER" ] && [ -f "$(_plist_of "$S_HOME")" ] \
    && _mutating_calls "$(_calls_of "$S_HOME")" | grep -q '^load '; then
    test_pass
else
    test_fail "detector could not see a real install: rc=$S_RC diff=$([ "$S_BEFORE" != "$S_AFTER" ] && echo y || echo n) calls=$(tr '\n' ';' < "$(_calls_of "$S_HOME")")"
fi

# ═══════════════════════════════════════════════════════════════════════════
# DRY-RUN CASES
# ═══════════════════════════════════════════════════════════════════════════
_assert_dry_noop() {   # <label> <home> <list_mode> <expect_regex>
    local name="$1" h="$2" mode="$3" want="$4" before after rc mut
    _reset_calls "$h"
    before="$(_snapshot "$h")"
    rc="$(_run "$h" true "$mode")"
    after="$(_snapshot "$h")"
    mut="$(_mutating_calls "$(_calls_of "$h")")"
    test_start "$name"
    if [ "$rc" = 0 ] && [ "$before" = "$after" ] && [ -z "$mut" ] && grep -qiE "$want" "$R_STDOUT"; then
        test_pass
    else
        test_fail "rc=$rc fs_changed=$([ "$before" != "$after" ] && echo y || echo n) mutating_calls=[$(printf '%s' "$mut" | tr '\n' ';')] diff=$(diff <(echo "$before") <(echo "$after") | head -5 | tr '\n' ' ') out=$(tail -3 "$R_STDOUT" | tr '\n' ' ')"
    fi
}

D1_HOME="$(_new_home)"
_assert_dry_noop "D1 — dry-run, agent absent: writes nothing, no launchctl load/unload, previews the install" \
    "$D1_HOME" absent "dry-run.*would"

D2_HOME="$(_installed_home)"
_assert_dry_noop "D2 — dry-run, agent current: writes nothing, no reload, says already current" \
    "$D2_HOME" loaded "already current"

D3_HOME="$(_installed_home)"
echo "<!-- stale -->" >> "$(_plist_of "$D3_HOME")"
cp "$TAP_ROOT/share/scripts/kb-knowledge-sync.sh" "$WORK_DIR/stale-src" && echo "# stale" >> "$WORK_DIR/stale-src"
cp "$WORK_DIR/stale-src" "$(_script_of "$D3_HOME")"
_backdate "$D3_HOME"
_assert_dry_noop "D3 — dry-run, plist + script stale: writes nothing, no reload, previews the refresh" \
    "$D3_HOME" loaded "dry-run.*would"

# ═══════════════════════════════════════════════════════════════════════════
# REAL-RUN CONTENT GATE
# ═══════════════════════════════════════════════════════════════════════════
R1_HOME="$(_installed_home)"
R1_BEFORE="$(_snapshot "$R1_HOME")"
R1_RC="$(_run "$R1_HOME" false loaded)"
R1_AFTER="$(_snapshot "$R1_HOME")"
R1_MUT="$(_mutating_calls "$(_calls_of "$R1_HOME")")"
test_start "R1 — real run, agent current + loaded: no rewrite, no reload"
if [ "$R1_RC" = 0 ] && [ "$R1_BEFORE" = "$R1_AFTER" ] && [ -z "$R1_MUT" ] && grep -qi "already current" "$R_STDOUT"; then
    test_pass
else
    test_fail "rc=$R1_RC fs_changed=$([ "$R1_BEFORE" != "$R1_AFTER" ] && echo y || echo n) mutating=[$(printf '%s' "$R1_MUT" | tr '\n' ';')] out=$(tail -3 "$R_STDOUT" | tr '\n' ' ')"
fi

R2_HOME="$(_installed_home)"
R2_PLIST="$(_plist_of "$R2_HOME")"
cp "$R2_PLIST" "$WORK_DIR/r2-good.plist"
echo "<!-- stale -->" >> "$R2_PLIST"; _backdate "$R2_HOME"
R2_RC="$(_run "$R2_HOME" false loaded)"
R2_MUT="$(_mutating_calls "$(_calls_of "$R2_HOME")")"
test_start "R2 — real run, plist stale: plist re-rendered and the job reloaded"
if [ "$R2_RC" = 0 ] && cmp -s "$R2_PLIST" "$WORK_DIR/r2-good.plist" && printf '%s\n' "$R2_MUT" | grep -q '^load '; then
    test_pass
else
    test_fail "rc=$R2_RC plist_restored=$(cmp -s "$R2_PLIST" "$WORK_DIR/r2-good.plist" && echo y || echo n) mutating=[$(printf '%s' "$R2_MUT" | tr '\n' ';')]"
fi

R3_HOME="$(_installed_home)"
R3_SCRIPT="$(_script_of "$R3_HOME")"; R3_PLIST="$(_plist_of "$R3_HOME")"
cp "$WORK_DIR/stale-src" "$R3_SCRIPT"; _backdate "$R3_HOME"
R3_PLIST_M="$(_mtime "$R3_PLIST")"
R3_RC="$(_run "$R3_HOME" false loaded)"
R3_MUT="$(_mutating_calls "$(_calls_of "$R3_HOME")")"
test_start "R3 — real run, only the script stale: script refreshed (+x), plist untouched, NO reload"
if [ "$R3_RC" = 0 ] && cmp -s "$R3_SCRIPT" "$TAP_ROOT/share/scripts/kb-knowledge-sync.sh" && [ -x "$R3_SCRIPT" ] \
    && [ "$(_mtime "$R3_PLIST")" = "$R3_PLIST_M" ] && [ -z "$R3_MUT" ]; then
    test_pass
else
    test_fail "rc=$R3_RC script_fresh=$(cmp -s "$R3_SCRIPT" "$TAP_ROOT/share/scripts/kb-knowledge-sync.sh" && echo y || echo n) plist_mtime_same=$([ "$(_mtime "$R3_PLIST")" = "$R3_PLIST_M" ] && echo y || echo n) mutating=[$(printf '%s' "$R3_MUT" | tr '\n' ';')]"
fi

R4_HOME="$(_installed_home)"
R4_PLIST_M="$(_mtime "$(_plist_of "$R4_HOME")")"
R4_RC="$(_run "$R4_HOME" false absent)"
R4_MUT="$(_mutating_calls "$(_calls_of "$R4_HOME")")"
test_start "R4 — real run, files current but label NOT loaded: job loaded, plist not rewritten"
if [ "$R4_RC" = 0 ] && printf '%s\n' "$R4_MUT" | grep -q '^load ' && [ "$(_mtime "$(_plist_of "$R4_HOME")")" = "$R4_PLIST_M" ]; then
    test_pass
else
    test_fail "rc=$R4_RC mutating=[$(printf '%s' "$R4_MUT" | tr '\n' ';')] plist_mtime_same=$([ "$(_mtime "$(_plist_of "$R4_HOME")")" = "$R4_PLIST_M" ] && echo y || echo n)"
fi

R5_HOME="$(_installed_home)"
R5_RC="$(_run "$R5_HOME" false decoy)"
R5_MUT="$(_mutating_calls "$(_calls_of "$R5_HOME")")"
test_start "R5 — loaded check is an exact label match: a '…knowledge-sync-old' label does not count"
if [ "$R5_RC" = 0 ] && printf '%s\n' "$R5_MUT" | grep -q '^load '; then
    test_pass
else
    test_fail "rc=$R5_RC mutating=[$(printf '%s' "$R5_MUT" | tr '\n' ';')] (expected a load: decoy label must not satisfy the loaded check)"
fi

# ═══════════════════════════════════════════════════════════════════════════
# E1 — the OPERATOR path: update_knowledge_sync, extracted verbatim from
# aiteamforge-upgrade.sh, run with a NON-exported DRY_RUN=true (exactly how
# `aiteamforge upgrade --dry-run` sets it). Proves the flag reaches the
# installer through update_knowledge_sync's subshell, not just when a test
# exports it directly.
# ═══════════════════════════════════════════════════════════════════════════
UPGRADE="$TAP_ROOT/libexec/commands/aiteamforge-upgrade.sh"
E1_FN="$(awk '/^update_knowledge_sync\(\) \{/{p=1} p{print} p&&/^\}/{exit}' "$UPGRADE")"
test_start "E1 — anti-vacuity: update_knowledge_sync extracted from aiteamforge-upgrade.sh"
if printf '%s\n' "$E1_FN" | grep -q 'install_knowledge_sync_launchagent'; then
    test_pass
else
    test_fail "could not extract update_knowledge_sync from $UPGRADE"
fi

_run_upgrade_fn() {   # <home> <dry true|false>
    local home_dir="$1" dry="$2"
    (
        unset AITEAMFORGE_SKIP_LAUNCHCTL DRY_RUN
        HOME="$home_dir"; export HOME
        KB_KNOWLEDGE_GLOBAL_ROOT="$home_dir/knowledge"; export KB_KNOWLEDGE_GLOBAL_ROOT
        # Read by the eval'd update_knowledge_sync below.
        # shellcheck disable=SC2034
        LIBEXEC_DIR="$TAP_ROOT/libexec"
        # shellcheck disable=SC2034
        WORKING_DIR="$home_dir/aiteamforge"
        # shellcheck disable=SC2034
        FRAMEWORK_DIR="$TAP_ROOT"
        DRY_RUN="$dry"      # deliberately NOT exported, as in the upgrade script
        _STUB_CALLS="$(_calls_of "$home_dir")"; export _STUB_CALLS
        launchctl() {
            printf '%s\n' "$*" >> "$_STUB_CALLS"
            return 0
        }
        print_section() { echo "== $*"; }
        print_info()    { echo "$*"; }
        print_success() { echo "$*"; }
        print_warning() { echo "$*"; }
        eval "$E1_FN"
        update_knowledge_sync
    ) >"$R_STDOUT" 2>"$R_STDERR"
    echo $?
}

E1_HOME="$(_new_home)"; _backdate "$E1_HOME"; _reset_calls "$E1_HOME"
E1_BEFORE="$(_snapshot "$E1_HOME")"
E1_RC="$(_run_upgrade_fn "$E1_HOME" true)"
E1_AFTER="$(_snapshot "$E1_HOME")"
E1_MUT="$(_mutating_calls "$(_calls_of "$E1_HOME")")"
test_start "E1 — update_knowledge_sync under upgrade --dry-run: writes nothing, no load/unload"
if [ "$E1_RC" = 0 ] && [ "$E1_BEFORE" = "$E1_AFTER" ] && [ -z "$E1_MUT" ] && grep -q '\[dry-run\] would' "$R_STDOUT"; then
    test_pass
else
    test_fail "rc=$E1_RC fs_changed=$([ "$E1_BEFORE" != "$E1_AFTER" ] && echo y || echo n) mutating=[$(printf '%s' "$E1_MUT" | tr '\n' ';')] out=$(tr '\n' ' ' < "$R_STDOUT" | cut -c1-300)"
fi

E2_RC="$(_run_upgrade_fn "$E1_HOME" false)"
test_start "E2 — control: the same path with DRY_RUN=false does install (E1 is not vacuous)"
if [ "$E2_RC" = 0 ] && [ -f "$(_plist_of "$E1_HOME")" ] && _mutating_calls "$(_calls_of "$E1_HOME")" | grep -q '^load '; then
    test_pass
else
    test_fail "rc=$E2_RC plist=$([ -f "$(_plist_of "$E1_HOME")" ] && echo y || echo n) out=$(tr '\n' ' ' < "$R_STDOUT" | cut -c1-300)"
fi

if [ -n "${_PASS_COUNT+x}" ]; then
    echo ""
    echo "XACA-1933 knowledge-sync dry-run tests: ${_PASS_COUNT} passed, ${_FAIL_COUNT} failed"
    [ "${_FAIL_COUNT:-0}" -eq 0 ] || exit 1
fi
exit 0
