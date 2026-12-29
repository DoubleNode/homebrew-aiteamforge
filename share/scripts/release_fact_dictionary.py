#!/usr/bin/env python3
"""
release_fact_dictionary.py -- XACA-1343-001.

The engine-fact placeholder dictionary for release content profiles
(docs/release-workflow/RELEASE-LIFECYCLE.md § 11.3, "The full fact dictionary is
part of the Academy handoff") and the assembler that builds the fact set a
template renders against (§ 10.1 "Templates render ... against a fact set").

Human-readable form: docs/release-workflow/FACT-DICTIONARY.md. Its canonical
table is GENERATED from CANONICAL_FACTS (``python3 release_fact_dictionary.py
--emit-table``), so this file is the single source of truth.

Three kinds of name appear in a template, and only the first is an engine fact:

  * CANONICAL_FACTS  -- engine facts, supplied by build_fact_set().
  * CONTENT_SLOTS    -- ``content.*`` prose slots the CALLER (the CR-stage
                        drafting session, XACA-1349) supplies. Never engine facts.
  * DEPRECATED_ALIASES -- older / spec-text names that still resolve, kept for
                        compatibility. New templates must use the canonical name.

Row-level ``this.*`` fields inside ``{{#each}}`` blocks are declared in
ROW_SHAPES, keyed by the iterated array's canonical name.

Date-only deploy windows (XACA-1343-036). ``kb-cr create --deploy-window
2026-10-02`` stores ``2026-10-02T00:00:00Z`` (``_kb_cr_normalize_iso_date`` pads a
bare date to UTC midnight and the padding is not recoverable). Converting that to a
west-of-UTC team timezone shows the PREVIOUS evening, so the four window-derived facts
(``cr.scheduledWindow``, ``release.scheduledDate``, ``release.scheduledTime``,
``release.dateMMMDDYYYY``) use one rule, the same one LCARS ``_formatDeployWindow``
uses: a window whose UTC time of day is exactly 00:00:00 (seconds; sub-second is
ignored) is DATE-ONLY. Its calendar date is the UTC date, rendered as recorded with no
timezone conversion, and it has no time (``release.scheduledTime`` is ``""``,
``cr.scheduledWindow`` is the date alone). Every other value is a real instant and
converts to the team timezone. Ambiguity: a genuine 00:00Z deploy time is
indistinguishable from a padded date, because kb-cr discards the distinction at write
time. We resolve it as date-only (the safe direction: the right day, no invented
time). A deploy that really is at 00:00 UTC must be recorded at a non-midnight instant
(e.g. 00:01Z); an offset form that equals UTC midnight is date-only too.

Stdlib only; runs under /usr/bin/python3 3.9.
"""
from __future__ import annotations

import copy
import os
import re
import sys
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional, Tuple

DEFAULT_TZ = "America/Chicago"


class FactSetError(ValueError):
    """The release/CR record is malformed in a way that would make a wrong fact set.

    Raised (fail closed) instead of skipping or guessing when a row array holds a
    non-object row, an array field is not an array, or an object field (``soak``,
    ``stageSha``, ``links``, ``waiver``) is not an object. The message names the field
    and, for rows, the index, e.g. ``release.notices[0] is NoneType, expected an object``.
    There is no silent normalization: a string where an array belongs raises.
    """

# name -> {type, source, example, kinds}. ``kinds`` lists the profile kinds that
# use the fact in the Academy defaults or the Main Event seed; the fact set itself
# is one shared dict for every kind. ``source`` names the engine record field.
CANONICAL_FACTS: Dict[str, Dict[str, Any]] = {
    # ---- release.* -------------------------------------------------------
    "release.id": {"type": "string", "source": "release record `id`", "example": "REL-0042",
                   "kinds": ["cr", "testing-log", "cr-record", "notice"]},
    "release.version": {"type": "string", "source": "release record `version`", "example": "1.2.0",
                        "kinds": ["cr", "testing-log", "cr-record", "notice"]},
    "release.platform": {"type": "string",
                         "source": "release record `platform`; falls back to wiki.json `platformName`",
                         "example": "iOS", "kinds": ["cr", "testing-log", "cr-record", "notice"]},
    "release.branch": {"type": "string", "source": "release record `branch`", "example": "releases/1.2.0",
                       "kinds": ["testing-log"]},
    "release.stageSha": {"type": "string",
                         "source": "release record `stageSha[<currentStage>]` (scalar, for the current stage only)",
                         "example": "9f2c1ab", "kinds": ["testing-log"]},
    "release.currentStage": {"type": "string", "source": "release record `currentStage`", "example": "QA",
                             "kinds": ["testing-log"]},
    "release.items": {"type": "array of {id, title}",
                      "source": "release record `items`, after `excludedFromScope` (XACA-1343-006)",
                      "example": "[{\"id\": \"XYZ-12\", \"title\": \"Faster checkout\"}]",
                      "kinds": ["testing-log", "cr-record"]},
    "release.foldedItemCount": {"type": "integer",
                                "source": "count of items removed by `excludedFromScope` with action `fold`; 0 otherwise",
                                "example": "3", "kinds": ["cr"]},
    "release.scopeNote": {"type": "string",
                          "source": "release record `scopeNote`; default \"This page records release integration testing only.\" (§ 12.3)",
                          "example": "This page records release integration testing only.",
                          "kinds": ["testing-log"]},
    "release.stages": {"type": "array of {name, enteredAt, completedAt, status}",
                       "source": "release record `stages` (spec § 6.1), in stage order, timestamps ISO-8601 UTC",
                       "example": "[{\"name\": \"QA\", \"status\": \"passed\", ...}]", "kinds": ["cr-record"]},
    "release.dateMMMDDYYYY": {"type": "string",
                              "source": "CR `deploy_window_planned` date (date-only windows unshifted), else the assembly date in the team timezone, `MMM DD YYYY`",
                              "example": "Sep 28 2026", "kinds": ["cr"]},
    "release.releaseType": {"type": "string", "source": "release record `releaseType`, title-cased; default \"Release\"",
                            "example": "Release", "kinds": ["cr"]},
    "release.briefTitle": {"type": "string",
                           "source": "release record `briefTitle`, else `name`; empty if neither is set",
                           "example": "Faster checkout and fixes", "kinds": ["cr"]},
    "release.scheduledDate": {"type": "string", "source": "CR `deploy_window_planned`, date part; team timezone, except a date-only window (UTC midnight, as `kb-cr` stores `--deploy-window YYYY-MM-DD`) keeps its date unshifted",
                              "example": "Oct 02 2026", "kinds": ["cr"]},
    "release.scheduledTime": {"type": "string", "source": "CR `deploy_window_planned`, time part, team timezone; empty for a date-only window (no time was entered)",
                              "example": "06:00 AM CDT", "kinds": ["cr"]},
    # ---- cr.* ------------------------------------------------------------
    "cr.id": {"type": "string", "source": "CR record `id`", "example": "CR-0107",
              "kinds": ["cr-record", "notice"]},
    "cr.title": {"type": "string", "source": "CR record `title`", "example": "[Sep 28 2026] Release: iOS Faster checkout",
                 "kinds": ["cr-record", "notice"]},
    "cr.risk": {"type": "string", "source": "CR record `risk`", "example": "Low", "kinds": ["cr-record"]},
    "cr.scheduledWindow": {"type": "string", "source": "CR record `deploy_window_planned`, team timezone, `MMM DD YYYY hh:mm AM/PM TZ`; a date-only window (UTC midnight) renders as the bare date `MMM DD YYYY`, unshifted; an unparseable value is passed through as recorded",
                           "example": "Oct 02 2026 06:00 AM CDT", "kinds": ["cr-record", "notice"]},
    "cr.approver": {"type": "string", "source": "CR record `approver`", "example": "Change Advisory Board",
                    "kinds": ["cr-record"]},
    "cr.approvalAssumed": {"type": "boolean", "source": "CR record `approval_assumed`", "example": "true",
                           "kinds": ["cr-record"]},
    "cr.approvalBasis": {"type": "string", "source": "CR record `approval_basis`", "example": "assumed-schedule",
                         "kinds": ["cr-record"]},
    "cr.approvalExpectedAt": {"type": "string",
                              "source": "CR record `cr_approval_expected_at`, team timezone",
                              "example": "Sep 30 2026 09:00 AM CDT", "kinds": ["notice"]},
    "cr.stateHistory": {"type": "array of {state, verb, actor, timestampCT, note}",
                        "source": "CR activity log, one row per transition (row count == transition count, § 12.4)",
                        "example": "[{\"state\": \"cr-submitted\", \"verb\": \"submit\", ...}]",
                        "kinds": ["cr-record"]},
    "cr.state": {"type": "string", "source": "CR record `crState` (board), else `state`; empty with no CR",
                 "example": "cr-submitted", "kinds": ["cr-record"]},
    # ---- status.* / release.* living-page facts (XACA-1662-001) ----------
    "status.stage": {"type": "string", "source": "release record `currentStage`/`stage`; `unknown` if neither is set",
                     "example": "DEV", "kinds": ["cr-record"]},
    "status.cr": {"type": "string",
                  "source": "`<cr.id> (<cr.state>)` for the current CR; `No open CR` when the release has linked CRs but none is current (all closed/superseded/held); `No CR yet` when it has none; on a `released` release with no current CR, `<id> (<state>), closed` for each linked CR (XACA-1726-004)",
                  "example": "CR-0107 (cr-submitted)", "kinds": ["cr-record"]},
    "status.release": {"type": "string",
                       "source": "terminal state: `Released - closed out <stages.PROD completedAt, else enteredAt, team timezone>` when release `status` is `released` (XACA-1726-004); empty for every other release",
                       "example": "Released - closed out Oct 30 2026 08:43 AM CDT", "kinds": ["cr-record"]},
    "status.testingLog": {"type": "string",
                          "source": "`links.testingLog`, else the release `wikiPages[testing-log].url`; `not yet published` if neither exists",
                          "example": "https://wiki.example/x/123", "kinds": ["cr-record"]},
    "status.updatedAtUTC": {"type": "string", "source": "the assembly instant (`now`), UTC, `YYYY-MM-DD HH:MM UTC`",
                            "example": "2026-10-27 18:04 UTC", "kinds": ["cr-record"]},
    "release.stageHistory": {"type": "array of {name, enteredAtCT, completedAtCT, status}",
                             "source": "release record `stages` in stage order, timestamps in the team timezone (the display form of `release.stages`); a stage never entered has empty timestamps",
                             "example": "[{\"name\": \"DEV\", \"enteredAtCT\": \"Oct 20 2026 09:00 AM CDT\", ...}]",
                             "kinds": ["cr-record"]},
    "release.linkedCrs": {"type": "array of {id, title, state, label, current, requestUrl}",
                          "source": "the `linked_crs` the caller passes (every CR linked to the release, any state): `label` is `Held (GAMMA failure)` for a GAMMA-held CR, `Superseded` for a closed CR whose log says it was superseded, else empty; `current` is true for `cr.id`; `requestUrl` is the DPD2 CR Request page (`links.crRequestPage` or `wikiPages[cr].url`). Empty when none passed",
                          "example": "[{\"id\": \"CR-0107\", \"state\": \"cr-submitted\", ...}]", "kinds": ["cr-record"]},
    "release.crHistory": {"type": "array of {crId, state, verb, actor, timestampCT, note}",
                          "source": "append-style: every transition of EVERY linked CR (superseded and GAMMA-held included), oldest first across CRs, each CR's own order kept for ties; an unparseable timestamp sorts last. Falls back to the current CR's own log when no `linked_crs` are passed",
                          "example": "[{\"crId\": \"CR-0107\", \"state\": \"cr-submitted\", ...}]", "kinds": ["cr-record"]},
    "release.earlierRecords": {"type": "array of {crId, url}",
                               "source": "linked CRs whose `wikiPages[cr-record]` points at a page other than the release's own (frozen legacy per-CR pages, design 017 section 3); empty when the release has no handle yet",
                               "example": "[{\"crId\": \"CR-0099\", \"url\": \"https://wiki.example/x/9\"}]", "kinds": ["cr-record"]},
    # ---- links.* / prod.* ------------------------------------------------
    "links.testingLog": {"type": "string (URL)",
                         "source": "release/CR record `links.testingLog` (stored at publish, § 8.3 step 5)",
                         "example": "https://wiki.example/x/123", "kinds": ["cr", "cr-record", "notice"]},
    "links.crRecord": {"type": "string (URL)",
                       "source": "CR record `links.crRecord`, else release `links.crRecord`, else the release `wikiPages[cr-record].url` (the Release & CR Status page); empty when none",
                       "example": "https://wiki.example/x/789", "kinds": ["cr", "cr-record", "notice"]},
    "links.crRequestPage": {"type": "string (URL)", "source": "CR record `links.crRequestPage`",
                            "example": "https://wiki.example/x/456", "kinds": ["cr-record", "notice"]},
    "prod.deployedSha": {"type": "string", "source": "release record `stageSha.GAMMA`", "example": "9f2c1ab",
                         "kinds": ["cr-record"]},
    "prod.deployedAt": {"type": "string", "source": "CR record `cr_deployed_prod_at`, team timezone",
                        "example": "Oct 02 2026 06:12 AM CDT", "kinds": ["cr-record"]},
    "prod.soak2h": {"type": "string", "source": "release `soak.2h`, else result of the GAMMA test named like `soak` + `2h` as a whole token (`soak 12h` does not match; `2 h` does, `2hr` does not); \"pending\" if none",
                    "example": "PASS", "kinds": ["cr-record"]},
    "prod.soak24h": {"type": "string", "source": "as `prod.soak2h`, for `24h`", "example": "pending",
                     "kinds": ["cr-record"]},
    # ---- rollback.* (GAMMA failure, spec 13.3; XACA-1349-005) -----------
    "rollback.sha": {"type": "string",
                     "source": "the CR record's OWN `gammaFailure.rollbackSha` only -- never the release's (a new CR that supersedes a held one has no marker and renders nothing); empty if this CR has no GAMMA failure marker",
                     "example": "3c1d9e0", "kinds": ["cr-record", "notice"]},
    "rollback.summary": {"type": "string",
                         "source": "the CR record's OWN `gammaFailure.summary` only (what failed, as the lead stated it); empty if this CR has no GAMMA failure marker",
                         "example": "T+2h soak: checkout error rate above threshold", "kinds": ["cr-record", "notice"]},
    "gammaFailure.rollbackSha": {"type": "string", "source": "release record `gammaFailure.rollbackSha`; empty if none",
                                 "example": "3c1d9e0", "kinds": ["testing-log"]},
    "gammaFailure.summary": {"type": "string", "source": "release record `gammaFailure.summary`; empty if none",
                             "example": "T+2h soak: checkout error rate above threshold", "kinds": ["testing-log"]},
    "gammaFailure.failedSha": {"type": "string", "source": "release record `gammaFailure.gammaSha` (the build that failed GAMMA); empty if none",
                               "example": "9f2c1ab", "kinds": ["testing-log"]},
    "gammaFailure.active": {"type": "boolean", "source": "release carries a `gammaFailure` marker with no `regressedAt` (the failure is still in force)",
                            "example": "true", "kinds": ["testing-log"]},
    "gammaFailure.regressed": {"type": "boolean", "source": "release `gammaFailure.regressedAt` is set (history: the release has been returned to DEV, whatever build it holds now)",
                               "example": "false", "kinds": ["testing-log"]},
    # ---- stage.* (single-stage view) ------------------------------------
    "stage.name": {"type": "string", "source": "the stage being rendered (default: `release.currentStage`)",
                   "example": "QA", "kinds": ["testing-log"]},
    "stage.tests": {"type": "array of test rows",
                    "source": "release record `tests` filtered to `stage.name`, in append order, superseded rows kept",
                    "example": "[{\"n\": 1, \"result\": \"PASS\", ...}]", "kinds": ["testing-log"]},
    "stage.testsCurrent": {"type": "array of test rows",
                           "source": "the `stage.tests` rows worth rendering: top-level (no `parent`), not superseded, "
                                     "recorded at the graded SHA (`stageSha[<stage>]`, else `stages[<stage>].sha`, case-insensitive); "
                                     "`n` is the row's number in `stage.tests`. If neither is recorded, every top-level non-superseded row",
                           "example": "[{\"n\": 4, \"result\": \"PASS\", ...}]", "kinds": ["testing-log"]},
    "stage.evidenceImages": {"type": "array of {n, recordId, heading, caption, name, file, sha256}",
                             "source": "XACA-1512: one row per evidence entry of each `stage.testsCurrent` record (none for a record without `evidence`), "
                                       "in record order. A row with evidence also gets ` (evidence: N below)` appended in `notesWithEvidence` (identical to `notesWithShaAndSuperseded` otherwise). `heading` is `Row <n> evidence - <test>` on the FIRST image of a record and empty on the rest; "
                                       "`caption` is markdown-safe; `name` is the deterministic attachment filename (`<record-id>-<basename>`, sanitized) the page links as "
                                       "`attachments/<name>`; `file`/`sha256` are the recorded evidence entry. Empty when no current record has evidence",
                             "example": "[{\"n\": 4, \"heading\": \"Row 4 evidence - walk\", \"name\": \"t4-login.png\", ...}]",
                             "kinds": ["testing-log"]},
    "stage.childCount": {"type": "integer",
                         "source": "stage records omitted from `stage.testsCurrent` because they have a `parent` (jsonl child cases); counted first",
                         "example": "6400", "kinds": ["testing-log"]},
    "stage.supersededCount": {"type": "integer",
                              "source": "top-level stage records omitted because they are superseded (any SHA); counted after children",
                              "example": "5", "kinds": ["testing-log"]},
    "stage.otherShaCount": {"type": "integer",
                            "source": "top-level, non-superseded stage records omitted because they ran on a SHA other than the graded SHA; 0 when none is recorded",
                            "example": "12", "kinds": ["testing-log"]},
    "stage.omittedCount": {"type": "integer",
                           "source": "`stage.childCount` + `stage.supersededCount` + `stage.otherShaCount` (each omitted record counted once)",
                           "example": "6417", "kinds": ["testing-log"]},
    "stage.totals.automated": {"type": "integer", "source": "count of current (not superseded) Automated tests in the stage",
                               "example": "12", "kinds": ["testing-log"]},
    "stage.totals.manual": {"type": "integer", "source": "count of current Manual tests in the stage",
                            "example": "3", "kinds": ["testing-log"]},
    "stage.totals.pass": {"type": "integer", "source": "current tests with result PASS", "example": "14",
                          "kinds": ["testing-log"]},
    "stage.totals.fail": {"type": "integer", "source": "current non-PASS tests NOT covered by a waiver",
                          "example": "0", "kinds": ["testing-log"]},
    "stage.totals.waived": {"type": "integer", "source": "current non-PASS tests covered by a waiver's `tests[]`",
                            "example": "1", "kinds": ["testing-log"]},
    # ---- tests.* / waivers / notices ------------------------------------
    "tests.byStage": {"type": "array of {stage, automated, manual, pass, fail, waived}",
                      "source": "per-stage totals, same counting rules as `stage.totals.*`",
                      "example": "[{\"stage\": \"QA\", \"automated\": 12, ...}]", "kinds": ["cr-record"]},
    "tests.failuresAndReruns": {"type": "array of {failedRow, supersededByRow, stage, notes}",
                                "source": "every FAIL record; `supersededByRow` is the row number of its superseding record, empty if none (§ 12.3)",
                                "example": "[{\"failedRow\": 4, \"supersededByRow\": 7, ...}]",
                                "kinds": ["testing-log"]},
    "waivers": {"type": "array of {by, reason, ts, tests[]}",
                "source": "every `stages.<STAGE>.waiver` on the release record (spec § 6.4); `ts` is ISO-8601 UTC as recorded",
                "example": "[{\"by\": \"Lead\", \"reason\": \"Known flaky\", ...}]",
                "kinds": ["testing-log", "cr-record"]},
    "notices": {"type": "array of {ts, provider, alias, template, ok, error}",
                "source": "release/CR record `notices` (kb-notify receipts, spec § 10.1); `ts` is ISO-8601 UTC as recorded",
                "example": "[{\"alias\": \"cr-approver\", \"ok\": true, ...}]", "kinds": ["cr-record"]},
}

# Caller-supplied prose slots. NOT engine facts: build_fact_set() passes ``content``
# through untouched under the ``content`` key; the drafting session fills it.
CONTENT_SLOTS: Dict[str, str] = {
    "content.descriptionOutcomes": "Description field: user-visible outcomes.",
    "content.descriptionOutcomesShort": "Short variant of the Description field.",
    "content.reasonForChange": "Reason for change field.",
    "content.reasonForChangeShort": "Short variant of the reason field.",
    "content.testingNarrative": "Plain-language summary of testing.",
    "content.testingNarrativeFirebase": "Testing summary variant for Firebase deploys (seed-observed).",
    "content.implementationPlan": "Implementation Plan field: the PROD deployment procedure, i.e. the ordered steps we execute to release the change (not what guests will see). Engine-rendered from the profile `deploymentSteps`; a team override must be a numbered list of >= 2 steps.",
    "content.implementationPlanShort": "Short variant of the PROD deployment procedure: the ordered steps we execute to release the change.",
    "content.rollbackPlanText": "Rollback plan field.",
    "content.behindScenesLine": "Optional behind-the-scenes line (seed-observed); Academy default uses `release.foldedItemCount` instead.",
}

# alias -> canonical target. A trailing ``[]`` on either side means "the array".
DEPRECATED_ALIASES: Dict[str, str] = {
    "items[]": "release.items[]",
    "platform.name": "release.platform",
    "links.crPage": "links.crRequestPage",
    "deploy.sha": "prod.deployedSha",
    "cr.history": "cr.stateHistory[]",
    "notices.receipts": "notices[]",
}

# Fields available as ``this.<field>`` inside ``{{#each <array>}}``.
ROW_SHAPES: Dict[str, List[str]] = {
    "release.items": ["id", "title"],
    "release.stages": ["name", "enteredAt", "completedAt", "status"],
    "cr.stateHistory": ["state", "verb", "actor", "timestampCT", "note"],
    "release.stageHistory": ["name", "enteredAtCT", "completedAtCT", "status"],
    "release.linkedCrs": ["id", "title", "state", "label", "current", "requestUrl"],
    "release.crHistory": ["crId", "state", "verb", "actor", "timestampCT", "note"],
    "release.earlierRecords": ["crId", "url"],
    "stage.tests": ["n", "timestampCT", "type", "env", "test", "result", "runBy", "notes",
                    "notesWithShaAndSuperseded", "notesWithEvidence"],
    "stage.testsCurrent": ["n", "timestampCT", "type", "env", "test", "result", "runBy", "notes",
                           "notesWithShaAndSuperseded", "notesWithEvidence"],
    "stage.evidenceImages": ["n", "recordId", "heading", "caption", "name", "file", "sha256"],
    "tests.byStage": ["stage", "automated", "manual", "pass", "fail", "waived"],
    "tests.failuresAndReruns": ["failedRow", "supersededByRow", "stage", "notes"],
    "waivers": ["by", "reason", "ts", "tests"],
    "notices": ["ts", "provider", "alias", "template", "ok", "error"],
}

STAGE_ORDER = ["DEV", "QA", "ALPHA", "BETA", "CR", "GAMMA"]
DEFAULT_SCOPE_NOTE = "This page records release integration testing only."


# ---------------------------------------------------------------- helpers
def _tzinfo(name: str):
    try:
        from zoneinfo import ZoneInfo
        return ZoneInfo(name)
    except Exception:  # missing tz database: degrade to UTC rather than fail a draft
        return timezone.utc


def _parse_iso(value: Any) -> Optional[datetime]:
    if not isinstance(value, str) or not value:
        return None
    try:
        dt = datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    return dt if dt.tzinfo else dt.replace(tzinfo=timezone.utc)


def _fmt_ts(value: Any, tz: str) -> str:
    """Team-timezone display string, or the value unchanged if it is not ISO-8601."""
    dt = _parse_iso(value)
    if dt is None:
        return "" if value is None else str(value)
    return dt.astimezone(_tzinfo(tz)).strftime("%b %d %Y %I:%M %p %Z")


def _date_only(dt: datetime) -> bool:
    """True when ``dt`` is exactly 00:00:00 UTC: a kb-cr date-only window (see docstring)."""
    u = dt.astimezone(timezone.utc)
    return u.hour == 0 and u.minute == 0 and u.second == 0


def _fmt_date(value: Any, tz: str) -> Optional[str]:
    """Calendar date of a deploy window. Date-only windows keep their UTC date, unshifted."""
    dt = _parse_iso(value)
    if dt is None:
        return None
    if _date_only(dt):
        return dt.astimezone(timezone.utc).strftime("%b %d %Y")
    return dt.astimezone(_tzinfo(tz)).strftime("%b %d %Y")


def _fmt_time(value: Any, tz: str) -> Optional[str]:
    """Time of a deploy window in the team tz; None for a date-only or unparseable window."""
    dt = _parse_iso(value)
    if dt is None or _date_only(dt):
        return None
    return dt.astimezone(_tzinfo(tz)).strftime("%I:%M %p %Z")


def _fmt_window(value: Any, tz: str) -> str:
    """``cr.scheduledWindow``: date+time in the team tz, the bare date when date-only,
    the value as recorded when it is not ISO-8601."""
    dt = _parse_iso(value)
    if dt is None:
        return "" if value is None else str(value)
    if _date_only(dt):
        return _fmt_date(value, tz) or ""
    return _fmt_ts(value, tz)


def _get(rec: Optional[Dict[str, Any]], *names: str, default: Any = "") -> Any:
    """First present key among ``names`` (snake_case spec name, then camelCase)."""
    for n in names:
        if rec and rec.get(n) is not None:
            return rec[n]
    return default


def _rows(value: Any, name: str, *, allow_str: bool = False) -> List[Any]:
    """Validate a row array: every row must be an object (or, if ``allow_str``, a string).

    Fail closed: a malformed row raises FactSetError naming the array and index
    rather than being skipped, because a skipped row is a silently wrong record.
    """
    if value is None or value == []:
        return []
    if not isinstance(value, list):
        raise FactSetError("%s is %s, expected an array" % (name, type(value).__name__))
    for i, row in enumerate(value):
        if isinstance(row, dict) or (allow_str and isinstance(row, str)):
            continue
        raise FactSetError("%s[%d] is %s, expected an object" % (name, i, type(row).__name__))
    return value


def _obj(value: Any, name: str) -> Dict[str, Any]:
    """An optional object field: None reads as {}; anything else that is not an object raises.

    Deliberately not ``value or {}``: that would turn ``[]``/``""``/``0`` into an empty
    object silently.
    """
    if value is None:
        return {}
    if not isinstance(value, dict):
        raise FactSetError("%s is %s, expected an object" % (name, type(value).__name__))
    return value


def _str_list(value: Any, name: str) -> List[str]:
    """An optional array of strings (test ids). A bare string is NOT split or wrapped."""
    if value is None:
        return []
    if not isinstance(value, list):
        raise FactSetError("%s is %s, expected an array" % (name, type(value).__name__))
    for i, v in enumerate(value):
        if not isinstance(v, str):
            raise FactSetError("%s[%d] is %s, expected a string" % (name, i, type(v).__name__))
    return list(value)


def raw_tests(release: Dict[str, Any]) -> Any:
    """``release.tests`` as stored. XACA-2119: a release whose records were moved out of the board carries
    ``testsArchive`` instead (kanban-hooks/release_test_archive.py); its caller must hydrate it first. Reading it
    here as "no tests" would publish a Testing Log without rows, so that is refused."""
    tests = release.get("tests")
    if release.get("testsArchive") is not None and not tests:
        raise FactSetError("release %s: its test records are archived and were not loaded" % release.get("id"))
    return tests


def _tests(release: Dict[str, Any]) -> List[Dict[str, Any]]:
    rows = _rows(raw_tests(release), "tests")
    for i, t in enumerate(rows):  # id / supersededBy are used as dict keys: they must be hashable scalars
        for f in ("id", "supersededBy"):
            if isinstance(t.get(f), (list, dict)):
                raise FactSetError("tests[%d].%s is %s, expected a scalar" % (i, f, type(t[f]).__name__))
    return rows


def _stages(release: Dict[str, Any]) -> Dict[str, Dict[str, Any]]:
    """``stages`` mapping with each value an object (a null stage entry reads as {})."""
    st = release.get("stages")
    if st is None:
        return {}
    if not isinstance(st, dict):
        raise FactSetError("stages is %s, expected an object" % type(st).__name__)
    out = {}
    for k, v in st.items():
        if v is not None and not isinstance(v, dict):
            raise FactSetError("stages.%s is %s, expected an object" % (k, type(v).__name__))
        out[k] = v or {}
    return out


def _waiver(stage: Dict[str, Any], stage_name: str) -> Optional[Dict[str, Any]]:
    w = stage.get("waiver")
    if w is not None and not isinstance(w, dict):
        raise FactSetError("stages.%s.waiver is %s, expected an object" % (stage_name, type(w).__name__))
    if w is not None:
        _str_list(w.get("tests"), "stages.%s.waiver.tests" % stage_name)
    return w


def _gamma_failure(holder: Optional[Dict[str, Any]], label: str) -> Dict[str, Any]:
    """The `gammaFailure` marker carried by ONE record (a CR or the release), or {} when it has none.
    No fallback between records: a document describes only the failure its own record carries (XACA-1349 PR #1044
    review). The release's marker survives the regress by design (it keeps `history`), so a CR with no marker of its
    own -- notably the NEW CR that supersedes a held one -- must render NO failure narrative, not the old CR's."""
    g = (holder or {}).get("gammaFailure")
    if g is None:
        return {}
    if not isinstance(g, dict):
        raise FactSetError("%s.gammaFailure is %s, expected an object" % (label, type(g).__name__))
    return g


def _release_gamma_failure_facts(g: Dict[str, Any]) -> Dict[str, Any]:
    """Release-level failure facts for the Testing Log banner. `active` = the failure is still in force (the
    protocol has not regressed the release yet); `regressed` = it has, so the banner is history, named by the
    failed build's SHA, and stays accurate after the release re-enters GAMMA on a newer build."""
    regressed = bool(g.get("regressedAt"))
    return {"rollbackSha": str(g.get("rollbackSha") or ""), "summary": str(g.get("summary") or ""),
            "failedSha": str(g.get("gammaSha") or ""),
            "active": bool(g) and not regressed, "regressed": bool(g) and regressed}


# ----------------------------------------------------- scope-exclusion filter
class ExcludedScopeError(ValueError):
    """Malformed ``excludedFromScope`` block or item; the filter fails closed."""


_EXCLUDED_ACTIONS = ("fold", "omit")


def _item_category_tags(item: Dict[str, Any]) -> Optional[List[str]]:
    """The item's category tags, or None when it carries no category field at all."""
    found = False
    tags: List[str] = []
    for key in ("category", "categories"):
        val = item.get(key)
        if val is None:
            continue
        found = True
        vals = [val] if isinstance(val, str) else val
        if not isinstance(vals, (list, tuple)) or not all(isinstance(v, str) for v in vals):
            raise ExcludedScopeError(
                f"item {item.get('id')!r}: {key!r} must be a string or a list of strings")
        tags.extend(vals)
    return tags if found else None


def apply_excluded_from_scope(items: List[Dict[str, Any]],
                              excluded: Optional[Dict[str, Any]]) -> Tuple[List[Dict[str, Any]], int]:
    """Apply profile ``excludedFromScope`` ({categories[], action: fold|omit}).

    Returns ``(kept_items, folded_count)``. Called by build_fact_set() on the assembled
    item list before rendering. Inputs are never mutated; the returned list is new.

    Matching (an item is excluded if either rule hits):
      (a) Tag path: the item has a ``category`` (str) or ``categories`` (list of str)
          field and any tag case-insensitively equals (whitespace-trimmed) one of
          ``excluded["categories"]``.
      (b) Title fallback: the item has NO category field at all, and a configured
          category appears in its ``title`` as a case-insensitive whole word or phrase
          ("ops" does not match "Shops").
    When an item carries a category field (even an empty one) the title is never
    consulted, so one item cannot be hit twice by two mechanisms.

    Actions: ``omit`` drops matched items (folded_count stays 0); ``fold`` drops them and
    counts each into folded_count.

    No-op (items copied, count 0): ``excluded`` is None, or its ``categories`` is empty
    or absent. Fails closed with ExcludedScopeError on a non-dict block, non-list or
    non-string/blank categories, an unknown or missing ``action`` (when categories are
    given), or a non-dict item / malformed item category field.
    """
    if excluded is None:
        return list(items), 0
    if not isinstance(excluded, dict):
        raise ExcludedScopeError(f"excludedFromScope must be an object, got {type(excluded).__name__}")
    action = excluded.get("action")
    if action is not None and action not in _EXCLUDED_ACTIONS:
        raise ExcludedScopeError(
            f"excludedFromScope.action must be one of {list(_EXCLUDED_ACTIONS)}, got {action!r}")
    cats = excluded.get("categories")
    if cats is None:
        cats = []
    if not isinstance(cats, list) or not all(isinstance(c, str) and c.strip() for c in cats):
        raise ExcludedScopeError("excludedFromScope.categories must be a list of non-blank strings")
    if not cats:
        return list(items), 0
    if action is None:
        raise ExcludedScopeError("excludedFromScope.action is required when categories are given")

    wanted = {c.strip().casefold() for c in cats}
    phrases = [re.compile(r"(?<!\w)" + re.escape(c.strip()) + r"(?!\w)", re.IGNORECASE) for c in cats]
    kept: List[Dict[str, Any]] = []
    removed = 0
    for item in items:
        if not isinstance(item, dict):
            raise ExcludedScopeError(f"items must be objects, got {type(item).__name__}")
        tags = _item_category_tags(item)
        if tags is not None:
            hit = any(t.strip().casefold() in wanted for t in tags)
        else:
            title = str(item.get("title") or "")
            hit = any(p.search(title) for p in phrases)
        if hit:
            removed += 1
        else:
            kept.append(dict(item))
    return kept, (removed if action == "fold" else 0)


# ------------------------------------------------------------ assembly
def _items(release: Dict[str, Any]) -> List[Dict[str, Any]]:
    out = []
    # a bare string is the legacy title-only shorthand; any other non-object raises
    for it in _rows(release.get("items"), "items", allow_str=True):
        if isinstance(it, dict):
            row = {"id": str(it.get("id", "")), "title": str(it.get("title", ""))}
            if it.get("category") is not None:
                row["category"] = it["category"]  # carried for the -006 tag path; not part of ROW_SHAPES
            if it.get("categories") is not None:
                row["categories"] = it["categories"]  # same, list form
            out.append(row)
        else:
            out.append({"id": "", "title": str(it)})
    return out


def _stage_names(release: Dict[str, Any]) -> List[str]:
    names = list(_stages(release))
    for t in _tests(release):
        if t.get("stage") and t["stage"] not in names:
            names.append(t["stage"])
    return sorted(names, key=lambda s: STAGE_ORDER.index(s) if s in STAGE_ORDER else len(STAGE_ORDER))


def _waived_ids(release: Dict[str, Any]) -> set:
    ids = set()
    for name, st in _stages(release).items():
        for tid in (_waiver(st, name) or {}).get("tests") or []:
            ids.add(tid)
    return ids


# ------------------------------------------------------------ evidence (XACA-1512-003)
_UNSAFE_NAME_RE = re.compile(r"[^A-Za-z0-9._-]+")


def _safe_name_part(text: str, limit: int) -> str:
    out = _UNSAFE_NAME_RE.sub("_", str(text)).strip("._-")
    return out[:limit].strip("._-")


def _safe_basename(basename: str) -> str:
    """A filename-safe basename that KEEPS the extension. The stem is squashed and truncated on its own so a
    non-ASCII stem (``screenshot.png`` in another script) or an over-long one cannot swallow the dot and leave
    ``t1-png`` (an attachment with no extension is not rendered as an image)."""
    stem, dot, ext = basename.rpartition(".")
    ext = re.sub(r"[^A-Za-z0-9]+", "", ext)[:10] if dot and stem else ""
    if not ext:
        return _safe_name_part(basename, 120) or "file"
    return "%s.%s" % (_UNSAFE_NAME_RE.sub("_", stem).lstrip("._-")[:100] or "file", ext)


def evidence_caption(caption: Any, fallback: str = "") -> str:
    """A caption that cannot break ``![caption](target)`` or a table: whitespace/newlines collapse to a
    space; ``[`` ``]`` become ``(`` ``)`` (md2storage has no backslash escape in alt text, so a ``]`` would end
    the image early); ``|`` and ``\\`` become ``/``. Empty after cleaning -> ``fallback``."""
    text = " ".join(str(caption if caption is not None else "").split())
    text = (text.replace("[", "(").replace("]", ")").replace("|", "/").replace("\\", "/"))
    return text.strip() or fallback


def evidence_attachment_names(case_id: str, entries: List[Dict[str, Any]]) -> List[str]:
    """Deterministic, unique attachment filenames for one record's evidence entries.

    ``<case-id>-<basename>`` with every character outside ``[A-Za-z0-9._-]`` squashed to ``_``. Two entries
    of the SAME record that land on one name -- compared case-insensitively -- but are different files
    (``a/x.png`` vs ``b/x.png``, ``Login.png`` vs ``login.png``, or names that only differ in squashed
    characters) all get the first 8 hex of their sha256 before the extension; the same ``file`` listed
    twice -- or identical bytes under case-variant names -- shares one name (the first spelling). The result is a pure function of the record
    (id + entries), so a republish names the files identically. Valid for ``check_attachment_filename``."""
    cid = _safe_name_part(case_id, 60) or "case"
    base = []
    for e in entries:
        base.append("%s-%s" % (cid, _safe_basename(str(e["file"]).split("/")[-1])))
    # Keyed on casefold(): APFS (the local provider's default) is case-insensitive and Confluence title
    # matching is unconfirmed, so `Login.png` / `login.png` must not share a slot (PR #1189 review).
    owners: Dict[str, set] = {}
    for n, e in zip(base, entries):
        owners.setdefault(n.casefold(), set()).add(str(e["file"]))
    names = []
    for n, e in zip(base, entries):
        if len(owners[n.casefold()]) > 1:
            stem, dot, ext = n.rpartition(".")
            tag = str(e.get("sha256") or "")[:8] or "x"
            n = ("%s-%s.%s" % (stem, tag, ext)) if dot and stem else "%s-%s" % (n, tag)
        names.append(n)
    # One spelling per case-insensitive name: identical bytes under `x.png` / `X.png` upload once, so
    # every embed must use the spelling that was uploaded (the first) -- PR #1189 round-2 advisory.
    first: Dict[str, str] = {}
    return [first.setdefault(n.casefold(), n) for n in names]


def _evidence_images(cur_pairs: List[Any]) -> List[Dict[str, Any]]:
    out = []
    for n, rec in cur_pairs:
        ev = rec.get("evidence")
        if ev is None or ev == []:
            continue
        if not isinstance(ev, list) or any(
                not isinstance(e, dict) or not isinstance(e.get("file"), str) or not e.get("file")
                for e in ev):
            raise FactSetError("test record %r: evidence must be a list of {file, sha256, caption} objects"
                               % (rec.get("id"),))
        rid = str(rec.get("id") or "row%d" % n)
        label = " ".join(str(rec.get("test") or "").split())[:80]
        heading = "Row %d evidence" % n + (" - %s" % evidence_caption(label) if evidence_caption(label) else "")
        for k, (e, nm) in enumerate(zip(ev, evidence_attachment_names(rid, ev))):
            out.append({"n": n, "recordId": rid, "heading": heading if k == 0 else "",
                        "caption": evidence_caption(e.get("caption"), os.path.basename(e["file"])),
                        "name": nm, "file": e["file"], "sha256": str(e.get("sha256") or "")})
    return out


def build_stage_facts(release_record: Dict[str, Any], stage_name: str, *, tz: str = DEFAULT_TZ) -> Dict[str, Any]:
    """The ``stage`` view for one stage: name, test rows, totals.

    build_fact_set() calls this for ``release.currentStage``. A caller that
    renders one table per stage calls it per stage and sets ``facts["stage"]``.
    """
    if not isinstance(release_record, dict):  # unlike build_fact_set, None is NOT read as {}: a stage view needs a record
        raise FactSetError("release_record is %s, expected an object" % type(release_record).__name__)
    recs = [t for t in _tests(release_record) if t.get("stage") == stage_name]
    row_of = {t.get("id"): i + 1 for i, t in enumerate(recs)}
    waived = _waived_ids(release_record)
    # XACA-1511: rows worth rendering by default; stage.tests stays the full record.
    # lower(): the record endpoint compares SHAs case-insensitively, so an upper-case hex record is current
    # Same SHA the gate grades (release_gate.graded_sha): stageSha[<stage>], else stages[<stage>].sha.
    stage_rec = (release_record.get("stages") or {}).get(stage_name) if isinstance(release_record.get("stages"), dict) else None
    cur_sha = str(_obj(release_record.get("stageSha"), "release.stageSha").get(stage_name)
                  or (stage_rec.get("sha") if isinstance(stage_rec, dict) else "") or "").lower()
    cur_rows, cur_pairs, omitted = [], [], {"child": 0, "superseded": 0, "otherSha": 0}
    rows, totals = [], {"automated": 0, "manual": 0, "pass": 0, "fail": 0, "waived": 0}
    for i, t in enumerate(recs, start=1):
        sup = t.get("supersededBy")
        note = str(t.get("notes") or "")
        extra = "sha %s" % str(t.get("sha", ""))[:7] if t.get("sha") else ""
        if sup:
            extra = (extra + "; " if extra else "") + "superseded by row %s" % row_of.get(sup, sup)
        row = {
            "n": i, "timestampCT": _fmt_ts(t.get("ts"), tz), "type": t.get("type", ""),
            "env": t.get("env", ""), "test": t.get("test", ""), "result": t.get("result", ""),
            "runBy": t.get("runBy", ""), "notes": note,
            "notesWithShaAndSuperseded": (note + (" (" + extra + ")" if extra else "")).strip(),
        }
        row["notesWithEvidence"] = row["notesWithShaAndSuperseded"]   # XACA-1512-014: marker added below
        rows.append(row)
        if t.get("parent"):  # precedence child > superseded > other SHA: each omitted record counts once
            omitted["child"] += 1
        elif sup:
            omitted["superseded"] += 1
        elif cur_sha and str(t.get("sha") or "").lower() != cur_sha:
            omitted["otherSha"] += 1
        else:
            cur_rows.append(row)
            cur_pairs.append((i, t))
        if sup:
            continue  # superseded rows are shown but never counted
        totals["automated" if t.get("type") == "Automated" else "manual"] += 1
        if t.get("result") == "PASS":
            totals["pass"] += 1
        elif t.get("id") in waived:
            totals["waived"] += 1
        else:
            totals["fail"] += 1
    images = _evidence_images(cur_pairs)
    counts: Dict[int, int] = {}
    for im in images:
        counts[im["n"]] = counts.get(im["n"], 0) + 1
    for n, k in counts.items():   # only a CURRENT record with evidence gets the cue; table-safe, one line
        row = rows[n - 1]
        row["notesWithEvidence"] = (row["notesWithShaAndSuperseded"] + " (evidence: %d below)" % k).strip()
    return {"name": stage_name, "tests": rows, "totals": totals, "testsCurrent": cur_rows,
            "evidenceImages": images,
            "childCount": omitted["child"], "supersededCount": omitted["superseded"],
            "otherShaCount": omitted["otherSha"], "omittedCount": sum(omitted.values())}


def _by_stage(release: Dict[str, Any], tz: str) -> List[Dict[str, Any]]:
    out = []
    for name in _stage_names(release):
        t = build_stage_facts(release, name, tz=tz)["totals"]
        out.append(dict(stage=name, **t))
    return out


def _failures(release: Dict[str, Any], tz: str) -> List[Dict[str, Any]]:
    out = []
    for name in _stage_names(release):
        recs = [t for t in _tests(release) if t.get("stage") == name]
        row_of = {t.get("id"): i + 1 for i, t in enumerate(recs)}
        for i, t in enumerate(recs, start=1):
            if t.get("result") == "FAIL":
                sup = t.get("supersededBy")
                out.append({"failedRow": i, "supersededByRow": row_of.get(sup, "") if sup else "",
                            "stage": name, "notes": str(t.get("notes") or "")})
    return out


def _soak_token(which: str) -> "re.Pattern[str]":
    """Whole-token duration match: ``2h`` must not be found inside ``12h``/``22h``/``72h``.

    No digit may precede the number and no letter/digit may follow the ``h``, so
    ``soak2h``, ``soak-2h`` and ``soak 2 h`` match; ``soak 12h``, ``soak 124h`` (for
    24h), ``2hr`` and ``2hours`` do not.
    """
    num = which[:-1] if which.endswith("h") else which
    return re.compile(r"(?<![0-9])%s\s*h(?![a-z0-9])" % re.escape(num), re.I)


def _soak(release: Dict[str, Any], which: str) -> str:
    explicit = _obj(release.get("soak"), "soak").get(which)
    if explicit:
        return str(explicit)
    token = _soak_token(which)
    for t in _tests(release):
        name = str(t.get("test", "")).lower()
        if t.get("stage") == "GAMMA" and "soak" in name and token.search(name) and not t.get("supersededBy"):
            return str(t.get("result", "pending"))
    return "pending"


def _page_url(rec: Optional[Dict[str, Any]], doc: str) -> str:
    """``rec.wikiPages[doc].url`` or '' (tolerant; same contract as release_cr_facts.wiki_page_url, which
    this module cannot import: that module imports this one)."""
    pages = (rec or {}).get("wikiPages")
    page = pages.get(doc) if isinstance(pages, dict) else None
    url = page.get("url") if isinstance(page, dict) else None
    return url.strip() if isinstance(url, str) else ""


def _page_id(rec: Optional[Dict[str, Any]], doc: str) -> str:
    pages = (rec or {}).get("wikiPages")
    page = pages.get(doc) if isinstance(pages, dict) else None
    pid = page.get("pageId") if isinstance(page, dict) else None
    return pid.strip() if isinstance(pid, str) else ""


def _cr_log_rows(cr: Dict[str, Any], tz: str, label: str) -> List[Dict[str, Any]]:
    """One display row per transition in a CR's ``activity_log`` (the shape cr.stateHistory uses)."""
    return [{"state": e.get("to", e.get("state", "")), "verb": e.get("verb", ""), "actor": e.get("actor", ""),
             "timestampCT": _fmt_ts(e.get("ts"), tz), "note": str(e.get("note") or ""),
             "_ts": e.get("ts")}
            for e in _rows(_get(cr, "activity_log", "activityLog", default=None), label)]


def _cr_state(cr: Dict[str, Any]) -> str:
    return str(_get(cr, "crState", "state"))


def _cr_label(cr: Dict[str, Any], log: List[Dict[str, Any]]) -> str:
    g = cr.get("gammaFailure")
    if _cr_state(cr) == "cr-held" and isinstance(g, dict) and g.get("at"):
        return "Held (GAMMA failure)"
    if _cr_state(cr) == "cr-closed" and any("supersed" in (r["note"] or "").lower() for r in log):
        return "Superseded"
    return ""


def _linked_cr_facts(linked: List[Dict[str, Any]], cr: Dict[str, Any], rel: Dict[str, Any],
                     tz: str) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]], List[Dict[str, Any]]]:
    """(linkedCrs rows, crHistory rows, earlierRecords rows) for the living release status page."""
    cur_id = cr.get("id", "")
    rel_page = _page_id(rel, "cr-record")
    rows, hist, earlier = [], [], []
    for i, lc in enumerate(linked):
        lc = _obj(lc, "linked_crs[%d]" % i)
        log = _cr_log_rows(lc, tz, "linked_crs[%d].activity_log" % i)
        lk = _obj(lc.get("links"), "linked_crs[%d].links" % i)
        cid = lc.get("id", "")
        rows.append({"id": cid, "title": lc.get("title", ""), "state": _cr_state(lc),
                     "label": _cr_label(lc, log), "current": bool(cid) and cid == cur_id,
                     "requestUrl": str(_get(lk, "crRequestPage", default="") or _page_url(lc, "cr"))})
        for n, r in enumerate(log):
            hist.append(dict(r, crId=cid, _n=(i, n)))
        pid = _page_id(lc, "cr-record")
        if rel_page and pid and pid != rel_page:
            earlier.append({"crId": cid, "url": _page_url(lc, "cr-record")})

    def key(r):
        dt = _parse_iso(r["_ts"]) if isinstance(r["_ts"], str) else None
        return (dt is None, dt or datetime.max.replace(tzinfo=timezone.utc), r["_n"])

    hist.sort(key=key)
    return rows, [{k: r[k] for k in ROW_SHAPES["release.crHistory"]} for r in hist], earlier


def build_fact_set(release_record: Dict[str, Any], cr_record: Optional[Dict[str, Any]] = None, *,
                   content: Optional[Dict[str, Any]] = None, tz: str = DEFAULT_TZ,
                   platform_name: str = "", now: Optional[datetime] = None,
                   excluded_from_scope: Optional[Dict[str, Any]] = None,
                   linked_crs: Optional[List[Dict[str, Any]]] = None) -> Dict[str, Any]:
    """Assemble the fact set a template renders against.

    ``linked_crs`` (XACA-1662): every CR linked to the release, in the same adapted shape as
    ``cr_record`` (release_cr_facts.cr_record_for_facts, with ``activity_log`` rows). It feeds the living
    release status page (``release.linkedCrs`` / ``release.crHistory`` / ``release.earlierRecords``) so
    superseded and GAMMA-held CRs stay on the one page. None / [] is valid (a release with no CR yet).

    ``release_record`` is required; ``cr_record`` may be None (a release with no CR
    yet), in which case every ``cr.*`` string is empty and ``cr.stateHistory`` is [].
    ``content`` is the caller's prose slots, passed through under ``content``.
    ``platform_name`` is the wiki.json ``platformName`` fallback for ``release.platform``.
    ``excluded_from_scope`` is the profile's ``excludedFromScope`` block, forwarded to
    apply_excluded_from_scope() (XACA-1343-006).
    Inputs are never mutated (``content`` is deep-copied too).

    Malformed input fails closed: a non-object row in ``tests``, ``notices`` (release or
    CR), the CR activity log or ``stages``, a non-array where an array belongs (including
    ``stages.X.waiver.tests`` as a string, never split into characters), or a non-object
    ``soak``/``stageSha``/``links``/``waiver``/record raises FactSetError naming the
    field and index. ``items`` additionally accepts a bare string as a title-only row.
    Date-only deploy windows: see the module docstring.
    """
    rel = _obj(copy.deepcopy(release_record), "release_record")
    cr = _obj(copy.deepcopy(cr_record), "cr_record")
    if content is not None and not isinstance(content, dict):
        raise FactSetError("content is %s, expected an object" % type(content).__name__)
    _tests(rel)
    _stages(rel)
    now = now or datetime.now(timezone.utc)
    window = _get(cr, "deploy_window_planned", "deployWindowPlanned")
    current = str(_get(rel, "currentStage", "stage"))

    items, folded = apply_excluded_from_scope(_items(rel), excluded_from_scope)
    rel_links, cr_links = _obj(rel.get("links"), "release.links"), _obj(cr.get("links"), "cr.links")
    stage_sha = _obj(rel.get("stageSha"), "release.stageSha")

    history = [{
        "state": e.get("to", e.get("state", "")), "verb": e.get("verb", ""), "actor": e.get("actor", ""),
        "timestampCT": _fmt_ts(e.get("ts"), tz), "note": str(e.get("note") or ""),
    } for e in _rows(_get(cr, "activity_log", "activityLog", default=None), "cr.activity_log")]

    if linked_crs is not None and not isinstance(linked_crs, list):
        raise FactSetError("linked_crs is %s, expected an array" % type(linked_crs).__name__)
    linked_rows, cr_hist, earlier = _linked_cr_facts(linked_crs or [], cr, rel, tz)
    if not linked_crs and cr.get("id"):  # no list passed: the one CR we do have
        cr_hist = [dict(h, crId=cr["id"]) for h in history]
    testing_url = str(_get(cr_links, "testingLog", default=_get(rel_links, "testingLog"))
                      or _page_url(rel, "testing-log"))
    cr_record_url = str(_get(cr_links, "crRecord", default=_get(rel_links, "crRecord"))
                        or _page_url(rel, "cr-record"))
    request_url = str(_get(cr_links, "crRequestPage", default=_get(rel_links, "crRequestPage"))
                      or _page_url(cr, "cr"))
    if cr.get("id"):
        cr_summary = "%s (%s)" % (cr["id"], _cr_state(cr) or "state unknown")
    elif linked_rows:
        cr_summary = "No open CR"
    else:
        cr_summary = "No CR yet"
    released = str(rel.get("status") or "") == "released"
    if released and not cr.get("id") and linked_rows:
        # XACA-1726-004: a closed-out release has no open CR by design; say which CRs closed, not "No open CR".
        cr_summary = "; ".join("%s (%s), closed" % (r["id"], r["state"] or "state unknown") for r in linked_rows)
    release_state = ""
    if released:
        prod = _stages(rel).get("PROD", {})
        when = _fmt_ts(prod.get("completedAt") or prod.get("enteredAt"), tz)
        release_state = "Released - closed out %s" % when if when else "Released"

    waivers = []
    for sname, st in _stages(rel).items():
        w = _waiver(st, sname)
        if w:
            waivers.append({"by": w.get("by", ""), "reason": w.get("reason", ""), "ts": w.get("ts", ""),
                            "tests": _str_list(w.get("tests"), "stages.%s.waiver.tests" % sname)})

    notices = [{"ts": n.get("ts", ""), "provider": n.get("provider", ""), "alias": n.get("alias", ""),
                "template": n.get("template", ""), "ok": bool(n.get("ok")), "error": str(n.get("error") or "")}
               for n in _rows(rel.get("notices"), "release.notices") + _rows(cr.get("notices"), "cr.notices")]

    facts: Dict[str, Any] = {
        "release": {
            "id": rel.get("id", ""), "version": rel.get("version", ""),
            "platform": rel.get("platform") or platform_name,
            "branch": rel.get("branch", ""),
            "stageSha": stage_sha.get(current, ""),
            "currentStage": current, "items": items, "foldedItemCount": folded,
            "scopeNote": _get(rel, "scopeNote", default=DEFAULT_SCOPE_NOTE),
            "stages": [{"name": n, "enteredAt": _stages(rel)[n].get("enteredAt", ""),
                        "completedAt": _stages(rel)[n].get("completedAt") or "",
                        "status": _stages(rel)[n].get("status", "")}
                       for n in _stage_names(rel) if n in _stages(rel)],
            "stageHistory": [{"name": n, "enteredAtCT": _fmt_ts(_stages(rel)[n].get("enteredAt"), tz),
                              "completedAtCT": _fmt_ts(_stages(rel)[n].get("completedAt"), tz),
                              "status": _stages(rel)[n].get("status", "")}
                             for n in _stage_names(rel) if n in _stages(rel)],
            "linkedCrs": linked_rows, "crHistory": cr_hist, "earlierRecords": earlier,
            "dateMMMDDYYYY": _fmt_date(window, tz) or now.astimezone(_tzinfo(tz)).strftime("%b %d %Y"),
            "releaseType": str(_get(rel, "releaseType", default="Release")).title(),
            "briefTitle": str(_get(rel, "briefTitle", "name")),
            "scheduledDate": _fmt_date(window, tz) or ("" if window is None else str(window)),
            "scheduledTime": _fmt_time(window, tz) or "",
        },
        "cr": {
            "id": cr.get("id", ""), "title": cr.get("title", ""), "risk": cr.get("risk", ""),
            "scheduledWindow": _fmt_window(window, tz), "approver": cr.get("approver", ""),
            "approvalAssumed": bool(_get(cr, "approval_assumed", "approvalAssumed", default=False)),
            "approvalBasis": _get(cr, "approval_basis", "approvalBasis"),
            "approvalExpectedAt": _fmt_ts(_get(cr, "cr_approval_expected_at", "approvalExpectedAt", default=None), tz),
            "stateHistory": history,
            "state": _cr_state(cr),
        },
        "status": {
            "stage": current or "unknown", "cr": cr_summary, "release": release_state,
            "testingLog": testing_url or "not yet published",
            "updatedAtUTC": now.astimezone(timezone.utc).strftime("%Y-%m-%d %H:%M UTC"),
        },
        "links": {
            "testingLog": testing_url,
            "crRecord": cr_record_url,
            "crRequestPage": request_url,
        },
        "prod": {
            "deployedSha": stage_sha.get("GAMMA", ""),
            "deployedAt": _fmt_ts(_get(cr, "cr_deployed_prod_at", "deployedProdAt", default=None), tz),
            "soak2h": _soak(rel, "2h"), "soak24h": _soak(rel, "24h"),
        },
        "rollback": {   # the CR's OWN marker only (cr-record / notice); never the release's
            "sha": str(_gamma_failure(cr, "cr").get("rollbackSha") or ""),
            "summary": str(_gamma_failure(cr, "cr").get("summary") or ""),
        },
        "gammaFailure": _release_gamma_failure_facts(_gamma_failure(rel, "release")),
        "stage": build_stage_facts(rel, current, tz=tz),
        "tests": {"byStage": _by_stage(rel, tz), "failuresAndReruns": _failures(rel, tz)},
        "waivers": waivers,
        "notices": notices,
        "content": copy.deepcopy(dict(content or {})),
    }
    return facts


# --------------------------------------------------------------- aliases
def _strip_arr(path: str) -> str:
    return path[:-2] if path.endswith("[]") else path


def _lookup(facts: Dict[str, Any], path: str) -> Any:
    cur: Any = facts
    for part in path.split("."):
        cur = cur[part]
    return cur


def _assign(facts: Dict[str, Any], path: str, value: Any) -> None:
    parts = path.split(".")
    cur = facts
    for part in parts[:-1]:
        cur = cur.setdefault(part, {})
        if not isinstance(cur, dict):
            return  # alias path runs through an array (notices.receipts): use rewrite_aliases()
    cur.setdefault(parts[-1], value)  # never overwrite a real fact with an alias


def resolve_aliases(facts: Dict[str, Any]) -> Dict[str, Any]:
    """Return a copy of ``facts`` with every deprecated alias path also populated.

    ``items[]`` becomes the top-level key ``items``. Aliases whose path runs through an
    array (``notices.receipts``) cannot be represented on the facts; use
    rewrite_aliases() on the template source, which covers every alias. Bracket forms inside a token (``{{items[].title}}``)
    are not renderer syntax and are not supported; use ``{{#each items}}``.
    """
    out = copy.deepcopy(facts)  # the nested setdefault in _assign must never reach the caller's dicts
    for alias, target in DEPRECATED_ALIASES.items():
        try:
            _assign(out, _strip_arr(alias), copy.deepcopy(_lookup(out, _strip_arr(target))))
        except (KeyError, TypeError):
            continue
    return out


_TOKEN_RE = re.compile(r"\{\{(\s*(?:#each\s+|#if\s+)?)([^{}\s?]+)(\??\s*)\}\}")


def rewrite_aliases(template_text: str) -> str:
    """Rewrite deprecated alias paths in a template's SOURCE to canonical paths.

    Handles every alias, including ones that run through an array
    (``notices.receipts``). ``this.*`` and unknown names are left alone.
    """
    pairs = [(_strip_arr(a), _strip_arr(t)) for a, t in DEPRECATED_ALIASES.items()]

    def sub(m):
        path = m.group(2)
        for a, t in pairs:
            if path == a or path.startswith(a + "."):
                path = t + path[len(a):]
                break
        return "{{%s%s%s}}" % (m.group(1), path, m.group(3))

    return _TOKEN_RE.sub(sub, template_text)


# ------------------------------------------------------------ doc table
def emit_table() -> str:
    """Markdown table of CANONICAL_FACTS, embedded verbatim in FACT-DICTIONARY.md."""
    lines = ["| Fact | Type | Source (engine record field) | Example | Used by kinds |",
             "| --- | --- | --- | --- | --- |"]
    for name, d in CANONICAL_FACTS.items():
        esc = lambda s: str(s).replace("|", "\\|")
        lines.append("| `%s` | %s | %s | `%s` | %s |" % (
            name, esc(d["type"]), esc(d["source"]), esc(d["example"]).replace("`", "'"), ", ".join(d["kinds"])))
    return "\n".join(lines)


if __name__ == "__main__":
    if "--emit-table" in sys.argv:
        print(emit_table())
    else:
        print(__doc__)
