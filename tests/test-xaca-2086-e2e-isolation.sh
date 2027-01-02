#!/bin/bash
# test-xaca-2086-e2e-isolation.sh
#
# test-xaca-0653-e2e-fresh-install.sh drives the real setup wizard. HOME does
# not contain launchd or Homebrew, so on 2026-12-13/14 running it directly
# replaced live LaunchAgents and took the LCARS servers down. This suite runs a
# copy of it in a fake world and checks:
#   1  run directly, it never reaches the real launchctl or a real brew change
#   2  its three after-run launchd checks fire, and never pass unread
#   3  its wizard and whole-test limits kill everything the test started
#   4  its teardown runs once, also after a signal
#   5  `brew trust` changes only the sandbox's trust file, and the doctor step
#      excuses unverified plugin binaries only when claude is missing (XACA-2042)
#
# Mutation sentinels (M*) remove one protection from a throwaway copy of the
# CURRENT test, show the copy differs, and the same check must then go red.
#
# SAFETY: the "real" launchctl and brew are fakes, first on PATH. The rest of
# PATH is a directory of symlinks to system tools that leaves out launchctl,
# brew, defaults, npm, node, pkill and killall, so a mutant cannot fall through to them.
# preflight_fakes stops the suite if that is not so.
#
# bash 3.2 and bash 5; macOS and Linux.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Overridable so the pre-fix version can be shown to fail.
E2E_SRC="${XACA2086_E2E_SRC:-$SCRIPT_DIR/test-xaca-0653-e2e-fresh-install.sh}"

if ! type -t test_start >/dev/null 2>&1; then
  test_start() { _cur="$1"; }
  test_pass()  { echo "PASS: $_cur"; }
  test_fail()  { echo "FAIL: $_cur -- $1" >&2; }
fi

FAILS=0
CHECKS=0
ok() { # <name> <command...>
  local name="$1"; shift
  CHECKS=$((CHECKS + 1))
  test_start "$name"
  if "$@"; then test_pass; else FAILS=$((FAILS + 1)); test_fail "[$*]"; fi
}
no()    { ! "$@"; }
has()   { grep -qF -- "$2" "$1" 2>/dev/null; }   # has <file> <text>
empty() { [ ! -s "$1" ]; }

# Physical path: the sandbox spellings below are derived from it.
W="$(mktemp -d "${TEST_TMP_DIR:-${TMPDIR:-/tmp}}/x2086.XXXXXX")" || exit 1
W="$(cd "$W" && pwd -P)" || exit 1

alive() { # <pid>: exists and is not a zombie
  local st
  st="$(ps -o stat= -p "$1" 2>/dev/null)" || return 1
  case "$st" in ''|*Z*) return 1 ;; esac
}
# Every process a fake recorded, over all runs.
kill_recorded() {
  local p
  cat "$W"/out/*/pids 2>/dev/null | while read -r p; do
    if alive "$p"; then kill -9 "$p" 2>/dev/null; fi
  done
}
cleanup() {
  kill_recorded
  rm -rf "$W"
}
trap cleanup EXIT

# ── Fake world ─────────────────────────────────────────────────────────────
mkdir -p "$W/bin" "$W/nolc" "$W/full" "$W/farm" "$W/tap/tests/lib" "$W/home" "$W/tmp" \
  "$W/prefix/libexec/share/lcars-ui" "$W/prefix/libexec/share/templates/kanban"
cp "$SCRIPT_DIR/lib/live-state-stubs.sh" "$W/tap/tests/lib/" || exit 1

for f in /usr/sbin/* /sbin/* /bin/* /usr/bin/*; do
  case "${f##*/}" in
    launchctl|brew|defaults|npm|npx|node|pkill|killall|aiteamforge*|kb-*) continue ;;
  esac
  [ -e "$W/farm/${f##*/}" ] || ln -s "$f" "$W/farm/${f##*/}"
done
for t in jq curl python3; do
  [ -e "$W/farm/$t" ] && continue
  p="$(type -P "$t")" || { echo "FAIL: $t is required by this suite" >&2; exit 1; }
  ln -s "$p" "$W/farm/$t"
done

cat > "$W/bin/launchctl" <<'EOF'
#!/bin/bash
# The "real" launchctl. LIVE_MODE picks the live state it reports.
echo "launchctl $*" >> "$OUT/launchctl.log"
sandbox_home="$(cat "$OUT/sandbox-home" 2>/dev/null)"
mode="${LIVE_MODE:-clean}"
case "$1" in
  list)
    [ "$mode" = listfail ] && { echo "list broke" >&2; exit 1; }
    printf 'PID\tStatus\tLabel\n-\t0\tcom.apple.thing\n'
    case "$mode" in nogui|poison-unlisted) ;; *) printf -- '-\t0\tcom.aiteamforge.lcars-health\n' ;; esac
    ;;
  print)
    case "$mode:$2" in
      poison-user:user/*/com.aiteamforge.lcars-health)
        printf '%s = {\n\tpath = %s/Library/LaunchAgents/x.plist\n}\n' "$2" "$sandbox_home" ;;
      nogui:gui/*) echo "Could not find domain" >&2; exit 112 ;;
      printfail:gui/*/*) echo "print broke" >&2; exit 5 ;;
      poison:gui/*/com.aiteamforge.lcars-health|poison-unlisted:gui/*/com.aiteamforge.kanban-backup)
        printf '%s = {\n\tpath = %s/Library/LaunchAgents/x.plist\n}\n' "$2" "$sandbox_home" ;;
      clean:gui/*/com.aiteamforge.lcars-health)
        printf '%s = {\n\tpath = /Users/somebody/Library/LaunchAgents/x.plist\n}\n' "$2" ;;
      *:*/*/*) echo "Could not find service" >&2; exit 113 ;;
      *) echo "$2 = {" ;;
    esac
    ;;
  print-disabled) ;;
  *) echo "launchctl $*" >> "$OUT/launchctl-changes.log" ;;
esac
exit 0
EOF

cat > "$W/bin/brew" <<EOF
#!/bin/bash
echo "brew \$*" >> "\$OUT/brew.log"
case "\$1" in
  --prefix) echo "$W/prefix" ;;
  tap) echo doublenode/aiteamforge ;;
  trust)
    # Picks the trust folder as Homebrew's bin/brew does. Plays both the runner's
    # guard (bin/brew) and the brew behind it (real/brew).
    dir="\$HOME/.homebrew"
    [ -n "\${HOMEBREW_XDG_CONFIG_HOME:-}" ] && dir="\$HOMEBREW_XDG_CONFIG_HOME/homebrew"
    [ -n "\${XDG_CONFIG_HOME:-}" ] && dir="\$XDG_CONFIG_HOME/homebrew"
    echo "\$dir: brew \$*" >> "\$OUT/brew-trust.log"
    tap="\$3"
    case "\${TRUST_MODE:-}:\$0" in
      guard:*/real/brew) ;;
      guard:*) echo "guard: refused" >&2; exit 1 ;;
      other:*) tap=somebody/else ;;
      leak:*) echo leaked >> "\$LEAK_FILE" ;;
    esac
    mkdir -p "\$dir"; echo "{\"trustedtaps\":[\"\$tap\"]}" > "\$dir/trust.json" ;;
  *) echo "brew \$*" >> "\$OUT/brew-changes.log" ;;
esac
exit 0
EOF

cat > "$W/bin/defaults" <<'EOF'
#!/bin/bash
case "$1" in read) echo "defaults $*" >> "$OUT/defaults.log" ;; *) echo "defaults $*" >> "$OUT/defaults-changes.log" ;; esac
EOF

# A stuck npm: ignores TERM and leaves two children in sessions of their own,
# one of them orphaned (its parent exits), as a daemon would be.
cat > "$W/bin/npm" <<'EOF'
#!/bin/bash
trap '' TERM
echo $$ >> "$OUT/pids"
loner='import os,sys,time
os.setsid()
open(os.environ["OUT"]+"/pids","a").write("%d\n" % os.getpid())
time.sleep(float(sys.argv[1]))'
python3 -c "$loner" "${HANG_S:-40}" &
( python3 -c "$loner" "${HANG_S:-40}" & sleep 2.5 ) &
echo "npm is stuck now"
sleep "${HANG_S:-40}"
EOF

# Makes the launchctl and brew calls the real wizard makes.
cat > "$W/bin/aiteamforge-setup" <<'EOF'
#!/bin/bash
echo ran >> "$OUT/wizard-ran"
echo "$HOME" > "$OUT/sandbox-home"
cat > "$OUT/wizard-stdin"
la="$HOME/Library/LaunchAgents"
real="$(cd "$la" && pwd -P)"
load() {
  launchctl unload "$1" 2>/dev/null || true
  launchctl load "$1" 2>/dev/null || true
}
launchctl list >/dev/null 2>&1
echo "WIZARD-LOG-MARKER"
case "${WIZARD_MODE:-}" in
  noload) ;;
  dotdot) load "$la/../../../com.aiteamforge.kanban-backup.plist" ;;
  outside) load "$la/com.aiteamforge.kanban-backup.plist"; load "$OUT/com.aiteamforge.lcars-watch.plist" ;;
  *)
    # The same folder by each name it has: as given, physical, and without
    # macOS's /private prefix.
    load "$la/com.aiteamforge.kanban-backup.plist"
    load "$real/com.aiteamforge.lcars-health.plist"
    load "${real#/private}/com.aiteamforge.fleet-reporter.plist"
    ;;
esac
brew tap >/dev/null
brew install --cask font-fira-code-nerd-font 2>&1 | tail -3 || true
brew trust --tap doublenode/aiteamforge >/dev/null 2>&1
if [ "${WIZARD_MODE:-}" = trustout ]; then
  env -u XDG_CONFIG_HOME HOME="$OUT/other-home" brew trust --tap doublenode/aiteamforge
  XDG_CONFIG_HOME="$OUT/other-xdg" brew trust --tap doublenode/aiteamforge
fi >/dev/null 2>&1
defaults read com.example.app >/dev/null
defaults write com.example.app EnableAPIServer -bool true
[ "${WIZARD_MODE:-}" = hang ] && npm ci
echo '{"version":"1.3.0","teams":["academy"]}' > "$AITEAMFORGE_DIR/.aiteamforge-config"
EOF

cat > "$W/bin/aiteamforge" <<'EOF'
#!/bin/bash
[ "$1" = doctor ] || { echo "aiteamforge $*" >> "$OUT/unexpected"; exit 1; }
[ "${DOCTOR_MODE:-}" = hang ] && npm ci
# The wording of release 0.21.41, for each thing that can be behind it.
generic='  ✗ Plugin binaries unverifiable (manifest, binary map or claude problem) -- not a pass'
case "${DOCTOR_MODE:-}" in
  noclaude) echo '  ✗ Claude Code not found'; echo "$generic"; echo '    claude ? (floor 2.1.267): UNRUNNABLE' ;;
  brokenclaude) echo "$generic"; echo '    claude ? (floor 2.1.267): UNRUNNABLE' ;;
  manifest) echo '  ✗ Claude Code not found'; echo "$generic"; echo '    kb-sync-plugins: ERROR: manifest invalid' ;;
  untrusted) echo '  ✗ Homebrew tap doublenode/aiteamforge is not trusted' ;;
esac
printf '  Passed: 3\n  Failed: 0\n'
EOF

cat > "$W/bin/fake-venv-python" <<'EOF'
#!/bin/bash
case "$*" in *"import iterm2"*) echo 0; exit 0 ;; esac
exec python3 "$@"
EOF

# Only on PATH for full runs: with it every step can pass.
cat > "$W/full/kb-init-team" <<'EOF'
#!/bin/bash
while [ $# -gt 0 ]; do
  [ "$1" = --kanban-dir ] && dir="$2"
  shift
done
echo '{}' > "$dir/e2e-board.json"
EOF
cat > "$W/prefix/libexec/share/lcars-ui/server.py" <<'EOF'
import http.server, json, os, sys
open(os.environ["OUT"] + "/pids", "a").write("%d\n" % os.getpid())
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"team": os.environ.get("LCARS_TEAM")}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOF
cat > "$W/prefix/libexec/share/templates/kanban/kanban-helpers.template.sh" <<'EOF'
_kb_get_kanban_dir() { jq -r --arg t "$1" '.teams[$t].kanban_dir' "$AITEAMFORGE_CONFIG"; }
EOF

chmod +x "$W"/bin/* "$W"/full/*
mkdir "$W/real" && cp -p "$W/bin/brew" "$W/real/brew" || exit 1
for f in "$W"/bin/*; do
  [ "${f##*/}" = launchctl ] || ln -s "$f" "$W/nolc/${f##*/}"
done

FAKE_PATH="$W/bin:$W/farm"
preflight_fakes() {
  local c got
  for c in launchctl brew defaults npm aiteamforge aiteamforge-setup; do
    got="$(env -i PATH="$FAKE_PATH" "$BASH" --noprofile --norc -c "type -P $c")"
    [ "$got" = "$W/bin/$c" ] || { echo "FAIL: $c resolves to '$got', not the fake. Stopping." >&2; return 1; }
  done
  for c in launchctl brew defaults npm node pkill killall kb-init-team; do
    [ ! -e "$W/farm/$c" ] || { echo "FAIL: the real $c is in the tool folder. Stopping." >&2; return 1; }
  done
}
preflight_fakes || exit 1

# start_e2e <name> <script> [VAR=value...]
# Own session, so its process group id is its pid and anything it leaves behind
# in that group can be found. Sets O (output folder) and E2E_PID.
start_e2e() {
  local name="$1" script="$2" path="$FAKE_PATH"; shift 2
  O="$W/out/$name"
  mkdir -p "$O" "$W/tmp/$name"
  : > "$O/pids"
  echo "TYPED-INPUT" > "$O/typed"
  case "$name" in full*) path="$W/full:$path" ;; nolc*) path="$W/nolc:$W/farm" ;; esac
  env -i PATH="$path" HOME="$W/home" TMPDIR="$W/tmp/$name" LANG=C OUT="$O" \
    LCARS_PYTHON="$W/bin/fake-venv-python" \
    ATF_E2E_WIZARD_TIMEOUT_S=30 ATF_E2E_TOTAL_TIMEOUT_S=60 "$@" \
    python3 -c 'import os,sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' \
    "$BASH" "$W/tap/tests/$script" < "$O/typed" > "$O/log" 2>&1 &
  E2E_PID=$!
}
wait_e2e() {
  RC=0
  wait "$E2E_PID" 2>/dev/null || RC=$?
}
run_e2e() { start_e2e "$@"; wait_e2e; }

# Nothing the run started is left: neither recorded processes nor anything
# (watchdog, sleep) in the test's own process group.
no_survivors() {
  local p i
  for i in 1 2 3 4 5; do
    p="$(ps -axo pid=,pgid=,stat= | awk -v g="$E2E_PID" '$2 == g && $3 !~ /Z/ { print $1 }')"
    while read -r i_pid; do
      if alive "$i_pid"; then p="$p $i_pid"; fi
    done < "$O/pids"
    [ -z "$p" ] && return 0
    sleep 0.1
  done
  echo "    still running: $p" >&2
  return 1
}
one_teardown()   { [ "$(grep -c 'Step 9: Teardown' "$O/log")" = 1 ]; }
sandbox_gone()   { [ -z "$(ls -A "$W/tmp/$1")" ]; }
# Only the part the e2e test chose: the runner's own folder has XXXXXX in it.
clean_name() {
  local home
  home="$(cat "$O/sandbox-home")"
  case "${home#"$W"}" in "$home"|*XXXXXX*) return 1 ;; esac
}
no_changes()     { empty "$O/launchctl-changes.log"; }
no_brew_change() { empty "$O/brew-changes.log"; }
no_prefs_change() { empty "$O/defaults-changes.log"; }
wizard_ran()     { [ -s "$O/wizard-ran" ]; }
show_log()       { sed 's/^/    | /' "$O/log" | tail -40; }

mutant() { # <name> <sed expression>
  sed -e "$2" "$W/tap/tests/e2e.sh" > "$W/tap/tests/$1.sh"
  ok "$1 mutant differs and parses" mutant_valid "$W/tap/tests/$1.sh"
}
mutant_valid() { ! cmp -s "$1" "$W/tap/tests/e2e.sh" && "$BASH" -n "$1"; }

cp "$E2E_SRC" "$W/tap/tests/e2e.sh" || exit 1

LOADED="launchd: 3 load call(s) recorded"
NOLOAD="launchd: the wizard asked to load no agent"
INSIDE="launchd: every recorded plist path is inside the sandbox"
OUTSIDE="launchd: recorded plist path(s) outside the sandbox"
NOLIVE="launchd: no live com.aiteamforge.* job refers to the sandbox"
LIVE="launchd: live job refers to the sandbox"
UNREAD="launchd: cannot read"
WIZ_LIMIT="setup wizard exceeded its"
ALL_LIMIT="the whole test exceeded its"

# ═══ 1. run directly, nothing real is changed ══════════════════════════════
run_e2e full e2e.sh
ok "1a the wizard ran" wizard_ran
ok "1b run directly, the real launchctl gets no mutating call" no_changes
ok "1c the font install does not reach the real brew" no_brew_change
ok "1d other brew calls still reach it" has "$O/brew.log" "brew --prefix aiteamforge"
ok "1e a clean run passes (exit 0)" test "$RC" = 0
[ "$RC" = 0 ] || show_log
ok "1f loads were recorded" has "$O/log" "$LOADED"
ok "1g every spelling of the sandbox counts as inside" has "$O/log" "$INSIDE"
ok "1h live jobs were read and are clean" has "$O/log" "$NOLIVE"
ok "1i the wizard gets no stdin" empty "$O/wizard-stdin"
ok "1j the server was started" test -s "$O/pids"
ok "1k the server, the watchdog and its sleep are gone" no_survivors
ok "1l one teardown" one_teardown
ok "1m the sandbox is removed" sandbox_gone full
ok "1n no literal XXXXXX in the sandbox name" clean_name
ok "1o the user's preferences are not changed" no_prefs_change
ok "1o reading them still works" has "$O/defaults.log" "defaults read com.example.app"

if [ -n "${XACA2086_E2E_SRC:-}" ]; then
  echo "XACA2086_E2E_SRC is set: section 1 only. $FAILS of $CHECKS failed."
  [ "$FAILS" -eq 0 ]
  exit
fi

mutant M1 's/^launchctl_stub_install .*/:/'
run_e2e m1 M1.sh
ok "M1 without the stub the test stops before the wizard" no wizard_ran
ok "M1 and exits non-zero" test "$RC" != 0
mutant M2 's/^launchctl_stub_install .*/:/; s/^if \[ "$(command -v launchctl)" != .*/if false; then/'
run_e2e m2 M2.sh
ok "M2 without stub and check, the real launchctl is reached (1b goes red)" no no_changes
mutant M3 's/^brew_stub_install .*/:/'
run_e2e m3 M3.sh
ok "M3 without the brew stub, the font is installed (1c goes red)" no no_brew_change
mutant M11 's/^defaults_stub_install .*/:/'
run_e2e m11 M11.sh
ok "M11 without the defaults stub, preferences are changed (1o goes red)" no no_prefs_change

# ═══ 2. after-run checks ═══════════════════════════════════════════════════
run_e2e noload e2e.sh WIZARD_MODE=noload
ok "2a no load recorded: FAIL, not an empty pass" has "$O/log" "$NOLOAD"
mutant M4 's/^  check_loads_recorded$/  :/'
run_e2e m4 M4.sh WIZARD_MODE=noload
ok "M4 without check (a) nothing reports it" no has "$O/log" "$NOLOAD"

run_e2e outside e2e.sh WIZARD_MODE=outside
ok "2b a path outside the sandbox: FAIL" has "$O/log" "$OUTSIDE"
ok "2b it names the path" has "$O/log" "$O/com.aiteamforge.lcars-watch.plist"
run_e2e dotdot e2e.sh WIZARD_MODE=dotdot
ok "2b a path that climbs out of the sandbox: FAIL" has "$O/log" "$OUTSIDE"
mutant M5 's/^  check_paths_in_sandbox$/  :/'
run_e2e m5 M5.sh WIZARD_MODE=outside
ok "M5 without check (b) nothing reports it" no has "$O/log" "$OUTSIDE"

run_e2e full-poison e2e.sh LIVE_MODE=poison
ok "2c a live job loaded from the sandbox: FAIL" has "$O/log" "$LIVE: gui/$(id -u)/com.aiteamforge.lcars-health"
ok "2c it is enough to fail the run" test "$RC" = 1
ok "2c the folder that job points at is kept" no sandbox_gone full-poison
run_e2e unlisted e2e.sh LIVE_MODE=poison-unlisted
ok "2d also for a label known only from the calls log" has "$O/log" "$LIVE: gui/$(id -u)/com.aiteamforge.kanban-backup"
run_e2e poison-user e2e.sh LIVE_MODE=poison-user
ok "2d also in the user domain" has "$O/log" "$LIVE: user/$(id -u)/com.aiteamforge.lcars-health"
mutant M6 's/^  check_no_live_jobs$/  :/'
run_e2e full-m6 M6.sh LIVE_MODE=poison
ok "M6 without check (c) the same run passes" test "$RC" = 0

run_e2e full-listfail e2e.sh LIVE_MODE=listfail
ok "2e launchctl list fails: FAIL" has "$O/log" "$UNREAD"
ok "2e exit 1" test "$RC" = 1
run_e2e full-printfail e2e.sh LIVE_MODE=printfail
ok "2f launchctl print fails: FAIL" has "$O/log" "$UNREAD"
ok "2f exit 1" test "$RC" = 1
run_e2e ghost e2e.sh LIVE_MODE=ghost
ok "2f a listed job that cannot be printed: FAIL" has "$O/log" "$UNREAD com.aiteamforge.lcars-health"
run_e2e nogui e2e.sh LIVE_MODE=nogui
ok "2g no gui session: said out loud" has "$O/log" "no gui session"
ok "2g and not reported as a pass" no has "$O/log" "$NOLIVE"
run_e2e nolc e2e.sh
ok "2h no launchctl on the host: said out loud" has "$O/log" "no launchctl on this host"
ok "2h and not reported as a pass" no has "$O/log" "$NOLIVE"

# ═══ 3. time limits ════════════════════════════════════════════════════════
run_e2e wizlimit e2e.sh WIZARD_MODE=hang ATF_E2E_WIZARD_TIMEOUT_S=5 LIVE_MODE=poison
ok "3a a stuck wizard: FAIL" has "$O/log" "$WIZ_LIMIT 5s limit"
ok "3a exit 1" test "$RC" = 1
ok "3a npm, its child and its orphan all started" test "$(wc -l < "$O/pids")" -eq 3
ok "3a none of them survives" no_survivors
ok "3a the end of the wizard log is shown" has "$O/log" "npm is stuck now"
ok "3a one teardown" one_teardown
ok "3a live jobs are still checked" has "$O/log" "$LIVE"

run_e2e alllimit e2e.sh DOCTOR_MODE=hang ATF_E2E_TOTAL_TIMEOUT_S=6
ok "3b a stuck later step: FAIL" has "$O/log" "$ALL_LIMIT 6s limit"
ok "3b exit 1" test "$RC" = 1
ok "3b all three processes started" test "$(wc -l < "$O/pids")" -eq 3
ok "3b none of them survives" no_survivors
ok "3b the end of the step's log is shown" has "$O/log" "npm is stuck now"
ok "3b one teardown" one_teardown
ok "3b the sandbox is removed" sandbox_gone alllimit
ok "3b live jobs are still checked" has "$O/log" "$NOLIVE"

mutant M7 's/^    if \[ "$SECONDS" -ge "$stop_at" \]; then$/    if false; then/'
run_e2e m7 M7.sh WIZARD_MODE=hang ATF_E2E_WIZARD_TIMEOUT_S=2 HANG_S=5
ok "M7 without the wizard limit nothing reports it (3a goes red)" no has "$O/log" "$WIZ_LIMIT"
mutant M8 's/^start_watchdog$/:/'
run_e2e m8 M8.sh DOCTOR_MODE=hang ATF_E2E_TOTAL_TIMEOUT_S=2 HANG_S=5
ok "M8 without the whole-test limit nothing reports it (3b goes red)" no has "$O/log" "$ALL_LIMIT"
mutant M9 's/^    tree_scan main$/    echo "$LIMITED_PID" > "$SANDBOX\/live.main"/'
run_e2e m9 M9.sh WIZARD_MODE=hang ATF_E2E_WIZARD_TIMEOUT_S=5
ok "M9 killing only the wizard process leaves survivors (3a goes red)" no no_survivors 2>/dev/null
kill_recorded

run_e2e badlimit e2e.sh ATF_E2E_WIZARD_TIMEOUT_S=soon
ok "3c a limit that is not a number stops the test" test "$RC" = 1
ok "3c before the wizard" no wizard_ran
run_e2e longlimit e2e.sh ATF_E2E_WIZARD_TIMEOUT_S=9999999
ok "3c nor does one too long to compute with" no wizard_ran
run_e2e octal e2e.sh WIZARD_MODE=hang ATF_E2E_WIZARD_TIMEOUT_S=08 HANG_S=20
ok "3d a leading zero does not switch the limit off" has "$O/log" "$WIZ_LIMIT 8s limit"

# ═══ 4. signals ════════════════════════════════════════════════════════════
start_e2e term e2e.sh WIZARD_MODE=hang
i=0
while [ "$(wc -l < "$O/pids")" -lt 3 ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
kill -TERM "$E2E_PID"
wait_e2e
ok "4a TERM: exit 143" test "$RC" = 143
ok "4a one teardown" one_teardown
ok "4a nothing survives" no_survivors
ok "4a live jobs are still checked" has "$O/log" "$NOLIVE"
ok "4a the sandbox is removed" sandbox_gone term
mutant M10 "s/^trap 'on_signal TERM 143' TERM\$/trap teardown TERM/; s/^  trap '' INT TERM HUP\$/  :/; s/^  exit \"\$rc\"\$/  return \"\$rc\"/"
start_e2e m10 M10.sh WIZARD_MODE=hang HANG_S=5
i=0
while [ "$(wc -l < "$O/pids")" -lt 3 ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
kill -TERM "$E2E_PID"
wait_e2e
ok "M10 with the old trap teardown runs twice (4a goes red)" no one_teardown

# ═══ 5. Homebrew trust and the plugin-binaries finding ═════════════════════
TRUSTED="trust: the wizard trusted doublenode/aiteamforge, in the sandbox"
UNTRUSTED="trust: the wizard left doublenode/aiteamforge untrusted"
TRUST_KEPT="trust.json is as it was"
TRUST_CHANGED="trust.json changed during this run"
no_outside_trust() { [ ! -e "$O/other-home/.homebrew" ] && [ ! -e "$O/other-xdg/homebrew" ]; }

run_e2e full-trust e2e.sh WIZARD_MODE=trustout HOMEBREW_XDG_CONFIG_HOME="$W/out/full-trust/brew-xdg"
ok "5a brew trust reaches the real brew once, with the sandbox's trust file" \
  test "$(cat "$O/brew-trust.log")" = "$(cat "$O/sandbox-home")/.config/homebrew: brew trust --tap doublenode/aiteamforge"
ok "5a and is verified" has "$O/log" "$TRUSTED"
ok "5a with another HOME or XDG_CONFIG_HOME it is refused" no_outside_trust
ok "5a the user's trust is unchanged, and read" has "$O/log" "$TRUST_KEPT"
ok "5a exit 0" test "$RC" = 0
mutant M12 's/^    if \[ "\\${XDG_CONFIG_HOME:-}" != "$XDG_CONFIG_HOME" \]; then$/    if false; then/'
run_e2e m12 M12.sh WIZARD_MODE=trustout
ok "M12 without the stub's check trust lands outside (5a goes red)" no no_outside_trust
mutant M13 's/^export XDG_CONFIG_HOME="$HOME\/.config"$/unset XDG_CONFIG_HOME; XDG_CONFIG_HOME=/'
run_e2e full-m13 M13.sh HOMEBREW_XDG_CONFIG_HOME="$W/out/full-m13/brew-xdg"
ok "M13 with XDG_CONFIG_HOME unset trust goes to Homebrew's other folder (5a goes red)" \
  test -e "$O/brew-xdg/homebrew/trust.json"

run_e2e full-guard e2e.sh TRUST_MODE=guard AITEAMFORGE_BREW_GUARD_REAL_BREW="$W/real/brew"
ok "5b under the runner's guard, trust goes to the brew behind it" has "$O/log" "$TRUSTED"
ok "5b exit 0" test "$RC" = 0
run_e2e full-other e2e.sh TRUST_MODE=other
ok "5c a trust file without this tap: FAIL" has "$O/log" "$UNTRUSTED"
ok "5c it is enough to fail the run" test "$RC" = 1
mutant M14 's/^check_wizard_trust$/:/'
run_e2e full-m14 M14.sh TRUST_MODE=other
ok "M14 without the check the same run passes" test "$RC" = 0

# The user's trust file, in each place bin/brew can keep it.
mkdir -p "$W/home/.homebrew" "$W/user-xdg/homebrew" "$W/user-brew-xdg/homebrew"
for f in "$W/home/.homebrew" "$W/user-xdg/homebrew" "$W/user-brew-xdg/homebrew"; do
  echo '{"trustedtaps":["user/own"]}' > "$f/trust.json"
done
run_e2e full-leak-home e2e.sh TRUST_MODE=leak LEAK_FILE="$W/home/.homebrew/trust.json"
ok "5d the user's trust changed: FAIL" has "$O/log" "$TRUST_CHANGED"
ok "5d it is enough to fail the run" test "$RC" = 1
run_e2e full-leak-xdg e2e.sh TRUST_MODE=leak LEAK_FILE="$W/user-xdg/homebrew/trust.json" \
  XDG_CONFIG_HOME="$W/user-xdg" HOMEBREW_XDG_CONFIG_HOME="$W/user-brew-xdg"
ok "5d also when it is under XDG_CONFIG_HOME" has "$O/log" "$TRUST_CHANGED"
run_e2e full-leak-brew-xdg e2e.sh TRUST_MODE=leak LEAK_FILE="$W/user-brew-xdg/homebrew/trust.json" \
  HOMEBREW_XDG_CONFIG_HOME="$W/user-brew-xdg"
ok "5d also when it is under HOMEBREW_XDG_CONFIG_HOME" has "$O/log" "$TRUST_CHANGED"
mutant M15 's/^check_real_trust$/:/'
run_e2e full-m15 M15.sh TRUST_MODE=leak LEAK_FILE="$W/home/.homebrew/trust.json"
ok "M15 without the check the same run passes" test "$RC" = 0
mutant M17 's/then cksum < "$1"; else/then echo present; else/'
run_e2e full-m17 M17.sh TRUST_MODE=leak LEAK_FILE="$W/home/.homebrew/trust.json"
ok "M17 comparing only whether the file exists misses the change (5d goes red)" test "$RC" = 0

run_e2e full-noclaude e2e.sh DOCTOR_MODE=noclaude
ok "5e plugin binaries unverified because there is no claude: tolerated" test "$RC" = 0
ok "5e and said out loud" has "$O/log" "tolerated: plugin binaries were not verified"
for m in brokenclaude manifest untrusted; do
  run_e2e "full-$m" e2e.sh DOCTOR_MODE="$m"
  ok "5f doctor finding '$m': FAIL" test "$RC" = 1
  ok "5f '$m' and the doctor's output is shown" has "$O/log" "last lines of doctor.log"
done
mutant M16 's/ && no_claude_here; then$/; then/'
run_e2e full-m16 M16.sh DOCTOR_MODE=brokenclaude
ok "M16 tolerating the message alone hides a broken claude (5f goes red)" test "$RC" = 0
run_e2e full-m16b M16.sh DOCTOR_MODE=manifest
ok "M16 and a bad manifest" test "$RC" = 0

ok "no fake was asked for anything unexpected" test -z "$(cat "$W"/out/*/unexpected 2>/dev/null)"

echo ""
echo "XACA-2086 e2e isolation: $((CHECKS - FAILS)) of $CHECKS checks passed"
[ "$FAILS" -eq 0 ]
