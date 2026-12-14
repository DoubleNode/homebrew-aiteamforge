#!/usr/bin/env bash
# ============================================================================
# check-tap-publisher-health.sh — classify the Tap Publisher's state on develop
# ============================================================================
# XACA-1828 (R7, local side). A failed Tap Publisher run on develop used to be
# invisible: PR gates and lane ALL-CLEARs never looked at the post-merge
# publisher run, so a pointer-parity wedge sat unnoticed for hours. This script
# is the one place that reads that state; kb-pr-monitor calls it pre-merge (to
# warn) and post-merge with --sha (to report and alert).
#
# Usage:
#   check-tap-publisher-health.sh [--repo owner/repo] [--sha <commit sha>]
#                                 [--workflow <file>] [--branch <branch>]
#
#   --repo      passed straight to gh (default: gh's own repo resolution)
#   --sha       classify ONLY the run(s) whose headSha is this commit (the FULL
#               40-hex sha: `gh run list --commit` matches only a full sha, so a
#               short one would read PENDING forever). Used post-merge with the
#               merge commit.
#               SUPERSEDED: if every run for that commit was cancelled/skipped
#               (tap-publisher.yml's concurrency group cancels a queued run
#               when a newer develop push queues behind it), it falls back to
#               the NEWEST develop run: in progress -> PENDING (keep polling),
#               completed -> its verdict. The publisher always publishes the
#               whole develop tip, so the run that superseded the merge commit's
#               run is the one that carries it (XACA-1828-013).
#               FLOOR (XACA-1828-015): only runs NEWER than the merge commit's
#               own newest run (by run id, monotonic per repo) may decide. A
#               pre-merge run never carried the merge commit, so if nothing above
#               the floor is conclusive or in flight the answer stays UNKNOWN rc 2
#               (fail-visible), never an older run's OK.
#   --workflow  default tap-publisher.yml      --branch  default develop
#
# Output: EXACTLY one line on stdout, always (every exit path):
#   PUBLISHER: <OK|FAILING|PENDING|UNKNOWN> run=<id|-> sha=<sha|-> step=<step|->
# `step=` is LAST because a step name contains spaces ("Gate — tap pointer
# parity before any write"); a reader takes everything after " step=".
#
# Exit codes:
#   0  OK        the deciding run concluded success
#   1  FAILING   the deciding run concluded failure / timed_out /
#                startup_failure / action_required; step= names the first
#                failing step (or "-" when the jobs read fails)
#   2  UNKNOWN   any gh error, unparseable output, an empty run list (default
#                mode), only cancelled/skipped runs, or a conclusion outside
#                the known vocabulary. FAIL-VISIBLE: never reads as OK.
#   3  PENDING   no deciding run yet but one is queued/in progress, or (with
#                --sha) no run exists yet for that commit.
# PENDING is a DISTINCT rc 3, not 0: a caller writing `if check; then` must
# never read "not finished" as "healthy", and the post-merge poll needs to
# tell "keep waiting" (3) from "give up, unreadable" (2).
#
# Which run decides:
#   default mode — runs newest first; cancelled/skipped/neutral/stale are
#     ignored; the newest COMPLETED run with a real conclusion decides, even if
#     a newer run is still in progress. A wedge stays FAILING until a run
#     actually passes: an in-flight run is not evidence of recovery.
#   --sha mode — the newest non-ignored run for that commit decides, and an
#     in-progress one means PENDING (a re-run supersedes an older result).
#
# Portability: bash 3.2 (macOS /bin/bash) and newer. The JSON filtering runs
# through gh's own --jq, so no separate jq binary is needed.
# ============================================================================

set -u

REPO=""
SHA=""
WORKFLOW="tap-publisher.yml"
BRANCH="develop"
NEWEST=0
AFTER_RUN=""
FIRST_ID=""

emit() { # <state> <run> <sha> <step> <rc>
    printf 'PUBLISHER: %s run=%s sha=%s step=%s\n' "$1" "${2:--}" "${3:--}" "${4:--}"
    exit "$5"
}

usage() {
    sed -n '/^# Usage:/,/^# Portability:/p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --repo)       [ $# -ge 2 ] || { echo "check-tap-publisher-health: --repo needs a value" >&2; emit UNKNOWN - - - 2; }
                      REPO="$2"; shift 2 ;;
        --repo=*)     REPO="${1#*=}"; shift ;;
        --sha)        [ $# -ge 2 ] || { echo "check-tap-publisher-health: --sha needs a value" >&2; emit UNKNOWN - - - 2; }
                      SHA="$2"; shift 2 ;;
        --sha=*)      SHA="${1#*=}"; shift ;;
        --workflow)   [ $# -ge 2 ] || { echo "check-tap-publisher-health: --workflow needs a value" >&2; emit UNKNOWN - - - 2; }
                      WORKFLOW="$2"; shift 2 ;;
        --branch)     [ $# -ge 2 ] || { echo "check-tap-publisher-health: --branch needs a value" >&2; emit UNKNOWN - - - 2; }
                      BRANCH="$2"; shift 2 ;;
        --newest)     NEWEST=1; shift ;;   # internal: the --sha superseded fallback
        --after-run)  [ $# -ge 2 ] || { echo "check-tap-publisher-health: --after-run needs a value" >&2; emit UNKNOWN - - - 2; }
                      AFTER_RUN="$2"; shift 2 ;;   # internal: the fallback's floor
        -h|--help)    usage; exit 0 ;;
        *)            echo "check-tap-publisher-health: unknown argument: $1" >&2
                      emit UNKNOWN - - - 2 ;;
    esac
done

# --sha is embedded in a jq program as a literal, so it is validated to hex:
# nothing else can reach the filter text.
if [ -n "$SHA" ]; then
    case "$SHA" in
        *[!0-9a-fA-F]*) echo "check-tap-publisher-health: --sha must be hex, got '$SHA'" >&2
                        emit UNKNOWN - - - 2 ;;
    esac
    # FULL sha only (XACA-1828-016): gh run list --commit does not match a
    # prefix, so a short sha found no run and read PENDING (keep waiting) forever.
    if [ "${#SHA}" -ne 40 ]; then
        echo "check-tap-publisher-health: --sha must be the full 40-hex commit sha, got ${#SHA} characters" >&2
        emit UNKNOWN - - - 2
    fi
    SHA=$(printf '%s' "$SHA" | tr 'A-F' 'a-f')
fi

if [ "$NEWEST" = 1 ]; then
    case "$AFTER_RUN" in ''|*[!0-9]*)
        echo "check-tap-publisher-health: --newest needs a numeric --after-run floor" >&2
        emit UNKNOWN - - - 2 ;; esac
fi

command -v gh >/dev/null 2>&1 || { echo "check-tap-publisher-health: gh not found" >&2; emit UNKNOWN - "$SHA" - 2; }

# One TSV row per run, newest first: id, headSha, status, conclusion. A row
# marker ("R") makes a blank/garbled line distinguishable from a real row.
JQ='sort_by(.createdAt) | reverse | .[]'
if [ -n "$SHA" ]; then
    JQ="$JQ | select((.headSha // \"\") | ascii_downcase | startswith(\"$SHA\"))"
fi
JQ="$JQ"' | ["R", (.databaseId|tostring), (.headSha // "-"), (.status // "-"), ((.conclusion // "") | if . == "" then "-" else . end)] | @tsv'

set -- run list --workflow "$WORKFLOW" --branch "$BRANCH" --limit 5 \
    --json databaseId,headSha,conclusion,status,createdAt --jq "$JQ"
[ -n "$SHA" ] && set -- "$@" --commit "$SHA"
[ -n "$REPO" ] && set -- "$@" --repo "$REPO"

ROWS=$(gh "$@" 2>/dev/null)
GH_RC=$?   # capture-first
if [ "$GH_RC" -ne 0 ]; then
    echo "check-tap-publisher-health: gh run list failed (rc=$GH_RC)" >&2
    emit UNKNOWN - "$SHA" - 2
fi

if [ -z "$ROWS" ]; then
    if [ -n "$SHA" ]; then
        emit PENDING - "$SHA" - 3   # the push's run has not been created yet
    fi
    echo "check-tap-publisher-health: no $WORKFLOW runs on $BRANCH" >&2
    emit UNKNOWN - - - 2
fi

D_STATE=""; D_RUN=""; D_SHA=""
P_RUN=""; P_SHA=""
TAB=$(printf '\t')
while IFS="$TAB" read -r r_tag r_id r_sha r_status r_concl; do
    if [ "$r_tag" != "R" ] || [ -z "$r_id" ] || [ -z "$r_concl" ]; then
        echo "check-tap-publisher-health: unparseable run row" >&2
        emit UNKNOWN - "$SHA" - 2
    fi
    case "$r_id" in *[!0-9]*) echo "check-tap-publisher-health: non-numeric run id '$r_id'" >&2
                              emit UNKNOWN - "$SHA" - 2 ;; esac
    [ -n "$FIRST_ID" ] || FIRST_ID="$r_id"
    # --newest floor: rows are newest first, so the first row at or below the
    # merge commit's own run ends the search with NO decision (see Usage).
    if [ "$NEWEST" = 1 ] && [ "$r_id" -le "$AFTER_RUN" ]; then break; fi
    if [ "$r_status" != "completed" ]; then
        if [ -z "$P_RUN" ]; then P_RUN="$r_id"; P_SHA="$r_sha"; fi
        # --sha / --newest: the newest run is still going, so it decides.
        { [ -n "$SHA" ] || [ "$NEWEST" = 1 ]; } && break
        continue
    fi
    case "$r_concl" in
        success)                                           D_STATE=OK ;;
        failure|timed_out|startup_failure|action_required) D_STATE=FAILING ;;
        cancelled|skipped|neutral|stale)                   continue ;;
        *)                                                 D_STATE=UNKNOWN ;;
    esac
    D_RUN="$r_id"; D_SHA="$r_sha"
    break
done <<EOF
$ROWS
EOF

# --sha: the newest non-ignored run for this commit is still running, so it
# decides (the loop broke on it before reaching any older result).
if { [ -n "$SHA" ] || [ "$NEWEST" = 1 ]; } && [ -n "$P_RUN" ] && [ -z "$D_STATE" ]; then
    emit PENDING "$P_RUN" "$P_SHA" - 3
fi

case "$D_STATE" in
    OK)      emit OK "$D_RUN" "$D_SHA" - 0 ;;
    UNKNOWN) echo "check-tap-publisher-health: run $D_RUN has an unrecognised conclusion" >&2
             emit UNKNOWN "$D_RUN" "$D_SHA" - 2 ;;
    FAILING)
        set -- run view "$D_RUN" --json jobs \
            --jq '.jobs[] | select(.conclusion == "failure" or .conclusion == "timed_out" or .conclusion == "startup_failure") | ((.steps // [])[] | select(.conclusion == "failure" or .conclusion == "timed_out") | .name), "JOB:" + .name'
        [ -n "$REPO" ] && set -- "$@" --repo "$REPO"
        STEPS=$(gh "$@" 2>/dev/null) || STEPS=""
        # Prefer a failing STEP; fall back to the failing job's name.
        STEP=$(printf '%s\n' "$STEPS" | grep -v '^JOB:' | sed -n '1p')
        [ -n "$STEP" ] || STEP=$(printf '%s\n' "$STEPS" | sed -n 's/^JOB:/job: /p' | sed -n '1p')
        STEP=$(printf '%s' "$STEP" | tr '\t\r\n' '   ')
        emit FAILING "$D_RUN" "$D_SHA" "${STEP:--}" 1 ;;
esac

if [ -n "$P_RUN" ]; then
    emit PENDING "$P_RUN" "$P_SHA" - 3
fi
# --sha and every run for that commit was cancelled/skipped: superseded by a
# newer develop push (see Usage). Decide on the newest develop run instead, so
# a failure of the superseding run still reaches the post-merge alert rather
# than reading UNKNOWN and alerting nobody.
if [ -n "$SHA" ]; then
    echo "check-tap-publisher-health: every run for $SHA was cancelled/skipped (superseded); deciding on the newest $BRANCH run" >&2
    set -- --newest --after-run "$FIRST_ID" --workflow "$WORKFLOW" --branch "$BRANCH"
    [ -n "$REPO" ] && set -- "$@" --repo "$REPO"
    exec "${BASH:-/bin/bash}" "$0" "$@"
fi
echo "check-tap-publisher-health: only cancelled/skipped runs in the window" >&2
emit UNKNOWN - "$SHA" - 2
