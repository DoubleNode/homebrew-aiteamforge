#!/bin/bash
# test-xaca-2115-live-launchagents.sh
#
# Tests must not be able to remove the user's live LaunchAgents or kill live
# LCARS servers. Covers, with fakes only:
#   1  test-integration.sh keeps `aiteamforge stop` away from launchd/processes
#   2  the runner's launchctl guard (tests/lib/launchctl-guard.sh)
#   3  leak_guard_assert acts only on jobs loaded from the suite's own sandbox
#   4  _aitf_launchctl refuses to unload a job loaded from another plist
#   5  `aiteamforge stop` does not misread a loaded agent as "not loaded"
#   6  static ratchet over tests/*.sh
#
# Every behaviour also has a mutation sentinel (M*): the old code is put back in
# a throwaway copy, the copy is shown to really differ, and the same check must
# then go red.
#
# SAFETY: nothing here can reach real launchd or real processes, not even the
# mutants. "The real launchctl" and "the real pgrep" are fakes placed first on
# PATH, _LEAK_GUARD_LAUNCHCTL_BIN points at the fake, and HOME is a sandbox.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
# Taken here, not inside a function: under bash 3.2 BASH_SOURCE[0] is wrong in a
# function when the runner's exported functions are in the environment.
SELF="$(basename "${BASH_SOURCE[0]}")"

_OWN_TMP=false
if [ -z "${TEST_TMP_DIR:-}" ] || [ ! -d "${TEST_TMP_DIR:-}" ]; then
  TEST_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/xaca2115-test.XXXXXX")" || exit 1
  export TEST_TMP_DIR
  _OWN_TMP=true
fi
trap '[ "$_OWN_TMP" = true ] && rm -rf "$TEST_TMP_DIR"' EXIT

if ! type -t test_start >/dev/null 2>&1; then
  test_start() { _cur="$1"; }
  test_pass()  { echo "PASS: $_cur"; }
  test_fail()  { echo "FAIL: $_cur -- $1" >&2; }
fi

FAILS=0
CHECKS=0
# ok <name> <command...>   passes when the command succeeds
ok() {
  local name="$1"; shift
  CHECKS=$((CHECKS + 1))
  test_start "$name"
  if "$@"; then test_pass; else FAILS=$((FAILS + 1)); test_fail "[$*] ${DETAIL:-}"; fi
}
no()   { ! "$@"; }
has()  { grep -qF -- "$2" "$1"; }          # has <file> <text>
hasnt() { ! grep -qF -- "$2" "$1"; }

WORK="$TEST_TMP_DIR/work"
FAKE_BIN="$WORK/fake-bin"
export HOME="$WORK/home"
LA="$HOME/Library/LaunchAgents"
mkdir -p "$FAKE_BIN" "$LA" "$WORK/tmp-real"
# Nested runs get a TMPDIR reached through a symlink, so launchd-style physical
# paths differ from the runner's spelling on Linux too (macOS: /var is one).
ln -s "$WORK/tmp-real" "$WORK/tmp"

# ── Fakes ──────────────────────────────────────────────────────────────────
export FAKE_STATE="$WORK/jobs"       # label|path, one per loaded job
export FAKE_LOG="$WORK/calls.log"    # every call except read-only ones
cat > "$FAKE_BIN/launchctl" <<'EOF'
#!/bin/bash
# Fake launchd. FAKE_LIST_FAILS=1: `list` errors. An empty path in the state
# file: the job is loaded but `print` does not say from where.
case "$1" in
  list)
    [ "${FAKE_LIST_FAILS:-}" = 1 ] && exit 1
    printf 'PID\tStatus\tLabel\n'
    awk -F'|' '{ printf "-\t0\t%s\n", $1 }' "$FAKE_STATE"
    if [ "${FAKE_LIST_LONG:-}" = 1 ]; then
      awk 'BEGIN { for (i = 0; i < 300000; i++) printf "-\t0\tcom.example.filler.%d\n", i }' || exit 141   # die of SIGPIPE like the real binary
    fi ;;
  print)
    label="${2##*/}"
    line="$(grep "^$label|" "$FAKE_STATE")" || exit 113
    printf '%s = {\n\tactive count = 0\n' "$2"
    [ -n "${line#*|}" ] && printf '\tpath = %s\n' "${line#*|}"
    printf '\ttype = LaunchAgent\n\tstdout path = /dev/null\n}\n' ;;
  bootout)
    echo "$*" >> "$FAKE_LOG"
    grep -v "^${2##*/}|" "$FAKE_STATE" > "$FAKE_STATE.tmp"
    mv "$FAKE_STATE.tmp" "$FAKE_STATE" ;;
  *) echo "$*" >> "$FAKE_LOG" ;;
esac
exit 0
EOF
export FAKE_PROC_LOG="$WORK/process-calls.log"
for t in pgrep pkill killall; do
  printf '#!/bin/bash\necho "%s $*" >> "$FAKE_PROC_LOG"\nexit 1\n' "$t" > "$FAKE_BIN/$t"
done
# setup --dry-run really calls `brew trust` (known, not this suite's subject).
printf '#!/bin/bash\nexit 0\n' > "$FAKE_BIN/brew"
chmod +x "$FAKE_BIN"/*

reset_fakes() { : > "$FAKE_STATE"; : > "$FAKE_LOG"; : > "$FAKE_PROC_LOG"; }

# mutant <name> <file under tap root> <sed -E script>
# Copies tests/ runner+lib (or one file) and applies the edit. Fails the suite
# if the edit changed nothing, because then the sentinel proves nothing.
mutate() { # <src> <dst> <sed script>
  mkdir -p "$(dirname "$2")"
  sed -E "$3" "$1" > "$2"
  chmod +x "$2"
  ! cmp -s "$1" "$2"
}
copy_runner() { # <dst dir>
  mkdir -p "$1/lib"
  cp "$SCRIPT_DIR/test-runner.sh" "$1/test-runner.sh"
  cp "$SCRIPT_DIR"/lib/*.sh "$1/lib/"
}

# nested <runner> <out> <suite...>   runs suites in a fresh runner on the fakes
nested() {
  local runner="$1" out="$2"; shift 2
  (
    unset AITEAMFORGE_LAUNCHCTL_GUARD_ACTIVE AITEAMFORGE_LAUNCHCTL_GUARD_DIR \
          AITEAMFORGE_LAUNCHCTL_GUARD_MARKER AITEAMFORGE_LAUNCHCTL_GUARD_REAL \
          AITEAMFORGE_LAUNCHCTL_GUARD_OWNER_PID TEST_TMP_DIR TEST_RESULTS_FILE
    # Brew guard off, as on a host without brew: only the fake brew is reachable.
    unset AITEAMFORGE_BREW_GUARD_DIR AITEAMFORGE_BREW_GUARD_MARKER \
          AITEAMFORGE_BREW_GUARD_REAL AITEAMFORGE_BREW_GUARD_OWNER_PID
    export AITEAMFORGE_BREW_GUARD_ACTIVE=1
    export PATH="$FAKE_BIN:$PATH" TMPDIR="$WORK/tmp" TEST_DIR="$SUITES"
    export _LEAK_GUARD_LAUNCHCTL_BIN="$FAKE_BIN/launchctl"
    bash "$runner" "$@"
  ) > "$out" 2>&1
}
RUNNER="$SCRIPT_DIR/test-runner.sh"
SUITES="$WORK/suites"
mkdir -p "$SUITES"
suite() { # <name>  body on stdin
  { echo '#!/bin/bash'; cat; echo 'exit 0'; } > "$SUITES/$1"
  chmod +x "$SUITES/$1"
}

# ═══ 3. leak guard attribution ═════════════════════════════════════════════
OP=com.aiteamforge.operator-job
SB=com.aiteamforge.sandbox-job

suite test-operator.sh <<EOF
printf '<plist><string>/usr/local/bin/tool</string></plist>\n' > "$LA/$OP.plist"
echo "$OP|$LA/$OP.plist" >> "$FAKE_STATE"
EOF
case_operator() { # <runner>
  reset_fakes; rm -f "$LA"/*.plist
  nested "$1" "$WORK/out" "$SUITES/test-operator.sh"; RC=$?
  DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
}
operator_survives() { [ "$RC" -eq 0 ] && has "$FAKE_STATE" "$OP|" && [ -f "$LA/$OP.plist" ] && hasnt "$FAKE_LOG" bootout; }
case_operator "$RUNNER"
ok "3a operator-bootstrapped label and its plist survive, suite not failed" operator_survives
ok "3b it is reported loudly as unattributed" has "$WORK/out" "LEAK [launchctl:unattributed]"

suite test-sandboxed.sh <<EOF
echo "$SB|\$TEST_TMP_DIR/home/Library/LaunchAgents/$SB.plist" >> "$FAKE_STATE"
EOF
suite test-sandboxed-physical.sh <<EOF
echo "$SB|\$(cd "\$TEST_TMP_DIR" && pwd -P)/$SB.plist" >> "$FAKE_STATE"
EOF
suite test-xaca-9999-own-tmp.sh <<EOF
d="\$(mktemp -d "\$TMPDIR/xaca9999-own.XXXXXX")"
echo "$SB|\$d/$SB.plist" >> "$FAKE_STATE"
EOF
booted_out() { [ "$RC" -ne 0 ] && hasnt "$FAKE_STATE" "$SB|" && has "$FAKE_LOG" "bootout gui/$(id -u)/$SB"; }
for s in test-sandboxed.sh test-sandboxed-physical.sh test-xaca-9999-own-tmp.sh; do
  reset_fakes
  nested "$RUNNER" "$WORK/out" "$SUITES/$s"; RC=$?
  DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
  ok "3c label loaded from the suite's sandbox is booted out and fails: $s" booted_out
done

mkdir -p "$WORK/tmp/xaca9999-someone-else"
suite test-xaca-9999-other-run.sh <<EOF
echo "$SB|$WORK/tmp/xaca9999-someone-else/$SB.plist" >> "$FAKE_STATE"
EOF
suite test-unreadable.sh <<EOF
echo "$SB|" >> "$FAKE_STATE"
EOF
suite test-dotdot.sh <<EOF
echo "$SB|\$TEST_TMP_DIR/../../elsewhere/$SB.plist" >> "$FAKE_STATE"
EOF
left_alone() { [ "$RC" -eq 0 ] && has "$FAKE_STATE" "$SB|" && hasnt "$FAKE_LOG" bootout && has "$WORK/out" "[launchctl:unattributed]"; }
for s in test-xaca-9999-other-run.sh test-unreadable.sh test-dotdot.sh; do
  reset_fakes
  nested "$RUNNER" "$WORK/out" "$SUITES/$s"; RC=$?
  DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
  ok "3d label that cannot be tied to the suite is left alone: $s" left_alone
done

suite test-loses.sh <<EOF
: > "$FAKE_STATE"
EOF
reset_fakes; echo "$OP|$LA/$OP.plist" > "$FAKE_STATE"
nested "$RUNNER" "$WORK/out" "$SUITES/test-loses.sh"; RC=$?
DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
ok "3e a label lost during a suite fails it" test "$RC" -ne 0
ok "3e and says so" has "$WORK/out" "real launchctl LOST"

suite test-plist-ours.sh <<EOF
printf '<plist><string>%s/run.sh</string></plist>\n' "\$TEST_TMP_DIR" > "$LA/$SB.plist"
EOF
suite test-plist-unknown.sh <<EOF
printf '<plist><string>/usr/local/bin/tool</string></plist>\n' > "$LA/$SB.plist"
EOF
reset_fakes; rm -f "$LA"/*.plist
nested "$RUNNER" "$WORK/out" "$SUITES/test-plist-ours.sh"; RC=$?
DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
ok "3f a new real plist pointing into the sandbox fails the suite" test "$RC" -ne 0
ok "3f and is removed" test ! -e "$LA/$SB.plist"
nested "$RUNNER" "$WORK/out" "$SUITES/test-plist-unknown.sh"; RC=$?
DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
ok "3g a new real plist that was never loaded fails the suite" test "$RC" -ne 0
ok "3g but is not deleted without proof" test -f "$LA/$SB.plist"

# Pre-existing plists: untouched is clean, rewritten is a failure.
suite test-clean.sh <<'EOF'
:
EOF
suite test-rewrites.sh <<EOF
echo changed >> "$LA/$SB.plist"
EOF
nested "$RUNNER" "$WORK/out" "$SUITES/test-clean.sh"; RC=$?
DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
ok "3h a suite that touches nothing is clean" test "$RC" -eq 0
nested "$RUNNER" "$WORK/out" "$SUITES/test-rewrites.sh"; RC=$?
DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
ok "3h a rewritten real plist still fails" test "$RC" -ne 0
rm -f "$LA"/*.plist

copy_runner "$WORK/mut-leak"
ok "M3 mutant differs: remediation without attribution" \
  mutate "$RUNNER" "$WORK/mut-leak/test-runner.sh" 's/if _leak_guard_path_is_ours "\$label_path"; then/if true; then/'
case_operator "$WORK/mut-leak/test-runner.sh"
ok "M3 old behaviour removes the operator's job, so 3a goes red" no operator_survives
ok "M3 and it did so by booting the label out" has "$FAKE_LOG" "bootout gui/$(id -u)/$OP"
rm -f "$LA"/*.plist

# ═══ 2. launchctl guard ════════════════════════════════════════════════════
suite test-unloads.sh <<'EOF'
launchctl unload /tmp/xaca2115-nope.plist || true
EOF
case_unload() { # <runner>
  reset_fakes
  nested "$1" "$WORK/out" "$SUITES/test-unloads.sh"; RC=$?
  DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
}
unload_refused() { [ "$RC" -ne 0 ] && [ ! -s "$FAKE_LOG" ] && has "$WORK/out" "LAUNCHCTL GUARD TRIPPED: test-unloads.sh"; }
case_unload "$RUNNER"
ok "2a unmocked 'launchctl unload || true' never reaches launchctl and fails the suite" unload_refused

for sub in load bootstrap bootout remove enable disable kickstart kill submit setenv frobnicate; do
  suite test-sub.sh <<EOF
launchctl $sub x || true
EOF
  reset_fakes
  nested "$RUNNER" "$WORK/out" "$SUITES/test-sub.sh"; RC=$?
  DETAIL="rc=$RC log: $(cat "$FAKE_LOG")"
  refused() { [ "$RC" -ne 0 ] && [ ! -s "$FAKE_LOG" ]; }
  ok "2b refused: launchctl $sub" refused
done

suite test-reads.sh <<EOF
launchctl list | grep -q "$OP" || exit 1
launchctl print "gui/\$(id -u)/$OP" | grep -q "path = /x" || exit 1
EOF
reset_fakes; echo "$OP|/x" > "$FAKE_STATE"
nested "$RUNNER" "$WORK/out" "$SUITES/test-reads.sh"; RC=$?
DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
ok "2c list and print pass through to the real launchctl" test "$RC" -eq 0

suite test-own-mock.sh <<'EOF'
mkdir -p "$TEST_TMP_DIR/bin"
printf '#!/bin/bash\necho "$*" >> "%s/mock.log"\n' "$TEST_TMP_DIR" > "$TEST_TMP_DIR/bin/launchctl"
chmod +x "$TEST_TMP_DIR/bin/launchctl"
PATH="$TEST_TMP_DIR/bin:$PATH" launchctl unload a.plist
grep -q "unload a.plist" "$TEST_TMP_DIR/mock.log" || exit 1
EOF
reset_fakes
nested "$RUNNER" "$WORK/out" "$SUITES/test-own-mock.sh"; RC=$?
DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
ok "2d a suite's own mock ahead on PATH wins and does not trip" test "$RC" -eq 0

# Trips, then runs a nested runner sharing the marker: the trip must survive.
suite test-trip-then-nest.sh <<EOF
launchctl unload x || true
unset TEST_TMP_DIR TEST_RESULTS_FILE
bash "$RUNNER" "$SUITES/test-clean.sh"
EOF
reset_fakes
nested "$RUNNER" "$WORK/out" "$SUITES/test-trip-then-nest.sh"; RC=$?
DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
ok "2e a nested runner does not erase the outer suite's violation" \
  has "$WORK/out" "LAUNCHCTL GUARD TRIPPED: test-trip-then-nest.sh"

suite test-deletes-guard.sh <<'EOF'
command rm -f "$AITEAMFORGE_LAUNCHCTL_GUARD_DIR/launchctl"
EOF
nested "$RUNNER" "$WORK/out" "$SUITES/test-deletes-guard.sh" "$SUITES/test-clean.sh"; RC=$?
DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
guard_lost_stops() { [ "$RC" -ne 0 ] && has "$WORK/out" "LAUNCHCTL GUARD LOST" && hasnt "$WORK/out" "Running: test-clean.sh"; }
ok "2f losing the guard stops the run before the next suite" guard_lost_stops
ok "2g no guard dir is left behind" test -z "$(ls -d "$WORK"/tmp/aiteamforge-launchctlguard.* 2>/dev/null)"

copy_runner "$WORK/mut-guard"
ok "M2 mutant differs: runner without the launchctl guard" \
  mutate "$RUNNER" "$WORK/mut-guard/test-runner.sh" 's/^launchctl_guard_install$/:/'
case_unload "$WORK/mut-guard/test-runner.sh"
ok "M2 old behaviour lets the unload through, so 2a goes red" no unload_refused
ok "M2 and the unload reached launchctl" has "$FAKE_LOG" "unload /tmp/xaca2115-nope.plist"

# ═══ 4. _aitf_launchctl unload ═════════════════════════════════════════════
COMMON="$TAP_ROOT/libexec/lib/common.sh"
SAND="$WORK/sandbox-la"; REAL="$WORK/real-la"
mkdir -p "$SAND" "$REAL"; ln -s "$REAL" "$WORK/linked-la"
J=com.aiteamforge.lcars-health
for d in "$SAND" "$REAL"; do
  printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>Label</key><string>%s</string></dict></plist>\n' "$J" > "$d/$J.plist"
done
# wrapper <shell> <common.sh> <args...>   sets RC; stderr in $WORK/err
wrapper() {
  local sh="$1" lib="$2"; shift 2
  : > "$FAKE_LOG"
  PATH="$FAKE_BIN:$PATH" "$sh" -c 'lib="$1"; shift; set -e; . "$lib"; _aitf_launchctl "$@"' x "$lib" "$@" 2> "$WORK/err" >/dev/null
  RC=$?
  DETAIL="shell=$sh rc=$RC err: $(cat "$WORK/err") log: $(cat "$FAKE_LOG")"
}
allowed() { [ "$RC" -eq 0 ] && has "$FAKE_LOG" unload; }
refused_one_line() { [ "$RC" -ne 0 ] && [ ! -s "$FAKE_LOG" ] && [ "$(wc -l < "$WORK/err" | tr -d ' ')" = 1 ]; }

unset AITEAMFORGE_SKIP_LAUNCHCTL
for sh in /bin/bash bash zsh; do
  command -v "$sh" >/dev/null 2>&1 || continue
  reset_fakes
  wrapper "$sh" "$COMMON" unload "$SAND/$J.plist";      ok "4a [$sh] not loaded: allowed" allowed
  echo "$J|$REAL/$J.plist" > "$FAKE_STATE"
  wrapper "$sh" "$COMMON" unload "$REAL/$J.plist";      ok "4b [$sh] loaded from this path: allowed" allowed
  wrapper "$sh" "$COMMON" unload -w "$REAL/$J.plist";   ok "4b [$sh] same with -w: allowed" allowed
  wrapper "$sh" "$COMMON" unload "$WORK/linked-la/$J.plist"; ok "4c [$sh] same file through a symlink: allowed" allowed
  wrapper "$sh" "$COMMON" unload "$SAND/$J.plist";      ok "4d [$sh] loaded from another path: refused" refused_one_line
  wrapper "$sh" "$COMMON" unload -w "$SAND/$J.plist";   ok "4d [$sh] same with -w: refused" refused_one_line
  wrapper "$sh" "$COMMON" bootout "gui/1/$J"
  ok "4e [$sh] bootout by label is not affected" has "$FAKE_LOG" "bootout gui/1/$J"
  echo "$J|" > "$FAKE_STATE"
  wrapper "$sh" "$COMMON" unload "$SAND/$J.plist";      ok "4f [$sh] loaded, path unreadable: refused" refused_one_line
  : > "$FAKE_STATE"
  FAKE_LIST_FAILS=1 wrapper "$sh" "$COMMON" unload "$SAND/$J.plist"; ok "4g [$sh] launchctl list fails: refused" refused_one_line
  echo "$J|$REAL/$J.plist" > "$FAKE_STATE"
  AITEAMFORGE_SKIP_LAUNCHCTL=1 wrapper "$sh" "$COMMON" unload "$SAND/$J.plist"
  skipped() { [ "$RC" -eq 0 ] && [ ! -s "$FAKE_LOG" ]; }
  ok "4h [$sh] SKIP=1 is still a silent success" skipped
done
if command -v plutil >/dev/null 2>&1; then
  cp "$SAND/$J.plist" "$SAND/renamed.plist"
  wrapper bash "$COMMON" unload "$SAND/renamed.plist"
  ok "4i the Label inside the plist decides, not the file name" refused_one_line
fi

ok "M4 mutant differs: unload without the path check" \
  mutate "$COMMON" "$WORK/mut-common.sh" 's/^( *)_aitf_launchctl_unload_allowed "\$@" \|\| return 1/\1:/'
wrapper bash "$WORK/mut-common.sh" unload "$SAND/$J.plist"
ok "M4 old behaviour unloads the other plist's job, so 4d goes red" no refused_one_line
ok "M4 and the unload reached launchctl" has "$FAKE_LOG" "unload $SAND/$J.plist"

# ═══ 5. stop: loaded agent never read as "not loaded" ══════════════════════
export AITEAMFORGE_HOME="$TAP_ROOT" AITEAMFORGE_DIR="$WORK/install"
mkdir -p "$AITEAMFORGE_DIR"; echo '{}' > "$AITEAMFORGE_DIR/.aiteamforge-config"
cp "$SAND/$J.plist" "$LA/$J.plist"
run_stop() { # <stop script>
  reset_fakes; echo "$J|$LA/$J.plist" > "$FAKE_STATE"
  FAKE_LIST_LONG=1 PATH="$FAKE_BIN:$PATH" bash "$1" agents > "$WORK/out" 2>&1; RC=$?
  DETAIL="rc=$RC out: $(tail -25 "$WORK/out")"
}
stop_unloaded() { has "$FAKE_LOG" "unload $LA/$J.plist" && hasnt "$WORK/out" "$J.plist not loaded"; }
run_stop "$TAP_ROOT/libexec/commands/aiteamforge-stop.sh"
ok "5a stop unloads a loaded agent when the job list is long" stop_unloaded

mkdir -p "$WORK/mut-stop/commands"; ln -s "$TAP_ROOT/libexec/lib" "$WORK/mut-stop/lib"
ok "M5 mutant differs: 'launchctl list | grep -q' under pipefail" \
  mutate "$TAP_ROOT/libexec/commands/aiteamforge-stop.sh" "$WORK/mut-stop/commands/aiteamforge-stop.sh" \
  's/if ! awk -v want=.*loaded_jobs"; then/if ! launchctl list 2>\/dev\/null | grep -q "${agent%.plist}"; then/'
run_stop "$WORK/mut-stop/commands/aiteamforge-stop.sh"
ok "M5 old behaviour reports the loaded agent as not loaded, so 5a goes red" no stop_unloaded
rm -f "$LA"/*.plist

# A refused unload says why.
reset_fakes; cp "$SAND/$J.plist" "$LA/$J.plist"; echo "$J|$REAL/$J.plist" > "$FAKE_STATE"
PATH="$FAKE_BIN:$PATH" bash "$TAP_ROOT/libexec/commands/aiteamforge-stop.sh" agents > "$WORK/out" 2>&1
DETAIL="out: $(cat "$WORK/out")"
ok "5b stop tells the user why it refused" has "$WORK/out" "Refusing to unload $J"
rm -f "$LA"/*.plist
unset AITEAMFORGE_HOME AITEAMFORGE_DIR

# ═══ 1. test-integration.sh contains its stop calls ════════════════════════
# A "live" agent is installed in the HOME the suite inherits, and process lookup
# is recorded. The suite must reach neither.
mkdir -p "$WORK/integ/tests/lib"
for d in bin libexec share VERSION; do [ -e "$TAP_ROOT/$d" ] && ln -s "$TAP_ROOT/$d" "$WORK/integ/$d"; done
cp "$SCRIPT_DIR"/lib/*.sh "$WORK/integ/tests/lib/"
run_integration() { # <suite file>
  reset_fakes; cp "$SAND/$J.plist" "$LA/$J.plist"; echo "$J|$LA/$J.plist" > "$FAKE_STATE"
  nested "$RUNNER" "$WORK/out" "$1"; RC=$?
  DETAIL="rc=$RC proc: $(sort -u "$FAKE_PROC_LOG") log: $(cat "$FAKE_LOG") out: $(tail -25 "$WORK/out")"
}
contained() { hasnt "$FAKE_PROC_LOG" 'server\.py' && [ ! -s "$FAKE_LOG" ] && hasnt "$WORK/out" "LAUNCHCTL GUARD TRIPPED"; }
run_integration "$SCRIPT_DIR/test-integration.sh"
ok "1a test-integration.sh passes" test "$RC" -eq 0
ok "1b its stop calls reach neither process lookup nor launchctl" contained

ok "M1 mutant differs: real HOME, no stubs" \
  mutate "$SCRIPT_DIR/test-integration.sh" "$WORK/integ/tests/test-integration.sh" \
  '/^export HOME=/d; /^live_state_stubs_install /d'
run_integration "$WORK/integ/tests/test-integration.sh"
ok "M1 old behaviour looks up live LCARS processes, so 1b goes red" no contained
ok "M1 and tries to unload the live agent (caught by the guard)" has "$WORK/out" "launchctl unload $LA/$J.plist"
rm -f "$LA"/*.plist

# ═══ 6. static ratchet ═════════════════════════════════════════════════════
# Changing launchd state through the absolute path skips every mock and guard.
LCTL='/bin/launch''ctl'
ratchet_absolute() { # <dir>
  grep -nE "${LCTL}[\"']?[[:space:]]+(load|unload|bootstrap|bootout|remove|enable|disable|kickstart|kill|submit|start|stop)" "$1"/*.sh \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#'
}
# Lines that execute a command which kills by process name on the whole machine.
# --help, bash -n and migrate's --retire-legacy-connect-scripts mode exit first.
stop_calls() { # <file>
  local v vars="aiteamforge-(stop|uninstall|migrate)\\.sh"
  for v in $(sed -nE 's/^[[:space:]]*(export )?([A-Za-z_]+)=.*aiteamforge-(stop|uninstall|migrate)\.sh"?$/\2/p' "$1" | sort -u); do
    vars="$vars|\\\$\\{?$v\\}?\""
  done
  grep -nE "(^|[^[:alnum:]_-])(bash|zsh|sh)\"?[[:space:]]+\"?[^;|]*($vars)|run_cli (stop|restart|uninstall)" "$1" \
    | grep -vE '^[0-9]+:[[:space:]]*#|--help|(bash|zsh) -n |--retire-legacy-connect-scripts'
}
# Executes a stop call before installing stubs, or without them.
ratchet_stop() { # <dir>
  local f first stubs
  for f in "$1"/test-*.sh; do
    [ "$(basename "$f")" = "$SELF" ] && continue
    first="$(stop_calls "$f" | head -1 | cut -d: -f1)"
    [ -n "$first" ] || continue
    echo "$(basename "$f")" >> "$WORK/stop-callers"
    stubs="$(grep -nE '^[[:space:]]*(live_state_stubs_install |setup_start_stop_mocks$)' "$f" | head -1 | cut -d: -f1)"
    if [ -z "$stubs" ] || [ "$stubs" -gt "$first" ]; then echo "$(basename "$f"):$first"; fi
  done
}
: > "$WORK/stop-callers"
DETAIL="$(ratchet_absolute "$SCRIPT_DIR")"
ok "6a no test changes launchd state through an absolute path" test -z "$DETAIL"
DETAIL="$(ratchet_stop "$SCRIPT_DIR")"
ok "6b every test that runs stop/uninstall/migrate installs process stubs first" test -z "$DETAIL"
DETAIL="found: $(tr '\n' ' ' < "$WORK/stop-callers")"
for f in test-integration.sh test-lifecycle.sh test-e2e-setup-launch.sh test-cli.sh test-migration.sh; do
  ok "6c the detector sees the known caller $f" grep -qx "$f" "$WORK/stop-callers"
done

mkdir -p "$WORK/mut-static"
ok "M6 mutant differs: lifecycle without stubs" \
  mutate "$SCRIPT_DIR/test-lifecycle.sh" "$WORK/mut-static/test-lifecycle.sh" '/^live_state_stubs_install /d'
ok "M6 mutant differs: tailscale cleanup with the absolute bootout" \
  mutate "$SCRIPT_DIR/test-tailscale.sh" "$WORK/mut-static/test-tailscale.sh" \
  "s#^_tailscale_test_cleanup\\(\\) \\{#&\\
    $LCTL bootout \"gui/502/com.aiteamforge.tailscale-funnel\"#"
ok "M6 the ratchet catches the unstubbed stop" test -n "$(ratchet_stop "$WORK/mut-static")"
ok "M6 the ratchet catches the absolute bootout" test -n "$(ratchet_absolute "$WORK/mut-static")"

echo ""
echo "XACA-2115: $CHECKS checks, $FAILS failed"
[ "$FAILS" -eq 0 ]
