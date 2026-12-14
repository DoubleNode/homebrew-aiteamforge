#!/bin/bash
# test-xaca-1774-legacy-plugins-keep-installed.sh  (XACA-1774-006)
#
# XACA-1227 (tap 0.21.16) removed the 5 template-era enabledPlugins keys whenever
# they were JSON true. Four of them (@claude-plugins-official) are INSTALLED and
# working on every fleet box, so the upgrade silently disabled them. XACA-1774
# keeps a legacy key whose plugin RESOLVES here (installed at any scope AND its
# marketplace is known) and removes only unresolvable ones. An unreadable plugin
# registry fails closed: nothing removed, no receipt, no backup (rc 3).
#
#   U   _xaca1774_legacy_plugin_resolvable unit rows (rc 0 / 1 / 3)
#   K1  v2 registry, 4 official ids installed (user scope) -> 4 kept, 1 removed
#   K2  v1-shape registry -> same as K1
#   K3  id installed ONLY at project scope -> kept
#   K4  installed but marketplace unknown -> removed
#   K5  no plugins/ dir -> all 5 removed (XACA-1227 parity)
#   K6  unreadable registry (garbage / .plugins array / marketplaces garbage)
#       -> rc 3, file byte-identical, no receipt, no backup; rerun after the
#       registry is fixed migrates
#   K7  all 4 installed + kanban-integration absent -> removed=0, receipt, file
#       byte-identical
#   K8  dry-run (helper + upgrade DRY_RUN): split reported, nothing written
#   K9  the REAL update_claude_settings (extracted) on the K1 seed -> 4 kept
#   K10 CONTROL: K1/K9 against the PRISTINE (pre-1774) installer -> the 4 keys
#       ARE removed there, so this suite discriminates. Skipped LOUDLY (never a
#       silent pass) when tap history is unavailable.
#   K11 jq ERROR during the per-id lookup (plugin or marketplace) on a READABLE
#       registry -> rc 3, fail closed (XACA-1774-014). A jq shim exits 5 only
#       on the lookup call. K11c CONTROL: the same row against an in-suite
#       mutant whose lookup maps rc>1 to 1 (fail open) MUST remove the keys.
#
# Mutation seams (unset in CI):
#   XACA1774_INSTALLER=<path>  run against a mutated install-claude-config.sh
#   XACA1774_UPGRADE=<path>    run against a mutated aiteamforge-upgrade.sh
#
# Sandboxed: HOME, AITEAMFORGE_DIR, CLAUDE_CONFIG_DIR, TEMPLATE_DIR, TMPDIR all
# live under TEST_TMP_DIR. Never touches the real $HOME or ~/.claude.
# Bash 3.2 compatible.

# shellcheck disable=SC2034  # variables are read by sourced/extracted functions
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALLER="${XACA1774_INSTALLER:-$TAP_ROOT/libexec/installers/install-claude-config.sh}"
UPGRADE_SH="${XACA1774_UPGRADE:-$TAP_ROOT/libexec/commands/aiteamforge-upgrade.sh}"
CANON_TEMPLATE="$TAP_ROOT/../scripts/templates/tap/settings.json.template"

unset GIT_DIR GIT_WORK_TREE TMUX
export GIT_CONFIG_GLOBAL=/dev/null

for _need in "$INSTALLER" "$UPGRADE_SH"; do
    [ -f "$_need" ] || { echo "FATAL: required file not found: $_need" >&2; exit 1; }
done
command -v jq >/dev/null 2>&1 || { echo "FATAL: jq required" >&2; exit 1; }

if ! type -t test_start >/dev/null 2>&1; then
    _PASS_COUNT=0
    _FAIL_COUNT=0
    _SKIP_COUNT=0
    _CURRENT_TEST=""
    test_start() { _CURRENT_TEST="$1"; echo "  >> $1"; }
    test_pass()  { _PASS_COUNT=$((_PASS_COUNT + 1)); echo "     PASS: $_CURRENT_TEST"; }
    test_fail()  { _FAIL_COUNT=$((_FAIL_COUNT + 1)); echo "     FAIL: $_CURRENT_TEST - $1" >&2; }
fi
: "${_SKIP_COUNT:=0}"
test_skip_loud() { _SKIP_COUNT=$((_SKIP_COUNT + 1)); echo "     SKIPPED (LOUD): $_CURRENT_TEST - $1"; }

if [ -z "${TEST_TMP_DIR:-}" ] || [ ! -d "${TEST_TMP_DIR:-}" ]; then
    TEST_TMP_DIR="$(mktemp -d -t xaca1774-keep.XXXXXX)"
    _OWN_TMP=true
else
    _OWN_TMP=false
fi
cleanup() {
    if [ "${_OWN_TMP:-false}" = true ] && [ -n "${TEST_TMP_DIR:-}" ] && [ -d "${TEST_TMP_DIR:-}" ]; then
        find "$TEST_TMP_DIR" -depth -delete 2>/dev/null || true
    fi
}
trap cleanup EXIT

_REAL_HOME="${HOME:-}"
export TMPDIR="$TEST_TMP_DIR/tmp"
mkdir -p "$TMPDIR"
export USER="${USER:-xaca1774}"

OFFICIAL_IDS='["frontend-design@claude-plugins-official","atlassian@claude-plugins-official","firebase@claude-plugins-official","swift-lsp@claude-plugins-official"]'
LOCAL_ID="kanban-integration@local"
LEGACY_IDS='["frontend-design@claude-plugins-official","atlassian@claude-plugins-official","firebase@claude-plugins-official","swift-lsp@claude-plugins-official","kanban-integration@local"]'

# ---- fixtures ---------------------------------------------------------------
GOOD_TMPL_DIR="$TEST_TMP_DIR/tmpl-good"
mkdir -p "$GOOD_TMPL_DIR/claude"
if [ -f "$CANON_TEMPLATE" ]; then
    cp "$CANON_TEMPLATE" "$GOOD_TMPL_DIR/claude/settings.json.template"
elif [ -f "$TAP_ROOT/share/templates/claude/settings.json.template" ]; then
    jq 'del(.enabledPlugins)' "$TAP_ROOT/share/templates/claude/settings.json.template" \
        > "$GOOD_TMPL_DIR/claude/settings.json.template" || { echo "FATAL: cannot derive template" >&2; exit 1; }
else
    echo "FATAL: no settings.json.template fixture source found" >&2
    exit 1
fi

UT_LIBEXEC="$TEST_TMP_DIR/ut-libexec"
mkdir -p "$UT_LIBEXEC/installers"
cp "$INSTALLER" "$UT_LIBEXEC/installers/install-claude-config.sh"

_extract_fn() {
    awk -v fn="$2" '
      $0 ~ ("^" fn "\\(\\) \\{") { capture=1 }
      capture { print }
      capture && /^}$/ { exit }
    ' "$1"
}
UPD_FN_SRC="$TEST_TMP_DIR/update_claude_settings.extracted.sh"
_extract_fn "$UPGRADE_SH" update_claude_settings > "$UPD_FN_SRC"
[ -s "$UPD_FN_SRC" ] || { echo "FATAL: could not extract update_claude_settings" >&2; exit 1; }

SEED_ALL='{
  "model": "opus",
  "permissions": {"allow": ["Bash(user-added:*)"]},
  "enabledPlugins": {
    "frontend-design@claude-plugins-official": true,
    "atlassian@claude-plugins-official": true,
    "firebase@claude-plugins-official": true,
    "swift-lsp@claude-plugins-official": true,
    "kanban-integration@local": true,
    "my-plugin@my-market": true
  }
}'

_sb_n=0
new_sandbox() {
    _sb_n=$((_sb_n + 1))
    SB="$TEST_TMP_DIR/sb$_sb_n"
    mkdir -p "$SB/home/.claude" "$SB/aiteamforge" "$SB/fw/share/templates/claude"
    cp "$GOOD_TMPL_DIR/claude/settings.json.template" "$SB/fw/share/templates/claude/settings.json.template"
    [ -n "${1:-}" ] && printf '%s\n' "$1" > "$SB/home/.claude/settings.json"
    return 0
}
settings() { printf '%s' "$SB/home/.claude/settings.json"; }
receipt()  { printf '%s' "$SB/aiteamforge/.xaca1227-legacy-plugins.receipt"; }
pdir()     { printf '%s' "$SB/home/.claude/plugins"; }
canon_path() { printf '%s/%s' "$(cd "$(dirname "$1")" && pwd -P)" "$(basename "$1")"; }
count_backups() { find "$SB/aiteamforge/.backups" -type d -name 'xaca1227-legacy-plugins-*' 2>/dev/null | wc -l | tr -d '[:space:]'; }
official_true_count() {
    jq -r --argjson ids "$OFFICIAL_IDS" '(.enabledPlugins // {}) as $e | [$ids[] | select($e[.] == true)] | length' "$1"
}
local_present() { jq -r --arg k "$LOCAL_ID" '(.enabledPlugins // {}) | has($k)' "$1"; }
receipt_kept() { jq -c --arg c "$(canon_path "$(settings)")" '.targets[$c].kept_installed // null' "$(receipt)" 2>/dev/null; }
receipt_removed() { jq -c --arg c "$(canon_path "$(settings)")" '.targets[$c].removed // null' "$(receipt)" 2>/dev/null; }

# seed_registry <installed-shape: v2|v1|v2-project|v2-empty|garbage|array|none>
#               <markets: known|unknown|garbage|none>
seed_registry() {
    local shape="$1" mk="$2" p
    p="$(pdir)"
    mkdir -p "$p"
    case "$shape" in
        v2) jq -n --argjson ids "$OFFICIAL_IDS" '{version:2, plugins:(reduce $ids[] as $k ({};
                .[$k] = [{scope:"user", installPath:"/x", version:"1.0.0"}]))}' > "$p/installed_plugins.json" ;;
        v2-project) jq -n --argjson ids "$OFFICIAL_IDS" '{version:2, plugins:(reduce $ids[] as $k ({};
                .[$k] = [{scope:"project", projectPath:"/some/repo", installPath:"/x"}]))}' > "$p/installed_plugins.json" ;;
        v2-empty) jq -n --argjson ids "$OFFICIAL_IDS" '{version:2, plugins:(reduce $ids[] as $k ({}; .[$k] = []))}' \
                > "$p/installed_plugins.json" ;;
        v1) jq -n --argjson ids "$OFFICIAL_IDS" '{plugins:(reduce $ids[] as $k ({};
                .[$k] = {version:"1.0.0", installPath:"/x"}))}' > "$p/installed_plugins.json" ;;
        garbage) printf '{"version":2, "plugins": {not json\n' > "$p/installed_plugins.json" ;;
        array) printf '{"version":2,"plugins":[]}\n' > "$p/installed_plugins.json" ;;
        none) : ;;
    esac
    case "$mk" in
        known) printf '{"claude-plugins-official":{"source":{"source":"github","repo":"x/y"}}}\n' > "$p/known_marketplaces.json" ;;
        unknown) printf '{"some-other-market":{"source":{}}}\n' > "$p/known_marketplaces.json" ;;
        garbage) printf 'nope{\n' > "$p/known_marketplaces.json" ;;
        none) : ;;
    esac
}

# run_helper [args]: output -> $OUT, rc -> $RC
run_helper() {
    local libexec="${HELPER_LIBEXEC:-$UT_LIBEXEC}"
    OUT="$(
        export HOME="$SB/home" AITEAMFORGE_DIR="$SB/aiteamforge" \
               CLAUDE_CONFIG_DIR="$SB/home/.claude" TEMPLATE_DIR="$GOOD_TMPL_DIR"
        # K11: HELPER_PATH_PREFIX puts a fault-injecting jq shim first on PATH
        if [ -n "${HELPER_PATH_PREFIX:-}" ]; then export PATH="$HELPER_PATH_PREFIX:$PATH"; fi
        # shellcheck source=/dev/null
        source "$libexec/installers/install-claude-config.sh" >/dev/null 2>&1
        set +e
        _xaca1227_remove_legacy_template_plugins "$@"
        echo "::rc=$?"
    )"
    RC="${OUT##*::rc=}"
    OUT="${OUT%::rc=*}"
}

# resolvable <id>: rc of _xaca1774_legacy_plugin_resolvable -> $RRC
resolvable() {
    RRC="$(
        export HOME="$SB/home" AITEAMFORGE_DIR="$SB/aiteamforge" CLAUDE_CONFIG_DIR="$SB/home/.claude"
        # shellcheck source=/dev/null
        source "$UT_LIBEXEC/installers/install-claude-config.sh" >/dev/null 2>&1
        set +e
        _xaca1774_legacy_plugin_resolvable "$1"
        echo "$?"
    )"
}

run_upgrade() {
    local libexec="${1:-$UT_LIBEXEC}" dry="${2:-false}"
    if [ "$SB/home/.claude" = "$_REAL_HOME/.claude" ]; then echo "FATAL: sandbox escaped" >&2; exit 99; fi
    UOUT="$(
        export HOME="$SB/home" AITEAMFORGE_DIR="$SB/aiteamforge" \
               CLAUDE_CONFIG_DIR="$SB/home/.claude"
        LIBEXEC_DIR="$libexec"
        FRAMEWORK_DIR="$SB/fw"
        WORKING_DIR="$SB/aiteamforge"
        DRY_RUN="$dry"
        print_section() { :; }
        print_info() { :; }
        print_success() { echo "OK: $*"; }
        print_warning() { echo "WARN: $*"; }
        # shellcheck source=/dev/null
        source "$UPD_FN_SRC"
        update_claude_settings
    ) 2>&1)"
}

# ===========================================================================
# U - helper unit rows
# ===========================================================================
# u_row <label> <installed-shape> <markets> <id> <want-rc>
u_row() {
    test_start "U: $1"
    new_sandbox "$SEED_ALL"
    seed_registry "$2" "$3"
    resolvable "$4"
    if [ "$RRC" = "$5" ]; then test_pass; else test_fail "rc=$RRC (want $5)"; fi
}
if ! grep -q '^_xaca1774_legacy_plugin_resolvable() {' "$UT_LIBEXEC/installers/install-claude-config.sh"; then
    test_start "U: _xaca1774_legacy_plugin_resolvable is defined"
    test_fail "helper not defined in the installer under test"
else
    u_row "v2 user-scope installed + marketplace known -> 0"   v2 known   "atlassian@claude-plugins-official" 0
    u_row "v1-shape installed + marketplace known -> 0"        v1 known   "firebase@claude-plugins-official" 0
    u_row "project-scope-only installed -> 0 (any scope counts)" v2-project known "swift-lsp@claude-plugins-official" 0
    u_row "empty install array -> 1"                           v2-empty known "swift-lsp@claude-plugins-official" 1
    u_row "installed, marketplace unknown -> 1"                v2 unknown "atlassian@claude-plugins-official" 1
    u_row "id not installed (kanban-integration@local) -> 1"   v2 known   "$LOCAL_ID" 1
    u_row "no registry files -> 1"                             none none  "atlassian@claude-plugins-official" 1
    u_row "installed file present, marketplaces absent -> 1"   v2 none    "atlassian@claude-plugins-official" 1
    u_row "garbage installed_plugins.json -> 3"                garbage known "atlassian@claude-plugins-official" 3
    u_row ".plugins is an array -> 3"                          array known "atlassian@claude-plugins-official" 3
    u_row "garbage known_marketplaces.json -> 3"               v2 garbage "atlassian@claude-plugins-official" 3
    u_row "garbage marketplaces even with installed absent -> 3" none garbage "atlassian@claude-plugins-official" 3
    u_row "id without @marketplace -> 1"                       v2 known   "frontend-design" 1
fi

# ===========================================================================
# K1/K2/K3 - installed legacy ids are kept; only the unresolvable one goes
# ===========================================================================
# k_keep_row <label> <installed-shape>
k_keep_row() {
    test_start "$1"
    new_sandbox "$SEED_ALL"
    seed_registry "$2" known
    BEFORE_REST="$(jq -S -c 'del(.enabledPlugins)' "$(settings)")"
    run_helper
    S="$(settings)"
    if [ "$RC" != "2" ]; then
        test_fail "rc=$RC (want 2); out: $OUT"
    elif [ "$(official_true_count "$S")" != "4" ]; then
        test_fail "installed official keys were removed: $(jq -c .enabledPlugins "$S"); out: $OUT"
    elif [ "$(local_present "$S")" != "false" ]; then
        test_fail "$LOCAL_ID (unresolvable) was NOT removed: $(jq -c .enabledPlugins "$S")"
    elif [ "$(jq -r '.enabledPlugins["my-plugin@my-market"]' "$S")" != "true" ]; then
        test_fail "unrelated user plugin lost"
    elif [ "$BEFORE_REST" != "$(jq -S -c 'del(.enabledPlugins)' "$S")" ]; then
        test_fail "other top-level keys changed"
    elif [[ "$OUT" != *"removed=1 "* ]] || [[ "$OUT" != *"keys=$LOCAL_ID"* ]] || [[ "$OUT" != *"kept=5"* ]]; then
        test_fail "report line wrong: $OUT"
    elif [[ "$OUT" != *"kept-installed=frontend-design@claude-plugins-official,atlassian@claude-plugins-official,firebase@claude-plugins-official,swift-lsp@claude-plugins-official"* ]]; then
        test_fail "report lacks kept-installed list: $OUT"
    elif [ "$(receipt_removed)" != "[\"$LOCAL_ID\"]" ]; then
        test_fail "receipt removed != [$LOCAL_ID]: $(receipt_removed)"
    elif [ "$(receipt_kept)" != "$(jq -c . <<<"$OFFICIAL_IDS")" ]; then
        test_fail "receipt kept_installed wrong: $(receipt_kept)"
    elif [ "$(count_backups)" != "1" ]; then
        test_fail "expected exactly 1 verified backup, got $(count_backups)"
    else
        test_pass
    fi
}
k_keep_row "K1: v2 registry, 4 official ids installed (user scope) -> 4 kept, kanban-integration@local removed, rc 2" v2
k_keep_row "K2: v1-shape registry -> same as K1" v1
k_keep_row "K3: ids installed ONLY at project scope -> kept" v2-project

# ===========================================================================
# K4/K5 - unresolvable ids are still removed (XACA-1227 behaviour preserved)
# ===========================================================================
test_start "K4: installed but marketplace unknown -> all 5 removed"
new_sandbox "$SEED_ALL"
seed_registry v2 unknown
run_helper
S="$(settings)"
if [ "$RC" != "2" ] || [ "$(official_true_count "$S")" != "0" ] || [ "$(local_present "$S")" != "false" ]; then
    test_fail "rc=$RC enabledPlugins=$(jq -c .enabledPlugins "$S"); out: $OUT"
elif [[ "$OUT" != *"removed=5"* ]] || [[ "$OUT" == *"kept-installed="* ]]; then
    test_fail "report wrong: $OUT"
else
    test_pass
fi

test_start "K5: no plugins/ dir -> all 5 removed (XACA-1227 parity), receipt kept_installed=[]"
new_sandbox "$SEED_ALL"
run_helper
S="$(settings)"
if [ "$RC" != "2" ] || [ "$(official_true_count "$S")" != "0" ] || [ "$(local_present "$S")" != "false" ]; then
    test_fail "rc=$RC enabledPlugins=$(jq -c .enabledPlugins "$S"); out: $OUT"
elif [[ "$OUT" != *"removed=5"* ]] || [[ "$OUT" == *"kept-installed="* ]]; then
    test_fail "report wrong: $OUT"
elif [ "$(receipt_kept)" != "[]" ]; then
    test_fail "receipt kept_installed != []: $(receipt_kept)"
else
    test_pass
fi

# ===========================================================================
# K6 - unreadable registry fails closed; a rerun after the fix migrates
# ===========================================================================
# k6_row <label> <installed-shape> <markets>
k6_row() {
    test_start "$1"
    new_sandbox "$SEED_ALL"
    seed_registry "$2" "$3"
    local before
    before="$(cksum < "$(settings)")"
    run_helper
    if [ "$RC" != "3" ]; then
        test_fail "rc=$RC (want 3); out: $OUT"
    elif [ "$before" != "$(cksum < "$(settings)")" ]; then
        test_fail "settings.json changed: $(jq -c .enabledPlugins "$(settings)")"
    elif [ -e "$(receipt)" ]; then
        test_fail "receipt written although the registry is unreadable"
    elif [ "$(count_backups)" != "0" ]; then
        test_fail "backup created although nothing was migrated"
    elif [[ "$OUT" != *"legacy-plugins: untouched (plugin registry"* ]]; then
        test_fail "report wrong: $OUT"
    elif [ -n "$(find "$SB/home/.claude" -name 'settings.json.*' 2>/dev/null)" ]; then
        test_fail "temp file left beside the target"
    else
        test_pass
    fi
}
k6_row "K6a: garbage installed_plugins.json -> rc 3, untouched, no receipt, no backup" garbage known
k6_row "K6b: installed_plugins.json .plugins is an array -> rc 3, untouched" array known
k6_row "K6c: garbage known_marketplaces.json -> rc 3, untouched" v2 garbage

test_start "K6d: after the registry is fixed, a rerun migrates (4 kept, 1 removed)"
seed_registry v2 known   # same sandbox as K6c: repair the marketplaces file
run_helper
S="$(settings)"
if [ "$RC" = "2" ] && [ "$(official_true_count "$S")" = "4" ] && [ "$(local_present "$S")" = "false" ] && [ -f "$(receipt)" ]; then
    test_pass
else
    test_fail "rc=$RC enabledPlugins=$(jq -c .enabledPlugins "$S"); out: $OUT"
fi

# ===========================================================================
# K7 - all legacy keys installed, nothing to remove -> receipt, byte-identical
# ===========================================================================
test_start "K7: all 4 installed and kanban-integration absent -> removed=0, receipt recorded, file byte-identical"
new_sandbox "$(jq --arg k "$LOCAL_ID" 'del(.enabledPlugins[$k])' <<<"$SEED_ALL")"
seed_registry v2 known
before="$(cksum < "$(settings)")"
run_helper
if [ "$RC" != "0" ]; then
    test_fail "rc=$RC (want 0); out: $OUT"
elif [ "$before" != "$(cksum < "$(settings)")" ]; then
    test_fail "file changed"
elif [ ! -f "$(receipt)" ] || [ "$(receipt_removed)" != "[]" ] || [ "$(receipt_kept)" != "$(jq -c . <<<"$OFFICIAL_IDS")" ]; then
    test_fail "receipt wrong: removed=$(receipt_removed) kept=$(receipt_kept)"
elif [[ "$OUT" != *"removed=0 kept=5 kept-installed="* ]] || [[ "$OUT" != *"installed here; kept; receipt recorded"* ]]; then
    test_fail "report wrong: $OUT"
elif [ "$(count_backups)" != "0" ]; then
    test_fail "backup created though nothing was removed"
else
    test_pass
fi

test_start "K7b: receipt-covered file is never revisited (prevent-only: no restore)"
# K7's receipt covers the file; the user now removes atlassian by hand. A rerun must not re-add it.
jq 'del(.enabledPlugins["atlassian@claude-plugins-official"])' "$(settings)" > "$(settings).t" && mv "$(settings).t" "$(settings)"
before="$(cksum < "$(settings)")"
run_helper
if [ "$RC" = "0" ] && [[ "$OUT" == *"already migrated"* ]] && [ "$before" = "$(cksum < "$(settings)")" ]; then
    test_pass
else
    test_fail "rc=$RC out=$OUT"
fi

# ===========================================================================
# K8 - dry-run reports the split and writes nothing
# ===========================================================================
test_start "K8a: helper --dry-run reports 'would remove 1' + kept-installed; no write/receipt/backup"
new_sandbox "$SEED_ALL"
seed_registry v2 known
before="$(cksum < "$(settings)")"
run_helper --dry-run
if [ "$RC" != "0" ]; then
    test_fail "rc=$RC; out: $OUT"
elif [[ "$OUT" != *"would remove 1: $LOCAL_ID"* ]] || [[ "$OUT" != *"kept-installed=frontend-design@claude-plugins-official"* ]]; then
    test_fail "report wrong: $OUT"
elif [ "$before" != "$(cksum < "$(settings)")" ] || [ -e "$(receipt)" ] || [ "$(count_backups)" != "0" ]; then
    test_fail "dry-run wrote something"
elif [ -n "$(find "$SB/home/.claude" -name 'settings.json.*' 2>/dev/null)" ]; then
    test_fail "dry-run left a temp file beside the target"
else
    test_pass
fi

test_start "K8b: upgrade DRY_RUN=true reports the split; no write/receipt/backup"
new_sandbox "$SEED_ALL"
seed_registry v2 known
before="$(cksum < "$(settings)")"
run_upgrade "$UT_LIBEXEC" true
if [[ "$UOUT" != *"legacy-plugins: dry-run (would remove 1: $LOCAL_ID"* ]] || [[ "$UOUT" != *"kept-installed="* ]]; then
    test_fail "report wrong: $UOUT"
elif [ "$before" != "$(cksum < "$(settings)")" ] || [ -e "$(receipt)" ] || [ "$(count_backups)" != "0" ]; then
    test_fail "upgrade dry-run wrote something"
else
    test_pass
fi

test_start "K8c: helper --dry-run with an unreadable registry -> rc 3 (not a misleading split)"
new_sandbox "$SEED_ALL"
seed_registry garbage known
run_helper --dry-run
if [ "$RC" = "3" ] && [[ "$OUT" == *"untouched (plugin registry"* ]] && [ ! -e "$(receipt)" ]; then test_pass
else test_fail "rc=$RC out=$OUT"; fi

# ===========================================================================
# K9 - the REAL update_claude_settings path
# ===========================================================================
test_start "K9: upgrade (real update_claude_settings) on the K1 seed keeps the 4 installed keys"
new_sandbox "$SEED_ALL"
seed_registry v2 known
run_upgrade
S="$(settings)"
if [ "$(official_true_count "$S")" != "4" ]; then
    test_fail "installed keys removed by the upgrade: $(jq -c .enabledPlugins "$S"); out: $UOUT"
elif [ "$(local_present "$S")" != "false" ]; then
    test_fail "$LOCAL_ID not removed by the upgrade"
elif [[ "$UOUT" != *"OK: legacy-plugins: removed=1 "* ]] || [[ "$UOUT" != *"kept-installed="* ]]; then
    test_fail "upgrade report line wrong: $UOUT"
else
    test_pass
fi

test_start "K9b: upgrade with an unreadable registry warns (rc 3 arm) and leaves enabledPlugins unchanged"
# (Only enabledPlugins is compared: other upgrade steps -- settings-keys,
#  settings-hooks -- legitimately write the same file in this run.)
new_sandbox "$SEED_ALL"
seed_registry array known
before="$(jq -S -c .enabledPlugins "$(settings)")"
run_upgrade
if [[ "$UOUT" == *"WARN: legacy-plugins: untouched (plugin registry"* ]] && [ "$before" = "$(jq -S -c .enabledPlugins "$(settings)")" ] && [ ! -e "$(receipt)" ]; then
    test_pass
else
    test_fail "out: $UOUT"
fi

# ===========================================================================
# K11 - jq ERROR on the per-id lookup fails closed (XACA-1774-014)
# ===========================================================================
# The registry files are valid, so the type pre-checks pass; only the lookup
# call (identified by its `--arg <name>`) errors. The shim records each firing
# so a row can't pass because the shim never ran.
REAL_JQ="$(command -v jq)"
make_jq_shim() {  # <dir> <arg-name-to-fail-on: id|m>
    mkdir -p "$1"
    cat > "$1/jq" <<SHIM
#!/bin/bash
prev=""
for a in "\$@"; do
    if [ "\$prev" = "--arg" ] && [ "\$a" = "$2" ]; then
        echo fired >> "$1/fired"
        echo "jq: error (injected by XACA-1774 K11)" >&2
        exit 5
    fi
    prev="\$a"
done
exec "$REAL_JQ" "\$@"
SHIM
    chmod +x "$1/jq"
}
SHIM_ID="$TEST_TMP_DIR/jqshim-id"
SHIM_M="$TEST_TMP_DIR/jqshim-m"
make_jq_shim "$SHIM_ID" id
make_jq_shim "$SHIM_M" m

# k11_row <label> <shim-dir>
k11_row() {
    test_start "$1"
    new_sandbox "$SEED_ALL"
    seed_registry v2 known
    : > "$2/fired"
    local before
    before="$(cksum < "$(settings)")"
    HELPER_PATH_PREFIX="$2" run_helper
    if [ ! -s "$2/fired" ]; then
        test_fail "jq shim never fired: the row is vacuous; out: $OUT"
    elif [ "$RC" != "3" ]; then
        test_fail "rc=$RC (want 3: a jq error must fail closed); out: $OUT"
    elif [ "$before" != "$(cksum < "$(settings)")" ]; then
        test_fail "settings.json changed: $(jq -c .enabledPlugins "$(settings)")"
    elif [ -e "$(receipt)" ]; then
        test_fail "receipt written although the lookup errored"
    elif [ "$(count_backups)" != "0" ]; then
        test_fail "backup created although nothing was migrated"
    elif [[ "$OUT" != *"legacy-plugins: untouched (plugin registry"* ]]; then
        test_fail "report wrong: $OUT"
    else
        test_pass
    fi
}
k11_row "K11a: jq errors on the installed-plugin lookup -> rc 3, untouched, no receipt, no backup" "$SHIM_ID"
k11_row "K11b: jq errors on the marketplace lookup -> rc 3, untouched, no receipt, no backup" "$SHIM_M"

test_start "K11c CONTROL: a fail-open lookup (rc>1 -> 1) REMOVES the installed keys under the K11a shim - proves K11 discriminates"
MUT="$TEST_TMP_DIR/failopen-libexec"
mkdir -p "$MUT/installers"
# shellcheck disable=SC2016  # literal $rc: this rewrites source text
sed 's/case "\$rc" in 0) ;; 1) return 1 ;; \*) return 3 ;; esac/case "$rc" in 0) ;; *) return 1 ;; esac/' \
    "$UT_LIBEXEC/installers/install-claude-config.sh" > "$MUT/installers/install-claude-config.sh"
# shellcheck disable=SC2016  # literal $rc in the grep pattern
N_MUT="$(grep -c 'case "\$rc" in 0) ;; \*) return 1 ;; esac' "$MUT/installers/install-claude-config.sh")"
if [ "$N_MUT" != "2" ]; then
    test_fail "fail-open mutant did not apply to both lookups (applied $N_MUT/2): K11 control NOT exercised"
else
    new_sandbox "$SEED_ALL"
    seed_registry v2 known
    : > "$SHIM_ID/fired"
    HELPER_PATH_PREFIX="$SHIM_ID" HELPER_LIBEXEC="$MUT" run_helper
    N="$(official_true_count "$(settings)")"
    if [ -s "$SHIM_ID/fired" ] && [ "$RC" = "2" ] && [ "$N" = "0" ]; then
        echo "     CONTROL OK: fail-open lookup removed all 4 installed keys (K11a would be RED there)"
        test_pass
    else
        test_fail "fail-open mutant did not strip keys (rc=$RC, official true=$N, fired=$(wc -l < "$SHIM_ID/fired" | tr -d ' ')): K11a may be vacuous. out: $OUT"
    fi
fi

# ===========================================================================
# K10 - NEGATIVE CONTROL against the pristine (pre-XACA-1774) installer
# ===========================================================================
pristine_blob() {  # <relpath> <marker-that-must-be-absent> -> stdout / rc 1
    local rel="$1" marker="$2" sha
    command -v git >/dev/null 2>&1 || return 1
    for sha in $(git -C "$TAP_ROOT" rev-list -n 60 HEAD -- "$rel" 2>/dev/null); do
        if git -C "$TAP_ROOT" show "$sha:$rel" 2>/dev/null | grep -q _xaca1227_remove_legacy_template_plugins \
           && ! git -C "$TAP_ROOT" show "$sha:$rel" 2>/dev/null | grep -q "$marker"; then
            git -C "$TAP_ROOT" show "$sha:$rel" 2>/dev/null
            return 0
        fi
    done
    return 1
}
CTRL="$TEST_TMP_DIR/pristine"
mkdir -p "$CTRL/installers"
CTRL_OK=true
pristine_blob libexec/installers/install-claude-config.sh _xaca1774_legacy_plugin_resolvable \
    > "$CTRL/installers/install-claude-config.sh" && [ -s "$CTRL/installers/install-claude-config.sh" ] || CTRL_OK=false

test_start "K10a CONTROL: K1's assertion FAILS on the pristine installer (installed keys REMOVED) - proves the suite discriminates"
if [ "$CTRL_OK" != true ]; then
    test_skip_loud "pristine pre-1774 installer not obtainable from tap git history; control NOT exercised"
else
    new_sandbox "$SEED_ALL"
    seed_registry v2 known
    HELPER_LIBEXEC="$CTRL" run_helper
    N="$(official_true_count "$(settings)")"
    if [ "$RC" = "2" ] && [ "$N" = "0" ]; then
        echo "     CONTROL OK: pristine installer removed all 4 installed keys (K1 would be RED there)"
        test_pass
    else
        test_fail "pristine installer did not strip installed keys (rc=$RC, official true=$N): K1 may be vacuous. out: $OUT"
    fi
fi

test_start "K10b CONTROL: K9's assertion FAILS through the real upgrade path on the pristine installer"
if [ "$CTRL_OK" != true ]; then
    test_skip_loud "pristine pre-1774 installer not obtainable; control NOT exercised"
else
    new_sandbox "$SEED_ALL"
    seed_registry v2 known
    run_upgrade "$CTRL"
    N="$(official_true_count "$(settings)")"
    if [ "$N" = "0" ] && [[ "$UOUT" == *"legacy-plugins: removed=5"* ]]; then
        echo "     CONTROL OK: pristine upgrade path stripped $((4 - N))/4 installed keys"
        test_pass
    else
        test_fail "pristine upgrade did not strip installed keys (official true=$N): K9 may be vacuous. out: $UOUT"
    fi
fi

# ===========================================================================
# S1 - wiring: the resolver is defined once and called by the removal function
# ===========================================================================
test_start "S1: _xaca1774_legacy_plugin_resolvable is defined once and called from _xaca1227_remove_legacy_template_plugins"
_def="$(grep -cE '^_xaca1774_legacy_plugin_resolvable\(\) \{' "$INSTALLER")"
_use="$(_extract_fn "$INSTALLER" _xaca1227_remove_legacy_template_plugins | grep -c '_xaca1774_legacy_plugin_resolvable')"
if [ "$_def" = "1" ] && [ "$_use" -ge 1 ]; then test_pass
else test_fail "def=$_def calls-in-removal=$_use (want 1, >=1)"; fi

# ---------------------------------------------------------------------------
if [ -n "${_PASS_COUNT+x}" ]; then
    _TOTAL=$((_PASS_COUNT + _FAIL_COUNT))
    echo ""
    echo "XACA-1774 legacy-plugins keep-installed tests: ${_PASS_COUNT} passed, ${_FAIL_COUNT} failed, ${_SKIP_COUNT} skipped-loud (${_TOTAL} assertions executed)"
    if [ "$_TOTAL" -eq 0 ]; then
        echo "FATAL: zero assertions executed - vacuous pass, not a real result" >&2
        exit 1
    fi
    [ "${_FAIL_COUNT:-0}" -eq 0 ] || exit 1
fi
exit 0
