#!/bin/bash
# tests/lib/live-state-stubs.sh — stubs for suites that run the real lifecycle
# commands (stop, uninstall, restart, migrate) (XACA-2115).
#
# `aiteamforge stop` kills every process matching `server\.py [0-9]`, by design
# (XACA-0560-001). Sandboxing HOME does not contain that: process lookup is
# machine-wide, so an unstubbed stop kills the developer's live LCARS servers.
#
# live_state_stubs_install <bin-dir>
#   Writes these to <bin-dir> and prepends it to PATH:
#     pgrep              finds nothing (exit 1)
#     pkill, killall     kill nothing (exit 1, "no process matched")
#     launchctl          `list` succeeds with no jobs, `print` reports not
#                        found, everything else succeeds and does nothing
#   Every call is appended to <bin-dir>/calls.log as "<tool> <args>".
#
# Returns non-zero if any stub cannot be written. Callers must stop then:
#   live_state_stubs_install "$TEST_TMP_DIR/live-stubs" || exit 1
#
# launchctl_stub_install <bin-dir>
#   Only the launchctl stub above, for a suite that needs the real pgrep/pkill
#   for processes of its own (XACA-2086). Same log, same return contract.
launchctl_stub_install() {
  local _bin="$1"
  [ -n "$_bin" ] || return 1
  mkdir -p "$_bin" || return 1
  : > "$_bin/calls.log" || return 1
  # shellcheck disable=SC2016  # $* and $1 belong to the generated stub
  printf '#!/bin/bash\necho "launchctl $*" >> "%s/calls.log"\n[ "${1:-}" = print ] && exit 113\nexit 0\n' \
    "$_bin" > "$_bin/launchctl" || return 1
  chmod +x "$_bin/launchctl" || return 1
  export PATH="$_bin:$PATH"
}

live_state_stubs_install() {
  local _bin="$1" _tool
  [ -n "$_bin" ] || return 1
  mkdir -p "$_bin" || return 1
  for _tool in pgrep pkill killall; do
    printf '#!/bin/bash\necho "%s $*" >> "%s/calls.log"\nexit 1\n' \
      "$_tool" "$_bin" > "$_bin/$_tool" || return 1
    chmod +x "$_bin/$_tool" || return 1
  done
  # Last: it changes PATH, which must stay untouched if a stub above failed.
  launchctl_stub_install "$_bin"
}
