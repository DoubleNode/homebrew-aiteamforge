#!/usr/bin/env bash
# Claude Code Configuration Installer
# Part of aiteamforge Homebrew tap setup wizard
#
# Installs and configures Claude Code CLI settings, CLAUDE.md files,
# MCP servers, skills, hooks, and agent personas.

set -euo pipefail

# Source shared utilities (will be sourced by setup wizard)
# shellcheck disable=SC2034
INSTALLER_NAME="Claude Code Configuration"
INSTALLER_VERSION="1.4.2"

# Default paths (will be overridden by setup wizard config)
# CLAUDE_CONFIG_DIR: Where Claude Code config lives. Precedence (XACA-0773):
#   1. A caller-provided CLAUDE_CONFIG_DIR is honored as-is (sandbox/agent
#      testing seam — lets a test harness point this installer at a scratch
#      dir without touching real ~/.claude, even when CLAUDE_SANDBOX isn't set).
#   2. Else, when CLAUDE_SANDBOX=1 (set by setup wizard for non-production
#      installs), configs are staged under AITEAMFORGE_DIR instead of
#      modifying real ~/.claude.
#   3. Else, real ~/.claude (production default).
# Production (aiteamforge-setup.sh) never pre-sets CLAUDE_CONFIG_DIR, so this
# new precedence is a no-op there — behavior is unchanged.
AITEAMFORGE_DIR="${AITEAMFORGE_DIR:-${HOME}/aiteamforge}"
TEMPLATE_DIR="${TEMPLATE_DIR:-}"

if [[ -n "${CLAUDE_CONFIG_DIR:-}" ]]; then
    :  # honor caller-provided path (sandbox/agent testing) — XACA-0773
elif [[ "${CLAUDE_SANDBOX:-0}" == "1" ]]; then
    CLAUDE_CONFIG_DIR="${AITEAMFORGE_DIR}/.claude-staging"
else
    CLAUDE_CONFIG_DIR="${HOME}/.claude"
fi

BACKUP_DIR="${AITEAMFORGE_DIR}/.backups/claude-config-$(date +%Y%m%d-%H%M%S)"

# Colors (if not already defined)
if [[ -z "${COLOR_BLUE:-}" ]]; then
    COLOR_BLUE='\033[0;34m'
    COLOR_GREEN='\033[0;32m'
    COLOR_YELLOW='\033[1;33m'
    COLOR_RED='\033[0;31m'
    COLOR_RESET='\033[0m'
fi

#------------------------------------------------------------------------------
# Helper Functions
#------------------------------------------------------------------------------

log_info() {
    echo -e "${COLOR_BLUE}[Claude Config]${COLOR_RESET} $*"
}

log_success() {
    echo -e "${COLOR_GREEN}[Claude Config]${COLOR_RESET} $*"
}

log_warning() {
    echo -e "${COLOR_YELLOW}[Claude Config]${COLOR_RESET} $*"
}

log_error() {
    echo -e "${COLOR_RED}[Claude Config]${COLOR_RESET} $*"
}

# Backup existing file if it exists
backup_file() {
    local file_path="$1"

    if [[ -f "$file_path" ]]; then
        local backup_path="${BACKUP_DIR}/$(basename "$file_path")"
        mkdir -p "$(dirname "$backup_path")"
        cp "$file_path" "$backup_path"
        log_info "Backed up: $(basename "$file_path")"
    fi
}

# Merge settings.json specifically (XACA-0773). A naive whole-array REPLACE
# merge (`jq -s '.[0] * .[1]'`) is fine for most settings.json fields but
# silently drops any box-local, hand-added hooks.<event> entry (e.g. a custom
# PreToolUse matcher) on every upgrade, because jq's `*` replaces arrays
# wholesale rather than merging them. This deep-merges everything EXCEPT
# hooks.<event> arrays, which are unioned instead via two keying modes:
#   - Entries that carry a non-null `.matcher` (PreToolUse/PostToolUse) are
#     keyed by that matcher string: the shipped template's matcher always
#     wins on a collision (so fixes/updates to shipped matchers still
#     propagate), and any base (existing/user) matcher absent from the
#     template is preserved.
#   - Matcher-less entries (SessionStart/Stop/SessionEnd/UserPromptSubmit,
#     which have no `.matcher` field at all) are keyed by exact object
#     identity instead: a base entry survives unless that EXACT object
#     already exists in the template. Keying these purely by `.matcher` would
#     collapse every matcher-less entry onto the same null key, silently
#     dropping a second custom base entry for the same event — the opposite
#     of what this function exists to prevent. Exact-duplicate matcher-less
#     entries still dedupe (no double-install of the same hook).
merge_settings_json() {
    local base_file="$1"
    local overlay_file="$2"
    local output_file="$3"

    if ! command -v jq &>/dev/null; then
        log_error "jq is required for JSON merging"
        return 1
    fi

    # If base doesn't exist, just copy overlay
    if [[ ! -f "$base_file" ]]; then
        cp "$overlay_file" "$output_file"
        return 0
    fi

    jq -s '
      .[0] as $base | .[1] as $ovl |
      def union_hooks($a; $b):
        ($b // [])
        + (($a // []) | map(select(
            . as $e
            | if ($e | has("matcher")) and ($e.matcher != null)
              then (($b // []) | map(.matcher) | index($e.matcher)) == null
              else (($b // []) | index($e)) == null
              end)));
      ($base * $ovl)
      | if (($base.hooks // $ovl.hooks) != null) then
          .hooks = ( reduce ((($base.hooks // {}) + ($ovl.hooks // {})) | keys_unsorted[]) as $e (.hooks // {};
                       .[$e] = union_hooks($base.hooks[$e]; $ovl.hooks[$e]) ) )
        else . end
    ' "$base_file" "$overlay_file" > "$output_file"
}

# Template substitution for configuration files
apply_template() {
    local template_file="$1"
    local output_file="$2"

    if [[ ! -f "$template_file" ]]; then
        log_error "Template not found: $template_file"
        return 1
    fi

    # Replace placeholders with actual values
    sed -e "s|{{AITEAMFORGE_DIR}}|${AITEAMFORGE_DIR}|g" \
        -e "s|{{HOME}}|${HOME}|g" \
        -e "s|{{CLAUDE_CONFIG_DIR}}|${CLAUDE_CONFIG_DIR}|g" \
        -e "s|{{USER}}|${USER}|g" \
        "$template_file" > "$output_file"
}

#------------------------------------------------------------------------------
# Installation Functions
#------------------------------------------------------------------------------

# Check if Claude Code is installed
check_claude_installed() {
    log_info "Checking Claude Code installation..."

    if ! command -v claude &>/dev/null; then
        log_error "Claude Code CLI not found"
        log_error "Install with: npm install -g @anthropic-ai/claude-code"
        return 1
    fi

    local claude_version
    claude_version=$(claude --version 2>/dev/null || echo "unknown")
    log_success "Claude Code CLI found: $claude_version"
    return 0
}

# Install global CLAUDE.md
install_global_claude_md() {
    log_info "Installing global CLAUDE.md..."

    local template="${TEMPLATE_DIR}/claude/claude-md-global.template"
    local target="${CLAUDE_CONFIG_DIR}/CLAUDE.md"

    # Backup existing. Note backup_file's `[[ -f ]]` follows a symlink, so for a
    # symlinked target this copies the DESTINATION's bytes -- which is what we
    # want before replacing the link below.
    backup_file "$target"

    # XACA-1159-026: if the target is a symlink, remove the LINK before
    # rendering. apply_template writes with a plain `>` redirect, which follows
    # the link and would otherwise write the rendered template THROUGH it into
    # whatever it points at -- typically a user's tracked dotfiles repo. Same
    # hazard and same remedy as install_tmux_conf() below; that function has
    # guarded this for years and this one did not inherit it.
    #
    # This is intentionally the OPPOSITE choice from the upgrade path
    # (_xaca1159_refresh_global_claude_md), which leaves a symlink entirely
    # alone. Justified on the case that ACTUALLY triggers it, which is not
    # "first-time provisioning": this branch only runs when a symlink is
    # already there, so by definition the box HAS a CLAUDE.md, reachable
    # through the link. The real trigger is a RE-RUN of `aiteamforge setup`
    # over an existing link.
    #
    # The two paths differ because their callers mean different things. Upgrade
    # is unattended and periodic, so a symlink there is standing evidence of a
    # deliberate arrangement it must not disturb. Setup is an explicit operator
    # action requesting that this file be (re)provisioned, and its contract is
    # to leave a real, tap-rendered CLAUDE.md behind; honouring the link instead
    # would either write THROUGH it into the operator's own repo -- the bug this
    # guard exists to stop -- or silently do nothing while reporting success.
    # Replacing the link is the only option that keeps setup's promise without
    # touching anything the operator owns.
    #
    # Nothing of the operator's is lost: backup_file above follows the link, so
    # the DESTINATION's bytes are already in BACKUP_DIR, the destination file
    # itself is never written, and the replacement is logged loudly rather than
    # done silently.
    if [[ -L "$target" ]]; then
        log_warning "${target} is a symlink; replacing the link with a real file (its previous content was backed up). The symlink destination itself was NOT modified."
        command rm "$target" 2>/dev/null || true
    fi

    # Apply template
    if [[ -f "$template" ]]; then
        apply_template "$template" "$target"
        # XACA-1159: write a render receipt -- an exact copy of the bytes we
        # just installed -- so a LATER `aiteamforge upgrade` run can tell
        # "pristine but stale" (live file still matches the receipt) apart
        # from "user-customized or hand-authored" (it doesn't) without
        # guessing from content alone. A fresh install always overwrites
        # unconditionally (via backup_file above, exactly as before) --
        # there is no prior customization to protect the first time this
        # file is written. See _xaca1159_refresh_global_claude_md() below,
        # the upgrade-side consumer of this receipt.
        _xaca1159_write_claude_md_receipt "$target" || log_warning "Could not write the CLAUDE.md render receipt; upgrade will re-derive provenance by comparison"
        log_success "Global CLAUDE.md installed"
    else
        log_warning "Template not found, skipping: $template"
    fi
}

#------------------------------------------------------------------------------
# XACA-1159: global CLAUDE.md upgrade-side overwrite guard + receipt.
#
# `aiteamforge upgrade` never touched ~/.claude/CLAUDE.md at all before this
# ticket -- same bug class as XACA-0751/XACA-0761/XACA-0771/XACA-0925:
# install-time-only provisioning the upgrade run sequence never learned
# about. See update_global_claude_md() in aiteamforge-upgrade.sh for the run
# sequence wiring and the full measured evidence trail.
#
# The hard part isn't detecting staleness -- it's that ~/.claude/CLAUDE.md has
# THREE possible provenances: (a) a pristine render of some past template,
# (b) a pristine render the user has since hand-edited, (c) a file the user
# authored from scratch and this project never wrote at all. `cmp` against
# the CURRENT template cannot tell (a) apart from (b)/(c) -- all three simply
# read as "differs" the moment the template gains a single new line.
# Overwriting on any difference clobbers real user work (b, c); refusing to
# overwrite on any difference means a stale-but-pristine box (a) never heals.
#
# The fix is a receipt: compare the live file against WHAT WE LAST WROTE, not
# against what we would write today.
#   live == receipt  -> pristine, only possibly stale -> safe to re-render
#   live != receipt  -> customized or foreign          -> warn, skip, never touch
#
# Already-installed boxes predate the receipt. _xaca1159_bootstrap_claude_md_provenance
# reconstructs provenance for them: this template has only ever shipped in a
# handful of commits (see the historical variant list below), so rendering
# each one with the box's OWN current substitution values and comparing is an
# EXACT, enumerable check -- not a heuristic -- and it fails CLOSED on the
# destructive axis: no match anywhere in that small set means "customized or
# foreign", never "safe to overwrite".
#------------------------------------------------------------------------------

# Single source of truth for the receipt path. Deliberately lives under
# AITEAMFORGE_DIR (our own state, e.g. alongside .installed-version /
# .aiteamforge-config), NOT under CLAUDE_CONFIG_DIR -- ~/.claude is Claude
# Code's own territory and a sidecar file there could be mistaken for
# something Claude Code itself manages.
_xaca1159_claude_md_receipt_path() {
    printf '%s' "${AITEAMFORGE_DIR}/.claude-md-global.receipt"
}

# XACA-1159: on a SKIP (the live file is customized or hand-authored, so we
# must not overwrite it), render the current shipped template alongside it as
# CLAUDE.md.new, giving the user something concrete to diff against. Without
# this, a customized box keeps a stale -- possibly fail-open -- CLAUDE.md
# forever, and the only signal is a single warning line scrolling past in an
# upgrade log. Fail-soft in every direction: this is a courtesy artifact, and
# failing to produce it must never turn a safe skip into an error.
_xaca1159_render_claude_md_sidecar() {
    local target="$1" template="$2"
    local sidecar="${target}.new"
    [[ -f "$template" ]] || return 1
    local tmp
    tmp="$(mktemp "${target}.XXXXXX" 2>/dev/null)" || return 1
    if ! apply_template "$template" "$tmp" >/dev/null 2>&1; then
        command rm "$tmp" 2>/dev/null || true
        return 1
    fi
    # Nothing worth offering if the sidecar would just duplicate what is there.
    if cmp -s "$tmp" "$target"; then
        command rm "$tmp" 2>/dev/null || true
        return 1
    fi
    if mv "$tmp" "$sidecar" 2>/dev/null; then
        chmod 644 "$sidecar" 2>/dev/null || true
        printf '%s' "$sidecar"
        return 0
    fi
    command rm "$tmp" 2>/dev/null || true
    return 1
}

# Copy the exact bytes we just installed as the receipt. Best-effort /
# fail-soft: a failed receipt write must never abort an install or upgrade --
# worst case, the NEXT upgrade run falls back to the historical bootstrap.
_xaca1159_write_claude_md_receipt() {
    local rendered_target="$1"
    local receipt
    receipt="$(_xaca1159_claude_md_receipt_path)"
    mkdir -p "$(dirname "$receipt")" 2>/dev/null
    if ! cp "$rendered_target" "$receipt" 2>/dev/null; then
        return 1
    fi
    return 0
}

# Every historical shipped render of claude-md-global.template, oldest first,
# paired with the placeholder token this project used for the "AITeamForge
# working directory" concept AT THAT TIME. That token was renamed
# DEV_TEAM_DIR -> AITEAMFORGE_DIR in commit d864622; every other
# apply_template() substitution ({{HOME}}, {{CLAUDE_CONFIG_DIR}}, {{USER}})
# has been byte-for-byte stable since the tap's first commit -- confirmed by
# diffing apply_template() itself across all four pre-XACA-1159 commits that
# ever touched this template (b99bf32, d864622, 322b99b, 51f6af4).
#
# XACA-1275 -- THIS LIST IS NO LONGER PURELY A PRE-XACA-1159 BOOTSTRAP SET.
# The first four entries are the pre-XACA-1159 renders described above. The
# fifth (75b6f33) is the render that shipped immediately BEFORE XACA-1275
# shrank section 5 ("PR Review Handoff & Monitoring") from ~630 embedded
# lines to a stub pointing at share/scripts/kb-pr-monitor -- a 1,483-line
# template becoming 905. It is registered here for a specific reason: a box
# that lost its receipt but is sitting on an untouched 75b6f33 render used to
# be recognized as pristine by the "try the CURRENT template first" shortcut
# below. Changing the current template silently revokes that recognition, so
# without this entry such a box fails provenance, is treated as customized,
# and is never refreshed again -- permanently stranded on the long render.
# GENERAL RULE for whoever edits this template next: before changing it,
# register the OUTGOING render here, or you strand every receipt-less box
# currently sitting on it.
#
# XACA-1835 -- that rule was missed four times after 75b6f33. Every template
# blob that ever shipped in a tagged tap release was re-derived from tap git
# history (`git rev-parse <tag>:share/templates/claude/claude-md-global.template`
# for every tag, deduplicated) and compared against this list; four had
# shipped and were never registered: cd5aafc (v0.20.9, 80,627 B), ab2af77
# (v0.20.18, 49,809 B), 89fddb2 (v0.21.3, 49,916 B) and 6c3e4ce (v0.21.6 ..
# v0.21.22, 50,035 B). XACA-1832's condensed render, 6e4f579 (v0.21.23,
# 19,606 B), shipped while XACA-1835 was in review and is the render that
# change replaces, so it is registered too. Each file is named after the tap
# commit that introduced that blob. They are registered below. The rule is
# now enforced in CI rather than by this comment: the
# dev-team guard tests/test-xaca-1835-claude-md-outgoing-render-registered.sh
# fails any PR that changes the template source without the outgoing render
# being registered here, and tests/test-xaca-1835-claude-md-historical-variants.sh
# (this repo) proves each row has its file and actually bootstraps.
# {{ORG_NAME}}/{{ORG_SLUG}}/{{SHARED_DEV_ROOT}} have NEVER been substituted
# by apply_template() in any of those commits (the template's own
# TODO(plugins/...) comment documents this as deliberate, pending a future
# org-plugin system) -- they survive as literal text in every historical AND
# current render alike, so their presence never interferes with the
# comparison below. Fixing that gap is out of scope for XACA-1159.
#
# Source files live under share/templates/claude/historical/ -- raw
# (unrendered) copies of this template as it existed at each commit, shipped
# alongside the current template so this check needs no git access at
# runtime (the installed Cellar payload is a plain file copy, not a git
# checkout: the formula does `libexec.install Dir["*"]`, which excludes
# `.git`).
# Since XACA-1835 those files are mirrored by the tap publisher from the
# dev-team canonical scripts/templates/tap/claude-md-historical/ (share/ is
# publisher staged). Add a new render THERE, and its row HERE.
_xaca1159_claude_md_historical_variants() {
    cat <<'EOF'
claude-md-global.b99bf32.template|DEV_TEAM_DIR
claude-md-global.d864622.template|AITEAMFORGE_DIR
claude-md-global.322b99b.template|AITEAMFORGE_DIR
claude-md-global.51f6af4.template|AITEAMFORGE_DIR
claude-md-global.75b6f33.template|AITEAMFORGE_DIR
claude-md-global.cd5aafc.template|AITEAMFORGE_DIR
claude-md-global.ab2af77.template|AITEAMFORGE_DIR
claude-md-global.89fddb2.template|AITEAMFORGE_DIR
claude-md-global.6c3e4ce.template|AITEAMFORGE_DIR
claude-md-global.6e4f579.template|AITEAMFORGE_DIR
claude-md-global.36b24bc.template|AITEAMFORGE_DIR
claude-md-global.3d1f2ac.template|AITEAMFORGE_DIR
claude-md-global.cc9296c.template|AITEAMFORGE_DIR
claude-md-global.93ec9a0.template|AITEAMFORGE_DIR
claude-md-global.2c7eef6.template|AITEAMFORGE_DIR
claude-md-global.21eda61.template|AITEAMFORGE_DIR
claude-md-global.5ce5a36.template|AITEAMFORGE_DIR
claude-md-global.0458350.template|AITEAMFORGE_DIR
claude-md-global.d54ffe2.template|AITEAMFORGE_DIR
claude-md-global.0294773.template|AITEAMFORGE_DIR
EOF
}

# Try every historical shipped render against the live file at $1, using THIS
# box's own current AITEAMFORGE_DIR/HOME/CLAUDE_CONFIG_DIR/USER. Returns 0 the
# moment any historical render matches byte-for-byte (proving "pristine, just
# stale"); returns 1 if none of them do (fail closed: "customized or foreign").
_xaca1159_bootstrap_claude_md_provenance() {
    local live="$1"
    local hist_dir="${TEMPLATE_DIR}/claude/historical"
    [[ -d "$hist_dir" ]] || return 1

    local fname varname src tmp matched=1

    # Try the CURRENT template first. Cheapest comparison, commonest case on a
    # box that simply lost its receipt (deleted, or the file was copied from an
    # already-updated machine). Rendered through apply_template -- the same path
    # install_global_claude_md uses -- so the comparison is exact rather than an
    # approximation of it.
    local cur_tmp
    cur_tmp="$(mktemp "${AITEAMFORGE_DIR:-/tmp}/.claude-md-cur.XXXXXX" 2>/dev/null)" || cur_tmp=""
    if [[ -n "$cur_tmp" ]]; then
        if apply_template "${TEMPLATE_DIR}/claude/claude-md-global.template" "$cur_tmp" >/dev/null 2>&1 \
           && cmp -s "$cur_tmp" "$live"; then
            command rm "$cur_tmp" 2>/dev/null || true
            return 0
        fi
        command rm "$cur_tmp" 2>/dev/null || true
    fi

    while IFS='|' read -r fname varname; do
        [[ -n "$fname" ]] || continue
        src="${hist_dir}/${fname}"
        [[ -f "$src" ]] || continue
        tmp="$(mktemp "${AITEAMFORGE_DIR:-/tmp}/.claude-md-hist.XXXXXX" 2>/dev/null)" || continue
        sed -e "s|{{${varname}}}|${AITEAMFORGE_DIR}|g" \
            -e "s|{{HOME}}|${HOME}|g" \
            -e "s|{{CLAUDE_CONFIG_DIR}}|${CLAUDE_CONFIG_DIR}|g" \
            -e "s|{{USER}}|${USER}|g" \
            "$src" > "$tmp" 2>/dev/null
        if cmp -s "$tmp" "$live"; then
            matched=0
            rm -f "$tmp"
            break
        fi
        rm -f "$tmp"
    done <<< "$(_xaca1159_claude_md_historical_variants)"

    return $matched
}

# The upgrade-side decision function -- called ONLY from update_global_claude_md
# (aiteamforge-upgrade.sh), never from a fresh install. Prints a one-line
# human-readable summary to stdout; the exit code tells the caller what
# happened:
#   0 = already current, nothing to do (receipt written/refreshed/re-synced if needed)
#   2 = refreshed from the shipped template
#   3 = left untouched: customized, hand-authored, or no historical match
#   1 = skipped for a soft reason (missing target/template, render/write failure)
_xaca1159_refresh_global_claude_md() {
    local target="${CLAUDE_CONFIG_DIR}/CLAUDE.md"
    local template="${TEMPLATE_DIR}/claude/claude-md-global.template"
    local receipt _x1159_sidecar=""
    receipt="$(_xaca1159_claude_md_receipt_path)"

    if [[ ! -f "$template" ]]; then
        echo "Shipped claude-md-global.template not found -- skipping"
        return 1
    fi
    # A symlink is user-managed by definition -- never destroy it, and never
    # write through it into whatever it points at. Checked BEFORE the receipt
    # comparison on purpose: `cmp` follows symlinks, so a symlinked file whose
    # bytes happen to match our receipt would otherwise read as pristine and
    # be replaced by the `mv` below.
    if [[ -L "$target" ]]; then
        _x1159_sidecar="$(_xaca1159_render_claude_md_sidecar "$target" "$template")" || _x1159_sidecar=""
        if [[ -n "$_x1159_sidecar" ]]; then
            echo "Left untouched: ${target} is a symlink (user-managed -- dotfiles, or a prior deploy-to-production.sh run). Neither the link nor its destination was modified. Current shipped version written alongside it for comparison: ${_x1159_sidecar}"
        else
            echo "Left untouched: ${target} is a symlink (user-managed). Neither the link nor its destination was modified."
        fi
        return 3
    fi

    # Checked AFTER the symlink branch on purpose: `-f` follows a symlink, so a
    # DANGLING link has no regular file behind it and would otherwise be
    # reported as "not installed" while a link is sitting right there.
    if [[ ! -f "$target" ]]; then
        echo "Global CLAUDE.md is not installed on this box (nothing to refresh) -- 'aiteamforge setup' installs it the first time"
        return 1
    fi


    if [[ -f "$receipt" ]]; then
        if ! cmp -s "$target" "$receipt"; then
            _x1159_sidecar="$(_xaca1159_render_claude_md_sidecar "$target" "$template")" || _x1159_sidecar=""
            if [[ -n "$_x1159_sidecar" ]]; then
                echo "Left untouched: live file differs from our last-known render (user-customized or hand-authored) -- see ${receipt}. Current shipped version written alongside it for comparison: ${_x1159_sidecar}"
            else
                echo "Left untouched: live file differs from our last-known render (user-customized or hand-authored) -- see ${receipt}"
            fi
            return 3
        fi
    else
        if ! _xaca1159_bootstrap_claude_md_provenance "$target"; then
            _x1159_sidecar="$(_xaca1159_render_claude_md_sidecar "$target" "$template")" || _x1159_sidecar=""
            if [[ -n "$_x1159_sidecar" ]]; then
                echo "Left untouched: no render receipt on file, and the live CLAUDE.md does not match any historically shipped render (user-customized or hand-authored). Current shipped version written alongside it for comparison: ${_x1159_sidecar}"
            else
                echo "Left untouched: no render receipt on file, and the live CLAUDE.md does not match any historically shipped render (user-customized or hand-authored)"
            fi
            return 3
        fi
    fi

    # Live file is now KNOWN-pristine (verified against our own receipt, or
    # proven via the historical bootstrap above) -- safe to compare against
    # what we'd render TODAY and refresh only if that differs.
    local candidate
    candidate="$(mktemp "${target}.XXXXXX" 2>/dev/null)" || {
        echo "Could not create a temp file to render the current template -- skipping this run"
        return 1
    }
    if ! apply_template "$template" "$candidate" >/dev/null 2>&1; then
        rm -f "$candidate"
        echo "Rendering the current template failed -- leaving the existing file untouched"
        return 1
    fi

    if cmp -s "$candidate" "$target"; then
        rm -f "$candidate"
        # self-heal a missing/stale receipt now that pristine-ness is verified;
        # checked so a failed copy cannot abort the caller under `set -e`.
        if _xaca1159_write_claude_md_receipt "$target"; then
            echo "Global CLAUDE.md already current"
        else
            echo "Global CLAUDE.md already current (render receipt could not be written; provenance will be re-derived next run)"
        fi
        return 0
    fi

    # Prefer preserving the live file's current mode (available when this
    # runs inside aiteamforge-upgrade.sh, which defines _aitf_file_mode and
    # is the only real caller); fall back to 644 -- what a fresh install
    # produces via apply_template's plain `>` under a normal umask -- if that
    # helper isn't in scope (e.g. a future standalone caller/test).
    local _mode=""
    if command -v _aitf_file_mode >/dev/null 2>&1; then
        _mode="$(_aitf_file_mode "$target")"
    fi
    case "$_mode" in ''|*[!0-7]*) _mode=644 ;; esac
    chmod "$_mode" "$candidate" 2>/dev/null || true

    if mv -f "$candidate" "$target" 2>/dev/null; then
        # Checked, never bare: an unchecked call would abort this subshell under
        # the upgrade's `set -e` AFTER the file was already rewritten, reporting
        # a skip for a refresh that happened.
        if _xaca1159_write_claude_md_receipt "$target"; then
            echo "Global CLAUDE.md refreshed from shipped template"
        else
            echo "Global CLAUDE.md refreshed from shipped template, but the render receipt could not be written -- the next upgrade will re-derive provenance by comparing against the shipped templates instead"
        fi
        return 2
    fi

    rm -f "$candidate"
    echo "Failed to install the refreshed CLAUDE.md -- existing file left in place"
    return 1
}

#------------------------------------------------------------------------------
# XACA-1669: ~/.tmux.conf upgrade-side refresh guard + receipt.
#
# install_tmux_conf() only ever ran at `aiteamforge setup` time, so a changed
# share/templates/claude/tmux.conf (e.g. the two-line tab bar) never reached an
# already-installed box -- same install-time-only bug class as XACA-1159. This
# block is a deliberate copy of the XACA-1159 receipt design, adapted to a file
# that has NO placeholders (rendered bytes == template bytes) and has shipped
# in exactly ONE historical form:
#   live == receipt  -> pristine, maybe stale -> re-render
#   live != receipt  -> customized / foreign  -> leave alone, write a sidecar
#   no receipt       -> bootstrap: live matches a known shipped render
#                       (sha256 list below, or the CURRENT template) -> pristine
#
# DIFFERENCES from XACA-1159 worth knowing:
#   - The historical render is an embedded sha256, NOT a file under share/
#     (share/ is publisher-owned). Compare with `shasum -a 256`.
#   - "No live file" returns a DISTINCT code (4): upgrade is not install, and
#     we never create ~/.tmux.conf for a box that did not opt in via setup.
#   - Backup goes to ${BACKUP_DIR} (this file's convention) before overwrite.
#
# GENERAL RULE for whoever edits tmux.conf next: register the OUTGOING render's
# sha256 in _xaca1669_tmux_conf_historical_sha256() BEFORE changing the
# template, or every receipt-less box sitting on it is stranded as "customized".
#------------------------------------------------------------------------------

# Single source of truth for the receipt path (our own state dir, like
# .claude-md-global.receipt).
_xaca1669_tmux_conf_receipt_path() {
    printf '%s' "${AITEAMFORGE_DIR}/.tmux-conf.receipt"
}

# Every shipped tmux.conf render except the current template, one sha256 per
# line, oldest first:
#   f83149da... git blob 2fec0ca5, the single-line tab bar (pre-XACA-1669)
#   542a8601... the XACA-1669 two-line tab bar with fixed 22-col labels
#               (v0.21.9 .. v0.21.16), outgoing when XACA-1678 made widths adaptive
_xaca1669_tmux_conf_historical_sha256() {
    cat <<'HIST'
f83149da485c2edf2aeefbd261e7d6d5378edb5b399df27d0b2266b42b92d924
542a8601ba49cc3715925111f3d02fc9b32a58072ba244ba0e300938df372d78
HIST
}

_xaca1669_sha256() {
    shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
}

# Copy the exact bytes just installed as the receipt. Fail-soft (rc 1 on error).
_xaca1669_write_tmux_conf_receipt() {
    local rendered_target="$1"
    local receipt
    receipt="$(_xaca1669_tmux_conf_receipt_path)"
    mkdir -p "$(dirname "$receipt")" 2>/dev/null
    cp "$rendered_target" "$receipt" 2>/dev/null || return 1
    return 0
}

# On a skip, render the current template next to the live file as
# ~/.tmux.conf.new (XACA-1159 naming) for the user to diff. Prints the path on
# success. Fail-soft: never turns a safe skip into an error.
_xaca1669_render_tmux_conf_sidecar() {
    local target="$1" template="$2"
    local sidecar="${target}.new"
    [[ -f "$template" ]] || return 1
    local tmp
    tmp="$(mktemp "${target}.XXXXXX" 2>/dev/null)" || return 1
    if ! apply_template "$template" "$tmp" >/dev/null 2>&1; then
        command rm "$tmp" 2>/dev/null || true
        return 1
    fi
    if cmp -s "$tmp" "$target"; then
        command rm "$tmp" 2>/dev/null || true
        return 1
    fi
    if mv "$tmp" "$sidecar" 2>/dev/null; then
        chmod 644 "$sidecar" 2>/dev/null || true
        printf '%s' "$sidecar"
        return 0
    fi
    command rm "$tmp" 2>/dev/null || true
    return 1
}

# 0 if the live file at $1 is byte-identical to the CURRENT template rendered
# through apply_template; 1 otherwise (including any render failure -- fail
# closed). Used to adopt a live file whose receipt is merely stale.
_xaca1669_live_equals_current_render() {
    local live="$1" template="$2" tmp rc=1
    tmp="$(mktemp "${live}.XXXXXX" 2>/dev/null)" || return 1
    if apply_template "$template" "$tmp" >/dev/null 2>&1 && cmp -s "$tmp" "$live"; then
        rc=0
    fi
    command rm "$tmp" 2>/dev/null || true
    return "$rc"
}

# Pre-receipt provenance: 0 if the live file at $1 equals the CURRENT template
# or any historically shipped render (by sha256); 1 otherwise (fail closed).
_xaca1669_bootstrap_tmux_conf_provenance() {
    local live="$1" template="$2"
    local live_sha tmpl_sha h
    live_sha="$(_xaca1669_sha256 "$live")"
    [[ -n "$live_sha" ]] || return 1
    tmpl_sha="$(_xaca1669_sha256 "$template")"
    if [[ -n "$tmpl_sha" && "$live_sha" == "$tmpl_sha" ]]; then
        return 0
    fi
    while IFS= read -r h; do
        [[ -n "$h" ]] || continue
        if [[ "$live_sha" == "$h" ]]; then
            return 0
        fi
    done <<< "$(_xaca1669_tmux_conf_historical_sha256)"
    return 1
}

# Upgrade-side decision function -- called ONLY from update_tmux_conf()
# (aiteamforge-upgrade.sh), never from a fresh install. Prints a one-line
# summary to stdout. Return codes:
#   0 = already current, nothing to do (receipt written/refreshed if needed)
#   1 = skipped for a soft reason (missing template, render/backup/write failure)
#   2 = refreshed from the shipped template (the ONLY code that means "file changed")
#   3 = left untouched: symlink, customized, or no provenance match
#       (sidecar ~/.tmux.conf.new written when it differs)
#   4 = no ~/.tmux.conf on this box (upgrade is not install) -- nothing done
_xaca1669_refresh_tmux_conf() {
    local target="${HOME}/.tmux.conf"
    local template="${TEMPLATE_DIR}/claude/tmux.conf"
    local receipt sidecar=""
    receipt="$(_xaca1669_tmux_conf_receipt_path)"

    if [[ ! -f "$template" ]]; then
        echo "Shipped tmux.conf template not found -- skipping"
        return 1
    fi

    # Symlink FIRST: `cmp`/`-f` follow links, so a link whose bytes match the
    # receipt would otherwise read as pristine. Never write through it and
    # never remove it (the OPPOSITE of install_tmux_conf, which replaces it).
    if [[ -L "$target" ]]; then
        sidecar="$(_xaca1669_render_tmux_conf_sidecar "$target" "$template")" || sidecar=""
        if [[ -n "$sidecar" ]]; then
            echo "Left untouched: ${target} is a symlink (user-managed). Neither the link nor its destination was modified. Current shipped version written alongside it for comparison: ${sidecar}"
        else
            echo "Left untouched: ${target} is a symlink (user-managed). Neither the link nor its destination was modified."
        fi
        return 3
    fi

    if [[ ! -f "$target" ]]; then
        echo "~/.tmux.conf is not installed on this box (nothing to refresh) -- 'aiteamforge setup' installs it the first time"
        return 4
    fi

    if [[ -f "$receipt" ]]; then
        if ! cmp -s "$target" "$receipt"; then
            # Receipt is stale but the live file already IS the current render
            # (hand-copied, restored from backup, or a refresh whose receipt
            # write failed). Nothing is customized and nothing to change:
            # adopt it -- re-sync the receipt -- instead of stranding the user
            # on "customized" with a pointless sidecar forever.
            if _xaca1669_live_equals_current_render "$target" "$template"; then
                if _xaca1669_write_tmux_conf_receipt "$target"; then
                    echo "tmux.conf already current (render receipt re-synced to the live file)"
                else
                    echo "tmux.conf already current (render receipt could not be written; provenance will be re-derived next run)"
                fi
                return 0
            fi
            sidecar="$(_xaca1669_render_tmux_conf_sidecar "$target" "$template")" || sidecar=""
            if [[ -n "$sidecar" ]]; then
                echo "Left untouched: live file differs from our last-known render (user-customized) -- see ${receipt}. Current shipped version written alongside it for comparison: ${sidecar}"
            else
                echo "Left untouched: live file differs from our last-known render (user-customized) -- see ${receipt}"
            fi
            return 3
        fi
    else
        if ! _xaca1669_bootstrap_tmux_conf_provenance "$target" "$template"; then
            sidecar="$(_xaca1669_render_tmux_conf_sidecar "$target" "$template")" || sidecar=""
            if [[ -n "$sidecar" ]]; then
                echo "Left untouched: no render receipt on file, and the live tmux.conf does not match any shipped render (user-customized or hand-authored). Current shipped version written alongside it for comparison: ${sidecar}"
            else
                echo "Left untouched: no render receipt on file, and the live tmux.conf does not match any shipped render (user-customized or hand-authored)"
            fi
            return 3
        fi
    fi

    # Live file is now KNOWN-pristine.
    local candidate
    candidate="$(mktemp "${target}.XXXXXX" 2>/dev/null)" || {
        echo "Could not create a temp file to render the current tmux.conf -- skipping this run"
        return 1
    }
    if ! apply_template "$template" "$candidate" >/dev/null 2>&1; then
        command rm "$candidate" 2>/dev/null || true
        echo "Rendering the current tmux.conf template failed -- leaving the existing file untouched"
        return 1
    fi

    if cmp -s "$candidate" "$target"; then
        command rm "$candidate" 2>/dev/null || true
        if _xaca1669_write_tmux_conf_receipt "$target"; then
            echo "tmux.conf already current"
        else
            echo "tmux.conf already current (render receipt could not be written; provenance will be re-derived next run)"
        fi
        return 0
    fi

    # Back up before overwriting; if we cannot, do not overwrite.
    local backup_path="${BACKUP_DIR:-${AITEAMFORGE_DIR}/.backups/claude-config-$(date +%Y%m%d-%H%M%S)}/tmux.conf"
    if ! { mkdir -p "$(dirname "$backup_path")" && cp "$target" "$backup_path"; } 2>/dev/null; then
        command rm "$candidate" 2>/dev/null || true
        echo "Could not back up ~/.tmux.conf to ${backup_path} -- existing file left in place"
        return 1
    fi

    local _mode=""
    if command -v _aitf_file_mode >/dev/null 2>&1; then
        _mode="$(_aitf_file_mode "$target")"
    fi
    case "$_mode" in ''|*[!0-7]*) _mode=644 ;; esac
    chmod "$_mode" "$candidate" 2>/dev/null || true

    if mv -f "$candidate" "$target" 2>/dev/null; then
        if _xaca1669_write_tmux_conf_receipt "$target"; then
            echo "tmux.conf refreshed from shipped template (previous version backed up to ${backup_path})"
        else
            echo "tmux.conf refreshed from shipped template (backup: ${backup_path}), but the render receipt could not be written -- the next upgrade will re-derive provenance by comparison"
        fi
        return 2
    fi

    command rm "$candidate" 2>/dev/null || true
    echo "Failed to install the refreshed tmux.conf -- existing file left in place"
    return 1
}

# XACA-1669-005: after a refresh that CHANGED ~/.tmux.conf, make running tmux
# servers pick it up. Each team runs its own `tmux -L <team>` server, so
# enumerate every socket in ${TMUX_TMPDIR:-/tmp}/tmux-<uid>/. Dead sockets and
# "no server running" are skipped silently; nothing here can fail the caller.
#
# XACA-1669-024: a socket is reloaded ONLY if that server's own #{config_files}
# (tmux >= 3.2) includes ~/.tmux.conf -- i.e. it was started on our file (the
# default search path, or -f pointing at it / a symlink to it). A personal
# server started with `-f other.conf` or `-f /dev/null` is never touched. We
# cannot prove an old tmux (no #{config_files}) uses the file either, so it is
# skipped too (fail safe: never layer our config onto a server we cannot prove
# is ours); the new file still applies at that server's next start. Measured on
# tmux 3.6a: a runtime `source-file` does NOT add to #{config_files}; with -f
# only the -f file is listed; a default start lists the whole candidate search
# list (system conf, ~/.tmux.conf, ~/.config/tmux/tmux.conf) whether or not
# each exists -- so we match one entry, not "the list equals".
#
# Prints one summary line: "reloaded N server(s), M client(s)" plus, only when
# non-zero, "; skipped: K unresponsive, F failed to source, O not using
# ~/.tmux.conf". Returns 0, or 3 when F > 0 (a live server that IS ours kept
# its old config because source-file failed) so the caller can warn. Never
# aborts the upgrade: the caller treats every rc as non-fatal.

# Canonical form of a path for comparison: follow file symlinks (bounded) and
# resolve the directory with pwd -P. Pure bash 3.2 (no realpath/readlink -f on
# older macOS). A path that cannot be resolved is returned unchanged, so it
# simply fails to match.
_xaca1669_canon_path() {
    local p="$1" t d b hops=0
    while [[ -L "$p" && "$hops" -lt 20 ]]; do
        t="$(readlink "$p" 2>/dev/null)" || break
        [[ -n "$t" ]] || break
        case "$t" in
            /*) p="$t" ;;
            *)  case "$p" in */*) p="${p%/*}/$t" ;; *) p="$t" ;; esac ;;
        esac
        hops=$((hops + 1))
    done
    case "$p" in
        */*) d="${p%/*}"; b="${p##*/}"; [[ -n "$d" ]] || d="/" ;;
        *)   d="."; b="$p" ;;
    esac
    if d="$(cd -P "$d" 2>/dev/null && pwd -P)"; then
        if [[ "$d" == "/" ]]; then echo "/${b}"; else echo "${d}/${b}"; fi
    else
        echo "$p"
    fi
}

# 0 if any comma-separated entry of $1 (a #{config_files} value) is the same
# file as $2. Empty list -> 1.
#
# Only ABSOLUTE entries can match. tmux keeps a relative `-f` path exactly as
# typed (`tmux -f .tmux.conf` reports `.tmux.conf`), relative to the directory
# that server was started from -- which we cannot know. Resolving it against
# the upgrade's own cwd would match a personal project config whenever the
# upgrade happens to run from that server's start directory, and reload our
# config into it (XACA-1669-029). An entry we cannot place is never ours.
_xaca1669_config_files_include() {
    local list="$1" want entry i n
    local -a arr=()
    [[ -n "$list" ]] || return 1
    want="$(_xaca1669_canon_path "$2")"
    IFS=, read -r -a arr <<< "$list"
    n="${#arr[@]}"
    i=0
    while [[ "$i" -lt "$n" ]]; do
        entry="${arr[$i]}"
        i=$((i + 1))
        [[ "$entry" == /* ]] || continue
        [[ "$(_xaca1669_canon_path "$entry")" == "$want" ]] && return 0
    done
    return 1
}

# Run `tmux <args>` with a wall-clock limit (default 5 s, override with
# XACA1669_TMUX_TIMEOUT). macOS has no timeout(1), and a SIGSTOPped or wedged
# server makes every tmux client call block forever -- fatal for an unattended
# upgrade -- so every call goes through here. Pure bash (works under 3.2): the
# command runs in the background, a polling watchdog TERMs (then KILLs) it at
# the deadline. The watchdog's stdio is detached so it can never hold a
# caller's $(...) pipe open, and it exits by itself as soon as the command is
# reaped. stdout of tmux is passed through; stderr is discarded.
# Returns tmux's rc, or 124 on timeout (also if no temp dir can be made, so
# the caller skips rather than risks an unbounded call). TMUX is unset, as in
# every other call here.
_xaca1669_tmux_bounded() {
    local limit="${XACA1669_TMUX_TIMEOUT:-5}"
    case "$limit" in ''|*[!0-9]*|0) limit=5 ;; esac
    local work out flag pid rc
    work="$(mktemp -d "${TMPDIR:-/tmp}/xaca1669-tmux.XXXXXX" 2>/dev/null)" || return 124
    out="${work}/out"
    flag="${work}/timeout"
    env -u TMUX tmux "$@" >"$out" 2>/dev/null </dev/null &
    pid=$!
    (
        local ticks=$((limit * 10)) i=0
        while [ "$i" -lt "$ticks" ]; do
            kill -0 "$pid" 2>/dev/null || exit 0
            sleep 0.1
            i=$((i + 1))
        done
        kill -0 "$pid" 2>/dev/null || exit 0
        : >"$flag"
        kill -TERM "$pid" 2>/dev/null || true
        i=0
        while [ "$i" -lt 10 ] && kill -0 "$pid" 2>/dev/null; do
            sleep 0.1
            i=$((i + 1))
        done
        kill -KILL "$pid" 2>/dev/null || true
        exit 0
    ) >/dev/null 2>&1 &
    rc=0
    wait "$pid" 2>/dev/null || rc=$?
    if [[ -e "$flag" ]]; then
        rc=124
    else
        cat "$out" 2>/dev/null || true
    fi
    command rm -f "$out" "$flag" 2>/dev/null || true
    rmdir "$work" 2>/dev/null || true
    return "$rc"
}

_xaca1669_reload_tmux_servers() {
    local conf="${HOME}/.tmux.conf"
    local dir="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)"
    local servers=0 clients=0 skipped=0 failed=0 notours=0 sock c rc clist cfiles
    if ! command -v tmux >/dev/null 2>&1 || [[ ! -d "$dir" ]]; then
        echo "reloaded 0 server(s), 0 client(s)"
        return 0
    fi
    for sock in "$dir"/*; do
        [[ -S "$sock" ]] || continue
        # Liveness probe; a stale socket or no server fails here, silently.
        # rc 124 = the server accepted the connection but never answered
        # (stopped/wedged): skip it, count it, keep going.
        rc=0
        _xaca1669_tmux_bounded -S "$sock" list-sessions >/dev/null || rc=$?
        if [[ "$rc" -eq 124 ]]; then skipped=$((skipped + 1)); continue; fi
        [[ "$rc" -eq 0 ]] || continue
        # XACA-1669-024: only servers that loaded ~/.tmux.conf. An old tmux
        # (format unknown -> empty), a server on -f /dev/null or another conf,
        # or a failed query all land in "not using ~/.tmux.conf".
        rc=0
        cfiles="$(_xaca1669_tmux_bounded -S "$sock" display-message -p '#{config_files}')" || rc=$?
        if [[ "$rc" -eq 124 ]]; then skipped=$((skipped + 1)); continue; fi
        if [[ "$rc" -ne 0 ]] || ! _xaca1669_config_files_include "$cfiles" "$conf"; then
            notours=$((notours + 1)); continue
        fi
        rc=0
        _xaca1669_tmux_bounded -S "$sock" source-file "$conf" >/dev/null || rc=$?
        if [[ "$rc" -eq 124 ]]; then skipped=$((skipped + 1)); continue; fi
        # XACA-1669-025: a live server of ours that rejected the file is NOT
        # "nothing to do" -- count it so the caller can say so.
        if [[ "$rc" -ne 0 ]]; then failed=$((failed + 1)); continue; fi
        servers=$((servers + 1))
        rc=0
        clist="$(_xaca1669_tmux_bounded -S "$sock" list-clients -F '#{client_name}')" || rc=$?
        if [[ "$rc" -eq 124 ]]; then skipped=$((skipped + 1)); continue; fi
        while IFS= read -r c; do
            [[ -n "$c" ]] || continue
            rc=0
            _xaca1669_tmux_bounded -S "$sock" refresh-client -S -t "$c" >/dev/null || rc=$?
            if [[ "$rc" -eq 0 ]]; then
                clients=$((clients + 1))
            elif [[ "$rc" -eq 124 ]]; then
                skipped=$((skipped + 1)); break
            fi
        done <<< "$clist"
    done
    local line="reloaded ${servers} server(s), ${clients} client(s)" parts=""
    [[ "$skipped" -gt 0 ]] && parts="${skipped} unresponsive"
    [[ "$failed" -gt 0 ]] && parts="${parts}${parts:+, }${failed} failed to source"
    [[ "$notours" -gt 0 ]] && parts="${parts}${parts:+, }${notours} not using ~/.tmux.conf"
    [[ -n "$parts" ]] && line="${line}; skipped: ${parts}"
    echo "$line"
    [[ "$failed" -gt 0 ]] && return 3
    return 0
}

# Install team-specific CLAUDE.md files
# NOTE (XACA-0285): Team CLAUDE.md files are no longer installed into
# ${CLAUDE_CONFIG_DIR}/agents/<team>/.  They live in each team's own
# repo under .claude/.  This function is retained as a no-op so that
# any external callers do not break, but the main install loop no
# longer calls it.
install_team_claude_md() {
    local team_name="$1"
    log_info "Skipping per-user CLAUDE.md for $team_name (per-repo install — XACA-0285)"
}

# Install MCP server configuration
install_mcp_config() {
    log_info "Configuring MCP servers..."

    local template="${TEMPLATE_DIR}/claude/mcp-settings.template"
    local temp_config="/tmp/mcp-settings-$$.json"

    if [[ ! -f "$template" ]]; then
        log_warning "MCP settings template not found, skipping"
        return 0
    fi

    # Apply template substitution
    apply_template "$template" "$temp_config"

    # We'll merge this into settings.json in the main settings function
    log_success "MCP server configuration prepared"
}

# Install Claude Code hooks
install_hooks() {
    log_info "Installing Claude Code hooks..."

    local hooks_dir="${CLAUDE_CONFIG_DIR}/hooks"
    mkdir -p "$hooks_dir"

    # Install damage control hooks (skip files that already exist and are read-only)
    if [[ -d "${TEMPLATE_DIR}/claude/hooks/damage-control" ]]; then
        log_info "Installing damage control hooks..."
        mkdir -p "$hooks_dir/damage-control"

        local hook_errors=0
        for hook_file in "${TEMPLATE_DIR}/claude/hooks/damage-control/"*; do
            [[ -f "$hook_file" ]] || continue
            local target="$hooks_dir/damage-control/$(basename "$hook_file")"
            if [[ -f "$target" && ! -w "$target" ]]; then
                log_warning "Skipping read-only hook: $(basename "$hook_file")"
                continue
            fi
            if cp "$hook_file" "$target" 2>/dev/null; then
                chmod +x "$target" 2>/dev/null || true
            else
                log_warning "Could not install: $(basename "$hook_file")"
                hook_errors=$((hook_errors + 1))
            fi
        done

        if [[ $hook_errors -eq 0 ]]; then
            log_success "Damage control hooks installed"
        else
            log_warning "Some hooks could not be installed (existing files may be protected)"
        fi
    fi

    # Install top-level hooks (skip files that already exist and are read-only)
    if [[ -f "${TEMPLATE_DIR}/claude/hooks/block-icloud-paths.py" ]]; then
        local icloud_guard_target="$hooks_dir/block-icloud-paths.py"
        if [[ -f "$icloud_guard_target" && ! -w "$icloud_guard_target" ]]; then
            log_warning "Skipping read-only hook: block-icloud-paths.py"
        elif cp "${TEMPLATE_DIR}/claude/hooks/block-icloud-paths.py" "$icloud_guard_target" 2>/dev/null; then
            chmod +x "$icloud_guard_target" 2>/dev/null || true
            log_success "iCloud path guard hook installed"
        else
            log_warning "Could not install: block-icloud-paths.py"
        fi
    fi

    # XACA-0771: install inject-time-context.sh (skip files that already exist
    # and are read-only). This hook was shipped in templates/claude/hooks/ and
    # wired as the UserPromptSubmit hook in settings.json.template, but this
    # function never actually copied it — a fresh install laid down a
    # settings.json referencing a hook script that did not exist on disk, so
    # the UserPromptSubmit hook silently failed on every invocation. Same
    # install-vs-template gap class as block-icloud-paths.py above; mirrors its
    # exact read-only-guard + chmod pattern.
    if [[ -f "${TEMPLATE_DIR}/claude/hooks/inject-time-context.sh" ]]; then
        local time_context_target="$hooks_dir/inject-time-context.sh"
        if [[ -f "$time_context_target" && ! -w "$time_context_target" ]]; then
            log_warning "Skipping read-only hook: inject-time-context.sh"
        elif cp "${TEMPLATE_DIR}/claude/hooks/inject-time-context.sh" "$time_context_target" 2>/dev/null; then
            chmod +x "$time_context_target" 2>/dev/null || true
            log_success "Time-context hook installed"
        else
            log_warning "Could not install: inject-time-context.sh"
        fi
    fi

    # Apply template substitution to any hook scripts
    find "$hooks_dir" -type f -name "*.sh" -o -name "*.py" | while read -r hook_file; do
        # If file contains template markers, apply substitution
        if grep -q "{{" "$hook_file" 2>/dev/null; then
            local temp_file="/tmp/hook-$$.tmp"
            apply_template "$hook_file" "$temp_file"
            mv "$temp_file" "$hook_file"
            chmod +x "$hook_file"
        fi
    done
}

# Install Claude Code skills
install_skills() {
    log_info "Installing Claude Code skills..."

    local skills_src="${AITEAMFORGE_DIR}/skills"
    local skills_target="${CLAUDE_CONFIG_DIR}/skills"

    if [[ ! -d "$skills_src" ]]; then
        log_warning "Skills directory not found in aiteamforge, skipping"
        return 0
    fi

    mkdir -p "$skills_target"

    # Copy all skills (or create symlinks for easier updates)
    # Using symlinks so skills can be updated in aiteamforge without reinstalling
    find "$skills_src" -mindepth 1 -maxdepth 1 -type d | while read -r skill_dir; do
        local skill_name=$(basename "$skill_dir")
        local target_link="${skills_target}/${skill_name}"

        # Remove existing symlink/directory
        if [[ -L "$target_link" ]] || [[ -d "$target_link" ]]; then
            rm -rf "$target_link"
        fi

        # Create symlink to aiteamforge skills
        ln -s "$skill_dir" "$target_link"
        log_info "Linked skill: $skill_name"
    done

    log_success "Skills installed (symlinked to aiteamforge)"
}

# Install agent personas — XACA-0285: per-team ~/.claude/agents/<team>/ install removed.
# Personas now live in each team repo's .claude/agents/ (populated by kb-sync-personas).
# This function is retained as a no-op so external callers do not break.
install_agent_personas() {
    local team_name="$1"
    log_info "Skipping user-level persona install for $team_name (per-repo sync — XACA-0285)"
}

# Deploy personas to all team repos via kb-sync-personas (XACA-0285).
# Master lives in ~/dev-team/.claude/agents-master/. Each team repo's
# .claude/agents/ is a synced copy. Run sync --all to populate every
# team repo that exists on this machine. Missing repos (user doesn't
# have that project) are skipped with warnings.
invoke_persona_sync() {
    log_info "Deploying personas to team repos via kb-sync-personas..."

    local devteam_dir="${HOME}/dev-team"
    local sync_script="${devteam_dir}/scripts/kb-sync-personas"

    # XACA-1261: this function pre-dates kb-sync-personas being shipped to tap
    # consumers, and its `command -v` test silently encoded "am I on the dev
    # machine?" as "does kb-sync-personas exist on PATH?". That proxy was true
    # only because the tool had never been delivered anywhere else. XACA-1261
    # ships it to every consumer AND kanban-helpers.sh puts
    # ${AITEAMFORGE_DIR}/scripts on PATH, so from this ticket forward the test
    # resolves TRUE on a consumer whenever the installer inherits a shell that
    # has sourced kanban-helpers.sh (the `command -v` here reads the AMBIENT
    # PATH — see tests/test-xaca-0787-012-claude-config-flag-guard.sh, which
    # sanitises PATH for exactly this reason).
    #
    # Left unguarded, that turns a consumer install/upgrade into an unrequested
    # `sync --all` WRITE across every registered team working dir — including
    # client-owned freelance repos. That write was never designed: XACA-1261-002
    # explicitly deferred the client-repo-write policy question to XACA-1260-002
    # on the stated assumption that consumer delivery does not introduce it.
    # Shipping the tool without this guard would have made that assumption false.
    #
    # The measured gap (XACA-1261-001) is the lack of an ON-DEMAND sync/drift
    # check, not a missing automatic one — persona CONTENT already refreshes on
    # every upgrade via update_team_personas (XACA-0925) and
    # deploy_team_personas_to_projects (XACA-0931). So the correct behaviour is
    # to keep install-time auto-sync a DEV-MACHINE-ONLY action and preserve the
    # consumer's existing no-op exactly. Anchor on the dev master root, which is
    # the same signal kb-sync-personas itself uses for KBSP_MODE detection, and
    # is never present on a consumer.
    if [[ ! -d "${devteam_dir}/.claude/agents-master" ]]; then
        log_info "Skipping install-time persona sync: no dev-machine persona master at ${devteam_dir}/.claude/agents-master."
        log_info "Persona content refreshes automatically on upgrade; run 'kb-sync-personas check --all' on demand to audit."
        return 0
    fi

    if command -v kb-sync-personas >/dev/null 2>&1; then
        if kb-sync-personas sync --all; then
            log_success "Persona sync complete"
        else
            log_warning "Persona sync had failures; run 'kb-sync-personas check --all' after install to review"
        fi
    elif [[ -x "$sync_script" ]]; then
        if "$sync_script" sync --all; then
            log_success "Persona sync complete"
        else
            log_warning "Persona sync had failures; run '$sync_script check --all' after install to review"
        fi
    else
        log_warning "kb-sync-personas not found; personas not deployed."
        log_warning "After sourcing kanban-helpers.sh, run:"
        log_warning "  source ~/dev-team/kanban-helpers.sh && kb-sync-personas sync --all"
    fi
}

# XACA-1599-006: offer the Claude Code L1 managed policy (blocks superpowers, commit-commands and
# ralph-loop fleet-wide, registers the official catalog, carries the AITEAMFORGE_MANAGED_POLICY
# marker). It is a ROOT-OWNED file under /Library/Application Support/ClaudeCode, so:
#   * it is only ever OFFERED, with the tool's own explicit [y/N] and a sudo password prompt; it is
#     never installed silently, and never from a non-interactive run (a brew post_install or CI run
#     has no terminal; the tool exits 4 and this prints how to run it later);
#   * it is skipped on the dev machine (the persona-master anchor, as in invoke_persona_sync) and for
#     sandbox / staged installs (CLAUDE_CONFIG_DIR is not the real ~/.claude), so no test or agent
#     run can reach the real managed dir;
#   * a failure is never fatal to the rest of the installer.
# kb-sync-plugins is delivered by install-kanban.sh (install_kb_sync_plugins_script). If this runs
# first on a fresh machine the tool is absent and the offer is deferred, not failed.
invoke_managed_policy_offer() {
    local tool="${AITEAMFORGE_DIR}/scripts/kb-sync-plugins"
    local manual="python3 ${tool} managed-policy --install"

    if [[ -d "${HOME}/dev-team/.claude/agents-master" ]]; then
        log_info "Skipping managed-policy offer: this is the dev machine (policy ships via deploy-to-production.sh)."
        return 0
    fi
    if [[ "${CLAUDE_CONFIG_DIR}" != "${HOME}/.claude" ]]; then
        log_info "Skipping managed-policy offer: staged/sandbox install (CLAUDE_CONFIG_DIR=${CLAUDE_CONFIG_DIR})."
        return 0
    fi
    if [[ ! -f "$tool" ]]; then
        log_warning "kb-sync-plugins not installed yet; the managed-policy offer is deferred."
        log_warning "After the kanban install step, run: ${manual}"
        return 0
    fi
    if [[ ! -t 0 || ! -t 1 ]]; then
        log_warning "Claude Code managed policy: PENDING (no terminal, so sudo cannot be offered)."
        log_warning "Install it later, from a terminal: ${manual}"
        return 0
    fi

    log_info "Claude Code managed policy (optional; needs sudo; blocks superpowers, commit-commands, ralph-loop)"
    local rc=0
    python3 "$tool" managed-policy --install || rc=$?
    case "$rc" in
        0) log_success "Claude Code managed policy is current" ;;
        4) log_warning "Claude Code managed policy: PENDING (declined). Install later: ${manual}" ;;
        *) log_warning "Claude Code managed policy install failed (rc=${rc}); nothing was left half-written. Retry: ${manual}" ;;
    esac
    return 0
}

# Install statusline command
install_statusline() {
    log_info "Installing statusline command..."

    local template="${TEMPLATE_DIR}/claude/statusline-command.sh"
    local target="${CLAUDE_CONFIG_DIR}/statusline-command.sh"

    if [[ -f "$template" ]]; then
        apply_template "$template" "$target"
        chmod +x "$target"
        # XACA-1926: render receipt (exact copy of the bytes just written) so a
        # later `aiteamforge upgrade` can tell a pristine-but-stale statusline
        # from a customized one. Same contract as the XACA-1669 tmux.conf
        # receipt; see _xaca1926_refresh_statusline() below. Fail-soft.
        _xaca1926_write_statusline_receipt "$target" || log_warning "Could not write the statusline render receipt; upgrade will re-derive provenance by comparison"
        log_success "Statusline command installed"
    else
        # Try copying from aiteamforge if template doesn't exist
        if [[ -f "${AITEAMFORGE_DIR}/claude/statusline-command.sh" ]]; then
            cp "${AITEAMFORGE_DIR}/claude/statusline-command.sh" "$target"
            chmod +x "$target"
            log_success "Statusline command installed from aiteamforge"
        else
            log_warning "Statusline command not found"
        fi
    fi
}

#------------------------------------------------------------------------------
# XACA-1926: ~/.claude/statusline-command.sh refresh on the UPGRADE path.
#
# install_statusline() above runs only from install_claude_config() (a fresh
# `aiteamforge setup`). No upgrade phase ever re-rendered the statusline, so a
# template change (XACA-1687's fleet system name) never reached an installed
# Mac: the XACA-1159 (CLAUDE.md) / XACA-1669 (tmux.conf) bug class. Same fix:
# refresh only a file PROVEN pristine (receipt match, or a byte match with a
# shipped render), leave customized/symlinked files alone and write
# statusline-command.sh.new beside them to diff against.
#
# Bootstrap by sha256 is sound HERE because no shipped statusline template has
# ever used an apply_template placeholder ({{AITEAMFORGE_DIR}}, {{HOME}},
# {{CLAUDE_CONFIG_DIR}}, {{USER}}; measured over every tap version), so a
# render is the raw template on every machine. The {{ORG_*}} tokens it does
# carry are not substituted by apply_template. If a template ever gains one of
# the four, the sha256 list stops working for it -- switch to rendered
# historical variants (the XACA-1159 design).
#
# The template is canonical in dev-team since XACA-1926
# (scripts/templates/tap/statusline-command.template.sh, mirrored by the
# publisher). Before changing it, add the OUTGOING template's sha256 below
# (tap-only edit), or every receipt-less Mac on it reads as "customized".
#------------------------------------------------------------------------------

_xaca1926_statusline_receipt_path() {
    printf '%s' "${AITEAMFORGE_DIR}/.statusline-command.receipt"
}

# Every shipped statusline template except the current one, one sha256 per
# line, oldest first (tap commit that last wrote it):
#   bccefb52 b99bf32  dca285bb d864622  da5e1c0c 72c48b5 (v0.10.0)
#   9bf9f675 322b99b (v0.11.1)  d19d5b37 53e6a0f  ea7de404 d620080 (v0.20.9 ..
#   v0.21.26, the XACA-1161 template every fleet Mac ran until XACA-1926)
#   cc240a3c 47b8660 (v0.21.37, replaced by XACA-1993's CI queue age)
_xaca1926_statusline_historical_sha256() {
    cat <<'HIST'
bccefb52636c383798435fc6f0fe7b7106b2b58bfd9a8e63a400eccae749f41f
dca285bb8f1a0b4d8ec45f0b13f3db5363685f5a57d3f90a1ed1be280eddbe32
da5e1c0c4543d5b79ea14f744ef6d639a58b8907e2210d6c8cb246ad95841034
9bf9f6751179f704be0d96e14fb7dce1620c3daa383b911732452d7d5a4ee198
d19d5b378033a12f78ca65c5708072bbd60ea9eff4038d343cf1b4c2b7bbf346
ea7de4043815daec4498aaa91e72e86892c386ffb4af10e64f68f2ef9fbfc53a
cc240a3c4b1b4ec93b045c13ded63facf5323f9d459d6450c0c62a37cebfe5cc
c5bc3fe761d4b6f14142a57464ff7ea4d506fc8259bb0dbad46aa17b82ac079a
5e2901e38e5cb099bc86c53ca4eb1729c4e788daa9f295bb2fd6ed4ebc1881c7
HIST
}

_xaca1926_sha256() {
    shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
}

_xaca1926_write_statusline_receipt() {
    local rendered_target="$1" receipt
    receipt="$(_xaca1926_statusline_receipt_path)"
    mkdir -p "$(dirname "$receipt")" 2>/dev/null
    cp "$rendered_target" "$receipt" 2>/dev/null || return 1
    return 0
}

# On a skip, render the current template as <target>.new for the user to diff.
# Prints the path on success; fail-soft.
_xaca1926_render_statusline_sidecar() {
    local target="$1" template="$2" sidecar tmp
    sidecar="${target}.new"
    [[ -f "$template" ]] || return 1
    tmp="$(mktemp "${target}.XXXXXX" 2>/dev/null)" || return 1
    if ! apply_template "$template" "$tmp" >/dev/null 2>&1 || cmp -s "$tmp" "$target"; then
        command rm "$tmp" 2>/dev/null || true
        return 1
    fi
    if mv "$tmp" "$sidecar" 2>/dev/null; then
        chmod 644 "$sidecar" 2>/dev/null || true
        printf '%s' "$sidecar"
        return 0
    fi
    command rm "$tmp" 2>/dev/null || true
    return 1
}

# 0 if the live file equals the CURRENT template's render; 1 otherwise (fail closed).
_xaca1926_live_equals_current_render() {
    local live="$1" template="$2" tmp rc=1
    tmp="$(mktemp "${live}.XXXXXX" 2>/dev/null)" || return 1
    if apply_template "$template" "$tmp" >/dev/null 2>&1 && cmp -s "$tmp" "$live"; then
        rc=0
    fi
    command rm "$tmp" 2>/dev/null || true
    return "$rc"
}

# Pre-receipt provenance: 0 if the live file equals the current render or a
# historically shipped template (by sha256); 1 otherwise (fail closed).
_xaca1926_bootstrap_statusline_provenance() {
    local live="$1" template="$2" live_sha h
    _xaca1926_live_equals_current_render "$live" "$template" && return 0
    live_sha="$(_xaca1926_sha256 "$live")"
    [[ -n "$live_sha" ]] || return 1
    while IFS= read -r h; do
        [[ -n "$h" && "$live_sha" == "$h" ]] && return 0
    done <<< "$(_xaca1926_statusline_historical_sha256)"
    return 1
}

# Upgrade-side decision function -- called ONLY from update_statusline()
# (aiteamforge-upgrade.sh), never from a fresh install. Prints one summary line.
#   0 = already current (receipt written/re-synced if needed)
#   1 = skipped for a soft reason (missing template, render/backup/write failure)
#   2 = refreshed from the shipped template (the ONLY code that means "changed")
#   3 = left untouched: symlink, customized, or no provenance match (+ .new sidecar)
#   4 = no statusline installed on this box -- nothing done
_xaca1926_refresh_statusline() {
    local target="${CLAUDE_CONFIG_DIR}/statusline-command.sh"
    local template="${TEMPLATE_DIR}/claude/statusline-command.sh"
    local receipt sidecar=""
    receipt="$(_xaca1926_statusline_receipt_path)"

    if [[ ! -f "$template" ]]; then
        echo "Shipped statusline template not found -- skipping"
        return 1
    fi

    # Symlink FIRST (cmp and -f follow links). Never write through it.
    if [[ -L "$target" ]]; then
        sidecar="$(_xaca1926_render_statusline_sidecar "$target" "$template")" || sidecar=""
        echo "Left untouched: ${target} is a symlink (user-managed)${sidecar:+. Current shipped version written alongside it for comparison: ${sidecar}}"
        return 3
    fi

    if [[ ! -f "$target" ]]; then
        echo "${target} is not installed on this box (nothing to refresh) -- 'aiteamforge setup' installs it the first time"
        return 4
    fi

    if [[ -f "$receipt" ]]; then
        if ! cmp -s "$target" "$receipt"; then
            # Stale receipt, but the live file already IS the current render: adopt it.
            if _xaca1926_live_equals_current_render "$target" "$template"; then
                _xaca1926_write_statusline_receipt "$target" || true
                echo "Statusline already current (render receipt re-synced to the live file)"
                return 0
            fi
            sidecar="$(_xaca1926_render_statusline_sidecar "$target" "$template")" || sidecar=""
            echo "Left untouched: live statusline differs from our last-known render (user-customized) -- see ${receipt}${sidecar:+. Current shipped version written alongside it for comparison: ${sidecar}}"
            return 3
        fi
    elif ! _xaca1926_bootstrap_statusline_provenance "$target" "$template"; then
        sidecar="$(_xaca1926_render_statusline_sidecar "$target" "$template")" || sidecar=""
        echo "Left untouched: no render receipt on file, and the live statusline matches no shipped version (user-customized or hand-authored)${sidecar:+. Current shipped version written alongside it for comparison: ${sidecar}}"
        return 3
    fi

    # Live file is now KNOWN-pristine.
    local candidate
    candidate="$(mktemp "${target}.XXXXXX" 2>/dev/null)" || {
        echo "Could not create a temp file to render the current statusline -- skipping this run"
        return 1
    }
    if ! apply_template "$template" "$candidate" >/dev/null 2>&1; then
        command rm "$candidate" 2>/dev/null || true
        echo "Rendering the current statusline template failed -- leaving the existing file untouched"
        return 1
    fi

    if cmp -s "$candidate" "$target"; then
        command rm "$candidate" 2>/dev/null || true
        _xaca1926_write_statusline_receipt "$target" || true
        echo "Statusline already current"
        return 0
    fi

    local backup_path="${BACKUP_DIR:-${AITEAMFORGE_DIR}/.backups/claude-config-$(date +%Y%m%d-%H%M%S)}/statusline-command.sh"
    if ! { mkdir -p "$(dirname "$backup_path")" && cp "$target" "$backup_path"; } 2>/dev/null; then
        command rm "$candidate" 2>/dev/null || true
        echo "Could not back up ${target} to ${backup_path} -- existing file left in place"
        return 1
    fi

    # Claude Code executes this file: keep it executable whatever mktemp gave us.
    chmod 755 "$candidate" 2>/dev/null || true

    if mv -f "$candidate" "$target" 2>/dev/null; then
        if _xaca1926_write_statusline_receipt "$target"; then
            echo "Statusline refreshed from shipped template (previous version backed up to ${backup_path})"
        else
            echo "Statusline refreshed from shipped template (backup: ${backup_path}), but the render receipt could not be written -- the next upgrade will re-derive provenance by comparison"
        fi
        return 2
    fi

    command rm "$candidate" 2>/dev/null || true
    echo "Failed to install the refreshed statusline -- existing file left in place"
    return 1
}

# Install tmux configuration
install_tmux_conf() {
    log_info "Installing tmux configuration..."

    local template="${TEMPLATE_DIR}/claude/tmux.conf"
    local target="${HOME}/.tmux.conf"

    if [[ ! -f "$template" ]]; then
        log_warning "tmux.conf template not found, skipping"
        return 0
    fi

    # Backup existing file (plain file only — leave existing symlinks alone)
    if [[ -f "$target" && ! -L "$target" ]]; then
        local backup_path="${BACKUP_DIR}/$(basename "$target")"
        mkdir -p "$(dirname "$backup_path")"
        cp "$target" "$backup_path"
        log_info "Backed up: $(basename "$target")"
    fi

    # If target is a symlink (e.g. from a prior deploy-to-production.sh run),
    # remove it so apply_template writes a fresh plain file. Without this, the
    # shell `>` redirection inside apply_template follows the link and writes
    # into the repo's tracked source instead of the user's live config.
    if [[ -L "$target" ]]; then
        rm -f "$target"
    fi

    # Apply template substitution (handles {{HOME}} etc. placeholders)
    apply_template "$template" "$target"
    # XACA-1669: record a render receipt (exact copy of the bytes just written)
    # so a LATER `aiteamforge upgrade` can tell a pristine-but-stale tmux.conf
    # from a user-customized one. Same contract as the XACA-1159 CLAUDE.md
    # receipt; see _xaca1669_refresh_tmux_conf() below. Fail-soft: a missing
    # receipt only means the next upgrade re-derives provenance by comparison.
    _xaca1669_write_tmux_conf_receipt "$target" || log_warning "Could not write the tmux.conf render receipt; upgrade will re-derive provenance by comparison"
    log_success "tmux.conf installed"
}

# Install agent tracking script
install_agent_tracking() {
    log_info "Installing agent tracking script..."

    local template="${TEMPLATE_DIR}/claude/agent-tracking.sh"
    local target="${CLAUDE_CONFIG_DIR}/agent-tracking.sh"

    if [[ -f "$template" ]]; then
        apply_template "$template" "$target"
        chmod +x "$target"
        log_success "Agent tracking script installed"
    else
        # Try copying from aiteamforge
        if [[ -f "${AITEAMFORGE_DIR}/claude/agent-tracking.sh" ]]; then
            cp "${AITEAMFORGE_DIR}/claude/agent-tracking.sh" "$target"
            chmod +x "$target"
            log_success "Agent tracking script installed from aiteamforge"
        else
            log_warning "Agent tracking script not found"
        fi
    fi
}

# Generate and install settings.json
install_settings_json() {
    log_info "Installing Claude Code settings.json..."

    local template="${TEMPLATE_DIR}/claude/settings.json.template"
    local target="${CLAUDE_CONFIG_DIR}/settings.json"
    local temp_file="/tmp/claude-settings-$$.json"

    # XACA-1227: remember whether the target pre-exists (fresh install => receipt).
    local _target_preexisted=true
    [[ -e "$target" || -L "$target" ]] || _target_preexisted=false

    # Backup existing settings
    backup_file "$target"

    if [[ -f "$template" ]]; then
        # Apply template substitution
        apply_template "$template" "$temp_file"

        # XACA-1227: before merging, drop the legacy template-force-enabled
        # plugin keys from an existing target (one-time, receipt-guarded,
        # verified backup). Fail-soft: a skip never blocks the settings install.
        if [[ -f "$target" || -L "$target" ]]; then
            _xaca1227_remove_legacy_template_plugins || true
        fi

        # If user has existing settings, merge them
        if [[ -f "$target" ]]; then
            log_info "Merging with existing settings..."
            local merged_file="/tmp/claude-settings-merged-$$.json"
            # XACA-1227: only replace the target when the merge succeeded AND
            # produced a JSON object. merge_settings_json's `> "$output_file"`
            # creates an EMPTY file before jq fails (e.g. invalid-JSON target),
            # and errexit is off in if/||/&& call contexts, so an unguarded mv
            # truncated the user's settings.json to 0 bytes.
            if merge_settings_json "$target" "$temp_file" "$merged_file" \
                && jq -e 'type == "object"' "$merged_file" >/dev/null 2>&1; then
                mv "$merged_file" "$target"
            else
                rm -f "$merged_file" "$temp_file"
                log_warning "Could not merge settings.json (is ${target} valid JSON?); existing file left untouched"
                return 0
            fi
        else
            # XACA-1227: a fresh target built from a template that carries no
            # legacy key can never hold template-originated legacy keys, so
            # record a removed=[] receipt: any legacy id the user enables later
            # is theirs and must survive every future upgrade. Order guard: never
            # when the rendered template still ships a legacy key.
            local _xaca1227_fresh_clean=false
            if [[ "$_target_preexisted" == false ]] \
                && command -v jq >/dev/null 2>&1 \
                && _xaca1227_template_is_clean "$temp_file" >/dev/null 2>&1; then
                _xaca1227_fresh_clean=true
            fi
            mv "$temp_file" "$target"
            if [[ "$_xaca1227_fresh_clean" == true ]]; then
                local _xaca1227_canon=""
                if _xaca1227_canon="$(_xaca1227_canon_target "$target")" \
                    && _xaca1227_write_receipt "$_xaca1227_canon" "[]" ""; then
                    :
                else
                    log_warning "legacy-plugins: could not record receipt for fresh settings.json; a later upgrade will re-check"
                fi
            fi
        fi

        log_success "settings.json installed"
    else
        log_warning "settings.json template not found"
    fi
}

# XACA-1283: settings.json key paths the UPGRADE path fills in when ABSENT.
# SINGLE SOURCE OF TRUTH -- the merge, the "added N" count/log line and the
# tests all read this list; nothing else hard-codes a key name. One JSON path
# array per line. To ship a settings key to already-installed boxes: add it to
# share/templates/claude/settings.json.template AND add its path here (a key
# only in the template reaches fresh installs, never upgrades). A listed path
# the template does not carry is a no-op, never an error.
#
# STAGED ROLLOUT (XACA-1283): Stage A ships only the scalar below. Stage B
# adds exactly one line here -- ["env","CLAUDE_AUTOCOMPACT_PCT_OVERRIDE"] --
# plus the matching template line, after the P=50 7-day gate on M3Pro.
#
# XACA-1837 (2026-11-16): the shipped VALUE is now "25" (was "50"), after the
# XACA-1832 context audit. Listing a path here is FILL-ABSENT, never
# force-sync: `aiteamforge upgrade` leaves any value a box already has
# (including a hand-set "25" or "70") alone, so changing the template value
# reaches only fresh installs and boxes that lack the key. A RE-RUN of
# install_settings_json() is different: merge_settings_json() is template-wins
# ($base * $ovl), so it overwrites the user's value with the template's.
#
# XACA-1300-004: cleanupPeriodDays pinned to 30 (the Claude Code documented
# default -- see docs/en/data-usage#data-retention, "Local caching ... 30
# days by default ... Adjust the period with cleanupPeriodDays"). Today the
# key is unset everywhere (fleet rides the implicit default); this makes the
# value explicit and deployed rather than an assumption that could change
# under us. Not experimental/staged like the autocompact override above --
# added directly alongside the existing scalar.
_xaca1283_upgrade_settings_key_paths() {
    cat <<'EOF'
["skipDangerousModePermissionPrompt"]
["cleanupPeriodDays"]
["env","CLAUDE_AUTOCOMPACT_PCT_OVERRIDE"]
EOF
}

# The key-path list above as ONE compact JSON array (e.g. [["a"],["env","b"]]).
_xaca1283_upgrade_settings_key_paths_json() {
    _xaca1283_upgrade_settings_key_paths | jq -s -c '.'
}

# Fill-absent merge (XACA-1283). For every listed path: if the base file has
# NO value there (key missing, or its parent object missing), take the
# template's value; if the base has ANY value -- including `false`, `"70"` or
# an empty string -- the user's value wins and is left alone. Nothing outside
# the list is touched: permissions arrays, hooks, model, plugins and every
# other key in the base pass through unchanged in value.
# Args: base_file template_rendered_file output_file
merge_settings_json_fill_absent() {
    local base_file="$1"
    local overlay_file="$2"
    local output_file="$3"

    if ! command -v jq &>/dev/null; then
        log_error "jq is required for JSON merging"
        return 1
    fi

    local paths_json
    paths_json="$(_xaca1283_upgrade_settings_key_paths_json)" || return 1

    # "Absent" means the path is not reachable in $base -- a missing key, or a
    # missing parent object -- NOT "the value at that path is null". Reviewer
    # fix (XACA-1283-022): getpath($base;$p) == null is ALSO true for an
    # explicit `"skipDangerousModePermissionPrompt": null` in the user's file,
    # which used to make this function overwrite a deliberate null with the
    # template's value -- contradicting the "ANY value wins" comment above.
    # path_exists() walks the path key-by-key with has(), so an explicit null
    # counts as present (has() is true regardless of the value) and is left
    # alone; only a truly missing key/parent counts as absent.
    jq -s --argjson paths "$paths_json" '
      def path_exists($obj; $p):
        if ($p | length) == 0 then true
        elif ($obj | type) != "object" then false
        else
          ($p[0]) as $k |
          if ($obj | has($k)) then path_exists($obj[$k]; $p[1:]) else false end
        end;
      .[0] as $base | .[1] as $ovl |
      reduce $paths[] as $p ($base;
        if (path_exists($base; $p) | not) and (($ovl | getpath($p)) != null)
        then setpath($p; ($ovl | getpath($p)))
        else . end)
    ' "$base_file" "$overlay_file" > "$output_file"
}

# Self-contained file-mode lookup for _xaca1283_refresh_settings_json_keys
# (XACA-1283-021 review fix). Does NOT depend on _aitf_file_mode being in
# scope -- this file is sourced standalone by tests and by other callers
# that never load aiteamforge-upgrade.sh, and command -v _aitf_file_mode
# was silently missing there, dropping a 0600 settings.json to 0644 on
# every refresh. BSD `stat -f %Lp` first since the shipped fleet is all
# macOS; GNU `stat -c %a` as the portable fallback (used by the test
# suite's Linux-shaped mocks). Prints nothing (empty string) if both fail.
_xaca1283_file_mode() {
    local f="$1" m=""
    m="$(stat -f '%Lp' "$f" 2>/dev/null)"          # BSD / macOS
    case "$m" in ''|*[!0-7]*) m="" ;; esac
    if [[ -z "$m" ]]; then
        m="$(stat -c '%a' "$f" 2>/dev/null)"       # GNU coreutils
        case "$m" in ''|*[!0-7]*) m="" ;; esac
    fi
    printf '%s' "$m"
}

# UPGRADE-path settings.json refresh (XACA-1283). Called ONLY from
# aiteamforge-upgrade.sh's update_claude_settings().
#
# Before this, `aiteamforge upgrade` had NO function that touched
# ~/.claude/settings.json at all: install_settings_json() is reached only from
# install_claude_config() on `aiteamforge setup` (same install-time-only bug
# class as XACA-0771 hooks / XACA-1159 CLAUDE.md). A key added to
# settings.json.template therefore never reached an already-installed box.
#
# Deliberately NOT a reuse of install_settings_json(): merge_settings_json()
# is template-WINS (`$base * $ovl`), and jq's `*` replaces arrays wholesale,
# so running it unattended every night would (a) reset any user-tuned value
# (e.g. skipDangerousModePermissionPrompt=false back to true) and (b) drop
# every box-local permissions.allow/deny/ask entry. That is acceptable for an
# operator explicitly re-running setup; it is not acceptable for a nightly
# LaunchAgent. Upgrade instead fills ONLY absent listed keys.
#
# Every outcome prints ONE line starting with the stable token
# "settings-keys:" so on-machine verification can grep auto-upgrade.log
# (auto-upgrade.sh appends all `aiteamforge upgrade` output to it):
#   settings-keys: added=N keys=<a,b>     settings-keys: added=0 (no-op ...)
#   settings-keys: untouched (...)        settings-keys: skipped (...)
#
# Return codes (mirrors _xaca1159_refresh_global_claude_md):
#   0 already current (nothing absent)  2 keys added  3 left untouched
#   1 skipped/error (existing file never modified)
_xaca1283_refresh_settings_json_keys() {
    local target="${CLAUDE_CONFIG_DIR}/settings.json"
    local template="${TEMPLATE_DIR}/claude/settings.json.template"

    if [[ ! -f "$template" ]]; then
        echo "settings-keys: skipped (shipped settings.json.template not found)"
        return 1
    fi
    # Symlink = user-managed (dotfiles / deploy-to-production.sh). Never write
    # through it into a tracked repo. Checked before -f, which follows links.
    if [[ -L "$target" ]]; then
        echo "settings-keys: untouched (${target} is a symlink -- user-managed; neither the link nor its destination was modified)"
        return 3
    fi
    if [[ ! -f "$target" ]]; then
        echo "settings-keys: skipped (${target} not installed -- 'aiteamforge setup' installs it the first time)"
        return 1
    fi
    if ! jq -e 'type == "object"' "$target" >/dev/null 2>&1; then
        echo "settings-keys: untouched (${target} is not a valid JSON object)"
        return 3
    fi

    local rendered candidate paths_json
    paths_json="$(_xaca1283_upgrade_settings_key_paths_json 2>/dev/null)" || paths_json=""
    if [[ -z "$paths_json" ]]; then
        echo "settings-keys: skipped (could not read the upgrade key list)"
        return 1
    fi
    rendered="$(mktemp "${target}.tmpl.XXXXXX" 2>/dev/null)" || {
        echo "settings-keys: skipped (could not create a temp file)"
        return 1
    }
    if ! apply_template "$template" "$rendered" >/dev/null 2>&1 \
        || ! jq -e 'type == "object"' "$rendered" >/dev/null 2>&1; then
        rm -f "$rendered"
        echo "settings-keys: skipped (rendering settings.json.template failed; existing file untouched)"
        return 1
    fi

    # Which listed paths are absent from the live file AND supplied by the
    # template -- exactly the set the merge below adds.
    local _added
    # Mirrors merge_settings_json_fill_absent's path_exists() (XACA-1283-022):
    # this drives the "settings-keys: added=..." log line, and must agree
    # with what the merge actually does or the log would claim a key was
    # added when an explicit user null left it untouched (or vice versa).
    _added="$(jq -r -n --argjson paths "$paths_json" \
        --slurpfile a "$target" --slurpfile b "$rendered" '
        def path_exists($obj; $p):
          if ($p | length) == 0 then true
          elif ($obj | type) != "object" then false
          else
            ($p[0]) as $k |
            if ($obj | has($k)) then path_exists($obj[$k]; $p[1:]) else false end
          end;
        [ $paths[] as $p | select((path_exists($a[0]; $p) | not) and (($b[0] | getpath($p)) != null))
          | $p | map(tostring) | join(".") ] | join(",")' 2>/dev/null)" || {
        rm -f "$rendered"
        echo "settings-keys: skipped (could not compare settings.json against the template)"
        return 1
    }
    if [[ -z "$_added" ]]; then
        rm -f "$rendered"
        echo "settings-keys: added=0 (no-op; every upgrade-managed key already present)"
        return 0
    fi

    candidate="$(mktemp "${target}.XXXXXX" 2>/dev/null)" || {
        rm -f "$rendered"
        echo "settings-keys: skipped (could not create a temp file)"
        return 1
    }
    if ! merge_settings_json_fill_absent "$target" "$rendered" "$candidate" 2>/dev/null \
        || ! jq -e 'type == "object"' "$candidate" >/dev/null 2>&1; then
        rm -f "$rendered" "$candidate"
        echo "settings-keys: skipped (merge failed; existing file untouched)"
        return 1
    fi
    rm -f "$rendered"

    backup_file "$target" >/dev/null 2>&1 || true

    local _mode=""
    if command -v _aitf_file_mode >/dev/null 2>&1; then
        _mode="$(_aitf_file_mode "$target")"
    else
        _mode="$(_xaca1283_file_mode "$target")"
    fi
    case "$_mode" in ''|*[!0-7]*) _mode=644 ;; esac
    chmod "$_mode" "$candidate" 2>/dev/null || true

    local _n
    _n="$(printf '%s\n' "$_added" | tr ',' '\n' | grep -c .)"
    if mv -f "$candidate" "$target" 2>/dev/null; then
        echo "settings-keys: added=${_n} keys=${_added}"
        return 2
    fi
    rm -f "$candidate"
    echo "settings-keys: skipped (failed to install the updated settings.json; existing file left in place)"
    return 1
}

# XACA-1227: one-time cleanup of the 5 enabledPlugins keys the shipped
# settings.json.template force-enabled before XACA-1227 (decision doc:
# kanban/plans/XACA-1227/XACA-1227-002-decision.md, section C). Four of them
# cannot resolve on a generic consumer (claude-plugins-official is not
# registered at user scope) and kanban-integration@local is an MCP server,
# not a plugin, so each produced a `claude doctor` plugin error.
#
# SINGLE SOURCE OF TRUTH for the closed legacy list. kotlin-lsp is excluded:
# it was only ever shipped as `false`, never `true`.
_xaca1227_legacy_template_plugins() {
    printf '%s\n' '["frontend-design@claude-plugins-official","atlassian@claude-plugins-official","firebase@claude-plugins-official","swift-lsp@claude-plugins-official","kanban-integration@local"]'
}

# XACA-1774: is legacy plugin <id> ("name@marketplace") resolvable on THIS
# machine? XACA-1227 assumed the 4 @claude-plugins-official ids never resolve on
# a consumer, but every fleet box has them INSTALLED and working, so blindly
# removing them silently disabled 4 working plugins. A legacy key is only
# removable when it CANNOT resolve here.
#
# Reads ${CLAUDE_CONFIG_DIR}/plugins/installed_plugins.json and
# known_marketplaces.json (the same config dir the target settings.json lives in).
#   installed_plugins.json v2: {"version":2,"plugins":{"<id>":[{scope,...},...]}}
#                          v1: {"plugins":{"<id>":{...}}}
#   "Installed" = .plugins has <id> with a non-empty value, at ANY scope. Keeping
#   a project-only key costs at most one `claude doctor` warning; wrongly removing
#   one disables a working plugin, so the asymmetric risk says keep.
#   known_marketplaces.json: object keyed by marketplace name.
# rc 0 resolvable (installed AND marketplace known) -- keep the key
#    1 unresolvable (a registry file is absent, the id is not installed, or its
#      marketplace is unknown) -- safe to remove
#    3 a registry file EXISTS but is unreadable / not the expected shape --
#      the caller must fail closed (remove nothing, record nothing)
# Both files are validated before either is consulted, so an unreadable file
# always yields rc 3 regardless of what the other one says.
_xaca1774_legacy_plugin_resolvable() {
    local id="$1" pdir installed markets market
    pdir="${CLAUDE_CONFIG_DIR}/plugins"
    installed="${pdir}/installed_plugins.json"
    markets="${pdir}/known_marketplaces.json"
    market="${id##*@}"
    [[ -n "$id" && "$market" != "$id" && -n "$market" ]] || return 1

    if [[ -e "$installed" || -L "$installed" ]]; then
        jq -e 'type == "object" and (((.plugins // {}) | type) == "object")' \
            "$installed" >/dev/null 2>&1 || return 3
    fi
    if [[ -e "$markets" || -L "$markets" ]]; then
        jq -e 'type == "object"' "$markets" >/dev/null 2>&1 || return 3
    fi
    [[ -f "$installed" && -f "$markets" ]] || return 1

    # jq -e: 0 true, 1 false/null, >1 error. An error is NOT "absent": fail closed.
    local rc=0
    jq -e --arg id "$id" '
        (.plugins // {}) as $p
        | ($p | has($id)) and ($p[$id] as $v
            | $v != null and $v != false
              and ((($v | type) != "array" and ($v | type) != "object") or ($v | length) > 0))' \
        "$installed" >/dev/null 2>&1 || rc=$?
    case "$rc" in 0) ;; 1) return 1 ;; *) return 3 ;; esac
    jq -e --arg m "$market" 'has($m)' "$markets" >/dev/null 2>&1 || rc=$?
    case "$rc" in 0) ;; 1) return 1 ;; *) return 3 ;; esac
    return 0
}

# Receipt (v2): ${AITEAMFORGE_DIR}/.xaca1227-legacy-plugins.receipt, a SET of
# covered settings files:
#   {"ticket":"XACA-1227","version":2,
#    "targets":{"<canonical path>":{"removed":[...],"backup":<path|null>,"at":"..."}}}
# A target is "covered" (already migrated; every later run is a no-op that can
# never delete anything) iff .targets[<canonical path>] exists.
#
# Identity = _xaca1227_canon_target: `pwd -P` of the PARENT dir + basename, so a
# trailing slash (dir//settings.json), a symlinked parent dir and `../`
# spellings are all the SAME file. (Not device:inode: the atomic mv that every
# write does changes the inode.) Used for EVERY lookup and write.
#
# Writes MERGE the new target into the existing object (temp file + jq -e
# validation + atomic mv) and never drop another target's record.
# Backward compat: the v1 single-record format ({ticket,target,removed,backup,
# at}) is honoured (its .target, canonicalized, counts as covered) and is
# upgraded to v2 on the next write, keeping that entry. A receipt that exists
# but does not parse / has an unknown shape is NEVER overwritten and NEVER
# migrated past (rc 3, "untouched").
#
# Ordering: on the removal path the receipt is written BEFORE the settings file
# is replaced. If the mv then fails, the keys simply stay and a later run sees
# "already migrated" -- a harmless no-op that never deletes.
#
# DOCUMENTED RESIDUAL (fail-soft by design): on the removed=0 path (and on a
# fresh install) a failed receipt write leaves the target uncovered. If the user
# then enables a legacy id (indistinguishable from a template-written `true`)
# BEFORE a later run manages to write the receipt, that later run removes it.
# Only reachable when the receipt cannot be written at all (read-only or full
# AITEAMFORGE_DIR); the removal path fails closed instead (nothing is removed
# unless the receipt was recorded first).
_xaca1227_receipt_path() {
    printf '%s' "${AITEAMFORGE_DIR}/.xaca1227-legacy-plugins.receipt"
}

# Canonical identity of a settings file path. rc 1 if the parent is unresolvable.
_xaca1227_canon_target() {
    local target="$1" dir base
    dir="$(cd "$(dirname "$target")" 2>/dev/null && pwd -P)" || return 1
    [[ -n "$dir" ]] || return 1
    base="$(basename "$target")"
    [[ "$dir" == "/" ]] && dir=""
    printf '%s/%s' "$dir" "$base"
}

# Prints one of: none | v2 | v1 | bad
_xaca1227_receipt_state() {
    local receipt
    receipt="$(_xaca1227_receipt_path)"
    if [[ ! -e "$receipt" && ! -L "$receipt" ]]; then
        echo none
    elif [[ -f "$receipt" ]] && jq -e 'type == "object" and .version == 2 and ((.targets // null) | type) == "object"' "$receipt" >/dev/null 2>&1; then
        echo v2
    elif [[ -f "$receipt" ]] && jq -e 'type == "object" and (.targets == null) and ((.target // null) | type) == "string"' "$receipt" >/dev/null 2>&1; then
        echo v1
    else
        echo bad
    fi
}

# $1 canonical target. rc 0 covered, 1 not covered, 3 receipt unreadable.
_xaca1227_receipt_covers() {
    local canon="$1" receipt state v1t v1c
    receipt="$(_xaca1227_receipt_path)"
    state="$(_xaca1227_receipt_state)"
    case "$state" in
        none) return 1 ;;
        v2)
            if jq -e --arg t "$canon" '.targets | has($t)' "$receipt" >/dev/null 2>&1; then
                return 0
            fi
            return 1 ;;
        v1)
            v1t="$(jq -r '.target' "$receipt" 2>/dev/null)" || return 3
            v1c="$(_xaca1227_canon_target "$v1t" 2>/dev/null)" || v1c="$v1t"
            if [[ "$v1t" == "$canon" || "$v1c" == "$canon" ]]; then
                return 0
            fi
            return 1 ;;
        *) return 3 ;;
    esac
}

# $1 canonical target, $2 JSON array of removed ids, $3 backup path or "",
# $4 (optional, XACA-1774) JSON array of legacy ids KEPT because they are
# installed here (default []). Readers ignore unknown fields: no version bump.
# Merges into the receipt set; refuses (rc 1) to touch an unreadable receipt.
_xaca1227_write_receipt() {
    local canon="$1" removed="$2" backup="$3" kept_installed="${4:-[]}" receipt tmp state existing v1t v1c
    receipt="$(_xaca1227_receipt_path)"
    state="$(_xaca1227_receipt_state)"
    case "$state" in
        none) existing='{"targets":{}}' ;;
        v2) existing="$(jq -c . "$receipt" 2>/dev/null)" || return 1 ;;
        v1)
            v1t="$(jq -r '.target' "$receipt" 2>/dev/null)" || return 1
            v1c="$(_xaca1227_canon_target "$v1t" 2>/dev/null)" || v1c="$v1t"
            existing="$(jq -c --arg k "$v1c" \
                '{targets:{($k):{removed:(.removed // []),backup:(.backup // null),at:(.at // null)}}}' \
                "$receipt" 2>/dev/null)" || return 1 ;;
        *) return 1 ;;
    esac
    mkdir -p "$(dirname "$receipt")" 2>/dev/null || return 1
    tmp="$(mktemp "${receipt}.XXXXXX" 2>/dev/null)" || return 1
    if ! jq -n -c --argjson ex "$existing" --arg k "$canon" --argjson r "$removed" --arg b "$backup" \
            --argjson ki "$kept_installed" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            '{ticket:"XACA-1227",version:2,
              targets:((($ex.targets) // {}) + {($k):{removed:$r,kept_installed:$ki,backup:(if $b=="" then null else $b end),at:$at}})}' \
            > "$tmp" 2>/dev/null \
        || ! jq -e --arg k "$canon" '.version == 2 and (.targets | has($k))' "$tmp" >/dev/null 2>&1 \
        || ! mv -f "$tmp" "$receipt" 2>/dev/null; then
        rm -f "$tmp"
        return 1
    fi
    return 0
}

# Order guard (fail closed). $1 = a RENDERED settings template file. Prints the
# comma-separated legacy ids it still enables. rc 0 clean (prints nothing),
# 1 still ships legacy key(s), 2 could not evaluate (also prints "?").
_xaca1227_template_is_clean() {
    local rendered="$1" ids shipped
    ids="$(_xaca1227_legacy_template_plugins)"
    if ! jq -e 'type == "object"' "$rendered" >/dev/null 2>&1; then
        echo "?"
        return 2
    fi
    shipped="$(jq -r --argjson ids "$ids" '
        (.enabledPlugins // {}) as $e
        | if ($e | type) == "object" then [$ids[] | . as $k | select($e | has($k))] | join(",") else "?" end' \
        "$rendered" 2>/dev/null)" || { echo "?"; return 2; }
    if [[ -n "$shipped" ]]; then
        echo "$shipped"
        return 1
    fi
    return 0
}

# One-time, receipt-guarded, exact-pair migration. Removes ONLY
# enabledPlugins[<id>] == true (JSON true; not "true", 1, false or objects) for
# the 5 legacy ids, once per settings file (canonical identity, see receipt v2
# above). Never touches any other key. An emptied enabledPlugins stays {}.
# XACA-1774: a true-valued legacy id that RESOLVES on this machine
# (_xaca1774_legacy_plugin_resolvable rc 0: installed + marketplace known) is
# KEPT; only unresolvable ids are removed. Already-migrated (receipt-covered)
# files are never revisited and nothing is restored (decision: prevent-only).
#
# Usage: _xaca1227_remove_legacy_template_plugins [--dry-run]
# Env:   CLAUDE_CONFIG_DIR (target = $CLAUDE_CONFIG_DIR/settings.json, plugin
#        registry = $CLAUDE_CONFIG_DIR/plugins/), AITEAMFORGE_DIR (receipt +
#        .backups), TEMPLATE_DIR (order guard).
# Every outcome prints ONE line starting with the stable token "legacy-plugins:".
#   legacy-plugins: removed=N kept=M keys=<a,b> [kept-installed=<c,d>] backup=<dir> (...)
#   legacy-plugins: removed=0 kept=M [kept-installed=<c,d>] (...)
#   legacy-plugins: already migrated
#   legacy-plugins: untouched (...)           legacy-plugins: skipped (...)
#   legacy-plugins: dry-run (...)
# (kept=M is the number of enabledPlugins keys remaining, of any value,
#  including the kept-installed ones.)
# Return codes: 0 nothing to do / already done / dry-run, 2 pairs removed,
#   3 left untouched (symlink, invalid JSON, unreadable receipt, unreadable
#     plugin registry -- no receipt, so a later run retries),
#   1 skipped/error (file untouched, or -- receipt present but mv failed --
#   keys left in place and the file treated as migrated from now on).
_xaca1227_remove_legacy_template_plugins() {
    local dry_run=false
    [[ "${1:-}" == "--dry-run" ]] && dry_run=true

    local target="${CLAUDE_CONFIG_DIR}/settings.json"
    local template="${TEMPLATE_DIR}/claude/settings.json.template"
    local ids
    ids="$(_xaca1227_legacy_template_plugins)"

    if ! command -v jq >/dev/null 2>&1; then
        echo "legacy-plugins: skipped (jq not available)"
        return 1
    fi
    local canon
    if ! canon="$(_xaca1227_canon_target "$target")"; then
        echo "legacy-plugins: skipped (${target} not installed -- nothing to migrate)"
        return 1
    fi
    local receipt_file cov_rc=0
    receipt_file="$(_xaca1227_receipt_path)"
    _xaca1227_receipt_covers "$canon" || cov_rc=$?
    case "$cov_rc" in
        0) echo "legacy-plugins: already migrated"
           return 0 ;;
        1) ;;
        *) echo "legacy-plugins: untouched (receipt ${receipt_file} unreadable; not migrating -- fix or remove it)"
           return 3 ;;
    esac

    # Order guard (fail closed): if the shipped template still enables any
    # legacy key, setup's template-wins merge would put it straight back after
    # we recorded the receipt. Skip WITHOUT a receipt; a later run retries.
    if [[ ! -f "$template" ]]; then
        echo "legacy-plugins: skipped (shipped settings.json.template not found)"
        return 1
    fi
    local rendered
    rendered="$(mktemp "${TMPDIR:-/tmp}/xaca1227-tmpl.XXXXXX" 2>/dev/null)" || {
        echo "legacy-plugins: skipped (could not create a temp file)"
        return 1
    }
    if ! apply_template "$template" "$rendered" >/dev/null 2>&1 \
        || ! jq -e 'type == "object"' "$rendered" >/dev/null 2>&1; then
        rm -f "$rendered"
        echo "legacy-plugins: skipped (rendering settings.json.template failed; existing file untouched)"
        return 1
    fi
    local still_shipped clean_rc=0
    still_shipped="$(_xaca1227_template_is_clean "$rendered")" || clean_rc=$?
    rm -f "$rendered"
    if [[ "$clean_rc" -ne 0 ]]; then
        echo "legacy-plugins: skipped (shipped template still enables legacy plugins: ${still_shipped:-?}; no receipt written)"
        return 1
    fi

    if [[ -L "$target" ]]; then
        echo "legacy-plugins: untouched (${target} is a symlink -- user-managed; neither the link nor its destination was modified)"
        return 3
    fi
    if [[ ! -f "$target" ]]; then
        echo "legacy-plugins: skipped (${target} not installed -- nothing to migrate)"
        return 1
    fi
    if ! jq -e 'type == "object" and ((.enabledPlugins // {}) | type) == "object"' \
            "$target" >/dev/null 2>&1; then
        echo "legacy-plugins: untouched (${target} is not a valid JSON object, or enabledPlugins is not an object)"
        return 3
    fi

    local removed removed_n kept_n removed_csv
    removed="$(jq -c --argjson ids "$ids" '
        (.enabledPlugins // {}) as $e | [$ids[] | select($e[.] == true)]' "$target" 2>/dev/null)" || {
        echo "legacy-plugins: untouched (could not read ${target})"
        return 3
    }
    removed_n="$(jq -r 'length' <<<"$removed" 2>/dev/null)" || removed_n=""
    case "$removed_n" in ''|*[!0-9]*)
        echo "legacy-plugins: untouched (could not evaluate ${target})"
        return 3 ;;
    esac
    # XACA-1774: keep every true-valued legacy id that RESOLVES on this machine
    # (installed + marketplace known); only unresolvable ones are removed. An
    # unreadable plugin registry fails closed: nothing removed, no receipt, no
    # backup, so a later run (after the registry is fixed) retries.
    local remove_ids="[]" kept_installed="[]" _lid _res_rc
    if [[ "$removed_n" -gt 0 ]]; then
        while IFS= read -r _lid; do
            [[ -n "$_lid" ]] || continue
            _res_rc=0
            _xaca1774_legacy_plugin_resolvable "$_lid" || _res_rc=$?
            case "$_res_rc" in
                0) kept_installed="$(jq -c --arg k "$_lid" '. + [$k]' <<<"$kept_installed")" ;;
                1) remove_ids="$(jq -c --arg k "$_lid" '. + [$k]' <<<"$remove_ids")" ;;
                *) echo "legacy-plugins: untouched (plugin registry ${CLAUDE_CONFIG_DIR}/plugins unreadable; not migrating -- fix it and re-run)"
                   return 3 ;;
            esac
        done < <(jq -r '.[]' <<<"$removed" 2>/dev/null)
        # Every candidate must land in exactly one bucket; otherwise the receipt
        # would mark a half-evaluated file migrated forever.
        if ! jq -e -n --argjson a "$remove_ids" --argjson b "$kept_installed" --argjson n "$removed_n" \
                '($a | length) + ($b | length) == $n' >/dev/null 2>&1; then
            echo "legacy-plugins: untouched (could not evaluate ${target})"
            return 3
        fi
        removed="$remove_ids"
        removed_n="$(jq -r 'length' <<<"$removed" 2>/dev/null)" || removed_n=""
        case "$removed_n" in ''|*[!0-9]*)
            echo "legacy-plugins: untouched (could not evaluate ${target})"
            return 3 ;;
        esac
    fi
    local kept_inst_csv="" kept_inst_field=""
    kept_inst_csv="$(jq -r 'join(",")' <<<"$kept_installed" 2>/dev/null)" || kept_inst_csv=""
    [[ -n "$kept_inst_csv" ]] && kept_inst_field=" kept-installed=${kept_inst_csv}"

    removed_csv="$(jq -r 'join(",")' <<<"$removed" 2>/dev/null)" || removed_csv=""
    kept_n="$(jq -r --argjson r "$removed" '((.enabledPlugins // {}) | keys | length) - ($r | length)' "$target" 2>/dev/null)" || kept_n="?"

    if [[ "$dry_run" == true ]]; then
        if [[ "$removed_n" -eq 0 ]]; then
            echo "legacy-plugins: dry-run (nothing to remove; kept=${kept_n}${kept_inst_field}; a receipt would be recorded)"
        else
            echo "legacy-plugins: dry-run (would remove ${removed_n}: ${removed_csv}; kept=${kept_n}${kept_inst_field}; backup first, then a receipt, then the write)"
        fi
        return 0
    fi

    if [[ "$removed_n" -eq 0 ]]; then
        local _why="no legacy plugin keys present"
        [[ -n "$kept_inst_csv" ]] && _why="legacy plugin keys present but installed here; kept"
        if _xaca1227_write_receipt "$canon" "[]" "" "$kept_installed"; then
            echo "legacy-plugins: removed=0 kept=${kept_n}${kept_inst_field} (${_why}; receipt recorded)"
        else
            echo "legacy-plugins: removed=0 kept=${kept_n}${kept_inst_field} (${_why}; could not record receipt; a later run will re-check)"
        fi
        return 0
    fi

    # Verified backup first: no verified backup, no write.
    local backup_dir backup_file_path
    backup_dir="${AITEAMFORGE_DIR}/.backups/xaca1227-legacy-plugins-$(date +%Y%m%d-%H%M%S)"
    [[ -e "$backup_dir" ]] && backup_dir="${backup_dir}-$$"
    backup_file_path="${backup_dir}/settings.json"
    if ! mkdir -p "$backup_dir" 2>/dev/null \
        || ! cp -p "$target" "$backup_file_path" 2>/dev/null \
        || ! cmp -s "$target" "$backup_file_path"; then
        echo "legacy-plugins: skipped (could not create a verified backup in ${backup_dir}; existing file untouched)"
        return 1
    fi

    local candidate
    candidate="$(mktemp "${target}.XXXXXX" 2>/dev/null)" || {
        echo "legacy-plugins: skipped (could not create a temp file next to ${target}; existing file untouched)"
        return 1
    }
    # Candidate = source minus exactly the removed pairs; then prove it with an
    # independent check (valid object, none of the removed ids remain, and
    # deleting them from the source reproduces the candidate exactly).
    if ! jq --argjson r "$removed" 'reduce $r[] as $k (.; del(.enabledPlugins[$k]))' \
            "$target" > "$candidate" 2>/dev/null \
        || ! jq -e 'type == "object"' "$candidate" >/dev/null 2>&1 \
        || ! jq -e -n --argjson r "$removed" --slurpfile a "$target" --slurpfile b "$candidate" '
              ($b[0].enabledPlugins // {}) as $e
              | ([$r[] | . as $k | select($e | has($k))] | length) == 0
              and ($a[0] | delpaths([$r[] | ["enabledPlugins", .]])) == $b[0]' >/dev/null 2>&1; then
        rm -f "$candidate"
        echo "legacy-plugins: skipped (candidate validation failed; existing file untouched)"
        return 1
    fi

    local _mode=""
    if command -v _aitf_file_mode >/dev/null 2>&1; then
        _mode="$(_aitf_file_mode "$target")"
    else
        _mode="$(_xaca1283_file_mode "$target")"
    fi
    case "$_mode" in ''|*[!0-7]*) _mode=644 ;; esac
    chmod "$_mode" "$candidate" 2>/dev/null || true

    # Receipt BEFORE the write: no recorded receipt, no removal.
    if ! _xaca1227_write_receipt "$canon" "$removed" "$backup_file_path" "$kept_installed"; then
        rm -f "$candidate"
        echo "legacy-plugins: skipped (could not record receipt; nothing removed)"
        return 1
    fi

    if ! mv -f "$candidate" "$target" 2>/dev/null; then
        rm -f "$candidate"
        echo "legacy-plugins: skipped (failed to install the updated settings.json; keys left in place, and the receipt is already recorded so later runs treat this file as migrated and will not remove anything; remove its entry from ${receipt_file} to retry)"
        return 1
    fi
    echo "legacy-plugins: removed=${removed_n} kept=${kept_n} keys=${removed_csv}${kept_inst_field} backup=${backup_dir} (receipt recorded; re-enable any of these deliberately with /plugin or 'claude plugin install <id>')"
    return 2
}

# XACA-1753-005: UPGRADE-path hook-registration union. The fill-absent refresh
# above only ever fills the fixed scalar key list, so hooks added to
# settings.json.template (the fleet session guards) never reached an
# already-installed box -- the script files landed but nothing ran them.
#
# SCOPE: only template hooks whose command lives under the rendered
# "${AITEAMFORGE_DIR}/scripts/" (the shipped guards) are ever added. Every other
# template hook (damage-control, kanban-*.py, statusline, ...) is deliberately
# NOT re-added: a user may have removed it on purpose and upgrade never merged
# those before. The filter is derived from the rendered AITEAMFORGE_DIR value,
# not from a basename list, so a new shipped guard needs only a template entry.
#
# ADD-ONLY: each in-scope hook not already registered under its event is appended
# (one new matcher-less group per template group, keeping only the missing
# hooks). Box-local hooks, every non-hook key and existing registrations survive.
#
# FAIL-CLOSED on stale entries: a shipped guard counts as "already registered"
# under an event only if some base registration under THAT event has a LIVE piece
# naming it (_xaca1753_presence: the exact rule is documented there -- the command
# is split on whitespace + shell metacharacters, no "which word is the script"
# grammar). Live = canonicalises to the shipped path, or names an existing file.
# A dead registration (e.g. ~/dev-team/claude-hooks/X.sh on a consumer with no
# ~/dev-team) must not suppress adding the working path; it is left in place and
# reported.
#
# PER-EVENT (XACA-1753-021): liveness is scoped to the event. A guard live only
# under SessionStart does not suppress its Stop registration (kb-where-refresh.sh
# ships under both). Within one event, matching is by script BASENAME among live
# entries, so a dev box that wires the same guard from its own (existing)
# checkout is not double-wired.
#
# CANONICAL PATHS (XACA-1753-019/-022): "already present" compares expanded,
# //-collapsed, symlink-resolved paths, never literal command text, so a
# WORKING_DIR spelling drift or a symlinked directory does not re-add a guard.
#
# ALWAYS-RESTORE (XACA-1753-020) is INTENTIONAL: the 2026-11-05 user directive
# is that every fleet machine runs these guards, so a shipped guard a user
# deleted from settings.json is re-added on the next upgrade. No opt-out exists
# in this ticket; if one is ever needed, the follow-up is an opt-out marker
# (e.g. a per-guard marker file/key that this union honours), not an edit here.
# Dead registrations stay ADD-ONLY (never deleted by upgrade): the per-entry
# stale line names the file to edit and says removal is safe once the shipped
# path is registered under that event.
#
# BACKUP FAILS => NO WRITE: if the pre-change backup cannot be written and
# verified, nothing is written (rc 1, file untouched, visible message). The backup
# lives in its own dir (never BACKUP_DIR/settings.json, which XACA-1283 also uses
# in the same second), is never overwritten, and its path is printed.
#
# Usage: _xaca1753_refresh_settings_hooks [--dry-run]
#   --dry-run: read-only. Computes and prints what WOULD be added (count +
#   commands). No temp beside the target, no backup, no write.
# Output: "settings-hooks:" lines. Returns 0 no-op/dry-run, 2 added, 3 untouched
# (symlink/invalid), 1 skipped/error (existing file never modified).

# Normalise a path: collapse //, drop /./ and a trailing /. Lexical only.
_xaca1753_norm_lex() {
    local p
    p="$(printf '%s' "$1" | sed -e 's#//*#/#g' -e 's#/\./#/#g' -e 's#/\.$##')"
    if [[ "$p" != "/" ]]; then p="${p%/}"; fi
    printf '%s' "$p"
}

# Lexically normalise and, when the path exists, resolve symlinks (the file
# itself and its directory). Missing paths are only lexically normalised.
_xaca1753_canon_path() {
    local p d b t n=0
    p="$(_xaca1753_norm_lex "$1")"
    case "$p" in */*) ;; *) printf '%s' "$p"; return 0 ;; esac
    if [[ -e "$p" ]]; then
        while [[ -L "$p" && $n -lt 20 ]]; do
            t="$(readlink "$p")"
            case "$t" in /*) p="$t" ;; *) p="${p%/*}/$t" ;; esac
            p="$(_xaca1753_norm_lex "$p")"
            n=$((n + 1))
        done
        d="${p%/*}"; b="${p##*/}"
        [[ -n "$d" ]] || d="/"
        if d="$(cd "$d" 2>/dev/null && pwd -P)"; then
            if [[ "$d" == "/" ]]; then p="/$b"; else p="$d/$b"; fi
        fi
    fi
    printf '%s' "$p"
}

# Expand ~ / $HOME / ${HOME} / $AITEAMFORGE_DIR / ${AITEAMFORGE_DIR} at the start
# of one piece, using the rendered values.
_xaca1753_expand_piece() {
    local p="$1"
    case "$p" in
        "~"|"~/"*) p="${HOME}${p#\~}" ;;
        "\$HOME"|"\$HOME/"*) p="${HOME}${p#\$HOME}" ;;
        "\${HOME}"|"\${HOME}/"*) p="${HOME}${p#\$\{HOME\}}" ;;
        "\$AITEAMFORGE_DIR"|"\$AITEAMFORGE_DIR/"*) p="${AITEAMFORGE_DIR}${p#\$AITEAMFORGE_DIR}" ;;
        "\${AITEAMFORGE_DIR}"|"\${AITEAMFORGE_DIR}/"*) p="${AITEAMFORGE_DIR}${p#\$\{AITEAMFORGE_DIR\}}" ;;
    esac
    printf '%s' "$p"
}

# XACA-1753-023/-025: STRUCTURAL presence check (replaces the old "which word is
# the script" grammar parser, which each review round found a new spelling for).
#
# Usage: _xaca1753_presence <command> <basename B> <shipped path S>
# Prints "live" (rc 0), "stale" (rc 2) or "none" (rc 1).
#
# THE RULE. The command is split into pieces on whitespace and on the shell
# metacharacters ; | & < > ( ) ' " \ and backtick. Each piece has ~, $HOME,
# ${HOME}, $AITEAMFORGE_DIR and ${AITEAMFORGE_DIR} expanded (rendered values).
# A piece NAME=Z also yields its value Z (env assignments, --opt=/path). A piece is
# a CANDIDATE when it contains a '/', or follows a `cd <dir>` piece (then it, and
# any relative path, resolves against that dir). A candidate whose basename == B is:
#   live  - it canonicalises to S (the shipped path itself, on disk or not), OR it
#           names an existing file;
#   stale - otherwise (a missing file that is not S).
# Any live candidate wins. A bare word with no '/' and no preceding cd is never a
# candidate (`echo B`). Pieces are not wire-format aware: a path containing
# whitespace is split and so is never live (shipped dirs contain none).
_xaca1753_presence() {
    local cmd="$1" bn="$2" ship="$3" p v r have_cd=false pend_cd=false cd_dir="" st="none" canon_ship
    local -a cands=()
    canon_ship="$(_xaca1753_canon_path "$ship")"
    if [[ "$cmd" == "$ship" ]]; then printf 'live'; return 0; fi
    while IFS= read -r p || [[ -n "$p" ]]; do
        [[ -n "$p" ]] || continue
        cands+=("$p")
        case "$p" in *=?*) cands+=("${p#*=}") ;; esac
    done < <(printf '%s' "$cmd" | tr ';|&<>()'"'"'"\\`[:space:]' '\n')
    for p in ${cands[@]+"${cands[@]}"}; do
        p="$(_xaca1753_expand_piece "$p")"
        if [[ "$pend_cd" == true ]]; then
            case "$p" in -*) continue ;; esac
            pend_cd=false; have_cd=true; cd_dir="$p"; continue
        fi
        if [[ "$p" == "cd" ]]; then pend_cd=true; continue; fi
        r=""
        case "$p" in
            /*) r="$p" ;;
            */*) if [[ "$have_cd" == true ]]; then r="${cd_dir}/${p}"; else r="$p"; fi ;;
            *) if [[ "$have_cd" == true ]]; then r="${cd_dir}/${p}"; fi ;;
        esac
        [[ -n "$r" && "${r##*/}" == "$bn" ]] || continue
        v="$(_xaca1753_canon_path "$r")"
        if [[ "$v" == "$canon_ship" ]] || [[ -f "$r" ]]; then printf 'live'; return 0; fi
        st="stale"
    done
    printf '%s' "$st"
    [[ "$st" == "stale" ]] && return 2
    return 1
}

# Prints "event<TAB>command" for every hook command in a settings-shaped file.
_xaca1753_hook_entries() {
    jq -r '.hooks // {} | to_entries[]? | .key as $e | (.value | arrays)[]? | objects
           | .hooks[]? | objects | (.command | strings) | "\($e)\t\(.)"' "$1" 2>/dev/null
}

# Args: base_file template_rendered_file output_file add_json
# add_json: [{"e":"<event>","c":"<command>"},...] -- exactly the template hooks to
# append (one new matcher-less group per template group, keeping only those).
merge_settings_json_hooks_union() {
    local base_file="$1" overlay_file="$2" output_file="$3" add_json="${4:-[]}"
    command -v jq &>/dev/null || { log_error "jq is required for JSON merging"; return 1; }
    jq -s --argjson add "$add_json" '
      .[0] as $base | .[1] as $ovl |
      reduce (($ovl.hooks // {}) | keys_unsorted[]) as $e ($base;
        ( ($ovl.hooks[$e] // [])
            | map(.hooks = [ .hooks[]?
                | select(.command as $c
                         | any($add[]; .e == $e and .c == $c)) ])
            | map(select((.hooks | length) > 0)) ) as $missing
        | if ($missing | length) > 0
          then .hooks[$e] = ((.hooks[$e] // []) + $missing) else . end)
    ' "$base_file" "$overlay_file" > "$output_file"
}

# XACA-1753-024/-026: own backup dir, never overwrite, verified, path printed.
# BACKUP_DIR/settings.json is the SAME second-resolution path that XACA-1283's
# backup_file writes, so a same-second run would overwrite the pre-upgrade copy
# with a post-1283 state. Like XACA-1227 (_xaca1227_remove_legacy_template_plugins),
# use a dir of our own (nested under BACKUP_DIR) and, when the name is taken, add
# a suffix instead of reusing it. Sets _XACA1753_BACKUP_PATH. Non-zero on ANY failure.
_xaca1753_backup_settings() {
    local f="$1" base d n=0 stamp
    _XACA1753_BACKUP_PATH=""
    [[ -n "${BACKUP_DIR:-}" ]] || return 1
    base="$(basename "$f")"
    stamp="${BACKUP_DIR}/xaca1753-settings-hooks-$(date +%Y%m%d-%H%M%S)"
    d="$stamp"
    [[ -e "$d" ]] && d="${stamp}-$$"
    while [[ -e "$d" && $n -lt 100 ]]; do
        n=$((n + 1)); d="${stamp}-$$-${n}"
    done
    [[ -e "$d" ]] && return 1
    mkdir -p "$d" 2>/dev/null || return 1
    cp -p "$f" "${d}/${base}" 2>/dev/null || return 1
    cmp -s "$f" "${d}/${base}" || return 1
    _XACA1753_BACKUP_PATH="${d}/${base}"
}

_xaca1753_refresh_settings_hooks() {
    local dry_run=false
    [[ "${1:-}" == "--dry-run" ]] && dry_run=true
    local target="${CLAUDE_CONFIG_DIR}/settings.json"
    local template="${TEMPLATE_DIR}/claude/settings.json.template"
    [[ -f "$template" ]] || { echo "settings-hooks: skipped (shipped settings.json.template not found)"; return 1; }
    if [[ -L "$target" ]]; then
        echo "settings-hooks: untouched (${target} is a symlink -- user-managed)"; return 3
    fi
    [[ -f "$target" ]] || { echo "settings-hooks: skipped (${target} not installed)"; return 1; }
    if ! jq -e 'type == "object"' "$target" >/dev/null 2>&1; then
        echo "settings-hooks: untouched (${target} is not a valid JSON object)"; return 3
    fi
    local rendered candidate
    if [[ "$dry_run" == true ]]; then
        # Read-only: the render goes to TMPDIR, never beside the target.
        rendered="$(mktemp "${TMPDIR:-/tmp}/xaca1753-tmpl.XXXXXX" 2>/dev/null)" || { echo "settings-hooks: skipped (temp file)"; return 1; }
    else
        rendered="$(mktemp "${target}.tmpl.XXXXXX" 2>/dev/null)" || { echo "settings-hooks: skipped (temp file)"; return 1; }
    fi
    if ! apply_template "$template" "$rendered" >/dev/null 2>&1 \
        || ! jq -e 'type == "object"' "$rendered" >/dev/null 2>&1; then
        rm -f "$rendered"; echo "settings-hooks: skipped (template render failed; existing file untouched)"; return 1
    fi

    local prefix="${AITEAMFORGE_DIR}/scripts/" tab=$'\t' nl=$'\n'
    local ev cmd bn rest
    local live_set="" stale_set="" add_lines="" shipped_list=""

    # Shipped guards from the rendered template: command == "<prefix><basename>"
    # exactly (plain, no wrapper). A wrapped guard is NOT silently dropped: it is
    # reported and skipped (a test asserts the template stays plain).
    while IFS=$'\t' read -r ev cmd; do
        [[ -n "$cmd" ]] || continue
        case "$cmd" in "${prefix}"*) ;; *) continue ;; esac
        rest="${cmd#"$prefix"}"
        case "$rest" in
            ''|*/*|*[[:space:]\;\|\&\<\>\(\)\'\"\\\`]*)
                echo "settings-hooks: template guard is not a plain ${prefix}<script> path, skipped: ${cmd}"
                continue ;;
        esac
        shipped_list="${shipped_list}${ev}${tab}${rest}${tab}${cmd}${nl}"
    done < <(_xaca1753_hook_entries "$rendered")

    # Base registrations vs the shipped guards of the SAME event.
    local bev bcmd sev sbn sship pres
    while IFS=$'\t' read -r bev bcmd; do
        [[ -n "$bcmd" ]] || continue
        while IFS=$'\t' read -r sev sbn sship; do
            [[ "$sev" == "$bev" ]] || continue
            pres="$(_xaca1753_presence "$bcmd" "$sbn" "$sship")" || true
            case "$pres" in
                live)  live_set="${live_set}${sev}${tab}${sbn}${nl}" ;;
                stale) stale_set="${stale_set}${sev}${tab}${bcmd}${tab}${sbn}${tab}${sship}${nl}" ;;
            esac
        done <<< "$shipped_list"
    done < <(_xaca1753_hook_entries "$target")

    # Shipped guards not live UNDER THEIR OWN EVENT are added (once each).
    while IFS=$'\t' read -r ev bn cmd; do
        [[ -n "$cmd" ]] || continue
        if printf '%s' "$live_set" | grep -Fxq -- "${ev}${tab}${bn}" \
            || printf '%s' "$add_lines" | grep -Fxq -- "${ev}${tab}${cmd}"; then
            continue
        fi
        add_lines="${add_lines}${ev}${tab}${cmd}${nl}"
    done <<< "$shipped_list"

    # Dead registrations that name a shipped guard: reported, never removed.
    while IFS=$'\t' read -r sev bcmd sbn sship; do
        [[ -n "$sbn" ]] || continue
        echo "settings-hooks: stale registration ${bcmd} (script missing) -- left in place (upgrade is add-only). To remove it, edit ${target} and delete that entry under ${sev}; removal is safe once the shipped path ${sship} is registered."
    done <<< "$stale_set"

    local _n
    _n="$(printf '%s' "$add_lines" | grep -c . || true)"
    if [[ "${_n:-0}" -eq 0 ]]; then
        rm -f "$rendered"
        if [[ "$dry_run" == true ]]; then
            echo "settings-hooks: dry-run would add=0 (no-op; every shipped guard hook already registered)"
        else
            echo "settings-hooks: added=0 (no-op; every shipped guard hook already registered)"
        fi
        return 0
    fi
    if [[ "$dry_run" == true ]]; then
        rm -f "$rendered"
        echo "settings-hooks: dry-run would add=${_n} (nothing written; no backup taken)"
        while IFS=$'\t' read -r ev cmd; do
            [[ -n "$cmd" ]] || continue
            echo "settings-hooks: dry-run would add ${ev}: ${cmd}"
        done <<< "$add_lines"
        return 0
    fi

    local add_json
    add_json="$(printf '%s' "$add_lines" | jq -R -s -c 'split("\n") | map(select(length>0) | split("\t") | {e: .[0], c: .[1]})' 2>/dev/null)"
    if [[ -z "$add_json" ]]; then
        rm -f "$rendered"; echo "settings-hooks: skipped (merge failed; existing file untouched)"; return 1
    fi
    candidate="$(mktemp "${target}.XXXXXX" 2>/dev/null)" || { rm -f "$rendered"; echo "settings-hooks: skipped (temp file)"; return 1; }
    if ! merge_settings_json_hooks_union "$target" "$rendered" "$candidate" "$add_json" 2>/dev/null \
        || ! jq -e 'type == "object"' "$candidate" >/dev/null 2>&1; then
        rm -f "$rendered" "$candidate"; echo "settings-hooks: skipped (merge failed; existing file untouched)"; return 1
    fi
    rm -f "$rendered"
    # Fail closed: no verified backup, no write.
    if ! _xaca1753_backup_settings "$target"; then
        rm -f "$candidate"
        echo "settings-hooks: skipped (backup failed; existing file untouched)"
        return 1
    fi
    echo "settings-hooks: backup=${_XACA1753_BACKUP_PATH}"
    local _mode
    if command -v _aitf_file_mode >/dev/null 2>&1; then _mode="$(_aitf_file_mode "$target")"; else _mode="$(_xaca1283_file_mode "$target")"; fi
    case "$_mode" in ''|*[!0-7]*) _mode=644 ;; esac
    chmod "$_mode" "$candidate" 2>/dev/null || true
    if mv -f "$candidate" "$target" 2>/dev/null; then
        echo "settings-hooks: added=${_n}"; return 2
    fi
    rm -f "$candidate"
    echo "settings-hooks: skipped (failed to install updated settings.json; existing file left in place)"; return 1
}


#------------------------------------------------------------------------------
# XACA-1605: fleet mods marketplace (aiteamforge-mods)
#------------------------------------------------------------------------------
# The mods live in the tap at share/claude-mods (a folder marketplace). This
# section registers that folder as the user-scope marketplace `aiteamforge-mods`
# and enables every plugin its .claude-plugin/marketplace.json lists, through
# the `claude plugin` CLI (measured offline-safe in a sandbox: marketplace add /
# install / uninstall / marketplace remove only touch CLAUDE_CONFIG_DIR).
#
# Rules (design record D1-D3, kanban/plans/XACA-1605):
#   * Marketplace path is the brew OPT spelling,
#       $(brew --prefix)/opt/aiteamforge/libexec/share/claude-mods
#     NEVER a Cellar or `pwd -P` path: the Cellar dir dies at `brew cleanup`.
#     (Test seam: XACA1605_MODS_DIR overrides the whole path.)
#   * A listed mod is installed ONLY when its enabledPlugins key is ABSENT. A
#     present key -- true, or a user `claude plugin disable` false -- is left
#     alone. (`claude plugin install` on a disabled key would flip it to true.)
#   * Retirement is by receipt, never by merge: an id is uninstalled only if it
#     is recorded in the receipt, is no longer listed by the shipped marketplace,
#     and its live value is still true. A user false stays. Plugins from any other
#     marketplace are never touched.
#   * Receipt: ${AITEAMFORGE_DIR}/.xaca1605-mods.receipt, v1:
#       {"ticket":"XACA-1605","version":1,"targets":{"<canonical settings path>":
#         {"marketplace":{"name":..,"path":..},"enabled":["<mod>@aiteamforge-mods"],"at":..}}}
#     Written BEFORE any settings change (XACA-1227 ordering). If the receipt
#     exists but is unreadable the run is ADD-ONLY: nothing is retired, the
#     receipt is never overwritten. A failed receipt write aborts before any
#     settings change.
#   * Fail-soft everywhere: `claude`, jq, brew or the shipped marketplace being
#     absent is a clear skip (rc 1, never an installer failure). The marketplace
#     dir being absent is expected between a tap-main installer release and the
#     publisher mirroring share/claude-mods.
#   * An empty/malformed marketplace.json is rejected (rc 1): an empty "desired"
#     list must never be read as "retire everything".
#
# _xaca1605_sync_mods [--dry-run]: prints ONE summary line on stdout (warnings go
# to stderr). rc: 0 no-op / nothing to do, 2 changed, 3 untouched (unreadable
# settings), 1 skipped or failed (non-fatal to the caller).
_XACA1605_MP_NAME="aiteamforge-mods"

_xaca1605_receipt_path() {
    printf '%s' "${AITEAMFORGE_DIR}/.xaca1605-mods.receipt"
}

# The directory registered as the marketplace (opt spelling). rc 1 if unknowable.
_xaca1605_mods_dir() {
    if [[ -n "${XACA1605_MODS_DIR:-}" ]]; then
        printf '%s' "$XACA1605_MODS_DIR"
        return 0
    fi
    local prefix=""
    command -v brew >/dev/null 2>&1 || return 1
    prefix="$(brew --prefix 2>/dev/null)" || return 1
    [[ -n "$prefix" ]] || return 1
    printf '%s/opt/aiteamforge/libexec/share/claude-mods' "$prefix"
}

# Prints one of: none | ok | bad
_xaca1605_receipt_state() {
    local receipt
    receipt="$(_xaca1605_receipt_path)"
    if [[ ! -e "$receipt" && ! -L "$receipt" ]]; then
        echo none
    elif [[ -f "$receipt" ]] && jq -e 'type == "object" and .version == 1
            and ((.targets // null) | type) == "object"
            and ([.targets[] | (.enabled // null) | type == "array"] | all)
            and ([.targets[] | ((.removed // []) | type == "array") and ((.pending // []) | type == "array")] | all)' \
            "$receipt" >/dev/null 2>&1; then
        echo ok
    else
        echo bad
    fi
}

# $1 canonical settings path. Prints the recorded enabled ids as a JSON array
# ("[]" when none/not recorded). rc 3 if the receipt is unreadable.
_xaca1605_receipt_enabled() {
    local canon="$1" state
    state="$(_xaca1605_receipt_state)"
    case "$state" in
        none) echo '[]'; return 0 ;;
        ok) jq -c --arg t "$canon" '(.targets[$t].enabled // [])' "$(_xaca1605_receipt_path)" 2>/dev/null || return 3 ;;
        *) return 3 ;;
    esac
}

# $1 canonical settings path, $2 field (removed|pending). Prints that JSON array
# ("[]" when absent, which is every pre-"removed" receipt). rc 3 if unreadable.
_xaca1605_receipt_field() {
    local canon="$1" field="$2" state
    state="$(_xaca1605_receipt_state)"
    case "$state" in
        none) echo '[]'; return 0 ;;
        ok) jq -c --arg t "$canon" --arg f "$field" '(.targets[$t][$f] // [])' "$(_xaca1605_receipt_path)" 2>/dev/null || return 3 ;;
        *) return 3 ;;
    esac
}

# $1 canon, $2 marketplace path, $3 JSON array of enabled ids,
# $4 optional JSON array "removed" (ids the user uninstalled; never re-added),
# $5 optional JSON array "pending" (ids about to be installed; a crash between
# the receipt write and the install must not read as a user uninstall).
# Merges into the
# receipt set (temp + jq -e validation + atomic mv); rc 1 on any failure, and
# never touches an unreadable receipt.
_xaca1605_write_receipt() {
    local canon="$1" mp_path="$2" enabled="$3" removed="${4:-[]}" pending="${5:-[]}" receipt tmp state existing
    receipt="$(_xaca1605_receipt_path)"
    state="$(_xaca1605_receipt_state)"
    case "$state" in
        none) existing='{"targets":{}}' ;;
        ok) existing="$(jq -c . "$receipt" 2>/dev/null)" || return 1 ;;
        *) return 1 ;;
    esac
    mkdir -p "$(dirname "$receipt")" 2>/dev/null || return 1
    tmp="$(mktemp "${receipt}.XXXXXX" 2>/dev/null)" || return 1
    if ! jq -n -c --argjson ex "$existing" --arg k "$canon" --arg n "$_XACA1605_MP_NAME" \
            --arg p "$mp_path" --argjson e "$enabled" --argjson rm "$removed" --argjson pd "$pending" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            '{ticket:"XACA-1605",version:1,
              targets:((($ex.targets) // {}) + {($k):({marketplace:{name:$n,path:$p},enabled:$e,at:$at}
                  + (if ($rm | length) > 0 then {removed:$rm} else {} end)
                  + (if ($pd | length) > 0 then {pending:$pd} else {} end))})}' \
            > "$tmp" 2>/dev/null \
        || ! jq -e --arg k "$canon" '.version == 1 and (.targets | has($k))' "$tmp" >/dev/null 2>&1 \
        || ! mv -f "$tmp" "$receipt" 2>/dev/null; then
        rm -f "$tmp"
        return 1
    fi
    return 0
}

# Run the claude CLI against CLAUDE_CONFIG_DIR only; output discarded.
_xaca1605_claude() {
    CLAUDE_CONFIG_DIR="$CLAUDE_CONFIG_DIR" claude plugin "$@" >/dev/null 2>&1
}

# Warn (stderr) while the interim CLAUDE_CODE_PLUGIN_DIRS / ~/.claude/mods copy
# still loads a mod the marketplace now provides: both load at once, so each
# status band is drawn twice until XACA-1605-015 removes the interim line.
# $1 = newline-separated desired mod names.
_xaca1605_warn_interim_dirs() {
    local names="$1" n hit="" entry
    local mods_home="${HOME}/.claude/mods"
    local dirs_file="${mods_home}/plugin-dirs.zsh"
    while IFS= read -r n; do
        [[ -n "$n" ]] || continue
        case ":${CLAUDE_CODE_PLUGIN_DIRS:-}:" in
            *":${mods_home}/${n}:"*|*":${mods_home}/${n}/"*) hit="${hit} ${n}" ;;
        esac
        if [[ -f "$dirs_file" ]] && grep -q -F "/.claude/mods/${n}" "$dirs_file" 2>/dev/null; then
            case " ${hit} " in *" ${n} "*) : ;; *) hit="${hit} ${n}" ;; esac
        fi
    done <<< "$names"
    if [[ -n "$hit" ]]; then
        echo "claude-mods: WARNING duplicate load: CLAUDE_CODE_PLUGIN_DIRS / ${dirs_file} still lists${hit} from ~/.claude/mods, and the ${_XACA1605_MP_NAME} marketplace now provides them. Both load until the interim line is removed (XACA-1605-015)." >&2
    fi
    return 0
}

_xaca1605_sync_mods() {
    local dry=false
    [[ "${1:-}" == "--dry-run" ]] && dry=true

    local label="claude-mods"
    $dry && label="claude-mods: dry-run"

    if ! command -v jq >/dev/null 2>&1; then
        echo "claude-mods: skipped (jq not found)"; return 1
    fi
    local mp_dir=""
    if ! mp_dir="$(_xaca1605_mods_dir)"; then
        echo "claude-mods: skipped (cannot determine the brew prefix; brew not found)"; return 1
    fi
    local manifest="${mp_dir}/.claude-plugin/marketplace.json"
    if [[ ! -d "$mp_dir" ]]; then
        echo "claude-mods: skipped (marketplace not shipped in this release: ${mp_dir} absent; nothing changed)"; return 0
    fi
    if [[ ! -f "$manifest" ]]; then
        echo "claude-mods: skipped (${manifest} missing; nothing changed)"; return 1
    fi
    if ! jq -e --arg n "$_XACA1605_MP_NAME" '.name == $n
            and ((.plugins // null) | type) == "array" and (.plugins | length) > 0
            and ([.plugins[] | (.name // "") | test("^[A-Za-z0-9][A-Za-z0-9._-]*$")] | all)' \
            "$manifest" >/dev/null 2>&1; then
        echo "claude-mods: skipped (${manifest} is not a valid ${_XACA1605_MP_NAME} marketplace; nothing changed)"; return 1
    fi
    if ! command -v claude >/dev/null 2>&1; then
        echo "claude-mods: skipped (claude CLI not found; install Claude Code, then re-run aiteamforge upgrade)"; return 1
    fi

    local desired_names desired_json
    desired_names="$(jq -r '.plugins[].name' "$manifest" 2>/dev/null)" || { echo "claude-mods: skipped (could not read ${manifest})"; return 1; }
    desired_json="$(jq -c '[.plugins[].name]' "$manifest" 2>/dev/null)" || { echo "claude-mods: skipped (could not read ${manifest})"; return 1; }

    local target="${CLAUDE_CONFIG_DIR}/settings.json" canon="" live='{}'
    mkdir -p "$CLAUDE_CONFIG_DIR" 2>/dev/null || { echo "claude-mods: skipped (cannot create ${CLAUDE_CONFIG_DIR})"; return 1; }
    canon="$(_xaca1227_canon_target "$target")" || { echo "claude-mods: skipped (cannot resolve ${target})"; return 1; }
    if [[ -f "$target" ]]; then
        live="$(jq -c '(.enabledPlugins // {})' "$target" 2>/dev/null)" || live=""
        if [[ -z "$live" ]] || ! printf '%s' "$live" | jq -e 'type == "object"' >/dev/null 2>&1; then
            echo "claude-mods: untouched (${target} is not valid settings JSON)"; return 3
        fi
    fi

    local rstate prior="[]" prior_removed="[]" prior_pending="[]" addonly=false rc=0
    rstate="$(_xaca1605_receipt_state)"
    if [[ "$rstate" == bad ]]; then
        addonly=true
        echo "claude-mods: WARNING receipt $(_xaca1605_receipt_path) is unreadable; add-only run (nothing retired, receipt left alone)" >&2
    else
        prior="$(_xaca1605_receipt_enabled "$canon")" || { addonly=true; prior="[]"; }
        prior_removed="$(_xaca1605_receipt_field "$canon" removed)" || prior_removed="[]"
        prior_pending="$(_xaca1605_receipt_field "$canon" pending)" || prior_pending="[]"
    fi

    # Plan: add = desired ids with an absent key that the user has not removed;
    # retire = recorded, no longer desired, still true; keep = recorded AND still
    # desired (survives in the receipt).
    # User removal (XACA-1605-022/027): `claude plugin uninstall` deletes the
    # enabledPlugins key, so "recorded as ours, key now absent" = the user
    # uninstalled it. That id moves to `removed` and is never re-added until the
    # key reappears (the user ran `claude plugin install` again), even across a
    # delist/relist of the mod (XACA-1605-032: `removed` is NOT pruned to the
    # current marketplace; only a reappearing key clears an id). Ids in
    # `pending` were written to the receipt but their install may never have run
    # (crash/failure) and are NOT user removals. A failed install is dropped from
    # `enabled` (see below), so it is simply re-added next time.
    local plan add_ids retire_ids new_enabled new_removed new_pending_changed
    plan="$(jq -n -c --argjson d "$desired_json" --argjson p "$prior" --argjson e "$live" \
        --argjson pr "$prior_removed" --argjson pp "$prior_pending" \
        --arg s "@${_XACA1605_MP_NAME}" '
        ($d | map(. + $s)) as $want
        | ($p | map(select(type == "string" and endswith($s)))) as $rec
        | ($rec | map(. as $i | select(($want | index($i)) != null and ($e | has($i) | not) and ($pp | index($i)) == null))) as $newrm
        | ((($pr + $newrm) | unique) | map(. as $i | select($e | has($i) | not))) as $removed
        | ($want | map(. as $i | select(($e | has($i) | not) and ($removed | index($i)) == null))) as $add
        | ($rec | map(select(. as $i | ($want | index($i)) == null))) as $gone
        | { add: $add,
            removed: $removed,
            retire: ($gone | map(. as $i | select($e[$i] == true))),
            enabled: ((($rec - $gone - $removed) + $add) | unique) }' 2>/dev/null)" \
        || { echo "claude-mods: skipped (could not compute the change plan)"; return 1; }
    add_ids="$(printf '%s' "$plan" | jq -r '.add[]')"
    retire_ids="$(printf '%s' "$plan" | jq -r '.retire[]')"
    new_enabled="$(printf '%s' "$plan" | jq -c '.enabled')"
    new_removed="$(printf '%s' "$plan" | jq -c '.removed')"
    new_pending_changed=false
    # Receipt content changed without any install/retire (a newly noticed
    # user removal, or a stale pending list): still has to be persisted.
    if [[ "$(printf '%s' "$new_removed" | jq -c 'sort')" != "$(printf '%s' "$prior_removed" | jq -c 'sort')" \
          || "$prior_pending" != "[]" ]]; then
        new_pending_changed=true
    fi
    $addonly && retire_ids=""

    local n_add=0 n_ret=0
    [[ -n "$add_ids" ]] && n_add="$(printf '%s\n' "$add_ids" | grep -c .)"
    [[ -n "$retire_ids" ]] && n_ret="$(printf '%s\n' "$retire_ids" | grep -c .)"

    _xaca1605_warn_interim_dirs "$desired_names"

    # XACA-1605-028: never silently repoint a registration that is not ours. Ours
    # = any */libexec/share/claude-mods spelling (opt, an older Cellar path) or
    # the path we would register anyway. Anything else is the user's own folder;
    # leave it (same rule as uninstall) unless AITEAMFORGE_MODS_REPOINT=1.
    local cur_reg=""
    cur_reg="$(jq -r --arg n "$_XACA1605_MP_NAME" '.extraKnownMarketplaces[$n].source.path // empty' "$target" 2>/dev/null)" || cur_reg=""
    if [[ -n "$cur_reg" && "$cur_reg" != "$mp_dir" && "${AITEAMFORGE_MODS_REPOINT:-}" != 1 ]]; then
        case "$cur_reg" in
            */libexec/share/claude-mods) : ;;
            *)
                echo "claude-mods: WARNING marketplace ${_XACA1605_MP_NAME} is registered at ${cur_reg}, not the shipped path ${mp_dir}; leaving it alone. Set AITEAMFORGE_MODS_REPOINT=1 and re-run aiteamforge upgrade to repoint it." >&2
                echo "claude-mods: skipped (${_XACA1605_MP_NAME} registered at a non-shipped path ${cur_reg}; nothing changed)"; return 1 ;;
        esac
    fi

    if $dry; then
        echo "${label} (would register ${_XACA1605_MP_NAME} at ${mp_dir}; add=${n_add} retire=${n_ret}; existing keys, including user-disabled ones, left as they are)"
        return 0
    fi

    # Marketplace registration: idempotent, repoints an older shipped spelling
    # (or anything, with AITEAMFORGE_MODS_REPOINT=1), keeps installed plugins.
    if ! _xaca1605_claude marketplace add "$mp_dir" --scope user; then
        echo "claude-mods: skipped (claude plugin marketplace add ${mp_dir} failed; nothing else changed)"; return 1
    fi

    if (( n_add == 0 && n_ret == 0 )); then
        # Nothing to enable or retire; still make sure the receipt exists (and
        # records any newly noticed user removal) so a later retirement works
        # (add-only/bad receipts are never written).
        if ! $addonly && { [[ "$rstate" == none ]] || $new_pending_changed; }; then
            _xaca1605_write_receipt "$canon" "$mp_dir" "$new_enabled" "$new_removed" || true
        fi
        echo "claude-mods: added=0 retired=0 (no-op; marketplace ${_XACA1605_MP_NAME} at ${mp_dir})"
        return 0
    fi

    # Receipt BEFORE settings (XACA-1227 ordering). A failed write aborts before
    # any plugin is touched; an unreadable receipt is never written (add-only).
    if ! $addonly; then
        if ! _xaca1605_write_receipt "$canon" "$mp_dir" "$new_enabled" "$new_removed" "$(printf '%s' "$plan" | jq -c '.add')"; then
            echo "claude-mods: skipped (could not record receipt $(_xaca1605_receipt_path); no plugin changed)"; return 1
        fi
    fi

    local id added=0 retired=0 failed="" ok_json="$new_enabled"
    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        if _xaca1605_claude install "$id" --scope user; then
            added=$((added + 1))
        else
            failed="${failed} ${id}"
            ok_json="$(printf '%s' "$ok_json" | jq -c --arg i "$id" 'map(select(. != $i))')"
            rc=1
        fi
    done <<< "$add_ids"
    while IFS= read -r id; do
        [[ -n "$id" ]] || continue
        if _xaca1605_claude uninstall "$id" --scope user; then
            retired=$((retired + 1))
        else
            failed="${failed} ${id}"
            rc=1
        fi
    done <<< "$retire_ids"

    # A failed install must not stay recorded as ours (it could then be retired
    # from under a later user choice, or later misread as a user removal), and
    # the pending list is cleared. Best effort.
    if ! $addonly; then
        _xaca1605_write_receipt "$canon" "$mp_dir" "$ok_json" "$new_removed" || true
    fi

    if (( rc != 0 )); then
        echo "claude-mods: added=${added} retired=${retired} FAILED:${failed} (non-fatal; re-run aiteamforge upgrade to retry)"
        return 1
    fi
    echo "claude-mods: added=${added} retired=${retired} (marketplace ${_XACA1605_MP_NAME} at ${mp_dir})"
    return 2
}

# Installer entry (called after install_settings_json). Never fails the install.
install_claude_mods() {
    log_info "Installing fleet mods marketplace (${_XACA1605_MP_NAME})..."
    local out="" rc=0
    out="$(_xaca1605_sync_mods)" || rc=$?
    case "$rc" in
        0|2) log_success "$out" ;;
        *)   log_warning "$out" ;;
    esac
    return 0
}

# Uninstall: remove the recorded mods and the marketplace (only when it still
# points at the shipped opt path), then the receipt entry. Prints one line.
# rc 0 done/nothing to do, 1 skipped.
_xaca1605_remove_mods() {
    if ! command -v jq >/dev/null 2>&1; then
        echo "claude-mods: not removed (jq not found)"; return 1
    fi
    if ! command -v claude >/dev/null 2>&1; then
        echo "claude-mods: not removed (claude CLI not found); remove by hand: claude plugin marketplace remove ${_XACA1605_MP_NAME}"; return 1
    fi
    local target="${CLAUDE_CONFIG_DIR}/settings.json" canon="" cur_path="" ids="" id
    [[ -f "$target" ]] || { echo "claude-mods: nothing to remove (no ${target})"; return 0; }
    canon="$(_xaca1227_canon_target "$target")" || { echo "claude-mods: not removed (cannot resolve ${target})"; return 1; }

    # Recorded ids first (cleans the plugin cache). Only values still true; a
    # user false is theirs and goes with the marketplace entry below anyway.
    if [[ "$(_xaca1605_receipt_state)" == ok ]]; then
        ids="$(jq -r --arg t "$canon" --slurpfile s "$target" \
            '(.targets[$t].enabled // [])[] as $i | select(($s[0].enabledPlugins // {})[$i] == true) | $i' \
            "$(_xaca1605_receipt_path)" 2>/dev/null)" || ids=""
        while IFS= read -r id; do
            [[ -n "$id" ]] || continue
            case "$id" in *"@${_XACA1605_MP_NAME}") _xaca1605_claude uninstall "$id" --scope user || true ;; esac
        done <<< "$ids"
    fi

    cur_path="$(jq -r --arg n "$_XACA1605_MP_NAME" '.extraKnownMarketplaces[$n].source.path // empty' "$target" 2>/dev/null)" || cur_path=""
    local removed_mp=false
    case "$cur_path" in
        */libexec/share/claude-mods)
            if _xaca1605_claude marketplace remove "$_XACA1605_MP_NAME"; then removed_mp=true; fi ;;
        "") : ;;
        *) echo "claude-mods: marketplace ${_XACA1605_MP_NAME} points at ${cur_path} (not the shipped path); left in place" >&2 ;;
    esac

    # Drop this target from the receipt (delete the file when empty). An
    # unreadable receipt is never touched.
    if [[ "$(_xaca1605_receipt_state)" == ok ]]; then
        local receipt tmp
        receipt="$(_xaca1605_receipt_path)"
        tmp="$(mktemp "${receipt}.XXXXXX" 2>/dev/null)" || tmp=""
        if [[ -n "$tmp" ]] && jq -c --arg t "$canon" 'del(.targets[$t])' "$receipt" > "$tmp" 2>/dev/null \
                && jq -e '.version == 1 and (.targets | type) == "object"' "$tmp" >/dev/null 2>&1; then
            if [[ "$(jq '.targets | length' "$tmp")" == "0" ]]; then
                rm -f "$tmp" "$receipt"
            else
                mv -f "$tmp" "$receipt"
            fi
        else
            [[ -n "$tmp" ]] && rm -f "$tmp"
        fi
    fi
    if $removed_mp; then
        echo "claude-mods: removed marketplace ${_XACA1605_MP_NAME} and recorded mods"
    else
        echo "claude-mods: recorded mods removed; marketplace entry not removed (absent or not the shipped path)"
    fi
    return 0
}

#------------------------------------------------------------------------------
# Main Installation Function
#------------------------------------------------------------------------------

install_claude_config() {
    local selected_teams=("$@")

    echo ""
    log_info "═══════════════════════════════════════════════════════"
    log_info "  Claude Code Configuration Installer"
    log_info "═══════════════════════════════════════════════════════"
    echo ""

    # Check prerequisites
    if ! check_claude_installed; then
        return 1
    fi

    # Create backup directory
    mkdir -p "$BACKUP_DIR"
    log_info "Backups will be saved to: $BACKUP_DIR"
    echo ""

    # Create .claude directory if it doesn't exist
    mkdir -p "$CLAUDE_CONFIG_DIR"

    # Install core components
    install_global_claude_md
    install_statusline
    install_agent_tracking
    install_tmux_conf
    install_hooks
    install_skills

    # NOTE (XACA-0285): per-team agent subdirs under ~/.claude/agents/<team>/ are
    # no longer installed.  Personas are deployed to each team's own repo
    # .claude/agents/ by kb-sync-personas below.  The selected_teams arg is
    # kept for call-site compatibility but no per-team file writes happen here.

    # Install settings.json (do this last so it can reference installed components)
    echo ""
    install_settings_json

    # XACA-1605: register the fleet mods marketplace + enable its mods. Fail-soft.
    echo ""
    install_claude_mods

    # Deploy personas to every team repo present on this machine (XACA-0285).
    # Must run after ~/dev-team/ clone is in place so agents-master/ and
    # personas-manifest.json are available to kb-sync-personas.
    echo ""
    invoke_persona_sync

    # Offer the L1 managed policy (explicit prompt, never silent; XACA-1599-006).
    echo ""
    invoke_managed_policy_offer

    # Final summary
    echo ""
    log_success "═══════════════════════════════════════════════════════"
    log_success "  Claude Code Configuration Complete!"
    log_success "═══════════════════════════════════════════════════════"
    echo ""
    log_info "Configuration installed to: $CLAUDE_CONFIG_DIR"
    log_info "Backups saved to: $BACKUP_DIR"
    echo ""
    log_info "Next steps:"
    log_info "  1. Review settings: cat ~/.claude/settings.json"
    log_info "  2. Test Claude Code: claude"
    log_info "  3. Check persona sync: kb-sync-personas check --all"
    echo ""

    return 0
}

# Usage/help text (XACA-0787-012). Printed by -h/--help and on an
# unrecognized flag. Kept in sync by hand with the flags actually parsed
# in the entry-point block at the bottom of this file.
usage() {
    cat <<'EOF'
Usage: install-claude-config.sh [OPTIONS] [TEAM...]

Installs and configures Claude Code CLI settings, CLAUDE.md files,
MCP servers, skills, hooks, and agent personas into CLAUDE_CONFIG_DIR
(defaults to ~/.claude; see the CLAUDE_CONFIG_DIR precedence notes near
the top of this file).

Options:
  -h, --help            Show this help message and exit. Does NOT install
                         anything.
  --restore TIMESTAMP   Restore a previous backup (format: YYYYMMDD-HHMMSS)
                         from AITEAMFORGE_DIR/.backups/claude-config-<TIMESTAMP>
                         instead of installing.

TEAM arguments are optional positional args accepted for call-site
compatibility (XACA-0285: personas are now deployed via kb-sync-personas
instead of per-team writes from this script, so TEAM args currently have
no effect).

With no options, runs the full installer against CLAUDE_CONFIG_DIR.
EOF
}

# Restore function for --restore flag
restore_claude_config() {
    local backup_date="$1"

    if [[ -z "$backup_date" ]]; then
        log_error "No backup date specified"
        log_info "Usage: install-claude-config.sh --restore YYYYMMDD-HHMMSS"
        return 1
    fi

    local backup_path="${AITEAMFORGE_DIR}/.backups/claude-config-${backup_date}"

    if [[ ! -d "$backup_path" ]]; then
        log_error "Backup not found: $backup_path"
        return 1
    fi

    log_info "Restoring Claude Code configuration from: $backup_path"

    # Restore backed up files
    find "$backup_path" -type f | while read -r backup_file; do
        local rel_path="${backup_file#$backup_path/}"
        local target="${CLAUDE_CONFIG_DIR}/${rel_path}"

        mkdir -p "$(dirname "$target")"
        cp "$backup_file" "$target"
        log_info "Restored: $rel_path"
    done

    log_success "Configuration restored from backup"
    return 0
}

# Wrapper to avoid name collision when sourced by setup wizard
_run_claude_config_installer() { install_claude_config "$@"; }

# If script is run directly (not sourced), parse flags and execute.
#
# XACA-0787-012: this used to be a bare `install_claude_config "$@"` fallback
# for anything that wasn't --restore — including -h/--help and any typo'd or
# future flag. That meant an unrecognized flag fell straight through to a
# FULL install (settings.json, hooks, skills, invoke_persona_sync, the
# works) against CLAUDE_CONFIG_DIR/HOME instead of failing loudly. An
# installer that fails OPEN on bad input is a trap for every future caller,
# test or human. Now: -h/--help prints usage and exits 0 without installing;
# an unrecognized `-`-prefixed flag prints an error and exits 1 without
# installing; anything else is treated as a positional TEAM arg (kept for
# call-site compatibility, see usage()) and passed through via "$@" — NOT
# collected into a bash array first, because an empty array reference under
# `set -u` throws "unbound variable" on bash < 4.4 (macOS ships 3.2 as
# /bin/bash), and the normal production call site (aiteamforge-setup.sh)
# passes zero args. See knowledge: verify under /bin/bash 3.2, not PATH
# bash 5.x.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            --restore)
                restore_claude_config "${2:-}"
                exit $?
                ;;
            --)
                shift
                break
                ;;
            -*)
                log_error "Unrecognized option: $1"
                usage >&2
                exit 1
                ;;
            *)
                # First non-flag token: stop parsing, pass it and everything
                # after it through unchanged (positional TEAM args).
                break
                ;;
        esac
    done
    install_claude_config "$@"
fi
