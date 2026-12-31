#!/bin/bash
# msg-client-deps.sh
# DoubleNode Dev-Team Infrastructure (AITeamForge)
#
# XACA-1225-001: idempotent, fail-soft installer for the kb-msg Tier-2 sealed-
# relay client's Node dependency (libsodium-wrappers), shared VERBATIM between
# install-shell.sh (fresh installs) and aiteamforge-upgrade.sh (already-
# provisioned machines) so the two paths can never drift out of sync with each
# other — the exact install-only-reaches-fresh-installs bug class this repo
# has hit before (XACA-0747/0751/0814/1078-004; see also
# feedback_install_time_provisioning_unreachable_from_upgrade.md).
#
# ROOT CAUSE (measured on M1Mini 2026-09-14, fresh tap v0.20.13, fleet=skip):
# install-shell.sh's install_helper_scripts() ships
# ~/aiteamforge/scripts/{msg-client.js,vault-keygen.js,package.json,
# package-lock.json}, but no installer ever ran `npm ci` there. The only
# `npm ci` anywhere in the tap is install-fleet-monitor.sh's Fleet Monitor
# SERVER install, which a fleet=skip consumer never reaches. kb-msg-provision
# then runs `node vault-keygen.js` DIRECTLY — bypassing msg-client.sh's own
# lazy-bootstrap-with-cooldown (msg-client.sh's bootstrap only fires when
# msg-client.sh itself is invoked, e.g. by fleet-reporter.sh's pull_messages())
# — and dies with "Cannot find module 'libsodium-wrappers'".
#
# Call sites:
#   - install-shell.sh: install_shell_environment(), right after
#     install_helper_scripts() lays the files down (fresh install).
#   - aiteamforge-upgrade.sh: update_msg_client_deps(), wired into the main
#     run sequence right after update_runtime_helpers() and right before
#     provision_msg_routing() — the exact call that fails today without this
#     step ever having run (already-provisioned machines).
#
# Must tolerate BOTH callers' shell strictness: install-kanban.sh-family
# scripts run `set -euo pipefail`; aiteamforge-upgrade.sh runs `set -eo
# pipefail` (no -u, but still `set -e`). Never end a function here on a bare
# `[[ cond ]] && cmd` — under `set -e` that silently aborts the CALLING
# script's entire run when cond is false
# (feedback_set_e_last_line_short_circuit.md) — every branch below returns
# explicitly via an `if`/`return 0`, never via `&&` short-circuit.

# XACA-1225-021: the vault-tier readiness vocabulary (credential census +
# the LOUD install/upgrade warning below). Located relative to THIS file so
# both callers (install-shell.sh via $SCRIPT_DIR/../lib, aiteamforge-upgrade.sh
# via $LIBEXEC_DIR/lib) pick up the sibling without threading a path through.
# Defensive: if the sibling is missing (partially-upgraded install), the call
# sites below fall back to an unconditional loud warning — never silence.
# shellcheck source=./vault-readiness.sh
_aitf_mcd_dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
if [ -n "$_aitf_mcd_dir" ] && [ -f "$_aitf_mcd_dir/vault-readiness.sh" ]; then
  . "$_aitf_mcd_dir/vault-readiness.sh"
fi
unset _aitf_mcd_dir

# _aitf_mcd_vault_warning <scripts_dir> <reason> — LOUD (not fatal) warning
# that the vault credential tier is off. Delegates the condition and wording
# to vault-readiness.sh; if that lib is unavailable, prints a short loud
# banner unconditionally (fail-closed: loud is the safe direction).
_aitf_mcd_vault_warning() {
  if command -v aitf_vault_tier_loud_warning >/dev/null 2>&1; then
    aitf_vault_tier_loud_warning "$1" "$2"
    return 0
  fi
  {
    echo "################################################################################"
    echo "##  WARNING: VAULT CREDENTIAL TIER IS OFF (${2}) — teams without an env-var"
    echo "##  key will REFUSE TO LAUNCH. Fix: (cd \"${1}\" && npm ci --omit=dev)"
    echo "################################################################################"
  } >&2
  return 0
}

# _aitf_consumer_datafiles: the non-executed require()/import payload that
# must ship alongside the executable helper scripts in
# $AITEAMFORGE_DIR/scripts/ on EVERY consumer box — msg-client.js's and
# vault-fetch.js's require()'d siblings, plus the package manifest/lockfile
# that anchors provision_msg_client_node_deps()'s `npm ci` above.
#
# XACA-1322-001: previously this exact five-name list was hand-duplicated in
# install-shell.sh's install_helper_scripts() (fresh installs) only.
# aiteamforge-upgrade.sh's update_runtime_helpers() never re-shipped it (its
# sweep targets *.sh/*.py, plus a vault-fetch.js-only special case) — so an
# upgraded box could end up with a NEW vault-fetch.js next to a STALE
# vault-keygen.js, e.g. vault-fetch.js calling a function
# (kg.resolveFleetUrl) that the old sibling doesn't define yet, and `cc`
# crashing with a TypeError at the require() boundary. This function is now
# the ONE place either caller reads the list from, so they can never drift
# apart again — same "shared source of truth" discipline this file already
# applies to provision_msg_client_node_deps() itself (see the file header).
#
# Call sites:
#   - install-shell.sh: install_helper_scripts()'s datafile loop (fresh
#     install).
#   - aiteamforge-upgrade.sh: update_runtime_helpers()'s datafile loop
#     (XACA-1322-002; replaces the vault-fetch.js-only XACA-1312 special
#     case) — already-provisioned machines, on upgrade.
#
# Style/compat: heredoc-to-stdout, mirroring
# _xaca0673_mandatory_materialize_basenames() in aiteamforge-upgrade.sh —
# bash 3.2 safe (no associative arrays, no mapfile), safe to source twice
# (plain function definition, no top-level side effects), and consumable
# with either `for f in $(_aitf_consumer_datafiles)` (word-splits on
# whitespace/newlines; every entry here is a bare filename with no spaces or
# glob metacharacters) or `case $'\n'"$(_aitf_consumer_datafiles)"$'\n' in`
# for a membership test.
_aitf_consumer_datafiles() {
  cat <<'EOF'
msg-client.js
vault-keygen.js
vault-fetch.js
package.json
package-lock.json
EOF
}

# Compute a cheap, portable content stamp for package-lock.json so repeat
# upgrades skip a reinstall unless the shipped lockfile actually changed.
# shasum/sha256sum preferred (content-addressed, both ship on stock macOS);
# falls back to size+mtime on a box with neither — a weaker but still
# functional change detector, never a hard failure.
_xaca1225_lockfile_stamp() {
  local f="$1"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$f" 2>/dev/null | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$f" 2>/dev/null | awk '{print $1}'
  else
    local sz mt
    sz=$(wc -c <"$f" 2>/dev/null | tr -d ' ')
    mt=$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || echo "")
    printf 'sz%s-mt%s' "$sz" "$mt"
  fi
}

# _aitf_mcd_npm_limit: seconds `npm ci` may run. AITEAMFORGE_NPM_CI_TIMEOUT
# overrides it; anything but a whole number from 1 to 86400 is ignored, loudly.
_aitf_mcd_npm_limit() {
  local limit="${AITEAMFORGE_NPM_CI_TIMEOUT:-300}"
  case "$limit" in
    *[!0-9]*|??????*) limit=0 ;;
  esac
  if [ "$limit" -lt 1 ] || [ "$limit" -gt 86400 ]; then
    echo "Note: ignoring AITEAMFORGE_NPM_CI_TIMEOUT='${AITEAMFORGE_NPM_CI_TIMEOUT:-}' (need 1-86400 seconds); using 300." >&2
    limit=300
  fi
  printf '%s\n' "$limit"
}

# _aitf_mcd_npm_ci <scripts_dir> <limit_seconds>: run `npm ci`, but never for
# longer than the limit (XACA-2086: one hung for 15 hours). Returns npm's exit
# code, or 124 when the limit was hit. macOS has no `timeout`.
#
# The supervisor is a separate bash, so the caller's traps, shell options and
# job table are untouched. Its output goes to /dev/null, so nothing it leaves
# behind can hold a caller's $(...) pipe open.
#   - npm gets its own process group; the whole group is killed, plus any
#     descendant that moved to another group.
#   - Ctrl-C or TERM kills npm too, then ends the supervisor by the same signal.
#   - It also watches the caller: a TERM sent only to the caller would otherwise
#     leave npm running with nobody to stop it. (A bash caller with an EXIT trap
#     puts such a TERM off until npm ends; the limit still bounds that wait.)
_aitf_mcd_npm_ci() {
  # shellcheck disable=SC2016  # expanded by the child bash, not here
  /bin/bash -c '
    set +eu
    cd "$1" || exit 1
    limit="$2" caller="$3" parent="$PPID" npm_pid=""

    # The given PIDs and all their descendants, one per line.
    family() {
      /bin/ps -axo pid=,ppid= | awk -v roots="$*" '\''
        { parent_of[$1] = $2 }
        END {
          n = split(roots, r, " ")
          for (i = 1; i <= n; i++) if (r[i] in parent_of) want[r[i]] = 1
          do {
            grew = 0
            for (p in parent_of)
              if (!(p in want) && (parent_of[p] in want)) { want[p] = 1; grew = 1 }
          } while (grew)
          for (p in want) print p
        }'\''
    }
    kill_npm() {
      npm_pid="${npm_pid:-$!}"   # a signal can land before npm_pid is set
      [ -n "$npm_pid" ] || return 0
      local pids tries=0
      pids="$(family "$npm_pid")"
      kill -TERM -- "-$npm_pid" $pids
      # 2 seconds to exit cleanly. Remember every PID seen: once npm is gone its
      # children no longer lead back to it.
      while [ "$tries" -lt 10 ]; do
        pids="$(family $pids)"
        [ -n "$pids" ] || kill -0 -- "-$npm_pid" || return 0
        /bin/sleep 0.2
        tries=$((tries + 1))
      done
      kill -KILL -- "-$npm_pid" $(family $pids)
    }
    die_by() {
      trap "" INT TERM HUP
      kill_npm
      trap - "$1"
      kill -s "$1" $$
    }
    trap "die_by INT" INT
    trap "die_by TERM" TERM
    trap "die_by HUP" HUP

    # Job control only for this one launch: it is what gives npm its own group.
    set -m
    npm ci --omit=dev --silent &
    npm_pid=$!
    set +m

    SECONDS=0
    while kill -0 "$npm_pid"; do
      if [ "$SECONDS" -ge "$limit" ]; then
        kill_npm
        exit 124
      fi
      if ! kill -0 "$parent" || ! kill -0 "$caller"; then
        kill_npm
        exit 1
      fi
      /bin/sleep 0.2
    done
    wait "$npm_pid"
    rc=$?
    [ "$rc" -ne 124 ] || rc=1   # 124 is reserved for the limit
    exit "$rc"
  ' aitf-npm-ci "$1" "$2" "$$" </dev/null >/dev/null 2>&1
}

# provision_msg_client_node_deps <scripts_dir> [dry_run]
#
# <scripts_dir>: directory containing the shipped msg-client.js/vault-keygen.js/
#   package.json/package-lock.json (normally $AITEAMFORGE_DIR/scripts, the
#   flattened tap-consumer layout — see msg-client.sh's own SCRIPT_DIR
#   resolution for why these files are always siblings on a consumer box).
# [dry_run]: "true" to preview only, never invokes npm. Defaults to
#   ${DRY_RUN:-false} so aiteamforge-upgrade.sh's own --dry-run flag is
#   honoured for free without every call site having to thread it through.
#
# ALWAYS returns 0 — every failure mode here (files not shipped, no node/npm
# on PATH, a network failure, npm exiting non-zero or running past its time
# limit) is fail-soft: this must never abort `aiteamforge setup` or
# `aiteamforge upgrade`. A missing Node.js disables cross-machine kb-msg
# (Tier 2, sealed relay) — same-machine kb-msg (Tier 1) is unaffected — AND the vault credential tier (vault-fetch.sh needs
# the same libsodium-wrappers), which is why those two failure branches print
# a LOUD boxed warning via _aitf_mcd_vault_warning (XACA-1225-021). Loud, not
# fatal: the rc stays 0. Callers that need to know whether deps ended
# up installed should test scripts_dir/node_modules/libsodium-wrappers
# themselves rather than trusting this function's exit code for that.
provision_msg_client_node_deps() {
  local scripts_dir="${1:?provision_msg_client_node_deps: scripts_dir required}"
  local dry_run="${2:-${DRY_RUN:-false}}"

  local lockfile="$scripts_dir/package-lock.json"
  local pkgjson="$scripts_dir/package.json"
  local node_modules_dir="$scripts_dir/node_modules"
  local stamp_file="$node_modules_dir/.xaca1225-lockfile-stamp"

  # Nothing shipped to this box yet (older tap install predating XACA-0777,
  # or a layout that never received the msg-client files) — silent no-op,
  # not an error: there is nothing to provision deps FOR.
  if [ ! -f "$lockfile" ] || [ ! -f "$pkgjson" ]; then
    return 0
  fi

  if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "Note: Node.js/npm not found on PATH — skipping kb-msg client dependency install." >&2
    echo "      Cross-machine kb-msg (Tier 2, sealed relay) will be unavailable until Node.js >= 18 is installed; same-machine kb-msg is unaffected." >&2
    # XACA-1225-021: the same Node deps back the vault credential tier, and
    # its failure mode is NOT benign — say so loudly.
    _aitf_mcd_vault_warning "$scripts_dir" "Node.js/npm not found on PATH"
    return 0
  fi

  local current_stamp
  current_stamp="$(_xaca1225_lockfile_stamp "$lockfile")"

  # Skip reinstalling on every nightly upgrade unless the shipped lockfile
  # actually changed since the last successful install.
  if [ -d "$node_modules_dir/libsodium-wrappers" ] && [ -f "$stamp_file" ]; then
    local prior_stamp
    prior_stamp="$(cat "$stamp_file" 2>/dev/null || echo "")"
    if [ -n "$current_stamp" ] && [ "$prior_stamp" = "$current_stamp" ]; then
      return 0
    fi
  fi

  if [ "$dry_run" = "true" ]; then
    echo "Would run: npm ci --omit=dev (kb-msg client Node deps) in $scripts_dir"
    return 0
  fi

  echo "Installing kb-msg client Node dependencies (npm ci --omit=dev) in $scripts_dir..."
  local npm_limit npm_rc=0
  npm_limit="$(_aitf_mcd_npm_limit)"
  _aitf_mcd_npm_ci "$scripts_dir" "$npm_limit" || npm_rc=$?
  if [ "$npm_rc" -eq 0 ]; then
    # npm ci recreates node_modules from scratch, so the stamp can only be
    # written AFTER a successful install (writing it earlier would survive
    # npm ci's own directory wipe and lie about what's actually installed).
    if mkdir -p "$node_modules_dir" 2>/dev/null; then
      printf '%s' "$current_stamp" >"$stamp_file" 2>/dev/null || true
    fi
    echo "kb-msg client Node dependencies installed."
    return 0
  fi

  # Fail soft: a network hiccup or a stale registry cache are both plausible
  # and recoverable later — never abort setup/upgrade over this.
  local npm_problem="failed"
  if [ "$npm_rc" -eq 124 ]; then
    npm_problem="timed out after ${npm_limit}s and was stopped"
  fi
  echo "Warning: npm ci ${npm_problem} for kb-msg client deps in $scripts_dir." >&2
  if [ "$npm_rc" -eq 124 ]; then
    echo "         On a slow connection, allow more time with AITEAMFORGE_NPM_CI_TIMEOUT=<seconds>." >&2
  fi
  echo "         Cross-machine kb-msg (Tier 2, sealed relay) will be unavailable until this is resolved by hand:" >&2
  echo "         (cd \"$scripts_dir\" && npm ci --omit=dev)" >&2
  # XACA-1225-021: ...and the vault credential tier is off too, which makes
  # undeclared/keyless routed teams REFUSE to launch. Loud, still non-fatal.
  _aitf_mcd_vault_warning "$scripts_dir" "npm ci --omit=dev ${npm_problem} in $scripts_dir"
  return 0
}
