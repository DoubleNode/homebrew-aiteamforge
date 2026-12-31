#!/bin/bash
# test-xaca-2086-product-guards.sh
#
# Two product guards from XACA-2086:
#   1  _aitf_launchctl refuses to load/bootstrap a plist from a temp folder, and
#      still loads every ordinary one (libexec/lib/common.sh)
#   2  callers stay honest, and survive, when a load is refused
#   3  `npm ci` in provision_msg_client_node_deps has a time limit and leaves no
#      process behind (libexec/lib/msg-client-deps.sh)
#   M* mutation sentinels: the guard is broken in a throwaway copy, the copy is
#      shown to differ, and the same check must then go red.
#
# SAFETY: launchctl, npm, node and pgrep are fakes placed first on PATH, and the
# suite stops if launchctl does not resolve to its fake. Nothing is written
# outside the temp dir; the real ~/Library/LaunchAgents is only ever named.
# Signals go only to PIDs and process groups this suite started.
#
# Runs standalone or via test-runner.sh.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
COMMON="$TAP_ROOT/libexec/lib/common.sh"
DEPS="$TAP_ROOT/libexec/lib/msg-client-deps.sh"
FLEET="$TAP_ROOT/libexec/installers/install-fleet-monitor.sh"

_OWN_TMP=false
if [ -z "${TEST_TMP_DIR:-}" ] || [ ! -d "${TEST_TMP_DIR:-}" ]; then
  TEST_TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/x2086.XXXXXX")" || exit 1
  _OWN_TMP=true
fi
WORK="$(cd "$TEST_TMP_DIR" && pwd -P)/x2086"
mkdir -p "$WORK" || exit 1

# Every PID a stub or caller records here is ours, and is killed at the end.
PIDS="$WORK/pids"
: > "$PIDS"
reap() {
  local p
  while read -r p; do kill -KILL "$p" 2>/dev/null; done < "$PIDS"
  : > "$PIDS"
}
cleanup() {
  reap
  if [ "$_OWN_TMP" = true ]; then
    find "$TEST_TMP_DIR" -depth -delete 2>/dev/null
  fi
}
trap cleanup EXIT

if ! type -t test_start >/dev/null 2>&1; then
  test_start() { _cur="$1"; }
  test_pass()  { echo "PASS: $_cur"; }
  test_fail()  { echo "FAIL: $_cur -- $1" >&2; }
fi
type -t test_skip >/dev/null 2>&1 || test_skip() { echo "SKIP: $_cur -- $1"; }

FAILS=0
CHECKS=0
ok() { # <name> <command...>
  local name="$1"; shift
  CHECKS=$((CHECKS + 1))
  test_start "$name"
  if "$@"; then test_pass; else FAILS=$((FAILS + 1)); test_fail "[$*] ${DETAIL:-}"; fi
}
skip() { test_start "$1"; test_skip "$2"; }
no()   { ! "$@"; }
has()  { grep -qF -- "$2" "$1"; }

mutate() { # <src> <dst> <sed -E script>: fails if the edit changed nothing
  sed -E "$3" "$1" > "$2"
  ! cmp -s "$1" "$2"
}

# ── Fakes ──────────────────────────────────────────────────────────────────
FAKE_BIN="$WORK/bin"
mkdir -p "$FAKE_BIN"
export FAKE_LOG="$WORK/launchctl.log" PIDS WORK
cat > "$FAKE_BIN/launchctl" <<'EOF'
#!/bin/bash
echo "$*" >> "$FAKE_LOG"
exit 0
EOF
# "A Fleet Monitor server is running": the fact that made a refused load look
# like a success.
printf '#!/bin/bash\nexit 0\n' > "$FAKE_BIN/pgrep"
printf '#!/bin/bash\nexit 0\n' > "$FAKE_BIN/node"
cat > "$FAKE_BIN/npm" <<'EOF'
#!/bin/bash
# NPM_MODE: ok | fail | stdin | hang | stubborn (hang, ignoring TERM)
install() { mkdir -p node_modules/libsodium-wrappers; }
case "$NPM_MODE" in
  ok)    install; exit 0 ;;
  fail)  exit 7 ;;
  stdin) cat > /dev/null; install; exit 0 ;;
esac
[ "$NPM_MODE" = stubborn ] && trap '' TERM
echo $$ >> "$PIDS"
sleep 300 &                          # an ordinary grandchild
echo $! >> "$PIDS"
set -m
bash -c 'sleep 301 & echo $! >> "$PIDS"; wait' &   # one in another group
echo $! >> "$PIDS"
set +m
: > "$WORK/npm-up"
while :; do sleep 1; done
EOF
chmod +x "$FAKE_BIN"/*
export PATH="$FAKE_BIN:$PATH"
hash -r
if [ "$(type -P launchctl)" != "$FAKE_BIN/launchctl" ] || [ "$(command -v launchctl)" != "$FAKE_BIN/launchctl" ]; then
  echo "FATAL: launchctl does not resolve to the fake; refusing to run" >&2
  exit 1
fi

# The runner allows temp plists for every other suite.
unset AITEAMFORGE_ALLOW_TEMP_LAUNCHAGENTS AITEAMFORGE_SKIP_LAUNCHCTL AITEAMFORGE_NPM_CI_TIMEOUT

DARWIN=false
[ "$(uname)" = Darwin ] && DARWIN=true

SHELLS="/bin/bash"
for s in /opt/homebrew/bin/bash /usr/local/bin/bash; do
  [ -x "$s" ] && { SHELLS="$SHELLS $s"; break; }
done
BASHES="$SHELLS"
if command -v zsh >/dev/null 2>&1; then
  SHELLS="$SHELLS $(command -v zsh)"
else
  skip "zsh sources common.sh" "no zsh on this host"
fi

# ── 1. The launchctl guard ─────────────────────────────────────────────────
# lc <shell> <common.sh> <args...>   sets RC; output in $WORK/out and $WORK/err
lc() {
  local sh="$1" lib="$2"; shift 2
  : > "$FAKE_LOG"
  RC=0
  # shellcheck disable=SC2016
  "$sh" -c 'set -eu; . "$1"; shift; _aitf_launchctl "$@"' lc "$lib" "$@" \
    > "$WORK/out" 2> "$WORK/err" || RC=$?
  DETAIL="rc=$RC err=$(cat "$WORK/err")"
}
loaded()  { [ "$RC" -eq 0 ] && [ -s "$FAKE_LOG" ] && [ ! -s "$WORK/err" ]; }
refused() {
  [ "$RC" -eq 1 ] && [ ! -s "$FAKE_LOG" ] && [ ! -s "$WORK/out" ] \
    && [ "$(wc -l < "$WORK/err" | tr -d ' ')" = 1 ] \
    && has "$WORK/err" "AITEAMFORGE_ALLOW_TEMP_LAUNCHAGENTS=1"
}

# As the account database has it, not $HOME: the suite may run with any HOME.
if [ "$DARWIN" = true ]; then
  REAL_HOME="$(/usr/bin/id -P | cut -d: -f9)"
else
  REAL_HOME="$(getent passwd "$(id -u)" | cut -d: -f6)"
fi
REAL_LA="$REAL_HOME/Library/LaunchAgents"
GHOST="com.aiteamforge.xaca2086-does-not-exist.plist"

BOX="$WORK/box/Library/LaunchAgents"     # a sandbox HOME, as a careless test has
mkdir -p "$BOX" "$WORK/custom tmp"
: > "$BOX/a.plist"
: > "$WORK/custom tmp/a.plist"
ln -s "$BOX/a.plist" "$WORK/link1.plist"
ln -s "link1.plist" "$WORK/link2.plist"
ln -s "$WORK/box" "$WORK/linkdir"
ln -s /etc/hosts "$WORK/to-hosts.plist"

for sh in $SHELLS; do
  t="1 [$sh]"

  for p in "/tmp/$GHOST" "/var/tmp/$GHOST" "/tmp/no-such-dir/$GHOST" /tmp /tmp/ "/tmp//$GHOST/"; do
    TMPDIR=/nonexistent lc "$sh" "$COMMON" load "$p"; ok "$t refuses $p" refused
  done
  if [ "$DARWIN" = true ]; then
    for p in "/private/tmp/$GHOST" "/private/var/tmp/$GHOST" "/var/folders/$GHOST" \
             "/private/var/folders/$GHOST" "/PRIVATE/TMP/$GHOST" "/System/Volumes/Data/private/tmp/$GHOST"; do
      TMPDIR=/nonexistent lc "$sh" "$COMMON" load "$p"; ok "$t refuses $p" refused
    done
  else
    skip "$t macOS-only temp roots" "no /private or /var/folders here"
  fi

  TMPDIR="$WORK/custom tmp/" lc "$sh" "$COMMON" load "$WORK/custom tmp/a.plist"
  ok "$t refuses a plist under TMPDIR (space, trailing slash)" refused
  lc "$sh" "$COMMON" load "$BOX/a.plist";       ok "$t refuses a sandbox HOME" refused
  lc "$sh" "$COMMON" load "$WORK/link2.plist";  ok "$t refuses a symlinked plist" refused
  lc "$sh" "$COMMON" load "$WORK/linkdir/Library/LaunchAgents/a.plist"
  ok "$t refuses a plist below a symlinked folder" refused
  ( cd "$BOX" && lc "$sh" "$COMMON" load a.plist && refused ); ok "$t refuses a relative path" test $? -eq 0
  lc "$sh" "$COMMON" load -w "$BOX/a.plist";    ok "$t refuses load -w" refused
  lc "$sh" "$COMMON" load -w /etc/hosts "$BOX/a.plist"
  ok "$t refuses when only the second plist is temporary" refused
  lc "$sh" "$COMMON" bootstrap "gui/$(id -u)" "$BOX/a.plist"; ok "$t refuses bootstrap" refused

  TMPDIR=/nonexistent lc "$sh" "$COMMON" load "$REAL_LA/$GHOST"
  ok "$t loads from the real LaunchAgents" loaded
  ok "$t and passes the arguments on unchanged" grep -qxF "load $REAL_LA/$GHOST" "$FAKE_LOG"
  HOME="$WORK/box" TMPDIR="$REAL_HOME" lc "$sh" "$COMMON" load -w "$REAL_LA/$GHOST"
  ok "$t loads from the real LaunchAgents with TMPDIR=<account home> and another HOME" loaded
  TMPDIR="$REAL_HOME" lc "$sh" "$COMMON" bootstrap "gui/$(id -u)" "$REAL_LA/$GHOST"
  ok "$t bootstraps from there too" loaded
  TMPDIR="$REAL_HOME" lc "$sh" "$COMMON" load "$REAL_LA-old/$GHOST"
  ok "$t but LaunchAgents-old is not LaunchAgents" refused
  for v in "" / // /.; do
    TMPDIR="$v" lc "$sh" "$COMMON" load /etc/hosts; ok "$t loads an ordinary path with TMPDIR='$v'" loaded
  done
  for p in "/tmpfoo/$GHOST" "/var/tmpfoo/$GHOST" "/etc/tmp/$GHOST" "$WORK/to-hosts.plist"; do
    lc "$sh" "$COMMON" load "$p"; ok "$t loads ${p##*x2086/} (not physically temporary)" loaded
  done
  ( cd "$WORK" && lc "$sh" "$COMMON" load -S Aqua -D user /etc/hosts && loaded )
  ok "$t does not mistake the values of -S and -D for files" test $? -eq 0
  ( cd "$WORK" && lc "$sh" "$COMMON" bootstrap system /etc/hosts && loaded )
  ok "$t does not mistake the bootstrap domain for a file" test $? -eq 0
  lc "$sh" "$COMMON" kickstart "$BOX/a.plist"; ok "$t leaves other subcommands alone" loaded

  AITEAMFORGE_ALLOW_TEMP_LAUNCHAGENTS=1 lc "$sh" "$COMMON" load "$BOX/a.plist"
  ok "$t the override loads it" loaded
  AITEAMFORGE_ALLOW_TEMP_LAUNCHAGENTS=0 lc "$sh" "$COMMON" load "$BOX/a.plist"
  ok "$t only the exact value 1 overrides" refused
  AITEAMFORGE_SKIP_LAUNCHCTL=1 lc "$sh" "$COMMON" load "$BOX/a.plist"
  ok "$t SKIP is still a silent success" test "$RC" -eq 0 -a ! -s "$FAKE_LOG" -a ! -s "$WORK/err"

  # A plist that sits in the account's LaunchAgents but is a symlink into a temp
  # folder. The real folder must not be written to, so stand in for its answer.
  ln -sf "$WORK/custom tmp/a.plist" "$BOX/linked.plist"
  for f in a linked; do
    RC=0
    # shellcheck disable=SC2016
    "$sh" -c '. "$1"; box="$2"; _aitf_account_home() { echo "$box"; }; _aitf_launchctl load "$3"' \
      x "$COMMON" "$WORK/box" "$BOX/$f.plist" > /dev/null 2>&1 || RC=$?
    if [ "$f" = a ]; then
      ok "$t a real file in the account's LaunchAgents loads" test "$RC" -eq 0
    else
      ok "$t a symlink there into a temp folder does not" test "$RC" -eq 1
    fi
  done
done

ok "M1 mutant differs: no guard" \
  mutate "$COMMON" "$WORK/m1.sh" 's/^( *load\|bootstrap\)) .*/\1 : ;;/'
lc /bin/bash "$WORK/m1.sh" load "$BOX/a.plist"
ok "M1 without the guard the sandbox plist reaches launchctl" loaded

ok "M2 mutant differs: no exemption for the account's LaunchAgents" \
  mutate "$COMMON" "$WORK/m2.sh" 's/^( *)account_home="\$\(_aitf_account_home\)"/\1account_home=""/'
TMPDIR="$REAL_HOME" lc /bin/bash "$WORK/m2.sh" load "$REAL_LA/$GHOST"
ok "M2 without the exemption a real agent is refused" refused

ok "M3 mutant differs: text prefix instead of path parents" \
  mutate "$COMMON" "$WORK/m3.sh" 's/if \[ "\$current" -ef "\$2" \]; then/if [ "${1#"$2"}" != "$1" ]; then/'
lc /bin/bash "$WORK/m3.sh" load "/tmpfoo/$GHOST"
ok "M3 with a text prefix /tmpfoo is refused" refused

# ── 2. Callers, when a load is refused ─────────────────────────────────────
fleet() { # <function> <args...>: run one installer function under set -e
  RC=0
  # shellcheck disable=SC2016
  HOME="$WORK/box" AITEAMFORGE_DIR="$WORK/af" /bin/bash -c '
    . "$1"; shift
    [ "$(command -v launchctl)" = "$WORK/bin/launchctl" ] || exit 99
    "$@"; echo SURVIVED' fleet "$FLEET" "$@" > "$WORK/out" 2>&1 || RC=$?
  DETAIL="rc=$RC out=$(cat "$WORK/out")"
}
mkdir -p "$WORK/af/logs"
fleet _write_funnel_restore_script /nonexistent/tailscale
ok "2a a refused funnel agent does not end setup" has "$WORK/out" SURVIVED
ok "2a and is reported as not loaded" has "$WORK/out" "Funnel LaunchAgent installed but not loaded"
ok "2a not as working" no has "$WORK/out" "will restore routes"
fleet install_fleet_launchagent
ok "2b a refused Fleet Monitor agent does not end setup" has "$WORK/out" SURVIVED
ok "2b and is reported as not loaded" has "$WORK/out" "Fleet Monitor LaunchAgent installed but not loaded"
ok "2b not as running, although a server is" no has "$WORK/out" "installed and running"
export AITEAMFORGE_ALLOW_TEMP_LAUNCHAGENTS=1
fleet _write_funnel_restore_script /nonexistent/tailscale
ok "2c an accepted load still reports success" has "$WORK/out" "will restore routes"
fleet install_fleet_launchagent
ok "2c for Fleet Monitor too" has "$WORK/out" "installed and running"
unset AITEAMFORGE_ALLOW_TEMP_LAUNCHAGENTS

# ── 3. The npm limit ───────────────────────────────────────────────────────
STAMP=node_modules/.xaca1225-lockfile-stamp
scripts_dir() { # <name>: a fresh scripts dir, path in DIR
  DIR="$WORK/npm-$1"
  mkdir -p "$DIR"
  echo '{}' > "$DIR/package.json"
  echo '{}' > "$DIR/package-lock.json"
  : > "$PIDS"
  : > "$WORK/npm-up.tmp"; mv "$WORK/npm-up.tmp" "$WORK/npm-up"; unlink "$WORK/npm-up"
}
# A caller as strict as the real ones. Captures output through a pipe, and shows
# that its own traps and options survive.
cat > "$WORK/caller.sh" <<'EOF'
set -euo pipefail
trap ':' USR1
# bash puts off a TERM until its foreground child ends if it has an EXIT trap.
# That caller is still there to be waited for, so nothing is orphaned.
[ "${PLAIN_CALLER:-}" = 1 ] || trap 'echo caller-exit-trap' EXIT
. "$1"
before="$(trap -p; set +o; jobs)"
rc=0
out="$(provision_msg_client_node_deps "$2" false 2>&1)" || rc=$?
after="$(trap -p; set +o; jobs)"
[ "$before" = "$after" ] && echo "STATE same"
echo "RC $rc"
echo "$out"
EOF
# bounded <command...>: kills it after 20 seconds, so a product without its limit
# fails here and does not hang. KILL, because bash puts off anything milder (see
# above).
bounded() {
  # shellcheck disable=SC2016  # perl code
  perl -MErrno -e '
    my $pid = fork // die; if (!$pid) { exec @ARGV or die }
    $SIG{ALRM} = sub { kill KILL => $pid }; alarm 20;
    1 while waitpid($pid, 0) == -1 && $!{EINTR};
    exit($? & 127 ? 128 + ($? & 127) : $? >> 8)' "$@"
}
# provision <shell> <lib> <mode> <limit>   sets RC and TOOK
provision() {
  local start=$SECONDS
  RC=0
  NPM_MODE="$3" AITEAMFORGE_NPM_CI_TIMEOUT="$4" bounded "$1" "$WORK/caller.sh" "$2" "$DIR" \
    > "$WORK/out" 2>&1 || RC=$?
  TOOK=$((SECONDS - start))
  DETAIL="rc=$RC took=${TOOK}s out=$(head -5 "$WORK/out")"
}
alive() { # succeeds while any recorded PID is still running
  local p
  while read -r p; do
    case "$(ps -o stat= -p "$p" 2>/dev/null)" in ''|Z*) ;; *) return 0 ;; esac
  done < "$PIDS"
  return 1
}
supervised() { ps -axo command= | grep -F "aitf-npm-ci $DIR " | grep -qv grep; }
wait_until() { # <seconds> <command...>
  local n=$(($1 * 5)); shift
  while ! "$@"; do
    [ "$n" -gt 0 ] || return 1
    n=$((n - 1)); sleep 0.2
  done
}

i=0
for sh in $BASHES; do
  i=$((i + 1))
  t="3 [$sh]"

  scripts_dir "ok$i"; provision "$sh" "$DEPS" ok 30
  ok "$t success: rc 0" has "$WORK/out" "RC 0"
  ok "$t success: stamp written" test -s "$DIR/$STAMP"
  ok "$t success: a captured call returns at once, not at the limit" test "$TOOK" -lt 5
  ok "$t success: the caller's traps, options and jobs are unchanged" has "$WORK/out" "STATE same"

  scripts_dir "fail$i"; provision "$sh" "$DEPS" fail 30
  ok "$t failure: rc 0" has "$WORK/out" "RC 0"
  ok "$t failure: says failed" has "$WORK/out" "Warning: npm ci failed for"
  ok "$t failure: does not say it timed out" no has "$WORK/out" "timed out"
  ok "$t failure: no stamp" test ! -e "$DIR/$STAMP"

  for mode in hang stubborn; do
    scripts_dir "$mode$i"; provision "$sh" "$DEPS" "$mode" 1
    ok "$t $mode: the stub really started its children" test "$(wc -l < "$PIDS" | tr -d ' ')" = 4
    ok "$t $mode: rc 0" has "$WORK/out" "RC 0"
    ok "$t $mode: stopped near the limit" test "$TOOK" -lt 10
    ok "$t $mode: says it timed out" has "$WORK/out" "npm ci timed out after 1s and was stopped"
    ok "$t $mode: no stamp" test ! -e "$DIR/$STAMP"
    ok "$t $mode: no job-control noise" no grep -qE 'Terminated|Killed|^\[[0-9]' "$WORK/out"
    ok "$t $mode: npm, its child and its detached grandchild are gone" no alive
    ok "$t $mode: no supervisor left" no supervised
    reap
  done
done

# npm must not wait for input: the fifo stays open and silent.
mkfifo "$WORK/fifo"
exec 8<>"$WORK/fifo"
scripts_dir stdin; provision /bin/bash "$DEPS" stdin 6 <&8
exec 8>&-
ok "3a npm gets no stdin from the caller" test -s "$DIR/$STAMP"

# limit <value>: what the validator makes of it
limit() { AITEAMFORGE_NPM_CI_TIMEOUT="$1" /bin/bash -c '. "$1"; _aitf_mcd_npm_limit' x "$DEPS" 2> "$WORK/err"; }
ok "3b the default is 300 seconds, silently" test "$(limit "")" = 300 -a ! -s "$WORK/err"
ok "3b a valid value is used" test "$(limit 45)" = 45
for v in 0 -5 abc 1.5 "3 0" 86401 99999999999999999999; do
  got="$(limit "$v")"
  ok "3b '$v' is ignored, with a note" test "$got" = 300 -a -s "$WORK/err"
done

if command -v zsh >/dev/null 2>&1; then
  scripts_dir zsh
  # shellcheck disable=SC2016
  NPM_MODE=hang AITEAMFORGE_NPM_CI_TIMEOUT=1 bounded zsh -c '. "$1"; provision_msg_client_node_deps "$2" false; echo "RC $?"' \
    x "$DEPS" "$DIR" > "$WORK/out" 2>&1
  DETAIL="$(cat "$WORK/out")"
  ok "3c zsh: rc 0 and timed out" test "$(grep -cE '^RC 0$|npm ci timed out after 1s' "$WORK/out")" -ge 2
  ok "3c zsh: nothing left" no alive
  reap
fi

# start_caller <lib>: a hanging run in its own process group; CALLER is its PID.
# perl restores SIGINT: a suite started with `&` inherits it ignored, and a shell
# cannot undo that, so the INT case would test nothing.
start_caller() {
  set -m
  # shellcheck disable=SC2016
  PLAIN_CALLER=1 NPM_MODE=hang AITEAMFORGE_NPM_CI_TIMEOUT=60 \
    perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV or die' /bin/bash "$WORK/caller.sh" "$1" "$DIR" \
    > "$WORK/out" 2>&1 &
  CALLER=$!
  set +m
  wait_until 10 test -e "$WORK/npm-up"
}
for how in INT-group TERM-group TERM-caller KILL-caller; do
  scripts_dir "$how"
  ok "3d $how: npm is up" start_caller "$DEPS"
  case "$how" in
    *-group) kill -s "${how%-*}" -- "-$CALLER" ;;       # Ctrl-C reaches the group
    *)       kill -s "${how%-*}" "$CALLER" ;;
  esac
  ok "3d $how: npm and its children are gone" wait_until 8 no alive
  ok "3d $how: no supervisor left" wait_until 5 no supervised
  { wait "$CALLER"; } 2>/dev/null
  ok "3d $how: the caller did not carry on" no has "$WORK/out" "RC "
  reap
done

# Mutants keep the sibling library, so only the edited line differs.
mkdir -p "$WORK/mut"
cp "$TAP_ROOT/libexec/lib/vault-readiness.sh" "$WORK/mut/"

ok "M4 mutant differs: no limit" \
  mutate "$DEPS" "$WORK/mut/m4.sh" 's/\[ "\$SECONDS" -ge "\$limit" \]/false/'
scripts_dir m4
NPM_MODE=hang AITEAMFORGE_NPM_CI_TIMEOUT=1 /bin/bash "$WORK/caller.sh" "$WORK/mut/m4.sh" "$DIR" > "$WORK/out" 2>&1 &
CALLER=$!
ok "M4 npm is up" wait_until 10 test -e "$WORK/npm-up"
ok "M4 without the limit it is still running long after" no wait_until 5 no alive
reap
wait "$CALLER" 2>/dev/null

ok "M5 mutant differs: only npm itself is killed" \
  mutate "$DEPS" "$WORK/mut/m5.sh" 's/(kill -(TERM|KILL)) -- "-\$npm_pid" .*/\1 "$npm_pid"/'
scripts_dir m5; provision /bin/bash "$WORK/mut/m5.sh" hang 1
ok "M5 the children survive" alive
reap

ok "M6 mutant differs: the caller is not watched" \
  mutate "$DEPS" "$WORK/mut/m6.sh" 's/if ! kill -0 "\$parent" .*; then/if false; then/'
scripts_dir m6
ok "M6 npm is up" start_caller "$WORK/mut/m6.sh"
kill -KILL "$CALLER"
ok "M6 npm outlives its caller" no wait_until 4 no alive
reap
{ wait "$CALLER"; } 2>/dev/null
ok "M6 its supervisor ends once npm is gone" wait_until 5 no supervised

echo ""
echo "XACA-2086 product guards: $CHECKS checks, $FAILS failed"
[ "$FAILS" -eq 0 ]
