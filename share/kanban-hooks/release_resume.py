"""
release_resume.py -- `kb-run <REL-ID>`: resume dispatcher + release worktree attach (XACA-1350-003/004,
spec RELEASE-LIFECYCLE 5.1 / 5.2 / 3.3).

Stdlib only, py3.9-safe. resume_plan() is PURE (no I/O, no clock unless `now` is omitted): the release record plus a
few pre-resolved facts in, a structured plan out. It never re-implements a rule: the gate's own grader
(release_gate._grade -- the "current record" rule of spec 6.4) decides passed/failed/missing, and the PLANNED / GAMMA
questions are asked of release_gate.evaluate. NEVER re-runs a record that is still current: a test with a current
PASS is not in any `run` list.

CLI (`kb-run` calls it; the session prompt embeds its text):
  plan      --release R --kanban-dir D [--repo-dir G] [--json]   print the resume plan
  worktree  --release R --kanban-dir D --repo-dir G --worktree-dir W   attach to / create the release worktree

Exit codes: 0 ok | 2 usage/config, no branch (PLANNED), branch not found | 4 release not found.
"""
import argparse
import glob
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone

import release_branches
import release_gate as G
import release_test_archive
from release_runner import RunnerError, _git

AUTO_SOURCES = ("QA", "ALPHA", "BETA")      # spec 3.3 rule 2: QA->ALPHA, ALPHA->BETA, BETA->CR, and with disabled gaps
AUTO_TARGETS = ("ALPHA", "BETA", "CR")
_OFFSET = re.compile(r"T\+([0-9]+)([hm])")


def auto_edge(cur, flow_config, cr_support_enabled):
    """The stage an auto-promote from `cur` would enter, or None. Spec 3.3: only from QA/ALPHA/BETA, only into
    the NEXT enabled stage, and only if that is ALPHA/BETA/CR. Never DEV->QA, never into GAMMA/PROD, never from CR."""
    if cur not in AUTO_SOURCES:
        return None
    order = G.enabled_stages(flow_config, cr_support_enabled=cr_support_enabled)
    later = [s for s in order if G.STAGES.index(s) > G.STAGES.index(cur)]
    return later[0] if later and later[0] in AUTO_TARGETS else None


def _eq(a, b):
    return bool(a) and bool(b) and str(a).lower() == str(b).lower()


def _slots(scheduled, tests, sha, t0, now):
    """GAMMA soak slots: one per (scheduled provider, offset). A slot is DONE once every test of that provider has a
    current record stamped at or after dueAt (the record carries no 'which slot' field, so time is the only key)."""
    cur = G._current_index(tests, "GAMMA", sha)
    out = []
    for p in scheduled or ():
        for off in p.get("schedule") or ():
            m = _OFFSET.fullmatch(str(off))
            if not m or t0 is None:
                out.append({"provider": p["provider"], "offset": off, "dueAt": None, "status": "unknown"})
                continue
            due = t0 + (timedelta(hours=int(m.group(1))) if m.group(2) == "h" else timedelta(minutes=int(m.group(1))))
            names = p.get("tests") or []
            done = bool(names) and all(
                n in cur and (G._parse_ts(cur[n].get("ts")) or t0 - timedelta(days=1)) >= due for n in names)
            out.append({"provider": p["provider"], "offset": off, "dueAt": due.isoformat(),
                        "status": "done" if done else ("due" if now >= due else "waiting")})
    return out


def resume_plan(release, *, flow_config, cr_support_enabled, items=None, other_releases=None, manual_tests=(),
                scheduled=(), cr=None, branch_head=None, now=None, board=None, production=None, version=None):
    """-> plan dict {release, stage, stageSha, branch, row, action, headline, lines[], offer, run{}}.

    row = the spec 5.2 table row (malformed-record (XACA-2004: a bad stage field, named; never an offer) | planned | dev-items-open | dev-deploy-pending | tests-running | tests-failed |
    cr-draft-not-approved | cr-submitted | gamma-soak-pending) or one of the follow-on rows the table implies
    (stage-passed, gamma-ready, gamma-passed, gamma-cr-unbound (XACA-1682), closeout-ready, cr-stage-incomplete, cr-held, gamma-failed, stage-sha-missing, branch-missing (XACA-1738), terminal,
    cancelled / closed (XACA-1642-014: status outranks stage; a retire-eligible cancelled release offers `kb-release retire`)).
    action = what the session does next. `items` [{id,title,status,prMerged}], `scheduled` [{provider, schedule[],
    tests[], note?}] (note, XACA-2002: an interpreter-preflight refusal or listing problem, shown on the GAMMA rows),
    `cr` {id, crState, draftApproved, feed} (feed = approval_providers.release_cr_feed) are pre-resolved by
    the loader; None means "could not read" and fails closed. `board` (optional) only feeds the
    PLANNED hint's branch name (XACA-1524); None = default releaseConfig.
    `production` (XACA-1705-003, optional) = {"inBuild": True|False|None, "check": None|"client-merge"|"same-branch"} as
    the loader resolved it (the SAME two facts the server hands the gate as production_in_build / production_check);
    None = not evaluated (no repo to ask), which adds nothing. At the close-out stage it feeds the gate's own
    PRODUCTION_NOT_IN_BUILD refusal into the row as a next-action hint.
    `version` (XACA-1736, optional) = the `version_source` fact (release_version_source.version_source_fact) as the
    loader resolved it, the same fact the server hands the gate; None = not evaluated, which adds nothing. At the
    close-out stage it feeds the gate's own VERSION_SOURCE_MISMATCH refusal into the row as a next-action hint."""
    now = now or datetime.now(timezone.utc)
    cur, rid = G.current_stage(release), release.get("id")
    sha = G.graded_sha(release, cur)
    tests = release_test_archive.inline_tests(release) or []
    plan = {"release": rid, "stage": cur, "stageSha": sha, "branch": release.get("branch"), "row": None, "action": None,
            "headline": "", "lines": [], "offer": None, "edge": None,
            "run": {"missingAutomated": [], "manualRemaining": [], "manualFirst": None, "soakDue": [], "all": False}}

    def done(row, action, headline, *lines, offer=None):
        plan.update(row=row, action=action, headline=headline, offer=offer)
        plan["lines"].extend(ln for ln in lines if ln)
        return plan

    def promote_offer(target, **kw):
        return dict({"promote": target, "confirmDeploy": target == G.deploy_confirm_stage(
            G.enabled_stages(flow_config, cr_support_enabled=cr_support_enabled))}, **kw)

    def production_hint():
        """XACA-1705-003: the close-out rows' hint when the gate would refuse PRODUCTION_NOT_IN_BUILD. Uses the gate's own
        refusal (G._production_refusal: same skips, same bound-record exemption) so the plan and the gate cannot disagree."""
        if not isinstance(production, dict):
            return None
        ctx = {"production_in_build": production.get("inBuild")}
        if production.get("check"):
            ctx["production_check"] = production["check"]
        try:
            order = G.enabled_stages(flow_config, cr_support_enabled=cr_support_enabled)
            ref = G._production_refusal(release, order, "PROD", cur, ctx)
        except ValueError:
            return None
        if not ref:
            return None
        s = G.closeout_stage(order)
        if production.get("inBuild") is False:
            return ("PRODUCTION_NOT_IN_BUILD: production has commits the build lacks, so close-out must NOT run yet "
                    "(it would tag a build that drops them). Next: regress to the stage before %s (or DEV), merge production "
                    "into the integration/release branch, re-record stageSha.%s on a SHA that contains production, "
                    "then re-run `kb-release close-out %s`. [%s]" % (s, s, rid, ref[0]))
        return ("PRODUCTION_NOT_IN_BUILD: could not verify production is contained in the build, so close-out must NOT "
                "run yet. Next: fetch the production ref / `git submodule update --init` in the release clone, "
                "then re-run `kb-release close-out %s`. [%s]" % (rid, ref[0]))

    def version_hint():
        """XACA-1736: the close-out rows' hint when the gate would refuse VERSION_SOURCE_MISMATCH. Uses the gate's own
        refusal (G._version_refusal: same skip, same tag-done exemption) so the plan and the gate cannot disagree."""
        if not isinstance(version, dict):
            return None
        try:
            ref = G._version_refusal(release, G.enabled_stages(flow_config, cr_support_enabled=cr_support_enabled),
                                     "PROD", cur, {"version_source": version})
        except ValueError:
            return None
        if not ref:
            return None
        return ("VERSION_SOURCE_MISMATCH: close-out must NOT run yet (it would tag a build whose version file does not "
                "say the release version). [%s]" % ref[0])

    # XACA-1642-014: the release STATUS outranks its stage. A cancelled release is never promoted (resume offered a DEV
    # promote for cancelled REL-2026-Q4-044), and an archived/retired record is closed. When a cancelled release meets
    # the retire rule (G.retire_unmet: the endpoint's own predicate), the next move is the lead's retire, not a promote.
    status = release.get("status")
    if status in G.CLOSED_RELEASE_STATUSES:
        return done("closed", "none", "Release is %s (closed): nothing to resume." % status)
    # XACA-2004: a stage record the gate cannot read (stageSha / stages as a str or list, a non-object stages.<STAGE>,
    # a non-string SHA) used to raise AttributeError out of graded_sha. Name every bad field and offer nothing: the
    # stage and SHA this plan would act on are not trustworthy, so no promote, deploy or test run is suggested.
    shape = G.record_shape_problems(release)
    if shape:
        plan["stageSha"] = None
        return done("malformed-record", "fix-record",
                    "MALFORMED RECORD: %d stage field(s) are not the shape the gate reads; nothing is offered until "
                    "they are repaired." % len(shape),
                    *["malformed: " + r for r in shape],
                    "Repair the named field(s) on the release record (stageSha and stages are objects keyed by stage; "
                    "each stages.<STAGE> is an object; each SHA is a string), then re-run `kb-release resume %s`."
                    % rid)
    if status == "cancelled":
        unmet = G.retire_unmet(release, items) if items is not None else ["cannot read the assigned items"]
        if not unmet:
            return done("cancelled", "offer-retire",
                        "CANCELLED: never promoted or resumed. Every assigned item is completed or cancelled and no "
                        "gated record exists, so the lead can retire it (archive; items keep their assignment).",
                        # Usage order (--reason first). The XACA-1350 G4 guard tokenises with shlex (XACA-2003), so
                        # the flags after the quoted reason are still checked against kb-release-retire.
                        "Preview:  kb-release retire %s --reason \"<why>\" --actor <lead> --dry-run" % rid,
                        "Retire:   kb-release retire %s --reason \"<why>\" --actor <lead>" % rid)
        return done("cancelled", "none", "CANCELLED: never promoted or resumed; it is not retire-eligible yet.",
                    *["retire unmet: " + r for r in unmet])
    if cur == "PROD":
        return done("terminal", "none", "Release is at PROD (terminal): nothing to resume.")
    if cur == "PLANNED":
        v = G.evaluate(release, "DEV", flow_config, cr_support_enabled=cr_support_enabled,
                       context={"items": items, "other_releases": other_releases})
        if v["allowed"]:
            return done("planned", "offer-dev-promote", "PLANNED: assignment and version checks pass.",
                        "Offer the DEV promote; it %s and records branch/branchBaseSha."
                        % release_branches.planned_branch_label(release, board),
                        offer=promote_offer("DEV"))
        return done("planned", "fix-planning", "PLANNED: the DEV promote would be refused.",
                    *["unmet: " + r for r in v["reasons"]])
    if release_branches.branchless_past_planned(release, board):   # shared with item-branch (XACA-1738)
        # XACA-1738: past PLANNED with no recorded branch (a report-mode promote that advanced on a failed cut).
        # Checked BEFORE the items: every PR for this release would otherwise target the integration branch.
        return done("branch-missing", "replan-and-repromote",
                    "%s: no release branch is recorded, so the release's PRs would target the integration branch."
                    % cur,
                    "Send it back to PLANNED and promote again so the branch is cut and recorded:",
                    "  kb-release plan %s --reason \"branch cut failed at the DEV promote; re-cutting\"" % rid,
                    "  kb-release promote %s --to DEV" % rid)
    if cur == "DEV":
        deliv = G.deliverable_items(items)
        bad = [it for it in deliv if G.item_blocks_dev_exit(it)]
        exempt = [it for it in deliv if not G.item_blocks_dev_exit(it) and not it.get("prMerged")]
        notes = ["PR-exempt: %s -- %s" % (it.get("id"), G.pr_exempt_reason(it)) for it in exempt]
        if items is None or not deliv or bad:
            if items is None:
                head = "cannot read the assigned items"
            elif not items:
                head = "no items are assigned"
            elif not deliv:
                head = "no deliverable items: all %d assigned items are cancelled" % len(items)
            else:
                head = "open items (work them in their own item sessions):"
            lines = [head]
            lines += ["  %s [%s] %s  PR merged into release branch: %s" % (
                it.get("id"), it.get("status"), it.get("title", ""), "yes" if it.get("prMerged") else "no") for it in bad]
            # A completed item blocks only for want of a PR record: name the two ways to supply one.
            lines += ["  fix %s: kb-backlog pr-merged %s <PR#>  (it has a merged PR)  OR  "
                      "kb-backlog no-pr %s --reason \"<evidence>\"  (it never had one)" % ((it.get("id"),) * 3)
                      for it in bad if it.get("status") == "completed" and not it.get("prMerged")]
            return done("dev-items-open", "report-items", "DEV: items are still open.", *(lines + notes))
        if not sha:
            return done("dev-deploy-pending", "offer-dev-deploy",
                        "DEV: every item is completed and either merged or exempted from a PR, but no DEV deploy is recorded."
                        + ("  [%s]" % "; ".join(notes) if notes else ""),   # headline, not lines: exempt items are not "open"
                        "Offer the DEV deploy from the release branch (the lead confirms), then run the DEV tests.",
                        # XACA-1915: the recorder. It RECORDS the deploy (stageSha.DEV = the remote branch tip);
                        # it does not deploy. Without it `kb-release test` refuses ("release has no stageSha.DEV").
                        "After deploying the release-branch tip to DEV, record it: "
                        "kb-release deploy-dev %s --reason \"<why>\" [--actor <lead>]" % rid,
                        "Then run:  kb-release test %s" % rid)
    if cur == "CR":
        return _cr_row(release, plan, done, promote_offer, cr, branch_head, flow_config, cr_support_enabled, now)
    if not sha:
        return done("stage-sha-missing", "record-stage-sha", "%s: stageSha.%s is not recorded." % (cur, cur),
                    "Nothing can run or be graded without it (release_stage_cli refuses). Branch HEAD: %s" % branch_head)

    gf = release.get("gammaFailure")
    if cur == "GAMMA" and gf is not None and (not isinstance(gf, dict) or (
            not gf.get("regressedAt") and _eq(gf.get("gammaSha"), sha))):
        return done("gamma-failed", "finish-gamma-fail", "GAMMA failed for this build and production was rolled back.",
                    "Run: kb-release gamma-fail %s --status (the protocol is resumable); no further GAMMA tests run." % rid)

    st = G._stage_rec(release, cur)
    stale = bool(st.get("expectedSha")) and not _eq(st.get("expectedSha"), sha)
    expected = [] if stale else st.get("expected")
    rows = G._grade(expected, tests, sha, st.get("waiver"), cur) if G._norm_expected(expected) else []
    soak = _slots(scheduled, tests, sha, G._parse_ts(st.get("deployedAt") or st.get("enteredAt")), now) \
        if cur == "GAMMA" else []
    plan["run"]["soakDue"] = sorted({s["provider"] for s in soak if s["status"] == "due"})
    sched_names = {n for p in scheduled or () for n in p.get("tests") or ()}
    # XACA-2002: why a scheduled provider's row is a `<p>::harness` entry, or why its run will be refused here. Shown
    # on every GAMMA row that sends the session to run tests (a broken listing leaves its tests "automated", not soak).
    notes = ["soak %s: %s" % (p["provider"], p["note"]) for p in scheduled or () if p.get("note")] \
        if cur == "GAMMA" else []
    if not rows and st.get("intentionallyEmpty") is not True:
        plan["run"]["all"] = True
        return done("tests-running", "run-tests", "%s: the expected test set is not recorded for %s." % (cur, sha[:12]),
                    "Run the stage providers (kb-release test); they record the expected set first.", *notes)
    failed = [(n, why) for n, o, why in rows if o == "failed"]
    missing = [n for n, o, _ in rows if o == "missing"]
    if failed:
        return done("tests-failed", "await-fix-or-waiver", "%s: %d expected test(s) failed." % (cur, len(failed)),
                    *["FAIL %s: %s" % f for f in failed],
                    "Wait for a fix to land (new SHA via kb-release new-sha) or a lead waiver (kb-release waive). "
                    "Do not re-run records that are current.")
    manual = [n for n in missing if n in set(manual_tests)]
    auto = [n for n in missing if n not in set(manual_tests) and n not in sched_names]
    plan["run"].update(missingAutomated=auto, manualRemaining=manual, manualFirst=manual[0] if manual else None)
    if auto or manual:
        lines = ["run only the %d automated test(s) with no current record (kb-release test --only-missing)"
                 % len(auto)] if auto else []
        if manual:
            lines.append("manual walkthrough resumes at the first unanswered case: %s (%d remaining)" % (manual[0], len(manual)))
        return done("tests-running", "run-tests" if auto else "walkthrough",
                    "%s: %d expected test(s) have no current record." % (cur, len(auto) + len(manual)), *lines, *notes)
    if any(s["status"] != "done" for s in soak) or (cur == "GAMMA" and set(missing) & sched_names):
        lines = ["soak %s %s: %s%s" % (s["provider"], s["offset"], s["status"],
                                       " (due %s)" % s["dueAt"] if s["dueAt"] else "") for s in soak]
        lines += notes
        return done("gamma-soak-pending", "soak", "GAMMA: soak checks are pending.", *lines,
                    *(["run the due checks: kb-release test --include-scheduled --provider <name>"]
                      if plan["run"]["soakDue"] else ["none is due yet; show the due times above and end the session"]))
    nxt = [s for s in G.enabled_stages(flow_config, cr_support_enabled=cr_support_enabled)
           if G.STAGES.index(s) > G.STAGES.index(cur)]
    edge = auto_edge(cur, flow_config, cr_support_enabled)
    status = "waived" if any(o == "waived" for _n, o, _w in rows) else "passed"
    plan["edge"] = edge
    if edge:
        return done("stage-passed", "chain", "%s %s: the auto-promote chain continues into %s." % (cur, status, edge))
    # XACA-1446-015: close-out guidance keys on S = closeout_stage(order), the last enabled stage before PROD (GAMMA
    # with it, else BETA/ALPHA/QA/DEV), never on GAMMA alone. A GAMMA-off plan would otherwise say "GAMMA-ready" or
    # offer a bare PROD promote the gate refuses until the close-out has run.
    try:
        s_stage = G.closeout_stage(G.enabled_stages(flow_config, cr_support_enabled=cr_support_enabled))
    except ValueError:
        s_stage = None
    if cur != "GAMMA" and cur == s_stage:
        return done("closeout-ready", "offer-closeout", "%s %s: PROD close-out is next (%s is the last stage before PROD)."
                    % (cur, status, cur),
                    production_hint(), version_hint(),
                    ("Run `kb-release close-out %s` (tag, merges, branch delete, CR close, then the gated promote); PROD is "
                     "the deploy-confirm stage, so only a lead (releaseConfig.leads) can run it; the gate refuses a bare "
                     "promote until it is done." % rid)
                    if release.get("branch") else
                    "PROD is the deploy-confirm stage: the lead confirms the production deploy with the session promote.",
                    offer=promote_offer("PROD") if nxt else None)
    if cur == "GAMMA" and cr_support_enabled and isinstance(cr, dict) and cr.get("id") \
            and cr.get("crState") in ("deployed-prod", "emergency-deployed"):
        # XACA-1703: the GAMMA gate also wants the CR cr-completed, and nothing but close-out completes it. A bare
        # promote would be refused (GAMMA_CR_NOT_COMPLETED), so no promote is offered here. A plan built without the
        # classification (completable/stuck absent) treats `cr` itself as the one completable CR.
        ready = cr["completable"] if isinstance(cr.get("completable"), list) else [cr]
        stuck = [x for x in (cr.get("stuck") or []) if isinstance(x, dict)]
        names = ", ".join("%s (%s)" % (x["id"], x["crState"]) for x in ready)
        ids = ", ".join(str(x["id"]) for x in ready)
        if ready and not stuck:
            return done("gamma-cr-complete-pending", "offer-closeout",
                        "GAMMA %s: CR %s %s and not yet cr-completed; the PROD promote is refused until %s."
                        % (status, names, "is" if len(ready) == 1 else "are", "it is" if len(ready) == 1 else "they are"),
                        production_hint(), version_hint(),
                        "`kb-release close-out %s` completes %s for you (it runs `kb-cr complete`), then tags, merges and "
                        "promotes; do not run the promote by hand." % (rid, ids))
        why = "; ".join("CR %s (%s): %s" % (x["id"], x["crState"], x.get("why") or
                        {"unbound": "belongs to an earlier build, not the current GAMMA build",
                         "other": "is not in a state close-out accepts (cr-completed, cr-rejected or cr-closed)",
                         "missing": "is listed on the release but not on the board"}.get(x.get("kind"), "cannot be completed"))
                        for x in stuck)
        head = ("GAMMA %s: CR %s deployed and not yet cr-completed, but `kb-release close-out %s` will refuse to complete "
                "%s until the other linked CR(s) are fixed; the PROD promote is refused until then."
                % (status, names, rid, "it" if len(ready) == 1 else "them")) if ready else \
               ("GAMMA %s: a deployed CR is not yet cr-completed and `kb-release close-out %s` cannot complete it; the PROD "
                "promote is refused until the CR is cr-completed." % (status, rid))
        return done("gamma-cr-complete-pending", "offer-closeout", head, production_hint(), version_hint(),
                    "Close-out completes CRs all-or-nothing, so fix first: %s. Then re-run `kb-release close-out %s`; do "
                    "not run the promote by hand." % (why or "no completable CR", rid))
    if cur == "GAMMA" and cr_support_enabled and isinstance(cr, dict) and isinstance(cr.get("feed"), dict):
        # XACA-1682: the GAMMA gate refuses a completed CR (open or closed) that is not bound to this build. Use the
        # gate's own CR predicates so the plan and the gate agree; only act when the feed names a reason.
        feed = cr["feed"]
        why = [w for k in ("completedNotBound", "closedNotCompleted") for w in (feed.get(k) or []) if isinstance(w, str)]
        if why and feed.get("state") != "cr-completed" and not G._cr_closed_by_close_out(release, feed) \
                and not G._cr_closed_after_completion(feed):
            return done("gamma-cr-unbound", "fix-cr",
                        "GAMMA %s: the linked CR is not this build's completed CR; the PROD promote is refused." % status,
                        "Why: %s." % "; ".join(why),
                        "Close the earlier build's CR superseded (`kb-cr close <CR> --reason \"superseded\" "
                        "--force-close`), then `kb-release regress %s --to CR --reason \"<why>\"` and `kb-release cr-stage %s` "
                        "so the current build gets its own CR; do not run the promote by hand." % (rid, rid))
    if cur == "GAMMA":
        return done("gamma-passed", "offer-promote", "GAMMA %s: offer the PROD promote (session promote)." % status,
                    production_hint(), version_hint(),
                    # XACA-1353-004: a branch-per-release release enters PROD only through the close-out
                    ("Close-out is the PROD entry: run `kb-release close-out %s` (tag, merges, branch delete, CR close, "
                     "then the gated promote); the gate refuses a bare promote until it is done." % rid)
                    if release.get("branch") else "",
                    offer=promote_offer("PROD") if nxt else None)
    if cur in AUTO_SOURCES:   # no auto edge and not GAMMA: the next enabled stage is GAMMA/PROD (a CR team always has an edge)
        return done("gamma-ready", "offer-promote", "%s %s: GAMMA-ready (no CR stage for this team)." % (cur, status),
                    "GAMMA needs the lead to confirm a production deploy: wait for the session promote.",
                    offer=promote_offer(nxt[0]) if nxt else None)
    return done("stage-passed", "offer-promote", "%s %s: the next move is a deliberate session promote." % (cur, status),
                "DEV -> QA is never automatic: the lead declares the release feature-complete."
                if cur == "DEV" else "", offer=promote_offer(nxt[0]) if nxt else None)


def _cr_row(release, plan, done, promote_offer, cr, branch_head, flow_config, cr_on, now):
    rid, cr = release.get("id"), cr or {}
    state = cr.get("crState")
    if not cr.get("id"):
        return done("cr-draft-not-approved", "cr-stage", "CR: no open CR is linked yet.",
                    "Run: kb-release cr-stage %s (reuses or creates the CR, drafts it, stops for the lead's approval)." % rid)
    if state == "cr-held":
        return done("cr-held", "hold", "CR %s is held: the GAMMA gate stays closed." % cr["id"],
                    "Resume with kb-cr resume <CR> (returns to exactly held_from), or close it with kb-cr close <CR> --force-close "
                    "--reason \"<why>\" (a release-linked CR's close is refused without --force-close until close-out runs; spec 13.2).")
    if state == "cr-drafted" and not cr.get("draftApproved"):
        return done("cr-draft-not-approved", "present-draft", "CR %s: draft is not approved." % cr["id"],
                    "Re-present the draft for the lead's approval (kb-release cr-stage %s stops at the approval step); "
                    "the lead records it with kb-cr approve-draft." % rid)
    if state in (None, "cr-drafted", "cr-published"):
        return done("cr-stage-incomplete", "cr-stage", "CR %s: stage flow is not finished (state %s)." % (cr["id"], state),
                    "Run: kb-release cr-stage %s (every step detects that it already happened)." % rid)
    feed = cr.get("feed") or {}
    lines = ["CR %s state: %s" % (cr["id"], state),
             "cr_approval_expected_at: %s" % (feed.get("cr_approval_expected_at") or "none (manual approval)"),
             "approved at: %s" % (feed.get("approvedAt") or "not yet")]
    ctx = {"now": now.isoformat(), "deploy_confirmed": True, "items": [], "other_releases": []}
    if branch_head:
        ctx["branch_head"] = branch_head
    v = G.evaluate(dict(release, cr=feed), "GAMMA", flow_config, cr_support_enabled=cr_on, context=ctx)
    if v["allowed"]:
        return done("cr-submitted", "offer-promote", "CR submitted and the GAMMA gate can pass.", *lines,
                    offer=promote_offer("GAMMA"))
    return done("cr-submitted", "await-cr-approval", "CR submitted: the GAMMA gate cannot pass yet.", *lines,
                *["unmet: " + r for r in v["reasons"]])


def format_plan(plan):
    out = ["Release %s  stage %s  row=%s  action=%s" % (plan["release"], plan["stage"], plan["row"], plan["action"]),
           plan["headline"]] + [ln for ln in plan["lines"] if ln]
    if plan.get("offer"):
        o = plan["offer"]
        out.append("Offer: kb-release promote %s --to %s%s" % (plan["release"], o["promote"],
                                                               " --confirm-deploy (ask the lead first)" if o["confirmDeploy"] else ""))
    return "\n".join(out)


# ------------------------------------------------------------------ loading (the only I/O)
def _is_member(item, rel, release_id):
    """XACA-1834: a batch release (kind "batch") owns its batchItems; any other release owns its releaseAssignment items.
    Same rule as release_orchestrator.is_member (kept local: this module does not import the orchestrator)."""
    if not isinstance(item, dict):
        return False
    if isinstance(rel, dict) and rel.get("kind") == "batch":
        return item.get("id") in [b for b in rel.get("batchItems") or [] if isinstance(b, str)]
    ra = item.get("releaseAssignment")
    return isinstance(ra, dict) and ra.get("releaseId") == release_id


def find_release(kanban_dir, release_id):
    """-> (board_path, board, release). RunnerError when absent. Archived test records are loaded into the returned
    release, which is then a copy: `board` keeps the pointer (XACA-2119)."""
    for path in sorted(glob.glob(os.path.join(kanban_dir, "*-board.json"))):
        with open(path, "r", encoding="utf-8") as fh:
            board = json.load(fh)
        for r in board.get("releases") or []:
            if r.get("id") == release_id:
                try:
                    return path, board, release_test_archive.hydrate(r, kanban_dir)
                except release_test_archive.TestArchiveError as e:
                    raise RunnerError(str(e))
    raise RunnerError("release %s not found under %s" % (release_id, kanban_dir))


def _production_fact(rel, rc, crsupport, repo_dir):
    """XACA-1705-003: {"inBuild", "check"} for resume_plan, resolved the way the server resolves the gate facts
    (lcars-ui/server.py _build_gate_context / _production_in_build): `check` is the affirmative skip (client-merge /
    same-branch), `inBuild` is release_branches.production_contained_in against the bound (else stageSha.<S>) sha.
    None when it cannot matter (not at the close-out stage / PROD, no branch, or no repo to ask: the plan then adds
    nothing, it never invents a refusal). A malformed releaseConfig yields check=None, inBuild=None (the check applies)."""
    if not repo_dir or not (isinstance(rel.get("branch"), str) and rel["branch"]):
        return None
    try:
        cfg = release_branches.effective_branches(rc)
    except ValueError:
        return {"inBuild": None, "check": None}
    if cfg["mode"] == "client-merge":
        return {"inBuild": None, "check": "client-merge"}
    if cfg["production"] == cfg["integration"]:
        return {"inBuild": None, "check": "same-branch"}
    cr_on = isinstance(crsupport, dict) and crsupport.get("enabled") is True
    try:
        s_stage = G.closeout_stage(G.enabled_stages(rc.get("flowConfig") or {}, cr_support_enabled=cr_on))
    except ValueError:
        return None
    if G.current_stage(rel) != s_stage:
        return None
    # XACA-1705-012: the bound sha counts only for a valid, current record bound to S (the gate's exemption rule).
    bound = None
    if isinstance(rel.get("closeOut"), dict) and G._closeout_binding_gap(rel) is None:
        bound = G._closeout_binding(rel.get("closeOut"))
        if bound is not None and bound[0] != s_stage:
            bound = None
    sha = bound[1] if bound else G.graded_sha(rel, s_stage)
    return {"inBuild": release_branches.production_contained_in(repo_dir, cfg["production"], sha), "check": None}


def _version_fact(rel, rc, crsupport, repo_dir, team):
    """XACA-1736: the `version_source` fact for resume_plan, resolved the way the server resolves it
    (lcars-ui/server.py _version_source_fact): the team's version_sources, the file read AT the bound (else
    stageSha.<S>) sha. None when it cannot matter (not at the close-out stage S, no repo or team to ask): the plan then
    adds nothing, it never invents a refusal. Never raises."""
    if not repo_dir or not team:
        return None
    cr_on = isinstance(crsupport, dict) and crsupport.get("enabled") is True
    try:
        s_stage = G.closeout_stage(G.enabled_stages(rc.get("flowConfig") or {}, cr_support_enabled=cr_on))
    except ValueError:
        return None
    if G.current_stage(rel) != s_stage:
        return None
    try:
        import aiteamforge_paths as _ap
        import release_closeout as _rc
        import release_version_source as _vs
        return _vs.team_fact(rel, _rc.bound_sha(rel, s_stage), team, _ap.read_config_view(), repo_dir,
                             _ap.get_team_version_sources, release_branches.file_at_sha)
    except Exception:  # noqa: BLE001 -- unreadable config: the server's gate is still the enforcement
        return {"state": "unknown", "sha": None, "platforms": []}


def _scheduled_row(p, repo_dir, kanban_dir, run, environ):
    """XACA-2002: one GAMMA soak row {provider, schedule, tests[, note]} for a scheduled automated provider.
    Lists with the interpreter the XACA-1800 preflight resolves (include_scheduled=True), exactly like
    `kb-release test --include-scheduled` would, so a venv-first PATH does not collapse the row to `<p>::harness`.
    A preflight refusal never raises: the listCommand is still resolved on its own when it can be, and the refusal
    text (plus any listing problem) goes in `note`. No `note` key when there is nothing to say. Read-only."""
    from release_runner import LIST_KEY, PreflightError, build_expected, preflight, resolve_interpreter
    notes, found = [], {}
    try:
        found = preflight([p], repo_dir=repo_dir, environ=environ, run=run, include_scheduled=True)
    except PreflightError as e:
        notes.append(str(e))
        # The run command is refused; the listing may still have a usable python. preflight raises without returning
        # what it resolved, so the listCommand is probed a second time here (refusal path only; bounded per candidate).
        try:
            res = resolve_interpreter(p, repo_dir=repo_dir, environ=environ, run=run, field="listCommand")
        except Exception:  # noqa: BLE001 -- best effort: fall back to the un-resolved listing
            res = None
        if res and res.get("interpreter"):
            found = {LIST_KEY % p.get("name"): res}
    except Exception as e:  # noqa: BLE001 -- the plan must still render; kb-release test names the cause
        notes.append("interpreter preflight could not run: %s" % e)
    names, problems = build_expected([p], repo_dir=repo_dir, kanban_dir=kanban_dir, run=run, environ=environ,
                                     interpreters=found)
    notes += [pr for pr in problems if pr not in notes]
    row = {"provider": p["name"], "schedule": p["schedule"],
           "tests": [e if isinstance(e, str) else e["test"] for e in names]}
    if notes:
        row["note"] = "; ".join(notes)
    return row


def load_plan(kanban_dir, release_id, repo_dir=None, now=None, *, run=subprocess.run, environ=None):
    """-> the resume plan for `release_id`. Read-only. `run`/`environ` (XACA-2002) feed only the scheduled-provider
    listing (its interpreter preflight and listCommand); tests pass fakes, callers keep the defaults."""
    from release_providers import load_providers, providers_for_stage
    from release_runner import build_expected
    path, board, rel = find_release(kanban_dir, release_id)
    rc = board.get("releaseConfig") if isinstance(board.get("releaseConfig"), dict) else {}
    cs = (board.get("teamConfig") or {}).get("crSupport")
    cr_on = isinstance(cs, dict) and cs.get("enabled") is True
    now = now or datetime.now(timezone.utc)
    cur = G.current_stage(rel)
    items = [{"id": it.get("id"), "title": it.get("title"), "status": it.get("status"), "prMerged": it.get("prMerged"),
              "prExempt": it.get("prExempt")}
             for it in board.get("backlog") or [] if _is_member(it, rel, release_id)]
    head = None
    if repo_dir and rel.get("branch"):
        head = release_branches.branch_tip(repo_dir, rel["branch"])   # remote tip; local refs lag/absent (XACA-1352-018)
    manual, sched = [], []
    try:
        provs = providers_for_stage(load_providers(os.path.join(kanban_dir, "config", "test-providers.json")), cur)
    except Exception:  # noqa: BLE001 -- no/invalid config: the plan still renders; kb-release test names the cause
        provs = []
    for p in provs:
        if p.get("kind") == "manual":
            manual += [e if isinstance(e, str) else e["test"] for e in build_expected([p], repo_dir=None, kanban_dir=kanban_dir)[0]]
        elif p.get("schedule") and repo_dir:
            sched.append(_scheduled_row(p, repo_dir, kanban_dir, run, environ))
    cr = None
    if cur == "GAMMA" and cr_on:   # XACA-1703: a deployed-prod CR still needs `kb-cr complete` before the promote
        import approval_providers as ap
        # Same classification close-out acts on (gamma-completable-crs), so this row never promises a completion the
        # engine will refuse: `completable` = what close-out will complete; `stuck` = why it will refuse instead.
        try:
            cls = ap.gamma_cr_classify(board, rel)
        except Exception:  # noqa: BLE001 -- unreadable linkage: say nothing rather than promise
            cls = []
        done_ = [{"id": c, "crState": st} for k, c, st, _w in cls if k == "completable"]
        stuck = [{"id": c, "crState": st, "kind": k, "why": w} for k, c, st, w in cls if k != "completable"]
        pend = [c for c in cls if c[0] in ("completable", "unbound", "blocked")]   # a deployed CR exists
        if pend:
            first = (done_ or [{"id": pend[0][1], "crState": pend[0][2]}])[0]
            cr = {"id": first["id"], "crState": first["crState"], "completable": done_, "stuck": stuck}
        else:
            # XACA-1682: no deployed CR pending, so the gate reads the feed. Carry it so the plan can see a completed
            # CR that is not this build's and not offer a promote the gate refuses.
            cr = {"id": None, "crState": None, "feed": ap.release_cr_feed(board, rel, now.isoformat())}
    if cur == "CR" and cr_on:
        import approval_providers as ap
        from release_cr_stage import is_gamma_held, RETIRED_STATES
        crs, _missing = ap._linked_crs(board, rel)
        open_crs = [c for c in crs if c.get("crState") not in RETIRED_STATES and not is_gamma_held(c)]
        if open_crs:
            c = open_crs[0]
            cr = {"id": c["id"], "crState": c.get("crState"),
                  "draftApproved": bool((c.get("timestamps") or {}).get("cr_draft_approved_at")),
                  "feed": ap.release_cr_feed(board, rel, now.isoformat())}
    plan = resume_plan(rel, flow_config=rc.get("flowConfig") or {}, cr_support_enabled=cr_on, items=items,
                       other_releases=board.get("releases") or [], manual_tests=manual, scheduled=sched, cr=cr,
                       branch_head=head, now=now, board=board, production=_production_fact(rel, rc, cs, repo_dir),
                       version=_version_fact(rel, rc, cs, repo_dir, rel.get("team") or board.get("team")))
    plan["name"] = rel.get("name")
    return plan


def ensure_worktree(release, repo_dir, worktree_dir, *, run=subprocess.run, board=None):
    """Attach to the worktree already on release.branch, else create one at worktree_dir from that branch (local, or the
    remote-tracking ref). -> (path, "attached"|"created"). Never defaults to develop and never switches branches."""
    branch = release.get("branch")
    if not isinstance(branch, str) or not branch.strip() or branch.startswith("-"):
        if release_branches.is_trunk_planned(release, board):   # XACA-1528: no "uses develop ... refusing develop"
            raise RunnerError("release %s has no branch recorded: a PLANNED release has none. In trunk mode the DEV "
                              "promote records the integration branch %s as the release branch (nothing is cut); "
                              "this session will not attach to it before then. Promote to DEV first."
                              % (release.get("id"), release_branches.integration_branch_name(board)))
        raise RunnerError("release %s has no branch recorded: a PLANNED release has none (the DEV promote %s). "
                          "Refusing to fall back to %s; promote to DEV first."
                          % (release.get("id"), release_branches.planned_branch_label(release, board),
                             release_branches.integration_branch_name(board)))
    path = None
    for ln in _git(run, repo_dir, "worktree", "list", "--porcelain").splitlines():
        if ln.startswith("worktree "):
            path = ln[9:]
        elif ln == "branch refs/heads/" + branch and path:
            return path, "attached"
    if os.path.exists(worktree_dir):
        raise RunnerError("%s exists but is not a worktree on %s; move it aside or remove it (never auto-removed)"
                          % (worktree_dir, branch))
    def has(ref):
        try:
            _git(run, repo_dir, "rev-parse", "--verify", "--quiet", ref + "^{commit}")
            return True
        except RunnerError:
            return False
    if not has("refs/heads/" + branch):
        remotes = _git(run, repo_dir, "remote").split()
        for rm in remotes:   # best effort: a release cut on another machine is only on the remote
            try:
                _git(run, repo_dir, "fetch", "--quiet", rm, "+refs/heads/%s:refs/remotes/%s/%s" % (branch, rm, branch))
            except RunnerError:
                pass
        found = [rm for rm in remotes if has("refs/remotes/%s/%s" % (rm, branch))]
        if not found:
            raise RunnerError("branch %s (release.branch) exists neither locally nor on any remote; push or fetch it" % branch)
        _git(run, repo_dir, "worktree", "add", "-b", branch, worktree_dir, "%s/%s" % (found[0], branch))
        return worktree_dir, "created"
    _git(run, repo_dir, "worktree", "add", worktree_dir, branch)
    return worktree_dir, "created"


def main(argv=None):
    ap_ = argparse.ArgumentParser(description="kb-run <REL-ID> resume plan / worktree (XACA-1350)")
    sub = ap_.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--release", required=True)
    p.add_argument("--kanban-dir", required=True)
    p.add_argument("--repo-dir", default=None)
    p.add_argument("--json", action="store_true")
    w = sub.add_parser("worktree")
    w.add_argument("--release", required=True)
    w.add_argument("--kanban-dir", required=True)
    w.add_argument("--repo-dir", required=True)
    w.add_argument("--worktree-dir", required=True)
    a = ap_.parse_args(argv)
    try:
        if a.cmd == "plan":
            plan = load_plan(a.kanban_dir, a.release, a.repo_dir)
            print(json.dumps(plan) if a.json else format_plan(plan))
        else:
            _p, _b, rel = find_release(a.kanban_dir, a.release)
            path, how = ensure_worktree(rel, a.repo_dir, a.worktree_dir, board=_b)
            print("%s\t%s" % (how, path))
    except RunnerError as e:
        print("release_resume: %s" % (e,), file=sys.stderr)
        return 4 if "not found under" in str(e) else 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
