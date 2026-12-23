#!/bin/bash
# validate-install.sh
# Post-install validation for AITeamForge
# Checks that all installed components landed correctly after setup
#
# Usage: source this file, then call validate_installation [install_dir]
# Returns: 0 if all required checks pass, 1 if any required checks fail
#
# Output: structured pass/warn/fail summary with remediation hints

# Guard against double-sourcing
if [[ -n "${_VALIDATE_INSTALL_SH_LOADED:-}" ]]; then
    return 0 2>/dev/null || true
fi
_VALIDATE_INSTALL_SH_LOADED=1

# Resolve tap-owned Python venv interpreter ($AITEAMFORGE_PYTHON).
# python-env.sh lives alongside this file in the same lib/ directory.
_atf_validate_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
# shellcheck source=./python-env.sh
[ -f "$_atf_validate_script_dir/python-env.sh" ] && . "$_atf_validate_script_dir/python-env.sh" 2>/dev/null || true
# shellcheck source=./common.sh
[ -f "$_atf_validate_script_dir/common.sh" ] && . "$_atf_validate_script_dir/common.sh" 2>/dev/null || true
# launchagents.sh: reachable from bin/aiteamforge-doctor.sh (sources it before
# this file) but NOT from bin/aiteamforge-setup.sh (sources common.sh only) —
# XACA-1097. Self-resolve it here too so _val_check_launchagents' load-verify
# and disabled-detection helpers (_xaca0734_launchctl_is_loaded,
# _xaca1097_launchctl_is_disabled) are available on both paths. Verified to
# have no top-level side effects beyond its own double-source guard, so it is
# safe to source unconditionally.
# shellcheck source=./launchagents.sh
[ -f "$_atf_validate_script_dir/launchagents.sh" ] && . "$_atf_validate_script_dir/launchagents.sh" 2>/dev/null || true
# config.sh: get_framework_dir() -- needed below to locate the shipped
# share/scripts/ copy the vault-drift check byte-compares against. Neither
# bin/aiteamforge-doctor.sh nor bin/aiteamforge-setup.sh (the two callers of
# validate_installation) source config.sh themselves, so self-resolve it
# here too, same as the other libs above. Has no top-level side effects
# (function definitions only) so it is safe to source defensively / twice.
# shellcheck source=./config.sh
[ -f "$_atf_validate_script_dir/config.sh" ] && . "$_atf_validate_script_dir/config.sh" 2>/dev/null || true
# XACA-1322-013: shared vault-fetch.js/vault-keygen.js drift detector -- ONE
# implementation sourced by both this file and aiteamforge-doctor.sh so the
# two checks can no longer drift apart (see vault-drift.sh's own header for
# the history of what happened when they did).
# shellcheck source=./vault-drift.sh
[ -f "$_atf_validate_script_dir/vault-drift.sh" ] && . "$_atf_validate_script_dir/vault-drift.sh" 2>/dev/null || true
unset _atf_validate_script_dir

# ─── Colors (safe to redefine if not already set) ───────────────────────────

_VAL_RED='\033[0;31m'
_VAL_GREEN='\033[0;32m'
_VAL_YELLOW='\033[1;33m'
_VAL_CYAN='\033[0;36m'
_VAL_BOLD='\033[1m'
_VAL_NC='\033[0m'

# ─── Counters ────────────────────────────────────────────────────────────────

_VAL_PASS=0
_VAL_WARN=0
_VAL_FAIL=0
_VAL_FAIL_MSGS=()
_VAL_WARN_MSGS=()

# ─── Internal helpers ─────────────────────────────────────────────────────────

_val_pass() {
    echo -e "  ${_VAL_GREEN}✓${_VAL_NC} $1"
    _VAL_PASS=$((_VAL_PASS + 1))
}

_val_warn() {
    local msg="$1"
    local hint="${2:-}"
    echo -e "  ${_VAL_YELLOW}⚠${_VAL_NC} ${msg}"
    [ -n "$hint" ] && echo -e "    ${_VAL_CYAN}Fix:${_VAL_NC} ${hint}"
    _VAL_WARN=$((_VAL_WARN + 1))
    _VAL_WARN_MSGS+=("$msg")
}

_val_fail() {
    local msg="$1"
    local hint="${2:-}"
    echo -e "  ${_VAL_RED}✗${_VAL_NC} ${msg}"
    [ -n "$hint" ] && echo -e "    ${_VAL_CYAN}Fix:${_VAL_NC} ${hint}"
    _VAL_FAIL=$((_VAL_FAIL + 1))
    _VAL_FAIL_MSGS+=("$msg")
}

_val_section() {
    echo ""
    echo -e "${_VAL_BOLD}${_VAL_CYAN}$1${_VAL_NC}"
    echo "  ─────────────────────────────────────────────────────"
}

_file_exists_x() {
    local path="$1"
    [ -f "$path" ] && [ -x "$path" ]
}

# ─── Reset counters (call before each validation run) ────────────────────────

_val_reset() {
    _VAL_PASS=0
    _VAL_WARN=0
    _VAL_FAIL=0
    _VAL_FAIL_MSGS=()
    _VAL_WARN_MSGS=()
}

# ─── Check: Config file exists and is valid JSON ─────────────────────────────

_val_check_config() {
    local install_dir="$1"
    local config="${install_dir}/.aiteamforge-config"

    _val_section "Installation Config"

    if [ ! -f "$config" ]; then
        _val_fail "Config file missing: ${config}" \
            "Run: aiteamforge setup"
        return
    fi
    _val_pass "Config file exists"

    if command -v jq &>/dev/null; then
        if jq empty "$config" 2>/dev/null; then
            _val_pass "Config file is valid JSON"
        else
            _val_fail "Config file is malformed JSON" \
                "Run: aiteamforge setup --upgrade  (will regenerate config)"
        fi

        # Validate required fields
        local version
        version="$(jq -r '.version // empty' "$config" 2>/dev/null || true)"
        if [ -n "$version" ]; then
            _val_pass "Config version: ${version}"
        else
            _val_warn "Config missing version field"
        fi

        local install_d
        install_d="$(jq -r '.install_dir // empty' "$config" 2>/dev/null || true)"
        if [ -n "$install_d" ]; then
            _val_pass "Config install_dir: ${install_d}"
        else
            _val_warn "Config missing install_dir field"
        fi
    else
        _val_warn "jq not installed — cannot validate JSON config structure"
    fi
}

# ─── Check: Core install directory structure ──────────────────────────────────

_val_check_install_dir() {
    local install_dir="$1"

    _val_section "Core Directory Structure"

    if [ ! -d "$install_dir" ]; then
        _val_fail "Install directory missing: ${install_dir}" \
            "Run: aiteamforge setup"
        return
    fi
    _val_pass "Install directory: ${install_dir}"

    # Directories that should always be present after setup
    local required_dirs=(
        "templates"
        "docs"
        "scripts"
        "avatars"
    )

    for d in "${required_dirs[@]}"; do
        if [ -d "${install_dir}/${d}" ]; then
            _val_pass "${d}/"
        else
            _val_warn "${d}/ missing" \
                "Run: aiteamforge setup --upgrade"
        fi
    done
}

# ─── Check: Helper scripts are present and executable ────────────────────────

_val_check_scripts() {
    local install_dir="$1"
    local scripts_dir="${install_dir}/scripts"

    _val_section "Helper Scripts"

    if [ ! -d "$scripts_dir" ]; then
        _val_fail "scripts/ directory missing" \
            "Run: aiteamforge setup --upgrade"
        return
    fi

    # Key scripts that must be present and executable
    local required_scripts=(
        "iterm2_window_manager.py"
        "agent-panel-display.sh"
        "display-agent-avatar.sh"
        "lcars-tmp-dir.sh"
        # XACA-0796: the kb-msg relay entrypoints. fleet-reporter.sh resolves
        # msg-client.sh as a SIBLING and Guard 1 tests `[ -x "$client" ]`, so
        # both must be present AND executable for the relay to run at all.
        "fleet-reporter.sh"
        "msg-client.sh"
        # XACA-1225-002: the kb-msg inbox hook script — a standalone
        # entrypoint (not a sibling any other file requires), but part of the
        # same kb-msg feature surface as fleet-reporter.sh/msg-client.sh
        # above, so it is checked alongside them.
        "msg-inbox-check.sh"
        # XACA-1184-008: the ai.credential resolver sourced by
        # display-agent-avatar.sh (listed above) and the nine team banners.
        # Checked here for precisely the reason the XACA-0796 note below gives:
        # this is a transitive SIBLING, and an entrypoint-only check cannot see
        # it go missing — display-agent-avatar.sh is present and passes while
        # the helper it sources is absent. Its callers guard on
        # `command -v atf_team_account_fields`, so the live symptom is an empty
        # account label, never an error. Executable, like the other sourced *.sh
        # libraries the installer chmod +x's.
        "team-account-display.sh"
        # XACA-1753: fleet session-guard set (hook guards + checkers + aitf-root).
        # Guards fail open silently when a sibling is absent, so presence AND
        # exec bit are checked here.
        "aitf-root.sh"
        "kb-gh-credential-guard.sh"
        "kb-knowledge-sync-guard.sh"
        "kanban-crash-detect.sh"
        "kb-session-knowledge-check.sh"
        "kb-team-registry-loss-guard.sh"
        "kb-lcars-port-drift-guard.sh"
        "kb-where-refresh.sh"
        "kb-gh-credential-check.sh"
        "kb-team-registry-loss-check.py"
        "kb-knowledge-sync-health-check.sh"
        "kb-lcars-port-drift-check.sh"
        "kb-live-config-drift-guard.sh"
        "kb-live-config-drift-check.sh"
        # XACA-2156: registered for 14 events by the settings template.
        "kb-agent-wait-state.sh"
    )

    for script in "${required_scripts[@]}"; do
        local path="${scripts_dir}/${script}"
        if [ ! -f "$path" ]; then
            _val_warn "${script} missing from scripts/"  \
                "Run: aiteamforge setup --upgrade"
        elif [ ! -x "$path" ]; then
            _val_warn "${script} not executable" \
                "Run: chmod +x '${path}'"
        else
            _val_pass "${script} (executable)"
        fi
    done

    # XACA-0796: non-executed relay payload — presence only, NO executable check.
    # These have no shebang and are never exec'd directly (msg-client.js is
    # reached via `exec node`, vault-keygen.js via require(), package.json is a
    # manifest), so asserting +x here would demand a mode bit the installer
    # deliberately does not set.
    #
    # Why doctor checks these at all: the original XACA-0796 defect was an
    # install-time ALLOWLIST GAP — files mirrored into share/ but never copied
    # to scripts/. That class is invisible to a check that only looks at
    # entrypoints, because the entrypoint is present and it is the transitive
    # sibling that is missing. Checking the payload is what makes a recurrence
    # detectable by `aiteamforge doctor` instead of surfacing as a silently
    # swallowed MODULE_NOT_FOUND every reporter cycle.
    local required_relay_data=(
        "msg-client.js"
        "vault-keygen.js"
        "package.json"
        "package-lock.json"
    )

    for datafile in "${required_relay_data[@]}"; do
        local dpath="${scripts_dir}/${datafile}"
        if [ ! -f "$dpath" ]; then
            _val_warn "${datafile} missing from scripts/ (kb-msg relay will fail)" \
                "Run: aiteamforge setup --upgrade"
        else
            _val_pass "${datafile} (present)"
        fi
    done

    # Root-level backward-compat copy of window manager
    local root_wm="${install_dir}/iterm2_window_manager.py"
    if [ -f "$root_wm" ]; then
        _val_pass "iterm2_window_manager.py (root copy)"
    else
        _val_warn "iterm2_window_manager.py missing from install root" \
            "Run: cp '${scripts_dir}/iterm2_window_manager.py' '${install_dir}/iterm2_window_manager.py'"
    fi
}

# ─── Check: vault-fetch.js / vault-keygen.js drift ────────────────────────────
#
# vault-fetch.js require()s ./vault-keygen.js (a same-directory sibling in
# scripts/) and calls several kg.* members on it to locate/talk to the
# fleet-monitor relay. An upgrade that refreshes vault-fetch.js but leaves a
# stale vault-keygen.js beside it crashes `cc` at runtime with
# "kg.<name> is not a function". _val_check_scripts above only confirms BOTH
# files are PRESENT — it cannot see that they've drifted apart, because the
# missing piece is a function inside a file that already exists. This check
# closes that gap.
#
# XACA-1322-013: the actual detection logic lives in the shared
# libexec/lib/vault-drift.sh (_aitf_vault_drift_check), sourced above --
# this function only renders that result in validate-install's PASS/WARN/
# FAIL style. Do not re-add drift-detection logic here; fix vault-drift.sh
# instead so aiteamforge-doctor.sh's copy of this check can't drift from it
# again (that duplication is exactly what let the same false-PASS/false-FAIL
# bug ship in both places -- PR #965 review).
_val_check_vault_drift() {
    local install_dir="$1"
    local scripts_dir="${install_dir}/scripts"
    local fetch_js="${scripts_dir}/vault-fetch.js"

    # Nothing to check if vault-fetch.js itself isn't installed — its own
    # presence/absence is already covered by _val_check_scripts above.
    #
    # XACA-1322-016: `return 0`, not a bare `return` -- a bare `return`
    # here propagates $? from the FAILING `[ -f ... ]` test it follows
    # (i.e. exit 1), so this "nothing to do" early exit itself makes
    # `_val_check_vault_drift` return non-zero. That's harmless when the
    # caller is `validate_installation`'s own internal (unguarded)
    # sequence, because `validate_installation` is always invoked wrapped
    # in `|| true` or an `if` condition by its own two real callers -- but
    # a direct, unguarded call to `_val_check_vault_drift` under a bare
    # `set -eo pipefail` (exactly how a reviewer/tester reproduces this
    # class of defect) would abort right here, before ever reaching a
    # PASS/WARN/FAIL/SKIP render.
    [ -f "$fetch_js" ] || return 0

    _val_section "Vault Fetch/Keygen Compatibility"

    local shipped_dir=""
    if command -v get_framework_dir >/dev/null 2>&1; then
        shipped_dir="$(get_framework_dir)/share/scripts"
    fi

    if ! command -v _aitf_vault_drift_check >/dev/null 2>&1; then
        _val_warn "vault-drift.sh not available — could not verify vault-keygen.js/vault-fetch.js compatibility" \
            "Expected: libexec/lib/vault-drift.sh alongside validate-install.sh"
        return
    fi

    _aitf_vault_drift_check "$scripts_dir" "$shipped_dir"

    case "$_AITF_VD_STATUS" in
        PASS) _val_pass "$_AITF_VD_MSG" ;;
        WARN) _val_warn "$_AITF_VD_MSG" ;;
        FAIL) _val_fail "$_AITF_VD_MSG" ;;
        *) : ;;  # SKIP (or unset) -- nothing to render; the fetch_js gate above already covers it
    esac
}

# ─── Check: Team directories have required structure ─────────────────────────

_val_check_teams() {
    local install_dir="$1"
    local config="${install_dir}/.aiteamforge-config"

    _val_section "Team Directories"

    # Read team list from config
    local teams=()
    if command -v jq &>/dev/null && [ -f "$config" ]; then
        while IFS= read -r t; do
            [ -n "$t" ] && teams+=("$t")
        done < <(jq -r '.teams[]? // empty' "$config" 2>/dev/null)
    fi

    if [ ${#teams[@]} -eq 0 ]; then
        _val_warn "No teams found in config — skipping team checks"
        return
    fi

    local team_paths_present=false
    if command -v jq &>/dev/null && [ -f "$config" ]; then
        local tp_count
        tp_count="$(jq '.team_paths | length' "$config" 2>/dev/null || echo 0)"
        [ "${tp_count:-0}" -gt 0 ] && team_paths_present=true
    fi

    for team_id in "${teams[@]}"; do
        echo ""
        echo -e "  ${_VAL_BOLD}Team: ${team_id}${_VAL_NC}"

        # Determine team working dir from config's team_paths
        local team_dir=""
        if [ "$team_paths_present" = true ] && command -v jq &>/dev/null; then
            team_dir="$(jq -r --arg t "$team_id" '.team_paths[$t].working_dir // empty' "$config" 2>/dev/null || true)"
        fi

        # Fallback to install_dir/<team_id>
        if [ -z "$team_dir" ]; then
            team_dir="${install_dir}/${team_id}"
        fi

        if [ ! -d "$team_dir" ]; then
            _val_fail "  Team directory missing: ${team_dir}" \
                "Run: aiteamforge setup --upgrade"
            continue
        fi
        _val_pass "  Directory: ${team_dir}"

        # Kanban board — can be at team_dir/kanban/ or install_dir/kanban/
        local kanban_found=false
        local kanban_locations=(
            "${team_dir}/kanban/${team_id}-board.json"
            "${install_dir}/kanban/${team_id}-board.json"
        )
        for kb in "${kanban_locations[@]}"; do
            if [ -f "$kb" ]; then
                _val_pass "  Kanban board: ${kb##*/}"
                kanban_found=true
                break
            fi
        done
        if [ "$kanban_found" = false ]; then
            _val_warn "  Kanban board missing (${team_id}-board.json)" \
                "Run: aiteamforge setup --upgrade"
        fi

        # Personas directory
        local personas_dir="${team_dir}/personas"
        if [ -d "$personas_dir" ]; then
            local agent_count
            agent_count="$(find "$personas_dir" -name '*.md' 2>/dev/null | wc -l | tr -d ' ')"
            if [ "${agent_count:-0}" -gt 0 ]; then
                _val_pass "  Personas: ${agent_count} agent file(s)"
            else
                _val_warn "  Personas directory empty — no agent .md files" \
                    "Run: aiteamforge setup --upgrade"
            fi
        else
            _val_warn "  personas/ directory missing" \
                "Run: aiteamforge setup --upgrade"
        fi

        # Startup/shutdown scripts at install_dir root
        local startup_script="${install_dir}/${team_id}-startup.sh"
        local shutdown_script="${install_dir}/${team_id}-shutdown.sh"
        if _file_exists_x "$startup_script"; then
            _val_pass "  ${team_id}-startup.sh (executable)"
        elif [ -f "$startup_script" ]; then
            _val_warn "  ${team_id}-startup.sh not executable" \
                "Run: chmod +x '${startup_script}'"
        else
            _val_warn "  ${team_id}-startup.sh missing" \
                "Run: aiteamforge setup --upgrade"
        fi

        if _file_exists_x "$shutdown_script"; then
            _val_pass "  ${team_id}-shutdown.sh (executable)"
        elif [ -f "$shutdown_script" ]; then
            _val_warn "  ${team_id}-shutdown.sh not executable" \
                "Run: chmod +x '${shutdown_script}'"
        else
            _val_warn "  ${team_id}-shutdown.sh missing" \
                "Run: aiteamforge setup --upgrade"
        fi
    done
}

# ─── Check: LCARS UI files deployed ──────────────────────────────────────────

_val_check_lcars() {
    local install_dir="$1"

    _val_section "LCARS Kanban UI"

    local lcars_dir="${install_dir}/lcars-ui"
    if [ ! -d "$lcars_dir" ]; then
        _val_warn "lcars-ui/ directory missing — LCARS not deployed" \
            "Run: aiteamforge setup --upgrade  (select LCARS Kanban)"
        return
    fi
    _val_pass "lcars-ui/ directory"

    # Core LCARS files
    local lcars_files=(
        "server.py"
        "index.html"
    )

    for f in "${lcars_files[@]}"; do
        if [ -f "${lcars_dir}/${f}" ]; then
            _val_pass "lcars-ui/${f}"
        else
            _val_warn "lcars-ui/${f} missing" \
                "Run: aiteamforge setup --upgrade"
        fi
    done

    # Port config file
    local port_file="${lcars_dir}/.lcars-port"
    if [ -f "$port_file" ]; then
        local port
        port="$(cat "$port_file" 2>/dev/null | tr -d '[:space:]')"
        _val_pass "LCARS port config: ${port:-unknown}"
    else
        _val_warn "LCARS .lcars-port file missing" \
            "Run: aiteamforge setup --upgrade"
    fi

    # Python executable check for server
    if [ -f "${lcars_dir}/server.py" ]; then
        if command -v python3 &>/dev/null; then
            _val_pass "python3 available for LCARS server"
        else
            _val_fail "python3 not found — LCARS server cannot start" \
                "Run: brew install python@3.13"
        fi
    fi
}

# ─── Check: Python venv (tap-owned) ─────────────────────────────────────────

_val_check_python_venv() {
    # install_dir kept as parameter for call-site compatibility; not used here —
    # Python deps now live in the tap-owned venv, not in ~/aiteamforge/.venv.
    local install_dir="$1"

    _val_section "Python Virtual Environment (tap-owned)"

    # AITEAMFORGE_PYTHON is resolved at file-source time via python-env.sh.
    if [ -n "${AITEAMFORGE_PYTHON:-}" ] && [ "$AITEAMFORGE_PYTHON" != "python3" ] \
       && [ -x "$AITEAMFORGE_PYTHON" ]; then
        local atf_py_version
        atf_py_version=$("$AITEAMFORGE_PYTHON" --version 2>&1 | awk '{print $2}')
        _val_pass "Tap-owned venv Python (${atf_py_version:-unknown}) — ${AITEAMFORGE_PYTHON}"

        local venv_pip
        venv_pip="$(dirname "$AITEAMFORGE_PYTHON")/pip"
        if [ -x "$venv_pip" ]; then
            if "$venv_pip" show iterm2 &>/dev/null 2>&1; then
                local iterm2_ver
                iterm2_ver="$("$venv_pip" show iterm2 2>/dev/null | grep '^Version:' | awk '{print $2}')"
                _val_pass "iterm2 package installed (${iterm2_ver:-unknown version})"
            else
                _val_warn "iterm2 package not in tap venv" \
                    "Run: brew reinstall aiteamforge (provisions the tap-owned venv with all Python deps)"
            fi
        else
            _val_warn "pip not found in tap venv — venv may be incomplete" \
                "Run: brew reinstall aiteamforge (provisions the tap-owned venv with all Python deps)"
        fi
    else
        _val_warn "Tap-owned Python venv not found — Python deps unavailable" \
            "Run: brew reinstall aiteamforge (provisions the tap-owned venv with all Python deps)"
    fi
}

# ─── Check: Shell profile integration ────────────────────────────────────────

_val_check_shell_integration() {
    local install_dir="$1"

    _val_section "Shell Profile Integration"

    local zshrc="$HOME/.zshrc"
    if [ ! -f "$zshrc" ]; then
        _val_warn "~/.zshrc not found — cannot verify shell integration" \
            "Create ~/.zshrc and run: aiteamforge setup --upgrade"
        return
    fi

    # Check if aiteamforge is sourced anywhere in zshrc
    if grep -q "aiteamforge" "$zshrc" 2>/dev/null; then
        _val_pass "aiteamforge sourced in ~/.zshrc"
    else
        _val_warn "aiteamforge not found in ~/.zshrc" \
            "Run: aiteamforge setup --upgrade  (select shell environment)"
    fi

    # Check for kanban-helpers sourcing (may be in .zshrc directly or via aiteamforge-env.sh)
    if grep -q "kanban-helpers" "$zshrc" 2>/dev/null; then
        _val_pass "kanban-helpers sourced in ~/.zshrc"
    elif [ -f "${install_dir}/kanban-helpers.sh" ]; then
        _val_pass "kanban-helpers available (sourced via aiteamforge-env.sh)"
    else
        _val_warn "kanban-helpers not sourced in ~/.zshrc" \
            "Run: aiteamforge setup --upgrade  (select shell environment)"
    fi

    # Check that the aliases file exists (even if not yet sourced in current shell)
    local aliases_file="${install_dir}/claude_agent_aliases.sh"
    if [ -f "$aliases_file" ]; then
        _val_pass "Agent aliases file exists"
    else
        _val_warn "Agent aliases file missing: claude_agent_aliases.sh" \
            "Run: aiteamforge setup --upgrade"
    fi
}

# ─── Check: Fleet reporter config (if fleet was installed) ───────────────────

_val_check_fleet() {
    local install_dir="$1"

    local fleet_config="$HOME/.aiteamforge/fleet-config.json"
    local fleet_dir="${install_dir}/fleet-monitor"

    # Only run this check if fleet was actually installed
    if [ ! -f "$fleet_config" ] && [ ! -d "$fleet_dir" ]; then
        return  # Fleet not installed — skip silently
    fi

    _val_section "Fleet Monitor"

    if [ -f "$fleet_config" ]; then
        _val_pass "Fleet reporter config: ${fleet_config}"

        if command -v jq &>/dev/null; then
            if jq empty "$fleet_config" 2>/dev/null; then
                _val_pass "Fleet config is valid JSON"
            else
                _val_warn "Fleet config is malformed JSON"
            fi
        fi
    else
        _val_warn "Fleet reporter config missing: ${fleet_config}"
    fi

    local reporter_script="${fleet_dir}/client/fleet-reporter.sh"
    if [ -f "$reporter_script" ]; then
        if [ -x "$reporter_script" ]; then
            _val_pass "fleet-reporter.sh (executable)"
        else
            _val_warn "fleet-reporter.sh not executable" \
                "Run: chmod +x '${reporter_script}'"
        fi
    else
        _val_warn "fleet-reporter.sh missing" \
            "Run: aiteamforge setup --upgrade  (select Fleet Monitor)"
    fi
}

# ─── Check: LaunchAgents loaded ──────────────────────────────────────────────

_val_check_launchagents() {
    _val_section "LaunchAgents"

    local agents=(
        "com.aiteamforge.kanban-backup"
        "com.aiteamforge.lcars-health"
        "com.aiteamforge.cr-confluence-poller"
    )

    # XACA-1097: `launchctl load` exits 0 even when launchd REJECTS the job
    # (measured: a disabled agent's `load` prints "Load failed: 5: Input/output
    # error" to stderr and still returns 0), so the exit code alone can never
    # be trusted as proof the agent came up. Every branch below that used to
    # take that exit code at face value now verifies the actual post-condition
    # via the canonical _xaca0734_launchctl_is_loaded (exact-match on
    # `launchctl list`, not a substring grep). A DISABLED service is detected
    # up front via _xaca1097_launchctl_is_disabled and is never attempted —
    # a disabled service cannot be loaded no matter how many times `load` is
    # retried, so attempting it would just repeat the same lie.
    local _val_la_uid
    _val_la_uid="$(id -u 2>/dev/null)" || true

    for agent in "${agents[@]}"; do
        local plist="$HOME/Library/LaunchAgents/${agent}.plist"
        if [ ! -f "$plist" ]; then
            _val_warn "${agent} plist missing" \
                "Run: aiteamforge setup --upgrade"
        elif type _xaca0734_launchctl_is_loaded >/dev/null 2>&1 && _xaca0734_launchctl_is_loaded "$agent"; then
            _val_pass "${agent} loaded"
        elif type _xaca1097_launchctl_is_disabled >/dev/null 2>&1 && _xaca1097_launchctl_is_disabled "$agent"; then
            _val_warn "${agent} is disabled — cannot be auto-fixed (a disabled service can never be loaded)" \
                "Run: launchctl enable gui/${_val_la_uid}/${agent}"
        elif ! type _xaca0734_launchctl_is_loaded >/dev/null 2>&1; then
            # launchagents.sh did not load (unexpected on either consumer
            # path) — degrade to a clear warning rather than silently
            # skipping load-verification or hitting "command not found".
            _val_warn "${agent} plist exists but load-verify helpers unavailable" \
                "Run: launchctl load '${plist}'"
        else
            # Auto-fix: attempt the load, but NEVER trust its exit code —
            # verify the post-condition with the same exact-match helper
            # used above. Capture stderr instead of discarding it: it is the
            # only signal (e.g. "Load failed: 5: Input/output error") that
            # would otherwise expose why a "successful" load never registered.
            # `|| true` is REQUIRED, not cosmetic: this file is sourced by
            # both bin/aiteamforge-doctor.sh and bin/aiteamforge-setup.sh,
            # both of which run under `set -eo pipefail` — a failing
            # command-substitution assignment aborts the WHOLE caller script
            # the instant `load` returns non-zero, before the `if` below ever
            # runs (verified empirically; see feedback_pipefail_hides_exit_code.md
            # and this codebase's own doctor.sh precedent at its REMEDIATION_LOG
            # grep -c capture).
            local _val_la_stderr
            _val_la_stderr="$(_aitf_launchctl load "$plist" 2>&1 >/dev/null)" || true
            if _xaca0734_launchctl_is_loaded "$agent"; then
                _val_pass "${agent} loaded (was unloaded — auto-fixed)"
            else
                if [ -n "$_val_la_stderr" ]; then
                    _val_warn "${agent} plist exists but could not load (${_val_la_stderr})" \
                        "Run: launchctl load '${plist}'"
                else
                    _val_warn "${agent} plist exists but could not load" \
                        "Run: launchctl load '${plist}'"
                fi
            fi
        fi
    done
}

# ─── Main validation entrypoint ───────────────────────────────────────────────

# validate_installation [install_dir]
# install_dir defaults to ~/aiteamforge if not provided
# Returns 0 on all-pass/warn-only, 1 if any failures
validate_installation() {
    local install_dir="${1:-$HOME/aiteamforge}"

    _val_reset

    # Detect install profile — read marker file to suppress cockpit-irrelevant checks
    local _val_profile="full"
    if [ -f "${install_dir}/.install-profile" ]; then
        _val_profile="$(tr -d '[:space:]' < "${install_dir}/.install-profile")"
    fi

    echo ""
    echo -e "${_VAL_BOLD}╔════════════════════════════════════════════════════════════╗${_VAL_NC}"
    echo -e "${_VAL_BOLD}║         AITeamForge - Post-Install Validation              ║${_VAL_NC}"
    echo -e "${_VAL_BOLD}╚════════════════════════════════════════════════════════════╝${_VAL_NC}"
    echo ""
    echo -e "  Validating install at: ${_VAL_CYAN}${install_dir}${_VAL_NC}"
    echo -e "  Install profile:       ${_VAL_CYAN}${_val_profile}${_VAL_NC}"

    _val_check_config      "$install_dir"
    _val_check_install_dir "$install_dir"
    _val_check_scripts     "$install_dir"
    _val_check_vault_drift "$install_dir"

    if [ "$_val_profile" = "cockpit" ]; then
        # Cockpit profile: skip team dirs, LCARS server, shell integration,
        # fleet monitor, and LaunchAgents — they are not installed by design.
        # Instead validate cockpit-critical components.
        #
        # XACA-1070-028 (PR #865 round 3 review): that used to be an
        # unconditional truth for EVERY cockpit install. Since XACA-1070's
        # "Cockpit mandatory-team LCARS instance" carve-out
        # (bin/aiteamforge-setup.sh), a cockpit box with a mandatory team
        # actually DOES get that team's directory (install-team.sh runs
        # unconditionally for it) and an LCARS UI instance (install_lcars_ui
        # + configure_lcars_port, narrowed to "cockpit + a mandatory team was
        # force-appended") — so the two blind `_val_pass` lines below became
        # false for exactly that case, and this branch never checked the
        # mandatory team's board at all. Route to the SAME real check
        # functions the non-cockpit branch below already uses whenever there
        # is actually something on disk to check; only fall back to the
        # blind pass when there genuinely is nothing (any cockpit box with no
        # mandatory team declared in its registry). `_val_check_teams` reads .teams[] itself, which on
        # cockpit can only ever contain mandatory ids by construction — no
        # separate mandatory-team lookup is needed here to decide whether to
        # route; the presence of ANY team in .teams[] already answers it.
        local _val_cockpit_team_count=0
        if command -v jq &>/dev/null && [ -f "${install_dir}/.aiteamforge-config" ]; then
            _val_cockpit_team_count="$(jq '[.teams[]? // empty] | length' "${install_dir}/.aiteamforge-config" 2>/dev/null || echo 0)"
        fi
        if [ "${_val_cockpit_team_count:-0}" -gt 0 ]; then
            _val_check_teams "$install_dir"   # prints its own "Team Directories" section
        else
            _val_section "Teams"
            _val_pass "Team directories (not installed — cockpit profile, no mandatory team declared)"
        fi

        if [ -d "${install_dir}/lcars-ui" ]; then
            _val_check_lcars "$install_dir"   # prints its own "LCARS Kanban UI" section
        else
            _val_section "LCARS Kanban UI"
            _val_pass "LCARS server (not installed — cockpit profile; runs on remote host)"
        fi

        _val_check_python_venv "$install_dir"

        _val_section "Shell Profile Integration"
        _val_pass "Shell aliases (not installed — cockpit profile)"

        _val_section "Fleet Monitor"
        _val_pass "Fleet monitor (not installed — cockpit profile)"

        _val_section "LaunchAgents"
        _val_pass "LaunchAgents (not installed — cockpit profile)"

        # Cockpit-specific: verify connect scripts exist
        _val_section "Connect Scripts (cockpit)"
        local _cs_count=0
        for _cs in "${install_dir}"/*-connect.sh; do
            [ -f "$_cs" ] && _cs_count=$((_cs_count + 1))
        done
        if [ "$_cs_count" -gt 0 ]; then
            _val_pass "Connect scripts installed (${_cs_count} team(s))"
        else
            _val_fail "No connect scripts found — re-run: aiteamforge setup --cockpit-only"
        fi
    else
        _val_check_teams       "$install_dir"
        _val_check_lcars       "$install_dir"
        _val_check_python_venv "$install_dir"
        _val_check_shell_integration "$install_dir"
        _val_check_fleet       "$install_dir"
        _val_check_launchagents
    fi

    # ── Summary ───────────────────────────────────────────────────────────────
    echo ""
    echo -e "${_VAL_BOLD}Validation Summary${_VAL_NC}"
    echo "  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo -e "  ${_VAL_GREEN}Passed:${_VAL_NC}   ${_VAL_PASS}"
    echo -e "  ${_VAL_YELLOW}Warnings:${_VAL_NC} ${_VAL_WARN}"
    echo -e "  ${_VAL_RED}Failed:${_VAL_NC}   ${_VAL_FAIL}"
    echo ""

    if [ $_VAL_FAIL -eq 0 ] && [ $_VAL_WARN -eq 0 ]; then
        echo -e "  ${_VAL_GREEN}Installation verified successfully — everything looks good.${_VAL_NC}"
    elif [ $_VAL_FAIL -eq 0 ]; then
        echo -e "  ${_VAL_YELLOW}Install complete with ${_VAL_WARN} warning(s). Non-critical items may need attention.${_VAL_NC}"
        echo -e "  Run ${_VAL_CYAN}aiteamforge doctor --verbose${_VAL_NC} for detailed diagnostics."
    else
        echo -e "  ${_VAL_RED}Install has ${_VAL_FAIL} failure(s) that need to be resolved.${_VAL_NC}"
        echo ""
        echo -e "  ${_VAL_BOLD}Failed checks:${_VAL_NC}"
        for msg in "${_VAL_FAIL_MSGS[@]}"; do
            echo -e "    ${_VAL_RED}•${_VAL_NC} ${msg}"
        done
        echo ""
        echo -e "  Run ${_VAL_CYAN}aiteamforge doctor${_VAL_NC} for diagnostics."
        echo -e "  Run ${_VAL_CYAN}aiteamforge setup --upgrade${_VAL_NC} to re-run the installer."
    fi

    echo ""

    [ $_VAL_FAIL -eq 0 ]
}
