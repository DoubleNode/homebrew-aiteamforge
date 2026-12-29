"""Pure release gate evaluator (XACA-1346-004, spec RELEASE-LIFECYCLE.md 3, 5.3, 6.4).

NO I/O, no server/board imports, deterministic. The promote endpoint (PR 3) and
any future caller feed it plain dicts and act on the returned verdict.

Record shape read (release-level state, XACA-1346-001):
  release.stage                     optional explicit current stage
  release.stages{S}                 {enteredAt, status, expected[], sha, waiver?}
  release.stageSha{S}               graded SHA per stage (wins over stages[S].sha)
  release.tests[]                   append-only; superseded records carry supersededBy
  release.branch                    release branch (spec 4.1)
  release.cr                        {state, approvedAt, deployWindowPlanned}  (documented, not yet written by anyone;
                                    state 'emergency-deployed' is accepted in place of 'cr-approved', spec 13.5)
  release.platforms{P}.version      PLANNED version check

Waiver shape (spec 6.1 plus one DELIBERATE addition): stages.<S>.waiver =
{by, reason, ts, tests[], sha}. `sha` is not in the 6.1 sketch; it is REQUIRED here
as the explicit binding for 6.4 "valid only for the SHA graded against". The PR 3
writer populates it. `tests` may name a current record id or a test name (a bare
string counts as one name); a waiver can never cover a test with no current record.
The gate re-validates by/reason/ts (non-blank) and treats a malformed waiver as void.

CR enablement (lead decision, XACA-1346 round 3): teamConfig.crSupport.enabled is the
SOLE source of truth for whether the CR stage exists (spec 3.1). It arrives as the
REQUIRED keyword-only `cr_support_enabled` (a real bool, else ValueError; omitted =
TypeError, never a silent CR skip). flowConfig.stages.CR is IGNORED because the
flow-config endpoint can toggle it. GAMMA (XACA-1375-013/017, user decisions 2026-10-01): when
crSupport is ON, GAMMA is ALWAYS enabled whatever flowConfig says (it is where the CR is completed:
CR -> GAMMA -> PROD, `cr-completed` on GAMMA exit); when crSupport is not true GAMMA FOLLOWS flowConfig
(missing entry = enabled, `enabled: false` skips it: a team with no CR and no GAMMA goes ... -> PROD). `intentionallyEmpty` counts only when it `is True`.

Data the release record does not carry (items, sibling releases, clock, branch
HEAD, lead deploy confirmation) arrives via the ``context`` dict. A condition
whose data is absent is UNMET ("cannot verify"), never assumed satisfied.
  context = {items: [{id, status, prMerged}], other_releases: [release,...],
             now: ISO-8601, branch_head: sha, deploy_confirmed: bool}
  Trunk mode (XACA-1446-011): the release branch IS the moving integration branch, so the DEV exit accepts a
  HEAD that DESCENDS from stageSha.DEV. The server (which owns git) sets BOTH keys, only for a non-hotfix release
  whose branch is the integration branch of a trunk-mode board: `branch_mode: "trunk"` and
  `dev_sha_reachable: True|False|None` (stageSha.DEV is an ancestor of / equal to the remote tip; None = could not
  verify). Absent / any other branch_mode = exact equality (release mode, hotfix: unchanged). Under trunk mode,
  None or an absent key fails closed. The CR head check is unchanged (CR teams are release-mode).
  Client-merge mode (XACA-1521): releaseConfig.branches.mode "client-merge" is gated EXACTLY like release mode
  (exact-equality head checks; the server never sets branch_mode "trunk" for it). Its close-out record has the same
  shape and STEPS, so closeout_gap() / the PROD entry check apply unchanged; only how the steps are performed differs.
  Production containment (XACA-1705): close-out must not tag a build that LACKS what production already holds
  (a hotfix shipped after stageSha.<S> was recorded). The server (which owns git) sets, for a release with a branch:
    `production_in_build`: True  = production's content is contained in stageSha.<S> (commit ancestry OR
                                   content-subsumed); False = production holds changes the build lacks;
                                   None = could not verify.  ABSENT is treated exactly like None (fails closed).
    `production_check`:    the ONLY affirmative skips are the exact strings "client-merge" (releaseConfig.branches.mode
                           == "client-merge": the engine never writes the client repo) and "same-branch" (production
                           branch == integration branch: nothing separate to contain). Absent / None / any other value
                           means the check APPLIES. The gate cannot see releaseConfig, so the server derives this key.
  Fires (CODE_PRODUCTION_NOT_IN_BUILD, blocking) on False/None/absent when the check applies, at (a) the exit of
  S = closeout_stage(order) and (b) a PROD-target promote, ONCE per evaluate (reasonData.at lists both when both hold).
  It is NOT enforced once close-out's mergeProduction is `done` for a record bound to the current S/stageSha: from then on
  production's tip descends FROM the build, so containment reads False by construction, and the check already passed
  before the tag. A stale / unbound / malformed record never excuses it.
  Version source at the build (XACA-1736): close-out must not tag `v<version>` on a build whose version_source file
  (VERSION for academy) says another version (REL-2026-Q4-070 tagged v1.25.1 on a VERSION of 1.25.0). The server reads
  the file AT the close-out-bound sha (release_version_source.version_source_fact) and sets, for a release at S:
    `version_source`: {"state": "match"|"mismatch"|"unknown"|"skip", "sha", "platforms": [rows]}.
                      skip = the team has no version_source for any release platform (the ONLY affirmative skip);
                      unknown (or any malformed / unrecognised value) fails closed.
  ABSENT means "not supplied" and does NOT refuse: the server always supplies it at S, and pure callers that own no
  git/config (fixtures, the resume planner without a repo) would otherwise be refused for a fact they cannot compute.
  Fires (CODE_VERSION_SOURCE_MISMATCH, blocking) at the exit of S and on a PROD-target promote, ONCE per evaluate.
  Not enforced once close-out's own `tag` step is `done` for a record bound to the current S/stageSha (the tag exists;
  refusing would only strand the rest of close-out).
"""
from datetime import datetime, timezone

from release_schema import STAGES  # single source of truth (XACA-1346-003); re-exported here
from release_test_archive import inline_tests  # XACA-2119: raises on archived records nobody loaded
from release_schema import release_holds_version, release_status_label, stored_version_key  # XACA-1859
from release_closeout import first_incomplete as _closeout_first_incomplete, binding_gap as _closeout_binding_gap, close_out_binding as _closeout_binding, _valid_sha  # pure stdlib (XACA-1353-004)

# GAMMA is deliberately NOT here: it follows flowConfig, EXCEPT that it is forced on when crSupport is on
# (enabled_stages, XACA-1375-017).
ALWAYS_ENABLED = ("PLANNED", "DEV", "PROD")
TEST_STAGES = ("DEV", "QA", "ALPHA", "BETA", "GAMMA")  # stages whose exit gate is a test set
PASSED, FAILED, WAIVED, PENDING, RUNNING = "passed", "failed", "waived", "pending", "running"
# XACA-1726-002: the terminal release.status a completed PROD close-out writes. Distinct from 'archived'
# (a housekeeping move off the board) and from 'in_progress'/'active' (still moving through the pipeline).
STATUS_RELEASED = "released"

# Stable machine-readable codes (XACA-1346-052/054). Reasons stay human strings; evaluate() and
# validate_waiver() return a PARALLEL `reasonCodes` list (and `reasonData`, per-reason params such
# as the stage/test a remedy names) so a UI never has to pattern-match prose. "other" = no remedy.
CODE_OTHER = "other"
CODE_GAMMA_CONFIRM_REQUIRED = "GAMMA_CONFIRM_REQUIRED"      # lead has not confirmed the prod deploy
CODE_GAMMA_ACTOR_NOT_LEAD = "GAMMA_ACTOR_NOT_LEAD"          # confirmation asserted by a non-lead
CODE_WAIVER_NEEDED = "WAIVER_NEEDED"                        # test FAIL / non-optional SKIP: a lead waiver can fix it
CODE_TEST_MISSING = "TEST_MISSING"                          # no current record: a waiver CANNOT cover it
CODE_WAIVER_VOID_SHA = "WAIVER_VOID_SHA"                    # waiver granted at another SHA
CODE_WAIVER_VOID_INVALID = "WAIVER_VOID_INVALID"            # stored waiver malformed
CODE_WAIVER_NOT_LEAD = "WAIVER_NOT_LEAD"                    # grantor is not the release lead
CODE_NOT_IN_LEADS = "NOT_IN_LEADS"                          # actor not in releaseConfig.leads
CODE_LEADS_NOT_CONFIGURED = "LEADS_NOT_CONFIGURED"          # releaseConfig.leads missing/empty: NO lead command can succeed
# XACA-1375: a release STRANDED at CR (crSupport turned off after it entered CR). INFORMATIONAL, never
# blocking: it replaces the CR exit conditions, and promote OUT of CR stays allowed. See is_blocking().
CODE_CR_SUPPORT_DISABLED = "CR_SUPPORT_DISABLED"
# XACA-1375: a forward promote that would skip an ENABLED CR or GAMMA stage. Always BLOCKING and a HARD refusal in
# BOTH gate modes (report mode included); other forward skips stay "refused in enforce, logged in report".
CODE_MANDATORY_STAGE_SKIPPED = "MANDATORY_STAGE_SKIPPED"
MANDATORY_STAGES = ("CR", "GAMMA")
# XACA-1349-004 (spec 13.3): entering the production-deploy stage with no determinable rollback target.
# Raised by the SERVER (it owns the git read); a HARD refusal in BOTH gate modes. The lead's remedy is
# `kb-release rollback-override` (release.rollbackShaOverride).
CODE_ROLLBACK_SHA_UNKNOWN = "ROLLBACK_SHA_UNKNOWN"
# PR #1036 round 1: a lead override that disagrees with the resolvable production tag. Also raised by the
# SERVER and HARD in both gate modes; the remedy is `kb-release rollback-override <id> --clear --by <lead>`.
CODE_ROLLBACK_OVERRIDE_CONFLICT = "ROLLBACK_OVERRIDE_CONFLICT"
# XACA-1353-004: GAMMA -> PROD before the PROD close-out finished. XACA-1353-013 (PR #1063 round 1): a HARD
# refusal in BOTH gate modes (report mode used to land the release at PROD, untagged and unmerged).
CODE_CLOSEOUT_INCOMPLETE = "CLOSEOUT_INCOMPLETE"
# XACA-1705: production holds changes the close-out-bound build lacks (or containment could not be verified).
# Blocking and, like CLOSEOUT_INCOMPLETE, meant to be a HARD refusal in both gate modes (server wiring).
CODE_PRODUCTION_NOT_IN_BUILD = "PRODUCTION_NOT_IN_BUILD"
# XACA-1703: at GAMMA the linked CR is not yet cr-completed. Blocking; `kb-release close-out` completes a CR that is
# deployed-prod/emergency-deployed and bound to the current build (kb-cr complete) before it promotes.
CODE_GAMMA_CR_NOT_COMPLETED = "GAMMA_CR_NOT_COMPLETED"
# XACA-1736: the version_source file at the close-out-bound build disagrees with the release version (or could not be
# read for a team that configures one). Blocking and a HARD refusal in both gate modes (server wiring).
CODE_VERSION_SOURCE_MISMATCH = "VERSION_SOURCE_MISMATCH"
REASON_CODES = (CODE_OTHER, CODE_GAMMA_CONFIRM_REQUIRED, CODE_GAMMA_ACTOR_NOT_LEAD, CODE_WAIVER_NEEDED,
                CODE_TEST_MISSING, CODE_WAIVER_VOID_SHA, CODE_WAIVER_VOID_INVALID, CODE_WAIVER_NOT_LEAD,
                CODE_NOT_IN_LEADS, CODE_LEADS_NOT_CONFIGURED, CODE_CR_SUPPORT_DISABLED,
                CODE_MANDATORY_STAGE_SKIPPED, CODE_ROLLBACK_SHA_UNKNOWN, CODE_ROLLBACK_OVERRIDE_CONFLICT,
                CODE_CLOSEOUT_INCOMPLETE, CODE_PRODUCTION_NOT_IN_BUILD, CODE_GAMMA_CR_NOT_COMPLETED,
                CODE_VERSION_SOURCE_MISMATCH)
INFORMATIONAL_CODES = frozenset((CODE_CR_SUPPORT_DISABLED,))
CR_SUPPORT_DISABLED_MSG = "CR support disabled"

# The text fragments _grade builds and _row_code classifies on: ONE definition, used by both.
_VOID_MARK = "; waiver VOID: "
_VOID_SHA_MARK = _VOID_MARK + "waiver sha "


class Reasons(list):
    """list of reason strings carrying parallel `.codes` / `.data` lists (kept in lockstep)."""

    def __init__(self, items=(), codes=None, data=None):
        super().__init__(items)
        self.codes = list(codes) if codes is not None else [CODE_OTHER] * len(self)
        self.data = list(data) if data is not None else [None] * len(self)

    def append(self, msg, code=CODE_OTHER, data=None):
        super().append(msg)
        self.codes.append(code)
        self.data.append(data)

    def extend(self, other):
        if isinstance(other, Reasons):
            super().extend(other)
            self.codes.extend(other.codes)
            self.data.extend(other.data)
        else:
            for m in other:
                self.append(m)

    def blocking(self):
        """The reasons that actually block a move: everything except INFORMATIONAL_CODES."""
        return [m for m, c in zip(self, self.codes) if c not in INFORMATIONAL_CODES]

    def payload(self):
        """{"reasons", "reasonCodes", "reasonData"} as plain JSON-able lists."""
        return {"reasons": list(self), "reasonCodes": list(self.codes), "reasonData": list(self.data)}


def deploy_confirm_stage(order):
    """XACA-1375-013: the stage whose ENTRY needs the lead's production-deploy confirmation:
    GAMMA when the team has it (GAMMA is the live-prod soak stage), else PROD (the stage that
    actually enters production). `order` = enabled_stages(...)."""
    return "GAMMA" if "GAMMA" in order else "PROD"


def closeout_stage(order):
    """XACA-1446: S, the stage a PROD close-out binds to = the enabled stage immediately BEFORE PROD in
    `order` (= enabled_stages(...)); GAMMA whenever the team has it. Fails closed (ValueError) when PROD is
    absent or the stage before it is PLANNED or CR, neither of which holds a build (DEV is always enabled, so
    neither can happen with a valid flow). The ONLY place S is computed."""
    order = list(order or [])
    if "PROD" not in order:
        raise ValueError("close-out stage: PROD is not an enabled stage (%r)" % (order,))
    i = order.index("PROD")
    if i == 0:
        raise ValueError("close-out stage: no enabled stage before PROD (%r)" % (order,))
    s = order[i - 1]
    if s in ("PLANNED", "CR"):
        raise ValueError("close-out stage: the stage before PROD is %s, which holds no build (%r)" % (s, order))
    return s


def _cr_flag(v):
    if not isinstance(v, bool):
        raise ValueError("cr_support_enabled must be a bool (teamConfig.crSupport.enabled), got %r" % (v,))
    return v


def enabled_stages(flow_config, *, cr_support_enabled):
    """Ordered enabled stages. CR exists iff cr_support_enabled (spec 3.1);
    flowConfig's CR key is ignored. GAMMA is forced ON when cr_support_enabled, else follows flowConfig
    (XACA-1375-017). A missing QA/ALPHA/BETA entry counts as ENABLED: fail closed, never
    silently drop a test stage."""
    cfg = (flow_config or {}).get("stages") or {}
    _cr_flag(cr_support_enabled)
    out = []
    for s in STAGES:
        if s in ALWAYS_ENABLED:
            out.append(s)
        elif s == "CR":
            if _cr_flag(cr_support_enabled):
                out.append(s)
        elif s == "GAMMA" and _cr_flag(cr_support_enabled):
            out.append(s)   # XACA-1375-017: a CR team ALWAYS has GAMMA (CR is completed there)
        elif (cfg.get(s) or {}).get("enabled", True) is not False:
            out.append(s)
    return out


def later_enabled(order, cur, target):
    """Enabled stages strictly between `cur` and `target` (what a forward promote cur -> target skips).
    Disabled stages are not in `order`, so they are never "skipped"."""
    lo, hi = STAGES.index(cur), STAGES.index(target)
    return [x for x in order if lo < STAGES.index(x) < hi]


def stranded_in_cr(release, cr_support_enabled):
    """XACA-1375: True iff the release sits AT the CR stage while teamConfig.crSupport.enabled is
    not true (CR was turned off after the release entered it). Nothing may ENTER CR in that state;
    a release already there may only leave it."""
    return current_stage(release) == "CR" and not _cr_flag(cr_support_enabled)


def _platforms(release):
    p = release.get("platforms")
    return p if isinstance(p, dict) else {}


def current_stage(release):
    """Rule: explicit release.stage; else the furthest stage in stages{} with an
    enteredAt; else the EARLIEST legacy platforms.*.environment (conservative:
    a release is only as far along as its slowest platform); else PLANNED."""
    st = release.get("stage")
    if st in STAGES:
        return st
    entered = [s for s, r in _stages_map(release).items()
               if s in STAGES and isinstance(r, dict) and r.get("enteredAt")]
    if entered:
        return max(entered, key=STAGES.index)
    legacy = [p.get("environment") for p in _platforms(release).values()
              if isinstance(p, dict) and p.get("environment") in STAGES]
    return min(legacy, key=STAGES.index) if legacy else "PLANNED"


def _parse_ts(v):
    try:
        d = datetime.fromisoformat(str(v).replace("Z", "+00:00"))
        return d if d.tzinfo else d.replace(tzinfo=timezone.utc)
    except (ValueError, TypeError):
        return None


def _norm_expected(expected):
    """[str | {test, optional}] -> [(test, optional)]. A non-list container yields ONE
    malformed entry (name None) so _grade can name it; it is never iterated as a string."""
    if expected and not isinstance(expected, (list, tuple)):
        return [(None, False)]
    out = []
    for e in expected or []:
        if isinstance(e, dict):
            out.append((e.get("test"), bool(e.get("optional"))))
        else:
            out.append((e, False))
    return out


def _stages_map(release):
    """release.stages when it is an object, else {} (XACA-2004: a str/list never reaches .get/.items)."""
    v = release.get("stages") if isinstance(release, dict) else None
    return v if isinstance(v, dict) else {}


def _stage_rec(release, stage):
    """release.stages[stage] when it is an object, else {} (XACA-2004: stages.QA = '2026-01-01' reads as absent here;
    record_shape_problems is what names it)."""
    v = _stages_map(release).get(stage)
    return v if isinstance(v, dict) else {}


def _graded_sha(release, stage):
    """stageSha[stage], else stages[stage].sha; None when neither holds a non-blank string. XACA-2004: never raises on
    a malformed record (a str/list stageSha or stages, a non-dict stages.<S>, a non-str SHA value) -- it reads such a
    field as absent. Callers that must not mistake a malformed record for an unrecorded SHA check
    record_shape_problems(release) first; resume_plan, evaluate and the server's waiver/tests writers do."""
    ss = release.get("stageSha") if isinstance(release, dict) else None
    for v in ((ss.get(stage) if isinstance(ss, dict) else None), _stage_rec(release, stage).get("sha")):
        if isinstance(v, str) and v:
            return v
    return None


graded_sha = _graded_sha  # public alias: the server stamps waivers with the same SHA the gate grades


def _current_record(tests, stage, name, sha):
    """Latest non-superseded record for `name` at the graded sha (spec 6.4)."""
    found = None
    for r in tests or []:
        if not isinstance(r, dict):
            continue  # a malformed record can never satisfy an expected test
        if (r.get("test") == name and (stage is None or r.get("stage") == stage)
                and sha and r.get("sha") == sha and not r.get("supersededBy")):
            found = r  # later in append-only list wins
    return found


def _current_index(tests, stage, sha):
    """{name: _current_record(tests, stage, name, sha)} for every name that has one, in ONE pass.
    _grade used to call _current_record once per expected name: O(names x records), 26 s of a 42 s
    /tests POST at 2,000 records (PR #1010 round 1). Same predicate, same last-wins rule; only string
    names are indexed because _grade refuses every non-string expected name before looking one up."""
    out = {}
    if not sha:
        return out
    for r in tests or []:
        if not isinstance(r, dict):
            continue
        name = r.get("test")
        if (isinstance(name, str) and (stage is None or r.get("stage") == stage)
                and r.get("sha") == sha and not r.get("supersededBy")):
            out[name] = r  # later in append-only list wins
    return out


def _waiver_problem(waiver):
    """Why a stored waiver is void regardless of SHA (defence in depth), or None."""
    if not isinstance(waiver, dict):
        return "waiver is not an object"
    for f in ("by", "reason", "ts"):
        v = waiver.get(f)
        if not isinstance(v, str) or not v.strip():
            return "waiver is malformed: '%s' is blank" % f
    return _tests_problem(waiver)


def _tests_problem(waiver):
    t = waiver.get("tests")
    if t is None or isinstance(t, str):
        return None
    if not isinstance(t, (list, tuple)) or not all(isinstance(x, str) for x in t):
        return "waiver is malformed: 'tests' must be a string or a list of strings"
    return None


def _waiver_tests(waiver):
    t = waiver.get("tests")
    if isinstance(t, str):
        return {t}
    if isinstance(t, (list, tuple)):
        return {x for x in t if isinstance(x, str)}
    return set()


def _grade(expected, tests, sha, waiver, stage=None):
    """-> [(test, outcome, detail)] outcome in passed|failed|waived|missing"""
    bad = _waiver_problem(waiver) if waiver else None
    w_ok = bool(waiver) and bad is None and bool(sha) and waiver.get("sha") == sha
    covered = _waiver_tests(waiver) if waiver and bad is None else set()
    rows = []
    current = _current_index(tests, stage, sha)
    for name, optional in _norm_expected(expected):
        if not isinstance(name, str) or not name.strip():
            # XACA-1346-033: an unhashable/blank expected `test` must be a NAMED refusal,
            # never a TypeError from the `in covered` set lookups below.
            rows.append(("<malformed>", FAILED, "expected test entry is malformed: 'test' must be a "
                         "non-empty string (got %r)" % (name,)))
            continue
        rec = current.get(name)
        if rec and rec.get("result") == "PASS":
            rows.append((name, PASSED, ""))
            continue
        if rec is None:
            outcome, why = "missing", "expected test '%s' has no current record at SHA %s (missing != passing)" % (name, sha or "<none recorded>")
            if name in covered:
                why += "; waiver cannot cover a missing test"
        elif rec.get("result") == "SKIP" and optional:
            rows.append((name, PASSED, ""))
            continue
        elif rec.get("result") == "SKIP":
            outcome, why = FAILED, "test '%s' was SKIPped and is not optional (needs a lead waiver)" % name
        else:
            outcome, why = FAILED, "test '%s' result is %s" % (name, rec.get("result"))
        rid = rec.get("id") if rec is not None else None
        rid = rid if isinstance(rid, str) else None  # XACA-1346-033: unhashable id can never be "covered"
        if rec is not None and waiver and (name in covered or (rid is not None and rid in covered)):
            if w_ok:
                rows.append((name, WAIVED, ""))
                continue
            why += _VOID_SHA_MARK + "%s != graded sha %s" % (waiver.get("sha"), sha)
        elif rec is not None and bad and waiver:
            why += _VOID_MARK + bad
        rows.append((name, outcome, why))
    return rows


# XACA-1726-003: crState values that decide the CR stage. The CR stage is not graded by test records; it
# follows the lifecycle of the CR(s) linked to the release.
CR_PASSED_STATES = ("cr-approved", "cr-completed", "cr-closed")
CR_FAILED_STATES = ("cr-held", "cr-rejected")
# Retired CR states, mirrored from approval_providers._CR_RETIRED (a test asserts the two stay equal) so callers of
# the gate can name them without importing the providers module. NOT used by derive_cr_stage_status: there only
# cr-rejected is history, because the effective cr-closed it receives (linked_cr_states) is this build's approval.
CR_RETIRED_STATES = ("cr-closed", "cr-rejected")


def derive_cr_stage_status(cr_states):
    """XACA-1726-003: stages.CR.status from the crState of every CR linked to the release.

    Per CR: cr-approved, cr-completed or cr-closed -> passed; cr-held or cr-rejected -> failed; any other
    state (drafted, published, submitted, implementing, ..., unknown, None) -> pending.
    Multi-CR rule: rejected CRs are dropped first, so a rejection never poisons a release that has a later CR
    (live, or closed after completing for this build). Of what remains: ANY failed (cr-held) -> failed; else ALL
    passed (approved / completed / effective cr-closed) -> passed; else pending. ONLY rejected CRs -> failed (no
    replacement). No linked CR (empty / None / not a list) -> pending: absence of a CR is never a pass.
    Pure; takes the crState strings, not the board, so callers choose the linkage rule
    (approval_providers._linked_crs). The caller passes EFFECTIVE states (linked_cr_states): a cr-closed CR that is
    not completed-and-bound-to-the-current-build is already left out, so a closed CR in the list always counts."""
    if not isinstance(cr_states, (list, tuple)) or not cr_states:
        return PENDING
    # Only a REJECTED CR is history here. A cr-closed state in the EFFECTIVE list has already passed
    # completed-and-bound-to-this-build (linked_cr_states), so it IS this build's approval and counts like a live
    # passed CR: an earlier rejection must not turn a replacement CR that completed and closed into `failed`.
    live = [st for st in cr_states if st != "cr-rejected"]
    if not live:
        return FAILED   # only rejected CRs, no replacement
    if any(st in CR_FAILED_STATES for st in live):
        return FAILED
    if all(st in CR_PASSED_STATES for st in live):
        return PASSED
    return PENDING


def linked_cr_states(board, release):
    """XACA-1726-003: the EFFECTIVE crState of every CR linked to `release` under THE linkage rule
    (approval_providers._linked_crs), ready for derive_cr_stage_status.

    A cr-closed CR approves THIS build only when BOTH existing checks pass (reused, never reimplemented):
    approval_providers.cr_closed_after_completion (completed before it closed, no revert after) AND
    approval_providers.cr_closed_bound_to_build (recorded SHA == stageSha.CR, else the GAMMA-entry time rule;
    XACA-1667-012). A closed CR failing either (superseded by a new build, abandoned without ever completing, or a
    binding that cannot be read) counts as NOTHING: it is left out of the list, as it no longer approves this build.
    Every other CR contributes its crState unchanged.

    None when the set cannot be read (module missing, malformed linkedCRs / crs, a linked id missing from the
    board): callers then leave stages.CR.status alone rather than manufacture a verdict (fail closed)."""
    if not isinstance(board, dict) or not isinstance(release, dict):
        return None
    try:
        import approval_providers as _ap  # noqa: PLC0415 - lazy: approval_providers imports this module lazily too
        crs, missing = _ap._linked_crs(board, release)
    except Exception:  # noqa: BLE001
        return None
    if missing:   # a linkedCRs id with no CR on this board (e.g. a cross-team link): the set is incomplete
        return None
    out = []
    for c in crs:
        if not isinstance(c, dict):
            continue
        st = c.get("crState")
        if st == "cr-closed":
            try:
                counts = (_ap.cr_closed_after_completion(c)[0] is True
                          and _ap.cr_closed_bound_to_build(c, release)[0] is True)
            except Exception:  # noqa: BLE001 - unreadable binding: fail closed toward pending, never passed
                counts = False
            if not counts:
                continue
        out.append(st)
    return out


def refresh_cr_stage_status(release, board):
    """XACA-1726-003: set release.stages.CR.status from the linked CRs (derive_cr_stage_status). In place; the
    caller holds the board lock and saves, so every writer of a CR's crState refreshes in the SAME locked write.
    Only an existing stages.CR record is touched. Unreadable linkage -> untouched. A released release whose CR
    stage already reads passed is left alone. With NO linked CR, a stage carrying a waiver or intentionallyEmpty
    is left alone (a lead decision, not a CR verdict). Returns True when the status changed."""
    stages = release.get("stages") if isinstance(release, dict) else None
    srec = stages.get("CR") if isinstance(stages, dict) else None
    if not isinstance(srec, dict):
        return False
    if release.get("status") == STATUS_RELEASED and srec.get("status") == PASSED:
        return False
    states = linked_cr_states(board, release)
    if states is None:
        return False
    # No linked CR: a stage resolved by the lead (a waiver) or declared intentionallyEmpty is a deliberate decision,
    # not a CR verdict, so an unrelated CR write must not reset it to pending. With >=1 linked CR the CRs rule.
    if not states and (srec.get("intentionallyEmpty") is True or isinstance(srec.get("waiver"), dict)):
        return False
    new = derive_cr_stage_status(states)
    if srec.get("status") == new:
        return False
    srec["status"] = new
    return True


def reconcile_closeout(release, board, apply=False):
    """XACA-1726-005: bring an ALREADY closed-out release to the terminal state the PROD promote now writes
    (spec 3.5). Returns (changes, reason):
      reason is a str  -> NOT eligible, changes == [] (the reason names the failed condition);
      reason is None   -> eligible; changes is the list of {"field", "old", "new"} (empty = already reconciled).
    Eligible ONLY when the release is not archived, is at stage PROD, AND carries a closeOut dict in which every
    REQUIRED step (closeout_required_steps: the base steps, plus crClose for a CR team) is present and `done`, and
    no recorded step is anything else (the shell _kb_release_close_out_already_done predicate, minus its `released`
    shortcut: that shortcut would make a released-but-PROD-pending release look finished). The record
    must also still be bound to the build it was started on (release_closeout.binding_gap, record-intrinsic so it
    reads correctly at PROD).
    closeout_gap() is deliberately NOT used: it binds the record to the pre-PROD stage and the release's CURRENT
    stage, so on a release already AT PROD it always reads "incomplete"; the promote handler therefore decides
    `_closes_out` before moving the stage, which a release that closed out earlier cannot replay.
    Effects: status -> released; stages.PROD.status -> passed; stages.CR re-derived (refresh_cr_stage_status) while
    the release still has its PRE-change status, so the released+passed freeze cannot skip the derive.
    Pure unless apply=True, which mutates `release` in place (caller holds the board lock). Never raises."""
    try:
        return _reconcile_closeout(release, board, apply)
    except Exception as e:  # noqa: BLE001 - malformed input is "not eligible", never a crash
        return [], "release record is unreadable (%s: %s)" % (type(e).__name__, e)


def closeout_incomplete_reason(release):
    """Why `release` has NOT genuinely completed its PROD close-out, or None when it has: stage PROD, a closeOut
    record with every required step present AND done, bound to the current build. THE completeness rule shared by
    _reconcile_closeout and the LCARS unarchive path (XACA-1706), so they can never disagree. Pure; fails closed."""
    if not isinstance(release, dict):
        return "release record is not an object"
    if release.get("stage") != "PROD":
        return "release is at stage %r, not PROD; close-out has not finished" % (release.get("stage"),)
    co = release.get("closeOut")
    if not isinstance(co, dict):
        return "release has no closeOut record"
    steps = co.get("steps")
    if not isinstance(steps, dict) or not steps:
        return "closeOut has no steps recorded"
    missing = [n for n in closeout_required_steps(co) if n not in steps]
    if missing:
        return "closeOut is missing required step(s): %s" % ", ".join(missing)
    for name in steps:
        rec = steps[name]
        if not (isinstance(rec, dict) and rec.get("status") == "done"):
            return "closeOut step %s is not done" % name
    return _closeout_binding_gap(release)


def closeout_complete(release):
    """True only when closeout_incomplete_reason(release) is None (see it)."""
    return closeout_incomplete_reason(release) is None


def _reconcile_closeout(release, board, apply):
    import copy  # noqa: PLC0415
    if not isinstance(release, dict):
        return [], "release record is not an object"
    if release.get("status") == "archived":
        return [], "release is archived (a deliberate end state; reconcile never resurrects it)"
    why = closeout_incomplete_reason(release)
    if why:
        return [], why
    stages = release.get("stages")
    prod = stages.get("PROD") if isinstance(stages, dict) else None
    if not isinstance(prod, dict):
        return [], "release has no stages.PROD record"
    work = release if apply else copy.deepcopy(release)
    changes = []
    # CR first, with the pre-change status (see docstring).
    cr_old = (work["stages"].get("CR") or {}).get("status") if isinstance(work["stages"].get("CR"), dict) else None
    if refresh_cr_stage_status(work, board):
        changes.append({"field": "stages.CR.status", "old": cr_old, "new": work["stages"]["CR"].get("status")})
    if work["stages"]["PROD"].get("status") != PASSED:
        changes.append({"field": "stages.PROD.status", "old": work["stages"]["PROD"].get("status"), "new": PASSED})
        work["stages"]["PROD"]["status"] = PASSED
    if work.get("status") != STATUS_RELEASED:
        changes.append({"field": "status", "old": work.get("status"), "new": STATUS_RELEASED})
        work["status"] = STATUS_RELEASED
    changes.sort(key=lambda c: ("status", "stages.PROD.status", "stages.CR.status").index(c["field"]))
    return changes, None


def refresh_all_cr_stage_status(board):
    """refresh_cr_stage_status for every release on `board` (in place). Returns the ids of releases changed.
    Used by the CR-state writers that know a CR changed but not which release(s) it is linked to."""
    releases = board.get("releases") if isinstance(board, dict) else None
    if not isinstance(releases, list):
        return []
    return [r.get("id") for r in releases if isinstance(r, dict) and refresh_cr_stage_status(r, board)]


def derive_stage_status(stage_record, tests, expected, stage=None, cr_states=None):
    """Spec 3.4. `tests` are the stage's records; graded at stage_record['sha'].
    XACA-1726-003: for stage 'CR' with `cr_states` supplied (a list of linked CRs' crState values), the status is
    derive_cr_stage_status(cr_states) and tests are ignored. cr_states=None (caller has no board) keeps the
    test-record derivation."""
    if stage == "CR" and cr_states is not None:
        return derive_cr_stage_status(cr_states)
    sr = stage_record or {}
    rows = _grade(expected, tests, sr.get("sha"), sr.get("waiver"), stage)
    if not rows:
        if sr.get("intentionallyEmpty") is True:
            return PASSED
        return RUNNING if sr.get("status") == RUNNING else PENDING
    outs = [r[1] for r in rows]
    if FAILED in outs:
        return FAILED
    if "missing" in outs:
        return PENDING if all(o == "missing" for o in outs) and sr.get("status") != RUNNING else RUNNING
    return WAIVED if WAIVED in outs else PASSED


def actor_is_lead(actor, release_config):
    """(is_lead, reason). THE lead check (XACA-1349): the LCARS endpoints (server._actor_is_lead
    delegates here) and `kb-release cr-stage --skip-notify --by` share it. FAILS CLOSED:
    releaseConfig.leads missing/empty/malformed means nobody is a lead. The actor is self-asserted
    (localhost trust model) but always recorded."""
    leads = release_config.get("leads") if isinstance(release_config, dict) else None
    names = {x.strip() for x in leads if isinstance(x, str) and x.strip()} if isinstance(leads, list) else set()
    if not names:
        return False, ("releaseConfig.leads is missing or empty; nobody can be authorized as lead "
                       "(fails closed)")
    if not isinstance(actor, str) or not actor.strip():
        return False, "an actor name is required and must be listed in releaseConfig.leads"
    if actor.strip() not in names:
        return False, "actor '%s' is not in releaseConfig.leads" % actor.strip()
    return True, None


def validate_waiver(waiver, stage_record, actor_is_lead):
    """Reasons a waiver is not acceptable ([] = valid). Lead check is the caller's fact."""
    r = Reasons()
    w = waiver if isinstance(waiver, dict) else {}
    if not actor_is_lead:
        r.append("only the release lead may grant a waiver", CODE_WAIVER_NOT_LEAD)
    for f in ("by", "reason", "ts", "sha"):
        if not str(w.get(f) or "").strip():
            r.append("waiver is missing required field '%s'" % f)
    if _tests_problem(w):
        r.append(_tests_problem(w))
    elif not _waiver_tests(w):
        r.append("waiver must name the test record ids/tests it covers")
    graded = (stage_record or {}).get("sha")
    if not graded:
        r.append("stage has no graded sha; nothing to bind the waiver to")
    elif w.get("sha") and w.get("sha") != graded:
        r.append("waiver sha %s != stage graded sha %s (a new SHA voids waivers)" % (w.get("sha"), graded))
    return r


def _row_code(outcome, why):
    """Code for one _grade row that blocks the gate (outcome missing|failed)."""
    if outcome == "missing":
        return CODE_TEST_MISSING
    if _VOID_SHA_MARK in why:
        return CODE_WAIVER_VOID_SHA
    if _VOID_MARK in why:
        return CODE_WAIVER_VOID_INVALID
    if why.startswith("expected test entry is malformed"):
        return CODE_OTHER
    return CODE_WAIVER_NEEDED


_CLOSEOUT_BASE_STEPS = ("tag", "mergeProduction", "mergeIntegration", "mergeOtherReleases", "deleteBranch")


def closeout_required_steps(co):
    """THE list of close-out steps that must exist AND be done: the base steps, plus `crClose` when the record says
    crTeam is True (a literal True; exactly how close-out itself decides CR-ness). Shared by closeout_gap and
    reconcile_closeout (XACA-1726-005) so the two can never disagree about what "complete" means."""
    return _CLOSEOUT_BASE_STEPS + (("crClose",) if isinstance(co, dict) and co.get("crTeam") is True else ())


def closeout_gap(release, order):
    """Why the PROD close-out (spec 3.2 PROD / 13.4) is not finished, or None when it is. Only a release that
    HAS a branch is subject (a pre-branch-model release has nothing to close out). Fails closed: a missing or
    malformed record is a gap, never 'complete' (first_incomplete({}) alone would read as complete).
    XACA-1446-003: `order` (= enabled_stages(...)) is required, never defaulted. The record must be bound to
    S = closeout_stage(order) AND to the release's current stage, else it is no record for THIS promote."""
    if not (isinstance(release.get("branch"), str) and release["branch"]):
        return None
    co = release.get("closeOut")
    if not isinstance(co, dict) or not isinstance(co.get("steps"), dict):
        return "close-out has not started"
    bound = _closeout_binding_gap(release)   # XACA-1353-014: a record from another build / with no gammaSha is no record
    if bound:
        return bound
    try:
        _s = closeout_stage(order)
    except ValueError as e:
        return "close-out stage cannot be resolved (%s)" % e
    _rec_stage = (_closeout_binding(co) or (None, None))[0]
    if _rec_stage != _s:
        return "close-out was started at %s but the last pre-PROD stage is now %s; archive it and re-run close-out" % (_rec_stage, _s)
    _cur = current_stage(release)
    if _rec_stage != _cur:
        return "close-out was started at %s but the release is at %s" % (_rec_stage, _cur)
    need = closeout_required_steps(co)
    miss = [s for s in need if s not in co["steps"]]
    if miss:
        return "close-out record is malformed (missing step %s)" % miss[0]
    nxt = _closeout_first_incomplete(co)
    return "close-out is incomplete (next step: %s)" % nxt if nxt else None


PRODUCTION_CHECK_SKIPS = ("client-merge", "same-branch")   # the ONLY affirmative skips (XACA-1705)


def _production_merged_for_build(release, S):
    """True only when release.closeOut is bound to S and the CURRENT stageSha[S] and its mergeProduction step is
    `done`: production's tip then descends from the build, so 'production contained in build' is False by
    construction and must not refuse a resume. Anything malformed/unbound/stale is False (the check still applies)."""
    co = release.get("closeOut")
    if not isinstance(co, dict) or not isinstance(co.get("steps"), dict) or _closeout_binding_gap(release) is not None:
        return False
    if (_closeout_binding(co) or (None, None))[0] != S:
        return False
    mp = co["steps"].get("mergeProduction")
    return isinstance(mp, dict) and mp.get("status") == "done"


def _production_refusal(release, order, target_stage, cur, ctx):
    """XACA-1705: the (message, data) of a PRODUCTION_NOT_IN_BUILD refusal, or None. See the module docstring."""
    if not (isinstance(release.get("branch"), str) and release["branch"]):
        return None   # pre-branch-model release: no build branch, nothing to contain (same scoping as closeout_gap)
    try:
        S = closeout_stage(order)
    except ValueError:
        return None   # closeout_gap() reports an unresolvable S on a PROD target
    at = [w for w, hit in (("exit", cur == S), ("prod-entry", target_stage == "PROD")) if hit]
    if not at:
        return None
    if ctx.get("production_check") in PRODUCTION_CHECK_SKIPS:
        return None   # affirmative, server-derived skip; absence/unknown never skips
    if _production_merged_for_build(release, S):
        return None
    ok = ctx.get("production_in_build")
    if ok is True:
        return None
    data = {"stage": S, "sha": _graded_sha(release, S), "at": at, "releaseId": release.get("id")}
    if ok is False:
        return ("production branch carries commits/content this build lacks: likely a hotfix shipped after "
                "stageSha.%s was recorded. Regress the release to the stage before %s (or DEV), bring production into "
                "the integration/release branch, and re-record stageSha.%s on a SHA that contains production; then "
                "re-run close-out" % (S, S, S), data)
    return ("could not verify production is contained in stageSha.%s (context.production_in_build %s); ensure the "
            "clone has the production remote ref fetched (`git fetch` in the team repo) and, if the repo has submodules, "
            "that they are initialised and present (`git submodule update --init`), then retry"
            % (S, "unknown" if "production_in_build" in ctx else "absent"), data)


def _tagged_for_build(release, S):
    """XACA-1736: True only when release.closeOut is bound to S and the CURRENT stageSha[S] and its `tag` step is `done`
    (same binding rule as _production_merged_for_build). Anything malformed/unbound/stale is False."""
    co = release.get("closeOut")
    if not isinstance(co, dict) or not isinstance(co.get("steps"), dict) or _closeout_binding_gap(release) is not None:
        return False
    if (_closeout_binding(co) or (None, None))[0] != S:
        return False
    tg = co["steps"].get("tag")
    return isinstance(tg, dict) and tg.get("status") == "done"


def _version_refusal(release, order, target_stage, cur, ctx):
    """XACA-1736: the (message, data) of a VERSION_SOURCE_MISMATCH refusal, or None. See the module docstring."""
    if "version_source" not in ctx:
        return None   # not supplied (pure callers); the server always supplies it at S
    try:
        S = closeout_stage(order)
    except ValueError:
        return None   # closeout_gap() reports an unresolvable S on a PROD target
    at = [w for w, hit in (("exit", cur == S), ("prod-entry", target_stage == "PROD")) if hit]
    if not at:
        return None
    fact = ctx.get("version_source")
    state = fact.get("state") if isinstance(fact, dict) else None
    if state in ("match", "skip"):
        return None
    if _tagged_for_build(release, S):
        return None
    rows = [r for r in (fact.get("platforms") if isinstance(fact, dict) else None) or [] if isinstance(r, dict)]
    data = {"stage": S, "sha": _graded_sha(release, S), "at": at, "releaseId": release.get("id"), "state": state,
            "platforms": rows}
    fix = ("Bump the version file to the release version through a PR into the release branch, record the new build "
           "as stageSha.%s (re-run the %s tests on it), then re-run close-out" % (S, S))
    if state == "mismatch":
        bad = ["%s: %s reads %s, release is %s" % (r.get("platform"), r.get("file"), r.get("found"), r.get("expected"))
               for r in rows if r.get("state") == "mismatch"]
        return ("the version file at stageSha.%s disagrees with the release version (%s); close-out would tag a build "
                "that reports the wrong version. %s" % (S, "; ".join(bad) or "details unavailable", fix), data)
    bad = ["%s: %s" % (r.get("platform"), r.get("file")) for r in rows if r.get("state") != "match"]
    return ("could not verify the version file at stageSha.%s says the release version (context.version_source %s%s); "
            "make sure the build commit is in the team clone (`git fetch`), the version_sources entry has file and "
            "match_pattern, and the release has a version, then retry. If the version is wrong: %s"
            % (S, state if isinstance(state, str) else "malformed", (": " + "; ".join(bad)) if bad else "", fix), data)


def _cr_closed_by_close_out(release, cr):
    """XACA-1353-016: the GAMMA-exit CR condition for a release whose CRs were closed BY ITS OWN close-out. crClose
    (spec 13.4, before the PROD promote) moves every linked CR to cr-closed, which release_cr_feed reads as "no open CR",
    so `state == cr-completed` can never hold again at the terminal promote. Satisfied ONLY when ALL of: the feed says
    every linked CR is cr-closed (a real linkage read, so a missing/unrelated CR cannot satisfy it), the closeOut is
    bound to the CURRENT build (gammaSha == stageSha.GAMMA), and its crClose step is done. Anything less still refuses."""
    co = release.get("closeOut")
    if not (isinstance(cr, dict) and cr.get("allClosed") is True and isinstance(co, dict)):
        return False
    if _closeout_binding_gap(release) is not None:
        return False
    rec = (co.get("steps") or {}).get("crClose")
    return isinstance(rec, dict) and rec.get("status") == "done"


def _cr_closed_after_completion(cr):
    """XACA-1667-003: the GAMMA-exit CR condition for a release whose CR was closed OUTSIDE close-out (LCARS EDIT STATE,
    `kb-cr close`) AFTER it genuinely reached cr-completed. Unlike _cr_closed_by_close_out it needs no closeOut: the
    CR's own evidence is the proof. The feed (approval_providers.release_cr_feed) reads each linked cr-closed CR through
    cr_closed_after_completion (cr_completed_at present and <= cr_closed_at, no revert after it) AND cr_closed_bound_to_build (the CR's SHA is
    stageSha.CR / it completed in the current GAMMA entry; XACA-1667-012) and reports the fact as
    `closedAfterCompletion`. A CR closed without ever completing, or reverted after completing, leaves it False. Only a
    literal True counts (a truthy non-bool does not), and a non-dict feed never satisfies it."""
    return isinstance(cr, dict) and cr.get("closedAfterCompletion") is True


def pr_exempt_reason(item):
    """XACA-1641: the item's explicit PR exemption reason (non-blank str inside a prExempt dict), else None.
    Never inferred: absent or malformed means no exemption (fail-closed)."""
    pe = item.get("prExempt") if isinstance(item, dict) else None
    reason = pe.get("reason") if isinstance(pe, dict) else None
    return reason.strip() if isinstance(reason, str) and reason.strip() else None


def deliverable_items(items):
    """XACA-1641: items that count toward DEV exit. Only status == "cancelled" (exactly) leaves the set."""
    return [it for it in (items or []) if not (isinstance(it, dict) and it.get("status") == "cancelled")]


RETIRE_STAGES = ("PLANNED", "DEV")          # XACA-1642: the only stages a pre-gate release can be retired from
CLOSED_RELEASE_STATUSES = ("archived", "retired")
RETIRE_STATUSES = ("active", "in_progress", "planned", "cancelled")  # XACA-1642-018/019: the open statuses retire accepts


def _json_kind(v):
    """XACA-2004-019: the JSON name of a value's type, so a shape reason uses the same vocabulary as the repair hint
    for someone editing the JSON record ("a string", not "str"). bool is checked before the number types."""
    if v is None:
        return "null"
    if isinstance(v, bool):
        return "a boolean"
    if isinstance(v, (int, float)):
        return "a number"
    if isinstance(v, str):
        return "a string"
    if isinstance(v, (list, tuple)):
        return "an array"
    if isinstance(v, dict):
        return "an object"
    return "a %s value" % type(v).__name__


def record_shape_problems(release, *, unknown_keys=False, sha_values=True):
    """XACA-2004: one named reason per stage-record field that is not the canonical shape ([] = canonical). Covers
    what the gate's SHA/stage readers walk: release.stages and release.stageSha must be objects (or absent), and each
    stages.<STAGE> entry an object (or null). current_stage() skips a non-dict entry, so a recorded QA/PROD entry would
    otherwise be invisible. `sha_values` also names a stageSha.<STAGE> / stages.<STAGE>.sha that is set but is not a
    non-blank string (graded_sha reads it as absent). `unknown_keys` names stages keys that are not stages (retire
    only: it is an archival action and fails closed on anything unrecognised). Extracted from _retire_shape_unmet
    (XACA-1642-018/019); every shape reason names the JSON kind (_json_kind). Never raises."""
    reasons = []
    if not isinstance(release, dict):
        return ["release record has an unrecognised shape (%s)" % _json_kind(release)]
    for key in ("stages", "stageSha"):
        v = release.get(key)
        if v is not None and not isinstance(v, dict):
            reasons.append("release %s has an unrecognised shape (%s)" % (key, _json_kind(v)))
    stages = release.get("stages")
    if isinstance(stages, dict):
        if unknown_keys:
            unknown = sorted(str(k) for k in stages if k not in STAGES)
            if unknown:
                reasons.append("release stages has unknown stage key(s): %s" % ", ".join(unknown))
        for k in sorted((k for k in stages if k in STAGES), key=STAGES.index):
            if stages[k] is not None and not isinstance(stages[k], dict):
                # current_stage() skips a non-dict entry, so a recorded QA/PROD entry would otherwise be invisible.
                reasons.append("release stages.%s has an unrecognised shape (%s)" % (k, _json_kind(stages[k])))
            elif sha_values and isinstance(stages[k], dict) and not _sha_value_ok(stages[k].get("sha")):
                reasons.append("release stages.%s.sha has an unrecognised shape (%s)"
                               % (k, _json_kind(stages[k].get("sha"))))
    ss = release.get("stageSha")
    if sha_values and isinstance(ss, dict):
        for k in sorted((k for k in ss if k in STAGES), key=STAGES.index):
            if not _sha_value_ok(ss[k]):
                reasons.append("release stageSha.%s has an unrecognised shape (%s)" % (k, _json_kind(ss[k])))
    return reasons


def _sha_value_ok(v):
    """An unset SHA (None or '') or a string. Anything else is a malformed value graded_sha would silently skip."""
    return v is None or isinstance(v, str)


def _retire_shape_unmet(release, items):
    """XACA-1642-018/019: retire is an archival action, so an unrecognised shape is NOT eligible (fail closed).
    The value checks in retire_unmet read only canonical shapes; a mistyped field (stageSha as a str/list, branch as
    a dict, platforms as a list, environment 'prod') would otherwise be skipped and pass. One reason per field."""
    reasons = []
    status = release.get("status")
    if status not in RETIRE_STATUSES and status != "released" and status not in CLOSED_RELEASE_STATUSES:
        reasons.append("release status %r is not one retire recognises (%s)" % (status, ", ".join(RETIRE_STATUSES)))
    br = release.get("branch")
    if br is not None and not isinstance(br, str):
        reasons.append("release branch has an unrecognised shape (%s)" % _json_kind(br))
    st = release.get("stage")
    if st is not None and st not in STAGES:
        reasons.append("release stage %r is not a known stage" % (st,))
    reasons += record_shape_problems(release, unknown_keys=True, sha_values=False)
    plats = release.get("platforms")
    if plats is not None and not isinstance(plats, dict):
        reasons.append("release platforms has an unrecognised shape (%s)" % _json_kind(plats))
    elif isinstance(plats, dict):
        for pname in sorted(plats, key=str):
            pv = plats[pname]
            if not isinstance(pv, dict):
                reasons.append("platform %s has an unrecognised shape (%s)" % (pname, _json_kind(pv)))
            elif pv.get("environment") is not None and pv.get("environment") not in STAGES:
                reasons.append("platform %s environment %r is not a known stage" % (pname, pv.get("environment")))
    bad_items = [it for it in (items or []) if not isinstance(it, dict)]
    if bad_items:
        reasons.append("%d assigned item record(s) have an unrecognised shape" % len(bad_items))
    return reasons


def retire_unmet(release, items):
    """XACA-1642: every reason `release` cannot be RETIRED pre-gate ([] = eligible). `items` = the items whose
    releaseAssignment points at it. The rule is "nothing a gated release would have recorded is recorded": a recorded
    branch, a stage past DEV on ANY platform, a stageSha, a rollback SHA or override, or a close-out record means the
    release entered the gated flow and must leave it through the gate. Status active / in_progress / cancelled are all
    accepted (XACA-1642-015). Shared by POST /api/releases/<id>/retire and release_resume's cancelled row."""
    reasons = _retire_shape_unmet(release, items)
    if reasons:
        # Fail closed and never raise: the value checks below (current_stage, the platform walk) assume canonical
        # shapes, and a non-dict stages would raise in current_stage. A shape refusal names the field(s) and stops here.
        return reasons
    rid = release.get("id")
    status = release.get("status")
    if status == "released":
        reasons.append("release is released (closed out); its shipped record is preserved as is")
    elif status in CLOSED_RELEASE_STATUSES:
        reasons.append("release status is %s: it is already closed" % status)
    br = release.get("branch")
    if isinstance(br, str) and br.strip():
        reasons.append("release records branch %r: it entered the gated flow (retire is for pre-gate releases "
                       "with no branch); take it through the gate instead" % br)
    cur = current_stage(release)
    if cur not in RETIRE_STAGES:
        reasons.append("release is at %s: retire applies only to a release at PLANNED or DEV" % cur)
    # Review round 4: "past DEV" must not rest on current_stage() alone. It lets an explicit `stage` win over stages{}
    # (a promote-then-regress keeps stages.QA with stage=DEV) and counts an entry only with a truthy enteredAt (the
    # GAMMA-failure writer records {"status": "failed"} with none). ANY non-None stages record past DEV is refused.
    stages = release.get("stages")
    past = [k for k in STAGES if k not in RETIRE_STAGES and isinstance(stages, dict) and stages.get(k) is not None]
    if past:
        reasons.append("release records stages %s: it entered the gated flow past DEV" % ", ".join(past))
    plats = _platforms(release)
    for pname in sorted(plats):
        env = plats[pname].get("environment") if isinstance(plats[pname], dict) else None
        if env in STAGES and env not in RETIRE_STAGES and env != cur:
            reasons.append("platform %s is at %s: retire applies only when every platform is at PLANNED or DEV"
                           % (pname, env))
    sha = release.get("stageSha")
    if isinstance(sha, dict) and any(v for v in sha.values()):  # a non-dict stageSha is refused above
        reasons.append("release records stageSha %s: a gated deploy was recorded"
                       % ", ".join(sorted(k for k, v in sha.items() if v)))
    if release.get("rollbackSha"):
        reasons.append("release records rollbackSha: it reached GAMMA entry")
    if release.get("rollbackShaOverride"):
        reasons.append("release records a rollback override: a lead set its production rollback target")
    if release.get("closeOut"):
        reasons.append("release records a closeOut: its PROD close-out has started; finish it with "
                       "`kb-release close-out %s`" % rid)
    open_items = sorted((str(it.get("id")), it.get("status")) for it in (items or []) if isinstance(it, dict)
                        and it.get("status") not in ("completed", "cancelled"))
    if open_items:
        reasons.append("assigned item(s) not completed or cancelled: %s"
                       % ", ".join("%s [%s]" % (i, s or "no status") for i, s in open_items))
    return reasons


def item_blocks_dev_exit(item):
    """XACA-1641: False iff completed AND (PR merged OR a valid explicit prExempt); True otherwise (fail-closed).
    Shared by the gate, release_resume and trunk mode; lcars-ui/server.py calls it for the release view (no JS copy)."""
    if not isinstance(item, dict) or item.get("status") != "completed":
        return True
    return not (item.get("prMerged") or pr_exempt_reason(item))


def _closeout_branch_head(release, cur, ctx):
    """XACA-1698: (sha, None) | (None, why). Close-out deletes the release branch before the gated PROD promote, so
    no remote tip exists. Stand in closeOut.sha as the branch head only when the record is bound to this build and
    stage, tag and deleteBranch are done, and the REMOTE tag (ctx closeout_tag_sha, read by the server) points at
    that same sha. why is None when there is no close-out past deleteBranch (original refusal text unchanged)."""
    co = release.get("closeOut") if isinstance(release, dict) else None
    steps = co.get("steps") if isinstance(co, dict) else None
    dele = steps.get("deleteBranch") if isinstance(steps, dict) else None
    if not (isinstance(dele, dict) and dele.get("status") == "done"):
        return None, None
    br = release.get("branch")
    if not isinstance(br, str) or not br.strip():
        return None, "release records no branch"
    gap = _closeout_binding_gap(release)
    if gap is not None:
        return None, gap
    bound = _closeout_binding(co)
    if bound is None or bound[0] != cur:
        return None, "close-out is bound to stage %s, not %s" % (bound[0] if bound else None, cur)
    tag = steps.get("tag")
    if not (isinstance(tag, dict) and tag.get("status") == "done"):
        return None, "close-out tag step is not done"
    if "closeout_tag_sha" not in ctx:   # the server never looked the tag up (trunk release, or no tag applies)
        return None, "remote tag lookup not applicable (trunk release or no close-out tag lookup)"
    ver = _valid_sha(ctx.get("closeout_tag_sha"))
    if ver is None:
        return None, "remote release tag missing/unreadable"
    if ver != bound[1]:
        return None, "remote tag at %s != closeOut.sha %s" % (ver[:12], bound[1][:12])
    return bound[1], None


def _exit_conditions(release, cur, cr_on, ctx):
    """Stage-specific unmet conditions for leaving `cur` (spec 3.2), all collected."""
    r = Reasons()
    sha = _graded_sha(release, cur)
    if cur == "PLANNED":
        items = ctx.get("items")
        if items is None:
            r.append("PLANNED: cannot verify assigned items (context.items absent)")
        elif not items:
            r.append("PLANNED: at least one item must be assigned")
        vers = [p.get("version") for p in _platforms(release).values() if isinstance(p, dict)]
        if not any(str(v or "").strip() for v in vers):
            r.append("PLANNED: a version must be set (platforms.<plat>.version)")
        others = ctx.get("other_releases")
        if others is None:
            r.append("PLANNED: cannot verify version uniqueness (context.other_releases absent)")
        mine = [(pn, p["version"]) for pn, p in _platforms(release).items()
                if isinstance(p, dict) and p.get("version")]
        for o in others or []:
            if not isinstance(o, dict):
                r.append("PLANNED: malformed entry in context.other_releases")
                continue
            same_id = bool(release.get("id")) and o.get("id") == release.get("id")
            if o is release or same_id:
                continue
            op = o.get("platforms") if isinstance(o.get("platforms"), dict) else {}
            for pn, ver in mine:
                theirs = op.get(pn)
                # XACA-1859 (folds XACA-1602): the shared predicate decides whether the other release still
                # holds its version (terminal status or '-cancelled' tombstone -> it does not).
                # Equality is the parsed version (PR #1438 advisories 020/021), as in the server guard: '1.6',
                # '1.6.0' and '1.6.0-rc1' collide. Unparseable strings fall back to exact string equality.
                if not isinstance(theirs, dict) or not release_holds_version(o, theirs.get("version")):
                    continue
                mine_k, theirs_k = stored_version_key(ver), stored_version_key(theirs.get("version"))
                same = (mine_k == theirs_k) if (mine_k is not None and theirs_k is not None) \
                    else theirs.get("version") == ver
                if same:
                    r.append("PLANNED: version %s on %s already used by release %s (status: %s)"
                             % (ver, pn, o.get("id"), release_status_label(o)))
    if cur == "DEV":
        if not release.get("branch"):
            r.append("DEV: release has no branch recorded (spec 4.1)")
        items = ctx.get("items")
        if items is None:
            r.append("DEV: cannot verify item completion (context.items absent)")
        else:
            deliverable = deliverable_items(items)
            if not items:
                r.append("DEV: no items assigned")
            elif not deliverable:
                r.append("DEV: no deliverable items: all %d assigned items are cancelled" % len(items))
            for it in deliverable:
                if item_blocks_dev_exit(it):
                    r.append("DEV: item %s is not completed with its PR merged into the release branch "
                             "(or an explicit prExempt reason)" % it.get("id"))
        head = ctx.get("branch_head")
        why = None
        if not head:
            head, why = _closeout_branch_head(release, cur, ctx)   # XACA-1698
        if not head:
            r.append("DEV: cannot verify DEV deploy SHA == branch HEAD (context.branch_head absent)"
                     + ("; close-out fallback not applicable: %s" % why if why else ""))
        elif sha != head:
            if ctx.get("branch_mode") != "trunk":
                r.append("DEV: stageSha.DEV %s != release branch HEAD %s" % (sha, head))
            elif ctx.get("dev_sha_reachable") is True:
                pass   # XACA-1446-011: trunk moved past the DEV build, which is still in its history
            elif ctx.get("dev_sha_reachable") is False:
                r.append("DEV: stageSha.DEV %s is not an ancestor of trunk branch HEAD %s (history rewritten or "
                         "the build never landed on the branch)" % (sha, head))
            else:
                r.append("DEV: cannot verify stageSha.DEV %s is an ancestor of trunk branch HEAD %s "
                         "(context.dev_sha_reachable unknown; if the remote tip is newer than this clone, run "
                         "`git fetch` in the team repo and retry)" % (sha, head))
    if cur == "CR" and not cr_on:
        # XACA-1375: CR support was turned off while the release sat at CR. The CR exit conditions
        # (cr-approved, deploy window, stageSha.CR) describe a stage that no longer exists for this
        # team, so they are REPLACED by one informational reason. Promote OUT stays allowed.
        r.append(CR_SUPPORT_DISABLED_MSG, CODE_CR_SUPPORT_DISABLED, {"stage": "CR"})
    elif cur == "CR":
        cr = release.get("cr") or {}
        state = cr.get("state")
        if state == "emergency-deployed":
            # Spec 13.5: the GAMMA gate accepts emergency-deployed IN PLACE OF cr-approved.
            # Approval is retroactive on this path, so there is no approval time / deploy
            # window to wait for; the branch-HEAD == stageSha.CR check below still applies.
            pass
        else:
            if state != "cr-approved":
                r.append("CR: CR state is '%s', must be cr-approved (or emergency-deployed, spec 13.5)" % state)
            if isinstance(cr.get("staleApproval"), str) and cr["staleApproval"]:   # XACA-1349 F1
                r.append("CR: " + cr["staleApproval"])
            now, ap, win = _parse_ts(ctx.get("now")), _parse_ts(cr.get("approvedAt")), _parse_ts(cr.get("deployWindowPlanned"))
            if not (now and ap and win):
                r.append("CR: cannot verify approval time / deploy window (need context.now, cr.approvedAt, cr.deployWindowPlanned)")
            elif now < max(ap, win):
                r.append("CR: now is before max(cr_approved_at, deploy_window_planned)")
        head = ctx.get("branch_head")
        if not head or head != sha:
            r.append("CR: release branch HEAD %s != stageSha.CR %s (branch moved or unknown)" % (head, sha))
    if cur == "GAMMA" and cr_on:
        _cr = release.get("cr") or {}
        if _cr.get("state") != "cr-completed" and not _cr_closed_by_close_out(release, _cr) \
                and not _cr_closed_after_completion(_cr):
            # XACA-1667-003: when the CRs are all closed, say WHY the closure does not count (never completed /
            # reverted after completing) instead of the bare condition, so the operator is not left guessing.
            # XACA-1682: also name why an OPEN cr-completed CR is not bound to this build (completedNotBound).
            _why = [w for k in ("closedNotCompleted", "completedNotBound") for w in (_cr.get(k) or []) if isinstance(w, str)]
            r.append("GAMMA: CR must be cr-completed" + (" (%s)" % "; ".join(_why) if _why else ""),
                     CODE_GAMMA_CR_NOT_COMPLETED,
                     {"crIds": [i for i in (_cr.get("crIds") or []) if isinstance(i, str)], "state": _cr.get("state")})
    if cur == "GAMMA" and release.get("gammaFailure") is not None:
        # XACA-1349-005 QA (spec 13.3): a build that failed in GAMMA and was rolled back is never promoted to PROD, even
        # when every expected test reads PASS (the lead may have declared the failure with no FAIL record, or waived
        # the failing test afterwards) and even for a team with no CR to hold. Scoped like `kb-release test`: this
        # build, and only until the protocol regressed the release out of GAMMA (marker.regressedAt).
        gfm = release.get("gammaFailure")
        if not isinstance(gfm, dict):
            r.append("GAMMA: release.gammaFailure is malformed; refusing (fails closed)")
        elif not gfm.get("regressedAt") and str(gfm.get("gammaSha", "")).lower() == str(sha or "").lower():
            r.append("GAMMA: a GAMMA failure is recorded for this build (%s); production was rolled back. A failed build "
                     "is not promoted: finish `kb-release gamma-fail` (regress to DEV) and ship the fix under a new CR"
                     % (gfm.get("summary") or "no summary"))
    if cur in TEST_STAGES:
        rec = _stage_rec(release, cur)
        expected = rec.get("expected")
        if not _norm_expected(expected):
            if rec.get("intentionallyEmpty") is not True:
                r.append("%s: empty expected test set fails the gate unless declared intentionally empty" % cur)
        else:
            wv = rec.get("waiver")
            for _n, outcome, why in _grade(expected, inline_tests(release), sha, wv, cur):
                if outcome in ("missing", FAILED):
                    r.append("%s: %s" % (cur, why), _row_code(outcome, why),
                             {"stage": cur, "test": _n, "sha": sha})
    return r


def evaluate(release, target_stage, flow_config, *, cr_support_enabled, actor=None, context=None):
    """Promote gate. Returns {allowed, reasons[], current, target, next, actor, status}."""
    ctx = context or {}
    reasons = Reasons()
    order = enabled_stages(flow_config, cr_support_enabled=cr_support_enabled)
    cur = current_stage(release)
    nxt = None
    for why in record_shape_problems(release):
        # XACA-2004: a malformed stage record cannot be graded (graded_sha reads the field as absent), so the promote
        # is refused by naming the field rather than crashing or grading against a SHA it could not read.
        reasons.append("malformed record: %s" % why)
    if release.get("status") == STATUS_RELEASED:
        reasons.append("release is already released (terminal status); it cannot be promoted")
    if cur == "PROD":
        reasons.append("release is at PROD (terminal); nothing to promote to")
    else:
        later = [s for s in order if STAGES.index(s) > STAGES.index(cur)]
        nxt = later[0] if later else None
        if target_stage not in STAGES:
            reasons.append("unknown target stage '%s'" % target_stage)
        elif target_stage == cur:
            reasons.append("release is already at %s" % cur)
        elif STAGES.index(target_stage) < STAGES.index(cur):
            reasons.append("backward move %s -> %s refused; use regress (with a reason)" % (cur, target_stage))
        elif target_stage == "CR" and not _cr_flag(cr_support_enabled):
            reasons.append("target CR refused: CR support disabled for this team "
                           "(teamConfig.crSupport.enabled is not true); next enabled stage is %s" % nxt)
        elif target_stage not in order:
            reasons.append("target %s is disabled for this team; next enabled stage is %s" % (target_stage, nxt))
        elif target_stage != nxt:
            _skipped = [x for x in later_enabled(order, cur, target_stage) if x in MANDATORY_STAGES]
            if _skipped:
                reasons.append("mandatory stage %s skipped: next enabled stage after %s is %s, not %s"
                               % (_skipped[0], cur, nxt, target_stage),
                               CODE_MANDATORY_STAGE_SKIPPED, {"stage": _skipped[0], "skipped": _skipped})
            else:
                reasons.append("skipping refused: next enabled stage after %s is %s, not %s" % (cur, nxt, target_stage))
        _cs = deploy_confirm_stage(order)
        if target_stage == _cs and not ctx.get("deploy_confirmed"):
            reasons.append("%s: lead must explicitly confirm the production deploy" % _cs,
                           CODE_GAMMA_CONFIRM_REQUIRED, {"stage": _cs})
        reasons.extend(_exit_conditions(release, cur, cr_support_enabled, ctx))
        _pr = _production_refusal(release, order, target_stage, cur, ctx)   # XACA-1705: exit of S and PROD entry
        if _pr:
            reasons.append("PROD close-out: " + _pr[0], CODE_PRODUCTION_NOT_IN_BUILD, _pr[1])
        _vr = _version_refusal(release, order, target_stage, cur, ctx)   # XACA-1736: exit of S and PROD entry
        if _vr:
            reasons.append("PROD close-out: " + _vr[0], CODE_VERSION_SOURCE_MISMATCH, _vr[1])
        if target_stage == "PROD":
            # XACA-1353-004 (spec 13.4) + XACA-1446-003: PROD entry is the LAST act of close-out, from whichever
            # stage S is last before PROD (GAMMA, or QA/BETA/... when GAMMA is off). Keyed on the TARGET, not the
            # stage left. The release stays at S until the tag, merges and branch delete are done, so a failed
            # close-out can never leave a release at PROD with an undeleted branch / untagged production. That is
            # only true because the server treats CLOSEOUT_INCOMPLETE as a HARD refusal in BOTH gate modes
            # (XACA-1353-013); never waivable, never a warning.
            _gap = closeout_gap(release, order)
            if _gap:
                reasons.append("PROD: %s; run `kb-release close-out %s` (kb-run resumes it)" % (_gap, release.get("id") or "<REL-ID>"),
                               CODE_CLOSEOUT_INCOMPLETE, {"releaseId": release.get("id")})
    rec = _stage_rec(release, cur)
    status = derive_stage_status(dict(rec, sha=_graded_sha(release, cur)), inline_tests(release), rec.get("expected"), cur) \
        if cur in TEST_STAGES else None
    return {"allowed": not reasons.blocking(), "reasons": list(reasons), "reasonCodes": list(reasons.codes),
            "reasonData": list(reasons.data), "current": cur, "target": target_stage,
            "next": nxt, "actor": actor, "status": status,
            "strandedInCR": stranded_in_cr(release, cr_support_enabled)}


def evaluate_regress(release, target_stage, flow_config, reason, *, cr_support_enabled):
    """The only sanctioned backward move: strictly earlier enabled stage + non-blank reason."""
    reasons = []
    order = enabled_stages(flow_config, cr_support_enabled=cr_support_enabled)
    cur = current_stage(release)
    if release.get("status") == STATUS_RELEASED:
        reasons.append("release is already released (terminal status); it cannot be regressed")
    if not str(reason or "").strip():
        reasons.append("regress requires a non-empty reason")
    # XACA-2004 (PR #1524 [Test] advisory): the regress/plan writer rebuilds stages; it must never replace a malformed
    # stageSha/stages without naming it. The server re-asserts these after its XACA-0729 reconcile heal.
    reasons.extend("malformed record: %s" % why for why in record_shape_problems(release))
    if target_stage not in STAGES:
        reasons.append("unknown target stage '%s'" % target_stage)
    elif STAGES.index(target_stage) >= STAGES.index(cur):
        reasons.append("regress target %s is not strictly earlier than current stage %s" % (target_stage, cur))
    elif target_stage == "CR" and not _cr_flag(cr_support_enabled):
        # XACA-1375: nothing may ENTER CR while CR support is off, regress included.
        reasons.append("regress target CR refused: CR support disabled for this team "
                       "(teamConfig.crSupport.enabled is not true)")
    elif target_stage not in order:
        reasons.append("regress target %s is disabled for this team" % target_stage)
    return {"allowed": not reasons, "reasons": reasons, "current": cur, "target": target_stage}
