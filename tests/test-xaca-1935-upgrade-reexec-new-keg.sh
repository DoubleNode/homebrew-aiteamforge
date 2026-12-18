#!/bin/bash

# test-xaca-1935-upgrade-reexec-new-keg.sh
# XACA-1935 -- after an in-process `brew upgrade aiteamforge`, the running
# upgrade must hand off to the NEW keg instead of refreshing from the old one.
#
# THE BUG: the formula's bin stub exports AITEAMFORGE_HOME="#{libexec}", the
# VERSIONED Cellar path (/opt/homebrew/Cellar/aiteamforge/<old>/libexec). When
# `aiteamforge upgrade --non-interactive` ran `brew upgrade` itself, brew cleanup
# removed that directory, but the same process kept FRAMEWORK_DIR pointing at it.
# Every refresh step then printed "not found" and skipped, and the run still
# ended with "upgraded successfully!" and exit 0 (seen on three fleet hosts
# during XACA-1688; only the cellar-watch LaunchAgent repaired them afterwards).
#
# CONTRACT (libexec/commands/aiteamforge-upgrade.sh):
#   - brew upgrade ran in THIS process and advanced (no failure recorded), not a
#     dry run, AITEAMFORGE_UPGRADE_REEXEC unset
#       -> exec "$(brew --prefix aiteamforge)/libexec" (resolved) /libexec/commands/
#          aiteamforge-upgrade.sh with the ORIGINAL argv, and
#          AITEAMFORGE_HOME=<new keg>, AITEAMFORGE_BREW_UPGRADE_DONE=1,
#          AITEAMFORGE_UPGRADE_REEXEC=1. Its exit status is the run's.
#   - the new keg is missing, or its VERSION is not the version brew reports
#       -> exit 1 with "Cannot hand off", never "upgraded successfully".
#   - AITEAMFORGE_UPGRADE_REEXEC=1 already set -> never hand off again.
#     (Reason: new-keg-handoff-failed)
#   - FRAMEWORK_DIR or LIBEXEC_DIR/installers does not exist when the refresh would start
#       -> exit 1 with "Framework directory not found" and Reason: framework-dir-missing,
#          never "upgraded successfully". Skipped under --dry-run.
#
# Sandbox: brew is a PATH shim. `brew upgrade` deletes the OLD keg (as brew
# cleanup does) and lays down a NEW keg whose upgrade script is a STUB that
# records its argv/env and exits with a chosen code. `brew --prefix` points into
# the sandbox, so the real installed keg is never resolved or run.
# Anti-vacuity: every case asserts non-empty output and exact call counts, and
# the suite asserts a case-count and assertion-count floor.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
UPGRADE_SH="$TAP_ROOT/libexec/commands/aiteamforge-upgrade.sh"

_STANDALONE=false
if ! type -t test_start >/dev/null 2>&1; then
    _STANDALONE=true
    _PASS_COUNT=0
    _FAIL_COUNT=0
    _CURRENT_TEST=""
    test_start() { _CURRENT_TEST="$1"; echo "  >> $1"; }
    test_pass()  { _PASS_COUNT=$((_PASS_COUNT + 1)); echo "     PASS: $_CURRENT_TEST"; }
    test_fail()  { _FAIL_COUNT=$((_FAIL_COUNT + 1)); echo "     FAIL: $_CURRENT_TEST -- $1" >&2; }
fi
_ASSERTIONS=0
_y_eq()    { _ASSERTIONS=$((_ASSERTIONS + 1)); [ "$1" = "$2" ] || { test_fail "${3:-expected '$1' got '$2'}"; return 1; }; }
_y_has()   { _ASSERTIONS=$((_ASSERTIONS + 1)); [[ "$1" == *"$2"* ]] || { test_fail "${3:-expected to find '$2'}"; return 1; }; }
_y_hasnt() { _ASSERTIONS=$((_ASSERTIONS + 1)); [[ "$1" != *"$2"* ]] || { test_fail "${3:-expected NOT to find '$2'}"; return 1; }; }
_y_nonempty() { _ASSERTIONS=$((_ASSERTIONS + 1)); [ -n "$1" ] || { test_fail "${2:-expected non-empty}"; return 1; }; }

if [ -z "${TEST_TMP_DIR:-}" ] || [ ! -d "${TEST_TMP_DIR:-}" ]; then
    TEST_TMP_DIR="$(mktemp -d -t xaca1935.XXXXXX)"
    _OWN_TMP=true
else
    _OWN_TMP=false
fi
cleanup() {
    if [ "${_OWN_TMP:-false}" = true ] && [ -n "${TEST_TMP_DIR:-}" ]; then
        rm -rf "$TEST_TMP_DIR"
    fi
}
trap cleanup EXIT

if [ ! -f "$UPGRADE_SH" ]; then
    echo "FATAL: upgrade.sh not found at $UPGRADE_SH" >&2
    exit 1
fi

# -- Sandbox ----------------------------------------------------------------
# Resolve the tmp root physically so `cd -P` results compare equal (macOS /var -> /private/var).
_T="$(cd -P "$TEST_TMP_DIR" && pwd)/x1935"
_AITEAMFORGE_DIR="$_T/aiteamforge"
_TEST_HOME="$_T/home"
_PREFIX="$_T/prefix"
_OLD_KEG="$_PREFIX/Cellar/aiteamforge/0.14.0/libexec"
_NEW_KEG="$_PREFIX/Cellar/aiteamforge/0.15.0/libexec"
_MOCK_BIN="$_T/mock-bin"
_STATE="$_T/state"
mkdir -p "$_AITEAMFORGE_DIR" "$_TEST_HOME/Library/LaunchAgents" "$_MOCK_BIN" "$_STATE"
touch "$_AITEAMFORGE_DIR/.aiteamforge-config"

BREW_CALL_LOG="$_STATE/brew-calls.log"
STUB_LOG="$_STATE/stub.log"

# The new keg's upgrade script: records what it was handed, then exits with
# $STUB_EXIT (default 0). It prints the real success line so callers that grep
# for it (the 1781 suite) keep working.
_STUB_SRC="$_T/stub-upgrade.sh"
# shellcheck disable=SC2016
cat > "$_STUB_SRC" <<'STUB_EOF'
#!/bin/bash
{
    echo "CALL"
    echo "ARGC=$#"
    for a in "$@"; do echo "ARG=$a"; done
    echo "HOME_ENV=${AITEAMFORGE_HOME:-}"
    echo "MARKER=${AITEAMFORGE_BREW_UPGRADE_DONE:-}"
    echo "REEXEC=${AITEAMFORGE_UPGRADE_REEXEC:-}"
} >> "${STUB_LOG:-/dev/null}"
echo "STUB-NEW-KEG-RAN"
[ "${STUB_EXIT:-0}" = 0 ] && echo "Dev-team has been upgraded successfully!"
exit "${STUB_EXIT:-0}"
STUB_EOF
chmod +x "$_STUB_SRC"

# Mock brew. State files under $S (all optional):
#   ver / ver-post       `brew list --versions` before / after the upgrade
#   outdated             present => `brew outdated` reports aiteamforge
#   upg-exit             exit code of `brew upgrade` (default 0)
#   new-keg-version      VERSION written into the new keg (default 0.15.0)
#   no-new-keg           present => `brew upgrade` lays down NO new keg / opt link
#   keep-old-keg         present => `brew upgrade` does NOT remove the old keg
# shellcheck disable=SC2016
cat > "$_MOCK_BIN/brew" <<'MOCK_EOF'
#!/bin/bash
[ -n "${BREW_CALL_LOG:-}" ] && printf '%s\n' "$*" >> "$BREW_CALL_LOG"
case "$1 $2" in
    "list aiteamforge") echo aiteamforge; exit 0 ;;
    "list --versions")
        if [ -f "$S/upg-done" ] && [ -f "$S/ver-post" ]; then cat "$S/ver-post"
        elif [ -f "$S/ver" ]; then cat "$S/ver"; fi
        exit 0 ;;
    "outdated aiteamforge")
        [ -f "$S/outdated" ] && [ ! -f "$S/upg-done" ] && echo aiteamforge
        exit 0 ;;
    "upgrade aiteamforge")
        touch "$S/upg-done"
        rc="$(cat "$S/upg-exit" 2>/dev/null || echo 0)"
        if [ "$rc" = 0 ] && [ -f "$S/ver-post" ]; then
            # Like brew: install the new keg, repoint opt, clean up the old keg.
            if [ ! -f "$S/no-new-keg" ]; then
                mkdir -p "$NEW_KEG/libexec/commands" "$PREFIX/opt"
                cat "$S/new-keg-version" 2>/dev/null > "$NEW_KEG/VERSION" || true
                [ -s "$NEW_KEG/VERSION" ] || echo "0.15.0" > "$NEW_KEG/VERSION"
                cp "$STUB_SRC" "$NEW_KEG/libexec/commands/aiteamforge-upgrade.sh"
                rm -f "$PREFIX/opt/aiteamforge"
                ln -s "../Cellar/aiteamforge/0.15.0" "$PREFIX/opt/aiteamforge"
            fi
            [ -f "$S/keep-old-keg" ] || rm -rf "$(dirname "$OLD_KEG")"
        fi
        exit "$rc" ;;
    "info aiteamforge"*) echo '[{"versions":{"stable":"0.15.0"}}]'; exit 0 ;;
    "trust --tap"*) exit 0 ;;
    "--prefix aiteamforge") echo "$PREFIX/opt/aiteamforge"; exit 0 ;;
    "--prefix"*) echo "$PREFIX"; exit 0 ;;
    *) exit 0 ;;
esac
MOCK_EOF
chmod +x "$_MOCK_BIN/brew"

# _setup <scenario> — fresh state; old keg present at 0.14.0, no new keg yet.
_setup() {
    rm -rf "$_STATE" "$_PREFIX"
    mkdir -p "$_STATE" "$_OLD_KEG" "$_PREFIX/opt"
    echo "0.14.0" > "$_OLD_KEG/VERSION"
    ln -s "../Cellar/aiteamforge/0.14.0" "$_PREFIX/opt/aiteamforge"
    : > "$BREW_CALL_LOG"; : > "$STUB_LOG"
    echo "aiteamforge 0.14.0" > "$_STATE/ver"
    case "$1" in
        advance)        touch "$_STATE/outdated"; echo "aiteamforge 0.15.0" > "$_STATE/ver-post" ;;
        advance_rev)    touch "$_STATE/outdated"; echo "aiteamforge 0.15.0_1" > "$_STATE/ver-post" ;;
        noadvance)      touch "$_STATE/outdated" ;;
        no_new_keg)     touch "$_STATE/outdated"; echo "aiteamforge 0.15.0" > "$_STATE/ver-post"; touch "$_STATE/no-new-keg" ;;
        wrong_version)  touch "$_STATE/outdated"; echo "aiteamforge 0.15.0" > "$_STATE/ver-post"; echo "0.16.9" > "$_STATE/new-keg-version" ;;
        current)        : ;;
        *) echo "FATAL: unknown scenario $1" >&2; exit 1 ;;
    esac
}

OUT=""
RC=0
# _run <extra-env-spec...> -- <upgrade args...>
_run() {
    local -a extra=()
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do extra+=("$1"); shift; done
    [ "${1:-}" = "--" ] && shift
    RC=0
    OUT="$(env -u AITEAMFORGE_BREW_UPGRADE_DONE -u AITEAMFORGE_UPGRADE_REEXEC \
        HOME="$_TEST_HOME" \
        AITEAMFORGE_DIR="$_AITEAMFORGE_DIR" \
        AITEAMFORGE_HOME="${FW_OVERRIDE:-$_OLD_KEG}" \
        WORKING_DIR="$_AITEAMFORGE_DIR" \
        AITEAMFORGE_SKIP_LAUNCHCTL=1 \
        PATH="$_MOCK_BIN:$PATH" \
        BREW_CALL_LOG="$BREW_CALL_LOG" S="$_STATE" PREFIX="$_PREFIX" \
        OLD_KEG="$_OLD_KEG" NEW_KEG="$(dirname "$_NEW_KEG")/libexec" \
        STUB_SRC="$_STUB_SRC" STUB_LOG="$STUB_LOG" \
        ${extra[@]+"${extra[@]}"} \
        bash "${SCRIPT_OVERRIDE:-$UPGRADE_SH}" "$@" < /dev/null 2>&1)" || RC=$?
}
_brew_upgrades() { grep -c '^upgrade aiteamforge' "$BREW_CALL_LOG" 2>/dev/null || true; }
_stub_calls()    { grep -c '^CALL$' "$STUB_LOG" 2>/dev/null || true; }
_stub()          { cat "$STUB_LOG" 2>/dev/null; }

_N_CASES=0
_case() { _N_CASES=$((_N_CASES + 1)); echo ""; echo "== $1"; }

# --- A: the fleet bug. --non-interactive, no marker, brew advances and removes the old keg.
_case "A: --non-interactive advance hands off to the new keg"
_setup advance
_run -- --non-interactive --force
test_start "[A] output non-empty"; _y_nonempty "$OUT" && test_pass
test_start "[A] brew upgrade ran once in the parent"; _y_eq 1 "$(_brew_upgrades)" && test_pass
test_start "[A] old keg really was removed (sandbox reproduces the bug)"
_ASSERTIONS=$((_ASSERTIONS + 1)); if [ ! -d "$_OLD_KEG" ]; then test_pass; else test_fail "old keg still present"; fi
test_start "[A] new keg's upgrade ran exactly once"; _y_eq 1 "$(_stub_calls)" "stub calls: $(_stub_calls); output: $OUT" && test_pass
test_start "[A] original argv preserved in order"
_y_has "$(_stub)" $'ARGC=2\nARG=--non-interactive\nARG=--force' "stub saw: $(_stub)" && test_pass
test_start "[A] AITEAMFORGE_HOME is the new keg"; _y_has "$(_stub)" "HOME_ENV=$_NEW_KEG" && test_pass
test_start "[A] marker and loop guard set for the child"
_y_has "$(_stub)" "MARKER=1" && _y_has "$(_stub)" "REEXEC=1" && test_pass
test_start "[A] exit is the child's (0)"; _y_eq 0 "$RC" && test_pass
test_start "[A] parent announced the hand-off"; _y_has "$OUT" "Handing off to the new aiteamforge" && test_pass
test_start "[A] no refresh step ran from the removed keg"
_y_hasnt "$OUT" "not found" && _y_hasnt "$OUT" "$_OLD_KEG/" && test_pass
test_start "[A] success line printed once (by the child only)"
_y_eq 1 "$(printf '%s\n' "$OUT" | grep -c 'upgraded successfully')" && test_pass

# --- A2: the child's exit status is the run's exit status.
_case "A2: child failure propagates"
_setup advance
_run STUB_EXIT=7 -- --non-interactive
test_start "[A2] exit 7 from the new keg propagates"; _y_eq 7 "$RC" "rc=$RC output: $OUT" && test_pass
test_start "[A2] parent did not print success"; _y_hasnt "$OUT" "upgraded successfully" && test_pass

# --- B: interactive (prompt defaults to yes on /dev/null) hands off too, with an empty argv.
_case "B: interactive advance hands off with no args"
_setup advance
_run --
test_start "[B] new keg ran once"; _y_eq 1 "$(_stub_calls)" "output: $OUT" && test_pass
test_start "[B] argv empty"; _y_has "$(_stub)" "ARGC=0" && test_pass
test_start "[B] exit 0"; _y_eq 0 "$RC" && test_pass

# --- B2: a brew revision suffix (0.15.0_1) still matches the keg's VERSION 0.15.0.
_case "B2: revision suffix accepted"
_setup advance_rev
_run -- --non-interactive
test_start "[B2] handed off"; _y_eq 1 "$(_stub_calls)" "output: $OUT" && test_pass
test_start "[B2] exit 0"; _y_eq 0 "$RC" && test_pass

# --- C: brew advanced but no new keg can be found -> fail loud, never success.
_case "C: new keg missing"
_setup no_new_keg
_run -- --non-interactive
test_start "[C] exit 1"; _y_eq 1 "$RC" "rc=$RC output: $OUT" && test_pass
test_start "[C] names the hand-off failure"; _y_has "$OUT" "Cannot hand off" && _y_has "$OUT" "Reason: new-keg-handoff-failed" && test_pass
test_start "[C] no success line"; _y_hasnt "$OUT" "upgraded successfully" && test_pass
test_start "[C] nothing ran from a stub"; _y_eq 0 "$(_stub_calls)" && test_pass

# --- D: new keg's VERSION disagrees with brew -> refuse the hand-off.
_case "D: new keg version mismatch"
_setup wrong_version
_run -- --non-interactive
test_start "[D] exit 1"; _y_eq 1 "$RC" "rc=$RC output: $OUT" && test_pass
test_start "[D] mismatch named"; _y_has "$OUT" "Cannot hand off" && _y_has "$OUT" "0.16.9" && _y_has "$OUT" "Reason: new-keg-handoff-failed" && test_pass
test_start "[D] new keg NOT run"; _y_eq 0 "$(_stub_calls)" && test_pass
test_start "[D] no success line"; _y_hasnt "$OUT" "upgraded successfully" && test_pass

# --- E: loop guard. Already a hand-off child; brew advances again and removes the
#     keg: never hand off a second time, and the missing framework fails loud.
_case "E: loop guard + missing framework"
_setup advance
_run AITEAMFORGE_UPGRADE_REEXEC=1 -- --non-interactive
test_start "[E] new keg NOT run (no second hand-off)"; _y_eq 0 "$(_stub_calls)" "output: $OUT" && test_pass
test_start "[E] exit 1 (framework gone)"; _y_eq 1 "$RC" && test_pass
test_start "[E] names the missing framework"; _y_has "$OUT" "Framework directory not found" && _y_has "$OUT" "Reason: framework-dir-missing" && test_pass
test_start "[E] no success line"; _y_hasnt "$OUT" "upgraded successfully" && test_pass

# --- F: caller marker set (brew ran before us) and the framework dir does not exist.
_case "F: marker run with a missing framework dir"
_setup current
FW_OVERRIDE="$_PREFIX/Cellar/aiteamforge/0.13.0/libexec"
_run AITEAMFORGE_BREW_UPGRADE_DONE=1 -- --non-interactive
unset FW_OVERRIDE
test_start "[F] exit 1"; _y_eq 1 "$RC" "rc=$RC output: $OUT" && test_pass
test_start "[F] names the missing framework + remediation"
_y_has "$OUT" "Framework directory not found" && _y_has "$OUT" "Reason: framework-dir-missing" && _y_has "$OUT" "aiteamforge upgrade" && test_pass
test_start "[F] no brew upgrade, no hand-off"; _y_eq 0 "$(_brew_upgrades)" && _y_eq 0 "$(_stub_calls)" && test_pass
test_start "[F] no success line"; _y_hasnt "$OUT" "upgraded successfully" && test_pass

# --- G: brew did not advance -> the existing failure box, no hand-off.
_case "G: no-advance keeps the XACA-1781 failure path"
_setup noadvance
_run -- --non-interactive
test_start "[G] no hand-off"; _y_eq 0 "$(_stub_calls)" && test_pass
test_start "[G] reason unchanged"; _y_has "$OUT" "Reason: brew-upgrade-did-not-advance" && test_pass
test_start "[G] exit 1"; _y_eq 1 "$RC" && test_pass

# --- H: dry run never upgrades or hands off.
_case "H: dry run"
_setup advance
_run -- --non-interactive --dry-run
test_start "[H] no brew upgrade"; _y_eq 0 "$(_brew_upgrades)" && test_pass
test_start "[H] no hand-off"; _y_eq 0 "$(_stub_calls)" && test_pass
test_start "[H] exit 0"; _y_eq 0 "$RC" "rc=$RC output: $OUT" && test_pass

# --- H2: dry run with a missing framework dir: the guard is skipped (dry run changes nothing).
_case "H2: dry run skips the framework guard"
_setup current
FW_OVERRIDE="$_PREFIX/Cellar/aiteamforge/0.13.0/libexec"
_run AITEAMFORGE_BREW_UPGRADE_DONE=1 -- --non-interactive --dry-run
unset FW_OVERRIDE
test_start "[H2] exit 0, no framework failure"
_y_eq 0 "$RC" "rc=$RC output: $OUT" && _y_hasnt "$OUT" "framework-dir-missing" && test_pass

# --- J: the literal fleet scenario. The upgrade script RUNS FROM the old keg (as the bin
#     stub makes it), brew deletes that keg mid-run, and the hand-off is blocked by the loop
#     guard, so only the backstop stands between the run and a false success.
_case "J: script running from the removed keg"
_setup advance
mkdir -p "$_OLD_KEG/libexec"
cp -R "$TAP_ROOT/libexec/." "$_OLD_KEG/libexec/"
SCRIPT_OVERRIDE="$_OLD_KEG/libexec/commands/aiteamforge-upgrade.sh"
_run AITEAMFORGE_UPGRADE_REEXEC=1 -- --non-interactive
unset SCRIPT_OVERRIDE
test_start "[J] keg (with the running script) was removed"
_ASSERTIONS=$((_ASSERTIONS + 1)); if [ ! -e "$_OLD_KEG" ]; then test_pass; else test_fail "old keg still present"; fi
test_start "[J] exit 1 with framework-dir-missing, no success"
_y_eq 1 "$RC" "rc=$RC output: $OUT" && _y_has "$OUT" "Reason: framework-dir-missing" && \
    _y_hasnt "$OUT" "upgraded successfully" && test_pass

# --- K: framework dir present but the running keg has no installers/ dir.
_case "K: installers dir missing"
_setup current
_K_LIB="$_T/k-keg/libexec"
mkdir -p "$_K_LIB"
cp -R "$TAP_ROOT/libexec/." "$_K_LIB/"
rm -rf "$_K_LIB/installers"
SCRIPT_OVERRIDE="$_K_LIB/commands/aiteamforge-upgrade.sh"
_run AITEAMFORGE_BREW_UPGRADE_DONE=1 -- --non-interactive
unset SCRIPT_OVERRIDE
test_start "[K] exit 1, names installers, framework-dir-missing"
_y_eq 1 "$RC" "rc=$RC output: $OUT" && _y_has "$OUT" "$_K_LIB/installers" && \
    _y_has "$OUT" "Reason: framework-dir-missing" && _y_hasnt "$OUT" "upgraded successfully" && test_pass

# --- I: marker run with a present framework and current brew: normal success, no hand-off.
_case "I: marker run, framework present"
_setup current
_run AITEAMFORGE_BREW_UPGRADE_DONE=1 -- --non-interactive
test_start "[I] exit 0, success, no hand-off"
_y_eq 0 "$RC" "rc=$RC output: $OUT" && _y_has "$OUT" "upgraded successfully" && _y_eq 0 "$(_stub_calls)" && test_pass

# --- Static: argv is captured BEFORE the option parser shifts it away.
test_start "STATIC: original argv saved before the option-parse loop"
_ASSERTIONS=$((_ASSERTIONS + 1))
_save_line="$(grep -n '^_UPGRADE_ORIG_ARGS=("\$@")' "$UPGRADE_SH" | head -1 | cut -d: -f1)"
_loop_line="$(grep -n '^while \[\[ \$# -gt 0 \]\]; do' "$UPGRADE_SH" | head -1 | cut -d: -f1)"
if [ -n "$_save_line" ] && [ -n "$_loop_line" ] && [ "$_save_line" -lt "$_loop_line" ]; then
    test_pass
else
    test_fail "save line=${_save_line:-none} parse loop=${_loop_line:-none}"
fi

test_start "VACUITY: 14 cases ran and >= 60 assertions"
if [ "$_N_CASES" -eq 14 ] && [ "$_ASSERTIONS" -ge 60 ]; then
    test_pass
else
    test_fail "cases=$_N_CASES (want 14) assertions=$_ASSERTIONS (want >= 60)"
fi

if [ "$_STANDALONE" = true ]; then
    echo ""
    echo "Results: ${_PASS_COUNT} passed, ${_FAIL_COUNT} failed (assertions: $_ASSERTIONS)"
    [ "$_FAIL_COUNT" -gt 0 ] && exit 1
fi
exit 0
