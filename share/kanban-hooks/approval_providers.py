"""
approval_providers.py -- CR approval-provider strategy interface (XACA-1348, spec 9).

Pure module: stdlib only, py3.9-safe (zoneinfo is stdlib from 3.9). No hidden clock:
every time-dependent function takes `now` explicitly.

A provider is a strategy object:
    name                         str
    applies_to(cr)               -> bool
    compute_expected(cr, profile)-> ISO-8601 UTC string ("...Z") | None

Providers:
    manual            compute_expected -> None (a human approves; nothing is auto-computed)
    assumed-schedule  spec 9.1: next meeting day strictly AFTER the local submit date, at
                      approveAt wall-clock in the team's IANA tz (DST-correct via zoneinfo,
                      NEVER a fixed UTC offset)
    wiki-signal       reserved for future clients; selecting it raises ProviderError

Profile (assumed-schedule): {"tz": "America/Chicago", "meetingDays": ["Mon","Wed"],
                             "approveAt": "12:00", "approver": "Charles Price, per assumption"}
meetingDays accepts 3-letter or full English day names, case-insensitive.

Output instants are UTC with a `Z` suffix (e.g. 2026-11-02T18:00:00Z). Input timestamps may
carry `Z` or a numeric offset; a naive timestamp is rejected (ambiguous). py3.9
fromisoformat rejects `Z`, so it is normalised here.

Board-level core (XACA-1348-005) -- the ONE implementation of the assumed-approval rules:
    stamp_assumed_approvals(board, now, actor, cr_ids, events) mutates a board dict in place;
    set_expected_approval(board, cr_id)                        computes cr_approval_expected_at.
Per-team profile: board.teamConfig.crSupport.approval =
    {provider: manual|assumed-schedule|wiki-signal, tz, meetingDays, approveAt, approver}.
Absent -> manual (nothing is ever assumed). Malformed -> ProviderError, nothing is stamped.
kb-cr.sh takes the board lock, runs the `stamp-board` / `set-expected` CLI modes below under
it (kanban-helpers' _kb_jq_atomic_write) and appends the returned events to the CR activity
log with its own writer; it has NO copy of the rules.

CR timestamps live under cr["timestamps"] on a board record; readers here fall back to the
top level so flat dicts keep working.

CLI (JSON on stdout, message on stderr + nonzero exit on error):
    approval_providers.py compute       --provider NAME --submitted ISO [--profile-json JSON]
    approval_providers.py should-stamp  --cr-json JSON --now ISO
    approval_providers.py stamp-payload --cr-json JSON --profile-json JSON --now ISO
    approval_providers.py stamp-board   --board FILE --now ISO [--cr-id ID ...] [--actor A]
                                        [--events-out FILE] [--dry-run]   (board JSON on stdout)
    approval_providers.py set-expected  --board FILE --cr-id ID           (board JSON on stdout)
"""
import argparse
import copy
import json
import os
import re
import sys
from datetime import datetime, time, timedelta, timezone

try:
    from zoneinfo import ZoneInfo, ZoneInfoNotFoundError
except ImportError:  # pragma: no cover - py<3.9
    ZoneInfo = None
    ZoneInfoNotFoundError = Exception

BASIS_ASSUMED = "assumed-schedule"
STATE_SUBMITTED = "cr-submitted"

_DAYS = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")   # index == date.weekday()
_FULL = {"monday": 0, "tuesday": 1, "wednesday": 2, "thursday": 3,
         "friday": 4, "saturday": 5, "sunday": 6}
_HHMM = re.compile(r"([01][0-9]|2[0-3]):([0-5][0-9])")


class ProviderError(Exception):
    """Bad input, unknown provider, or a reserved/unimplemented provider."""


def cr_ts(cr, key):
    """A CR timestamp: cr["timestamps"][key], falling back to cr[key]. "" / None -> None."""
    if not isinstance(cr, dict):
        return None
    t = cr.get("timestamps")
    v = t.get(key) if isinstance(t, dict) else None
    if not v:
        v = cr.get(key)
    return v or None


# -- time helpers -------------------------------------------------------------

def parse_iso(value, field="timestamp"):
    """Parse ISO-8601 to an AWARE datetime. Accepts `Z`; rejects naive values."""
    if not isinstance(value, str) or not value.strip():
        raise ProviderError("%s: expected an ISO-8601 string, got %r" % (field, value))
    s = value.strip()
    if s[-1] in "zZ":
        s = s[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(s)
    except ValueError:
        raise ProviderError("%s: not ISO-8601: %r" % (field, value))
    if dt.tzinfo is None:
        raise ProviderError("%s: timestamp has no timezone (use Z or an offset): %r" % (field, value))
    return dt


def to_iso_z(dt):
    """Aware datetime -> UTC ISO string with `Z`, second precision."""
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _zone(tz):
    if not isinstance(tz, str) or not tz:
        raise ProviderError("profile.tz: required IANA zone name (e.g. America/Chicago)")
    if ZoneInfo is None:
        raise ProviderError("zoneinfo unavailable (python >= 3.9 required)")
    try:
        return ZoneInfo(tz)
    except (ZoneInfoNotFoundError, ValueError, OSError):
        raise ProviderError("profile.tz: unknown IANA zone %r" % (tz,))


def _meeting_weekdays(days):
    if not isinstance(days, (list, tuple)) or not days:
        raise ProviderError('profile.meetingDays: non-empty list required, e.g. ["Mon","Wed"]')
    out = set()
    for d in days:
        key = d.strip().lower() if isinstance(d, str) else None
        if key in _DAYS:
            out.add(_DAYS.index(key))
        elif key in _FULL:
            out.add(_FULL[key])
        else:
            raise ProviderError("profile.meetingDays: unrecognised day %r (use Mon..Sun)" % (d,))
    return out


def _approve_at(value):
    m = _HHMM.fullmatch(value) if isinstance(value, str) else None
    if not m:
        raise ProviderError('profile.approveAt: "HH:MM" 24h required, got %r' % (value,))
    return time(int(m.group(1)), int(m.group(2)))


def validate_assumed_profile(profile):
    """Return (ZoneInfo, weekday-set, time, approver) or raise ProviderError."""
    if not isinstance(profile, dict):
        raise ProviderError("profile: object required")
    zone = _zone(profile.get("tz"))
    days = _meeting_weekdays(profile.get("meetingDays"))
    at = _approve_at(profile.get("approveAt"))
    approver = profile.get("approver")
    if not isinstance(approver, str) or not approver.strip():
        raise ProviderError("profile.approver: non-empty string required")
    return zone, days, at, approver


# -- providers ----------------------------------------------------------------

class ManualProvider:
    name = "manual"

    def applies_to(self, cr):
        return True

    def compute_expected(self, cr, profile):
        return None


class AssumedScheduleProvider:
    name = BASIS_ASSUMED

    def applies_to(self, cr):
        return isinstance(cr, dict) and bool(cr_ts(cr, "cr_submitted_at"))

    def compute_expected(self, cr, profile):
        zone, days, at, _approver = validate_assumed_profile(profile)
        submitted = parse_iso(cr_ts(cr, "cr_submitted_at"), "cr_submitted_at")
        # LOCAL date of submission (not the UTC date), then strictly the next day onward.
        d = submitted.astimezone(zone).date() + timedelta(days=1)
        while d.weekday() not in days:
            d += timedelta(days=1)
        # Wall-clock in the zone; zoneinfo resolves the DST offset for THAT date.
        local = datetime.combine(d, at, tzinfo=zone)
        # XACA-1348 (PR B review, unfiled observation): a wall-clock time inside a DST
        # spring-forward gap does not exist on that date (zoneinfo fold=0 would silently
        # read 02:30 as 03:30 local). Fail closed instead of inventing a time: refuse, so no
        # expected time is recorded and nothing is auto-approved for this CR (the lead
        # approves explicitly, or reschedule-approval picks a real time). Chosen over
        # rejecting the profile outright because the gap exists on ONE date per year, so a
        # profile-level rejection would be too coarse (it would also refuse every other
        # day), and it cannot be decided without the date. A repeated time (fall-back fold)
        # is NOT refused: fold=0, the first occurrence, is a real instant and the earlier of
        # the two -- documented, pinned by a test.
        rt = local.astimezone(timezone.utc).astimezone(zone)
        if (rt.year, rt.month, rt.day, rt.hour, rt.minute) != (d.year, d.month, d.day, at.hour, at.minute):
            raise ProviderError(
                "profile.approveAt %s does not exist on %s in %s (DST spring-forward gap); "
                "pick an approveAt outside the gap hour" % (at.strftime("%H:%M"), d.isoformat(), profile.get("tz")))
        return to_iso_z(local)


class WikiSignalProvider:
    name = "wiki-signal"

    def applies_to(self, cr):
        return True

    def compute_expected(self, cr, profile):
        raise ProviderError("approval provider 'wiki-signal' is reserved for future clients "
                            "and not implemented in v1")


_REGISTRY = {p.name: p for p in (ManualProvider(), AssumedScheduleProvider(), WikiSignalProvider())}


def get_provider(name):
    try:
        return _REGISTRY[name]
    except (KeyError, TypeError):
        raise ProviderError("unknown approval provider %r (known: %s)"
                            % (name, ", ".join(sorted(_REGISTRY))))


# -- stamping (spec 9.2 / 9.3) ------------------------------------------------

def backdate_refusal(cr):
    """Reason string if stamping `cr` would backdate / mis-date the approval, else None.

    XACA-1348-020 (second layer; kb-cr reschedule-approval is the first). The stamp writes
    cr_approved_at = cr_approval_expected_at, so an expected time EARLIER than cr_submitted_at
    would date an approval before the CR was even submitted (and make the deploy timing gate
    pass at once). `reschedule-approval --at`, a hand edit or an LCARS write could all produce
    one. Fail closed: refuse when expected < submitted, or when EITHER value is missing or
    unparseable (an approval we cannot place in time is not stamped). `expected == submitted`
    is not a backdate. Pure: never raises.
    """
    expected = cr_ts(cr, "cr_approval_expected_at")
    submitted = cr_ts(cr, "cr_submitted_at")
    try:
        exp_dt = parse_iso(expected, "cr_approval_expected_at")
        sub_dt = parse_iso(submitted, "cr_submitted_at")
    except ProviderError as e:
        return "cannot place the approval in time (%s)" % e
    if exp_dt < sub_dt:
        return ("cr_approval_expected_at %s is before cr_submitted_at %s; refusing to stamp a "
                "backdated approval" % (expected, submitted))
    return None


def assumption_suppressed(cr):
    """True unless approval_assumption_suppressed is absent/None or the bool False.

    Identity checks, not ``in (None, False)``: 0 == False in Python, so a membership
    test would read a stored 0 as "not suppressed" and let the sweep stamp (XACA-1348-022).
    """
    value = cr.get("approval_assumption_suppressed")
    return not (value is None or value is False)


def should_stamp(cr, now):
    """True only for a still-cr-submitted, not-yet-approved CR whose expected time has passed.

    `now` is an aware datetime or ISO string; the caller owns the clock.
    """
    if not isinstance(cr, dict):
        return False
    if cr.get("crState") != STATE_SUBMITTED or cr_ts(cr, "cr_approved_at"):
        return False
    # Spec 9.3: a hold recorded before the approval was stamped (even one placed after the
    # expected time but before the sweep ran) suppresses the assumed approval for good; resume
    # does not resurrect it. kb-cr.sh hold sets the flag, reschedule-approval clears it.
    # Fail-closed: any value other than absent / null / false counts as suppressed.
    if assumption_suppressed(cr):
        return False
    expected = cr_ts(cr, "cr_approval_expected_at")
    if not expected:
        return False
    now_dt = now if isinstance(now, datetime) else parse_iso(now, "now")
    if now_dt.tzinfo is None:
        raise ProviderError("now: timestamp has no timezone")
    if backdate_refusal(cr):                  # XACA-1348-020: fail closed, never stamp
        return False
    return now_dt >= parse_iso(expected, "cr_approval_expected_at")


def stamp_payload(cr, profile):
    """Fields for an assumed approval. cr_approved_at is the EXPECTED time, never wall-clock."""
    expected = cr_ts(cr, "cr_approval_expected_at")
    if not expected:
        raise ProviderError("cr_approval_expected_at: missing; nothing to stamp")
    refusal = backdate_refusal(cr)
    if refusal:
        raise ProviderError(refusal)
    _z, _d, _a, approver = validate_assumed_profile(profile)
    return {
        "cr_approved_at": to_iso_z(parse_iso(expected, "cr_approval_expected_at")),
        "approver": approver,
        "approval_basis": BASIS_ASSUMED,
        "approval_assumed": True,
    }


# -- board-level core (XACA-1348-005) ----------------------------------------------------------

LIFECYCLE_MARKER = "v2"
STATE_APPROVED = "cr-approved"


def board_profile(board):
    """(provider, profile) from board.teamConfig.crSupport.approval.

    Absent (no teamConfig / crSupport / approval key) -> (manual provider, {}). Anything present
    but not a usable object, or naming an unknown provider, raises ProviderError: a half-written
    profile must never degrade to 'manual' silently on one path and 'stamp' on another.
    """
    cs = ((board or {}).get("teamConfig") or {})
    cs = cs.get("crSupport") if isinstance(cs, dict) else None
    if not isinstance(cs, dict) or "approval" not in cs:
        return get_provider("manual"), {}
    prof = cs["approval"]
    if not isinstance(prof, dict):
        raise ProviderError("teamConfig.crSupport.approval: object required")
    provider = get_provider(prof.get("provider", "manual"))
    if provider.name == "assumed-schedule":
        validate_assumed_profile(prof)          # raises on any malformed field
    return provider, prof


def set_expected_approval(board, cr_id):
    """Compute + store timestamps.cr_approval_expected_at for a v2 CR; True iff one is now set.

    manual -> any stale value is removed (nothing is assumed). Mutates `board` in place.
    """
    provider, prof = board_profile(board)
    for cr in (board or {}).get("crs") or []:
        if not isinstance(cr, dict) or cr.get("id") != cr_id:
            continue
        if cr.get("cr_lifecycle") != LIFECYCLE_MARKER:
            return False
        ts = cr.setdefault("timestamps", {})
        if provider.name == "manual":
            ts.pop("cr_approval_expected_at", None)
            return False
        ts["cr_approval_expected_at"] = provider.compute_expected(cr, prof)
        return True
    raise ProviderError("CR %r not found on board" % (cr_id,))


def _state_event(actor, now_iso, note):
    # Same keys, same order as kb-cr.sh _kb_cr_activity_event "cr_state_changed" + note.
    return {"ts": now_iso, "type": "cr_state_changed", "actor": actor,
            "from_state": STATE_SUBMITTED, "to_state": STATE_APPROVED, "note": note}


def stamp_assumed_approvals(board, now, actor="kb-cr", cr_ids=None, events=None, refusals=None):
    """Stamp every due assumed approval on `board` (in place); return the stamped CR ids.

    The rules, applied to each v2 CR (optionally restricted to `cr_ids`), RE-CHECKED here against
    the board as passed (the caller holds the lock and loaded it moments ago):
      marker cr_lifecycle == "v2"  AND  should_stamp (state cr-submitted, no cr_approved_at,
      now >= expected).  A held / rejected / already-approved CR therefore never qualifies.
    A stamp writes cr_approved_at = cr_approval_expected_at (NEVER `now`), approver, approval_basis
    "assumed-schedule", approval_assumed true, and enters cr-approved the way
    kb-cr.sh _kb_cr_lifecycle_advance does (crState, timestamps.cr_approved_at, updatedAt,
    lastUpdated). `events` (a list, optional) receives (cr_id, event-dict) per stamp for the
    caller to append to the CR activity log. `refusals` (a list, optional) receives
    (cr_id, reason) for each otherwise-due CR refused by backdate_refusal (XACA-1348-020).

    manual provider -> []. Malformed profile -> ProviderError before anything is touched.
    """
    now_dt = now if isinstance(now, datetime) else parse_iso(now, "now")
    now_iso = to_iso_z(now_dt)
    provider, prof = board_profile(board)
    if provider.name == "manual":
        return []
    if provider.name != "assumed-schedule":
        raise ProviderError("approval provider %r cannot stamp approvals" % provider.name)
    wanted = set(cr_ids) if cr_ids is not None else None
    stamped = []
    for cr in (board or {}).get("crs") or []:
        if not isinstance(cr, dict):
            continue
        if wanted is not None and cr.get("id") not in wanted:
            continue
        if cr.get("cr_lifecycle") != LIFECYCLE_MARKER:
            continue
        if not should_stamp(cr, now_dt):
            # Report a due-but-refused CR (backdate guard) so the refusal is visible, not silent.
            if refusals is not None and cr.get("crState") == STATE_SUBMITTED \
                    and not cr_ts(cr, "cr_approved_at") and cr_ts(cr, "cr_approval_expected_at") \
                    and not assumption_suppressed(cr):
                reason = backdate_refusal(cr)
                if reason:
                    refusals.append((cr.get("id"), reason))
            continue
        payload = stamp_payload(cr, prof)
        cr["crState"] = STATE_APPROVED
        ts = cr.setdefault("timestamps", {})
        ts["cr_approved_at"] = payload["cr_approved_at"]
        cr["approver"] = {"name": payload["approver"]}
        cr["approval_basis"] = payload["approval_basis"]
        cr["approval_assumed"] = payload["approval_assumed"]
        cr["updatedAt"] = now_iso
        board["lastUpdated"] = now_iso
        stamped.append(cr.get("id"))
        if events is not None:
            events.append((cr.get("id"), _state_event(
                actor, now_iso,
                "approve --assumed (assumed-schedule; cr_approved_at=%s)" % payload["cr_approved_at"])))
    if stamped:
        # XACA-1726-003: same write as the stamp, so the release's CR stage reads passed with no promote.
        try:
            import release_gate as _rg  # noqa: PLC0415
            _rg.refresh_all_cr_stage_status(board)
        except Exception:  # noqa: BLE001 - a refresh problem never blocks the approval stamp
            pass
    return stamped


# -- release.cr gate feed (XACA-1349-014) ------------------------------------------------------

# Canonical crState ranks (kb-cr.sh _kb_cr_state_rank). cr-closed is deliberately absent, as there.
_CR_RANK = {"cr-drafted": 0, "cr-published": 5, "cr-submitted": 10, "cr-rejected": 11,
            "cr-held": 12, "cr-approved": 20, "implementing": 30, "deployed-dev": 40,
            "deployed-prod": 50, "emergency-deployed": 60, "cr-completed": 70}
_CR_RETIRED = ("cr-closed", "cr-rejected")   # spec 8.3 step 1 / G8: one CR = one approval decision


# Keys a CR record may carry for the SHA its approval was written for. cr-stage stamps the first one
# (XACA-1349 QA F1); the others are tolerated spellings. The first non-empty value wins.
_STAGE_SHA_KEYS = ("cr_stage_sha", "stage_sha", "stageSha")


def cr_stamped_sha(cr):
    """The SHA stamped on a CR record (see _STAGE_SHA_KEYS), or None when absent/blank/not a string."""
    for k in _STAGE_SHA_KEYS:
        v = cr.get(k) if isinstance(cr, dict) else None
        if isinstance(v, str) and v.strip():
            return v.strip()
    return None


def is_engine_managed(cr):
    """True when `cr` carries an engine stamp: ANY of _STAGE_SHA_KEYS present (the same key set the gate
    reads via cr_stamped_sha), whatever the CR's lifecycle. Only `kb-release cr-stage` step 1 writes
    cr_stage_sha. A present-but-malformed stamp (not a string, e.g. a number or object) counts as
    managed (fail closed); None and blank strings count as absent. Anything unreadable answers True.

    INVARIANT (XACA-1349 PR #1036 round 3): the `kb-cr submit` receipt guard and the Confluence poller
    skip key on THIS predicate, never on release linkage (kb-cr assign-release / kb-release link-cr also
    write releaseAssignment, XACA-0657/0897). That is safe because release_cr_feed refuses any CR at
    cr-approved or later whose stamp is absent or != stageSha.CR: linkage alone can never open CR exit.
    So: gate allows CR exit  =>  CR is engine-managed AND guarded."""
    try:
        if not isinstance(cr, dict):
            return True
        for k in _STAGE_SHA_KEYS:
            v = cr.get(k)
            if v is None:
                continue
            if not isinstance(v, str) or v.strip():
                return True
        return False
    except Exception:  # noqa: BLE001
        return True


def cr_closed_after_completion(cr):
    """XACA-1667-003: (ok, why) for ONE cr-closed CR -- did it genuinely reach cr-completed before it was closed?

    ok is True ONLY when ALL of: crState is cr-closed, timestamps.cr_completed_at and cr_closed_at are both present
    and parse, cr_completed_at is not later than cr_closed_at, and no revert_history[] entry is stamped after
    cr_completed_at (a revert after completion withdrew it; `kb-cr revert` also strips cr_completed_at, so a reverted
    then re-closed CR normally fails the first test already). Anything unreadable fails closed with a reason, so a
    CR closed without ever completing (an abandoned one) can never satisfy the GAMMA exit by being closed."""
    try:
        cid = cr.get("id") if isinstance(cr, dict) else None
        if not isinstance(cr, dict) or cr.get("crState") != "cr-closed":
            return False, "%s is not cr-closed" % cid
        done, closed = cr_ts(cr, "cr_completed_at"), cr_ts(cr, "cr_closed_at")
        if not done:
            return False, "%s was closed without ever reaching cr-completed (no timestamps.cr_completed_at)" % cid
        if not closed:
            return False, "%s has no timestamps.cr_closed_at to order against cr_completed_at" % cid
        t_done, t_closed = parse_iso(done, "cr_completed_at"), parse_iso(closed, "cr_closed_at")
        if t_done > t_closed:
            return False, "%s cr_completed_at (%s) is later than cr_closed_at (%s)" % (cid, done, closed)
        hist = cr.get("revert_history")
        if hist is not None and not isinstance(hist, list):
            return False, "%s revert_history is malformed" % cid
        for ent in hist or []:
            ts = ent.get("ts") if isinstance(ent, dict) else None
            if not ts or parse_iso(ts, "revert_history.ts") > t_done:
                return False, "%s was reverted after it completed (%s)" % (cid, ts or "unreadable revert entry")
        return True, ""
    except Exception as e:  # noqa: BLE001 - fail closed, whatever went wrong
        return False, "completion of CR could not be verified (%s: %s)" % (type(e).__name__, e)


def cr_closed_bound_to_build(cr, release):
    """XACA-1667-012: (ok, why) -- is this cr-closed CR the release's CURRENT build's CR, not an earlier one's?

    cr_closed_after_completion only says the CR completed before it closed. That alone would let a CR that completed
    for an EARLIER build (closed "superseded" by cr-stage) satisfy the GAMMA exit for the build being shipped. So it is
    bound to the build with the SAME comparison the close-out binding uses (release_closeout.binding_gap): the CR's
    recorded build SHA (cr_stamped_sha) against the release's current stageSha.CR (else stages.CR.sha).
      0. A present but unreadable recorded SHA refuses (never falls through to the time rule).
      1. A recorded SHA must equal the current stageSha.CR. No current stageSha.CR to compare to -> refuse.
      2. No recorded SHA -> fall back to time: cr_completed_at must be at or after the release's most recent entry
         into GAMMA (stages.GAMMA.enteredAt); neither established -> refuse.
      3. Whenever stages.GAMMA.enteredAt is readable, cr_completed_at must also be at or after it (a CR that completed
         before a rollback and re-entry is not this GAMMA's CR even if the SHA still matches); a present but unparseable
         enteredAt refuses.
    Fails closed: anything unreadable is a refusal with a reason naming the binding that failed.
    The binding itself lives in completed_cr_bound_to_build (XACA-1682), shared with the OPEN cr-completed path."""
    return completed_cr_bound_to_build(cr, release)


def completed_cr_bound_to_build(cr, release):
    """XACA-1682: (ok, why) -- is this COMPLETED CR (open cr-completed or cr-closed) the CURRENT build's CR?
    The binding described in cr_closed_bound_to_build's docstring; it does not depend on crState."""
    try:
        cid = cr.get("id") if isinstance(cr, dict) else None
        stamp = cr_stamped_sha(cr)
        if stamp is None and is_engine_managed(cr):
            # a present-but-malformed stamp (a number, an object) is an engine stamp we cannot read: never fall
            # back to the weaker time rule for it
            return False, "%s has a recorded build SHA that is unreadable, so it cannot be bound to the current build" % cid
        import release_gate as _rg  # noqa: PLC0415 -- XACA-2004: shape-safe readers (never raise on a str/list field)
        sha = _rg.graded_sha(release, "CR")
        sha = sha.strip() if isinstance(sha, str) and sha.strip() else None
        entered = _rg._stage_rec(release, "GAMMA").get("enteredAt")
        t_entered = None
        if entered:
            try:
                t_entered = parse_iso(entered, "stages.GAMMA.enteredAt")
            except ProviderError:
                return False, "%s: stages.GAMMA.enteredAt (%r) is unreadable, so the CR cannot be bound to this GAMMA entry" % (cid, entered)
        if stamp:
            if not sha:
                return False, "%s: release has no stageSha.CR to bind the CR's recorded SHA %s to" % (cid, stamp[:12])
            if stamp.lower() != sha.lower():
                return False, ("%s superseded: recorded SHA %s != stageSha.CR %s (it completed for an earlier build)"
                               % (cid, stamp[:12], sha[:12]))
        elif t_entered is None:
            return False, ("%s has no recorded build SHA and the release has no stages.GAMMA.enteredAt, so it cannot be "
                           "bound to the current build" % cid)
        if t_entered is not None:
            done = cr_ts(cr, "cr_completed_at")
            if parse_iso(done, "cr_completed_at") < t_entered:
                return False, ("%s completed (%s) before the release's current GAMMA entry (%s), so it is not this "
                               "build's completion" % (cid, done, entered))
        return True, ""
    except Exception as e:  # noqa: BLE001 - fail closed
        return False, "binding of CR to the current build could not be verified (%s: %s)" % (type(e).__name__, e)


def cr_open_bound_to_build(cr, release):
    """XACA-1703: True iff this OPEN deployed-prod / emergency-deployed CR belongs to the release's CURRENT build, so
    `kb-release close-out` may complete it. Mirrors cr_closed_bound_to_build's binding (stamp vs stageSha.CR; else time
    vs stages.GAMMA.enteredAt) but for a CR that has not completed yet, so the time evidence is the deploy stamp
    (timestamps.cr_deployed_prod_at, or cr_emergency_deployed_at for the 13.5 path), not cr_completed_at.
      - a recorded SHA must equal the current stageSha.CR (else stages.CR.sha); no current SHA to compare -> False
      - a present but unreadable recorded SHA -> False (never falls back to the weaker time rule)
      - no recorded SHA -> the deploy stamp must be at or after stages.GAMMA.enteredAt; neither present -> False
    Fails closed: anything unreadable is False, never an exception."""
    try:
        if not isinstance(cr, dict) or not isinstance(release, dict):
            return False
        stamp = cr_stamped_sha(cr)
        if stamp is None and is_engine_managed(cr):
            return False
        if stamp:
            import release_gate as _rg  # noqa: PLC0415 -- XACA-2004: shape-safe
            sha = _rg.graded_sha(release, "CR")
            if not isinstance(sha, str) or not sha.strip():
                return False
            return stamp.lower() == sha.strip().lower()
        entered = ((release.get("stages") or {}).get("GAMMA") or {}).get("enteredAt")
        deployed = cr_ts(cr, "cr_deployed_prod_at") or cr_ts(cr, "cr_emergency_deployed_at")
        if not entered or not deployed:
            return False
        return parse_iso(deployed, "cr_deployed_prod_at") >= parse_iso(entered, "stages.GAMMA.enteredAt")
    except Exception:  # noqa: BLE001 - fail closed
        return False


def _fail_closed_feed(reason, ids=(), stale=None, all_closed=False, closed_after_completion=False, closed_not_completed=(),
                      completed_not_bound=()):
    # state None: release_gate reports "CR state is 'None', must be cr-approved" and refuses.
    # `stale` (XACA-1349 F1) carries the distinct stale-approval reason release_gate also prints.
    # `allClosed` (XACA-1353-016): True ONLY when every CR linked to the release is cr-closed (and there is >= 1).
    # It is a FACT about the board, never an approval: the gate lets it satisfy the GAMMA exit only together with a
    # close-out bound to the current build whose crClose step is done (release_gate._cr_closed_by_close_out).
    # `closedAfterCompletion` (XACA-1667-003) is the same kind of FACT: at least one linked CR is cr-closed AND
    # genuinely completed first (cr_closed_after_completion); `closedNotCompleted` lists why the others are not, so the
    # gate can say so. The gate lets the first satisfy the GAMMA CR condition (release_gate._cr_closed_after_completion).
    # Since XACA-1667-012 "genuinely completed" also means bound to the CURRENT build (cr_closed_bound_to_build).
    # `completedNotBound` (XACA-1682) lists why an OPEN cr-completed CR is not this build's, for the GAMMA message.
    return {"allClosed": bool(all_closed), "closedAfterCompletion": bool(closed_after_completion),
            "closedNotCompleted": list(closed_not_completed),
            "completedNotBound": list(completed_not_bound), "state": None, "approvedAt": None,
            "deployWindowPlanned": None, "crIds": list(ids),
            "crStatus": None, "cr_approved_at": None, "cr_approval_expected_at": None,
            "stageSha": None, "approvalAssumed": False, "stamped": [], "refusals": [],
            "staleApproval": stale, "error": reason}


# -- CR <-> release linkage: ONE rule, ONE implementation (XACA-1349 PR #1036 round 3) -----------
# LINKAGE (the gate feed and cr-stage) goes through _linked_crs / is_release_linked: a half-unlink
# (the LCARS unlink endpoint is two separate writes) leaves a CR in release.linkedCRs[] with no
# releaseAssignment, and the gate still drives it.
# GUARD / SKIP (the `kb-cr submit` receipt guard, the Confluence poller skip, CLI mode
# `is-engine-managed`) key on is_engine_managed (the cr_stage_sha stamp), NOT on linkage: the gate
# refuses unstamped CRs, so linkage alone can never open CR exit, while hand-linked CRs
# (kb-cr assign-release, XACA-0657/0897) keep their pre-PR submit path.

def _assignment_rid(cr):
    """The release id a CR's own releaseAssignment names ('' when absent/blank/not a dict)."""
    ra = cr.get("releaseAssignment") if isinstance(cr, dict) else None
    return str(ra.get("releaseId") or "").strip() if isinstance(ra, dict) else ""


def _listed_cr_ids(release):
    """Ids named by release.linkedCRs[] (entries are {crId: ..} objects or bare id strings).
    Raises TypeError on a non-list linkedCRs so callers can fail closed."""
    lst = release.get("linkedCRs")
    if lst is None:
        return []
    if not isinstance(lst, list):
        raise TypeError("linkedCRs is not a list")
    return [ent.get("crId") if isinstance(ent, dict) else ent for ent in lst]


def _cr_linked_to(cr_id, assigned_rid, release_id, listed_ids):
    """THE predicate. A CR's own releaseAssignment wins (it links to AT MOST ONE release); the
    release's linkedCRs[] mirror counts only for a CR that carries no assignment."""
    if assigned_rid:
        return assigned_rid == release_id
    return cr_id in listed_ids


def _linked_crs(board, release):
    """(crs, missing_ids): the board CRs linked to `release`. A linkedCRs id with no CR on the
    board is reported as missing. Linkage rule: _cr_linked_to."""
    rid = release.get("id")
    listed = _listed_cr_ids(release)
    by_id = {c.get("id"): c for c in (board.get("crs") or []) if isinstance(c, dict)}
    out, seen, missing = [], set(), []
    for cr in by_id.values():
        if _assignment_rid(cr) and _cr_linked_to(cr.get("id"), _assignment_rid(cr), rid, listed):
            out.append(cr)
            seen.add(cr.get("id"))
    for cid in listed:
        if cid in seen:
            continue
        cr = by_id.get(cid)
        if cr is None:
            missing.append(cid)
        elif _cr_linked_to(cid, _assignment_rid(cr), rid, listed):
            out.append(cr)
            seen.add(cid)
    return out, missing


def is_release_linked(board, cr):
    """True when `cr` (a CR record from `board`) is linked to ANY release under the _linked_crs
    rule: releaseAssignment.releaseId set (even if that release is missing), or its id listed in
    any release's linkedCRs[]. FAILS CLOSED: any malformation (releases / linkedCRs not lists,
    non-dict release, unreadable record) answers True so the receipt guard applies."""
    try:
        if _assignment_rid(cr):
            return True
        ids = {i for i in (cr.get("id"), cr.get("crId")) if i}
        releases = board.get("releases")
        if releases is None:
            return False
        if not isinstance(releases, list):
            return True
        for rel in releases:
            if not isinstance(rel, dict):
                return True
            listed = _listed_cr_ids(rel)
            if any(_cr_linked_to(i, "", rel.get("id"), listed) for i in ids):
                return True
        return False
    except Exception:  # noqa: BLE001
        return True


def open_linked_cr_ids(board, release):
    """Ids of the open (not closed/rejected) CRs linked to `release`; [] on any malformation."""
    try:
        return [c.get("id") for c in _linked_crs(board, release)[0]
                if c.get("crState") not in _CR_RETIRED and isinstance(c.get("id"), str)]
    except Exception:  # noqa: BLE001
        return []


# XACA-1353-017: the CR states `kb-release close-out`'s crClose step can deal with. cr-completed is closed;
# cr-rejected is closed too (a re-CR history: the rejected CR is part of the release's story and
# `kb-cr close` accepts it, scripts/kb-cr.sh `_kb_cr_v2_guard` exempts to=cr-closed and `close` records reason
# "rejected"); cr-closed is already done (skipped). Anything else cannot be closed out without dropping a CR
# that is still live.
CLOSE_OUT_CR_CLOSABLE = ("cr-completed", "cr-rejected", "cr-closed")


def close_out_cr_preflight(board, release):
    """XACA-1353-017: refusal texts (empty list = OK) for a CR team about to START a PROD close-out. Names every
    linked CR crClose could not handle, with its state and the remedy, so the refusal comes BEFORE the tag/merge/
    branch-delete steps rather than after production shipped. Same linkage as the gate feed (_linked_crs).
    Fails closed: an unreadable board / release yields one refusal."""
    try:
        if not isinstance(board, dict) or not isinstance(release, dict):
            return ["linked CR preflight: board or release is not an object"]
        crs, missing = _linked_crs(board, release)
        out = []
        for cid in missing:
            out.append("CR %s is listed on the release but is not on the board; unlink it (or restore it), then re-run" % cid)
        if not crs and not missing:
            out.append("no CR is linked to this release; a CR team's GAMMA needs a cr-completed CR")
        for c in crs:
            st = c.get("crState")
            if st in CLOSE_OUT_CR_CLOSABLE:
                continue
            out.append("CR %s is '%s': close-out closes only cr-completed, cr-rejected or already-closed CRs; take it to "
                       "cr-completed, or `kb-cr close %s --force-close --reason \"<why>\"` if it is abandoned "
                       "(a release-linked CR's close is refused without --force-close until close-out runs), then re-run"
                       % (c.get("id"), st if isinstance(st, str) else "<none>", c.get("id")))
        return out
    except Exception as e:  # noqa: BLE001
        return ["linked CR preflight failed (%s: %s); refusing" % (type(e).__name__, e)]


# XACA-1667-004: closing a CR that is linked to a release whose close-out has not closed its CRs is refused, because the
# close belongs to `kb-release close-out` (its crClose step). ONE rule, used by every closer: the shell paths
# (`kb-cr close`, `kb-cr transition <CR> cr-closed`, via kb-cr.sh `_kb_cr_close_guard` -> the `cr-close-block` CLI below)
# and the LCARS transition endpoint (server.py imports this function). Nothing else re-implements it.
def cr_close_block(board, cr_id):
    """None when `cr_id` may be closed now, else {"releaseId": <REL>, "message": <text>} naming the release and the command
    to run instead. Linkage is THE rule (_cr_linked_to), so an assigned CR and a linkedCRs[]-only CR are both covered.

    Allowed (returns None): the CR is not on the board (the caller reports that), is already cr-closed (idempotent), or is
    cr-rejected (closing a rejected CR is the routine retire, spec 8.3); its release is not on the board, is at PROD or
    finished (nothing left to strand), or its close-out already completed crClose; the release has ANOTHER open
    (not closed/rejected) linked CR, so this close cannot leave it without one (the supersede flow); or -- the sanctioned pass for
    close-out's OWN crClose -- the release has a close-out record that is BOUND to its current build (a stale record
    does not count) with a crClose step that is not yet done. The pass is keyed to that board state, never to a flag
    the caller can set: nobody can name their way past the rule without a live, bound close-out.

    FAILS CLOSED: any unreadable shape yields a block with releaseId "" and the reason, so an unevaluable board cannot
    be read as "no release is waiting"."""
    try:
        if not isinstance(board, dict):
            return {"releaseId": "", "message": "cannot evaluate which release waits on CR %s: board is not an object" % cr_id}
        cr = next((c for c in (board.get("crs") or []) if isinstance(c, dict) and c.get("id") == cr_id), None)
        if cr is None or cr.get("crState") in ("cr-closed", "cr-rejected"):
            return None
        releases = board.get("releases")
        if releases is None:
            return None
        if not isinstance(releases, list):
            raise TypeError("releases is not a list")
        import release_closeout as _rc  # noqa: PLC0415 - pure stdlib, lazy like the other cross-module imports
        import release_gate as _rg  # noqa: PLC0415
        assigned = _assignment_rid(cr)
        for rel in releases:
            if not isinstance(rel, dict):
                continue
            rid = rel.get("id")
            if not _cr_linked_to(cr_id, assigned, rid, _listed_cr_ids(rel)):
                continue
            if _rg.current_stage(rel) == "PROD" or (rel.get("status") or "") in ("completed", "cancelled", "closed", "released"):  # XACA-1726-002
                continue
            co = rel.get("closeOut")
            steps = co.get("steps") if isinstance(co, dict) else None
            crclose = steps.get("crClose") if isinstance(steps, dict) else None
            if isinstance(crclose, dict) and crclose.get("status") == "done":
                continue
            if isinstance(co, dict) and co.get("crTeam") is True and isinstance(crclose, dict) \
                    and _rc.binding_gap(rel) is None:
                continue   # close-out's own crClose, in progress and bound to this build
            # Only the LAST open CR can strand a release: another live linked CR keeps the GAMMA exit satisfiable (the
            # feed ignores retired CRs), which is exactly the supersede flow -- `kb-release cr-stage` creates and links
            # the new CR, THEN closes the GAMMA-held one.
            if any(c.get("id") != cr_id and c.get("crState") not in _CR_RETIRED for c in _linked_crs(board, rel)[0]):
                continue
            return {"releaseId": str(rid),
                    "message": ("CR %s is linked to release %s, whose close-out has not closed its CRs yet. Closing it here "
                                "would strand the release (its GAMMA gate wants the CR cr-completed): run "
                                "`kb-release close-out %s` instead. To close it anyway, override with a reason "
                                "(`--force-close --reason \"<why>\"`, or override+reason in the LCARS EDIT STATE); the "
                                "override is recorded in the CR activity log." % (cr_id, rid, rid))}
        return None
    except Exception as e:  # noqa: BLE001 - fail closed
        return {"releaseId": "", "message": "cannot evaluate which release waits on CR %s (%s: %s); refusing" % (
            cr_id, type(e).__name__, e)}


def _cr_close_block_cli(args):
    """`cr-close-block --board B --cr-id C` (XACA-1667-004): prints {"blocked": false} or {"blocked": true, "releaseId",
    "message"} and exits 0; exit 2 when the board cannot be read at all (callers fail closed on any non-zero)."""
    try:
        with open(args.board, encoding="utf-8") as fh:
            board = json.load(fh)
    except (OSError, ValueError) as e:
        sys.stderr.write("approval_providers cr-close-block: %s\n" % e)
        return 2
    blk = cr_close_block(board, args.cr_id)
    sys.stdout.write(json.dumps({"blocked": False} if blk is None else dict(blk, blocked=True)) + "\n")
    return 0


def _release_at_cr(release):
    """True when the release is at CR by the GATE's own derivation (release_gate.current_stage: explicit
    stage, else furthest stages{}.enteredAt, else legacy platform environments). FAILS CLOSED: if the
    stage cannot be determined (module missing, malformed record) answer True so the stamp check runs.
    (A feed that tested only the explicit `stage` let an unstamped approved CR open the CR exit on a
    release whose stage was only derived.)"""
    try:
        import release_gate  # noqa: PLC0415 - lazy: keeps this module importable standalone
        return release_gate.current_stage(release) == "CR"
    except Exception:  # noqa: BLE001
        return True


def _release_at_gamma(release):
    """XACA-1682: True when the release is at GAMMA by the gate's own derivation. Fails closed like _release_at_cr:
    stage undeterminable -> True, so the cr-completed binding runs."""
    try:
        import release_gate  # noqa: PLC0415
        return release_gate.current_stage(release) == "GAMMA"
    except Exception:  # noqa: BLE001
        return True


def release_cr_feed(board, release, now, actor="lcars-release-gate"):
    """The `release.cr` dict release_gate reads, built from the board's CRs (XACA-1349-014).

    Pure: `board` is NOT mutated (assumed approvals are stamped on a deep copy of the CRs, with the
    SAME stamp_assumed_approvals the kb-cr sweep uses, so the gate sees what the sweep will write).
    The caller holds the board lock and passes the board it read under it. No I/O, no shell-out.

    Shape (keys release_gate reads first, then the ones the GAMMA gate will read):
      state                 lowest-ranked crState across the linked CRs (the gate wants cr-approved,
                            emergency-deployed, or on GAMMA exit cr-completed)
      approvedAt            LATEST cr_approved_at; None if any CR lacks one
      deployWindowPlanned   LATEST deploy_window_planned; None if any CR lacks one
      crIds, crStatus (== state), cr_approved_at (== approvedAt), cr_approval_expected_at (latest
      present), stageSha (release.stageSha.CR, else stages.CR.sha, else None), staleApproval (None, or the
      refusal text when an approved CR's cr_stage_sha is absent/!= stageSha.CR; state is then None),
      approvalAssumed, stamped, refusals

    Fail closed: no linked CR, a linkedCRs id missing from the board, a non-dict CR, an unknown
    crState, or ANY exception (malformed approval profile included) yields state None with an
    `error`. It can never produce an approved state it did not read from a CR.
    """
    try:
        if not isinstance(board, dict) or not isinstance(release, dict):
            return _fail_closed_feed("board or release is not an object")
        crs, missing = _linked_crs(board, release)
        ids = [c.get("id") for c in crs]
        if missing:
            return _fail_closed_feed("linked CR(s) not found on the board: %s" % ", ".join(map(str, missing)), ids)
        if not crs:
            return _fail_closed_feed("no CR is linked to this release")
        # G8: a rejected CR is closed and a re-CR links a NEW one to the same release, so retired CRs
        # must not drag the minimum state down (or be read stale). None open = not approved.
        all_linked = list(crs)
        crs = [c for c in crs if c.get("crState") not in _CR_RETIRED]
        ids = [c.get("id") for c in crs]
        if not crs:
            # XACA-1667-003: a CR closed OUTSIDE close-out after it completed is a legitimate end state, not a
            # stranded release. At least one linked cr-closed CR must have genuinely completed first; the rest
            # (superseded / abandoned siblings, as the stale-SHA remedy tells the operator to close) are retired and
            # ignored exactly as they are when another CR is still open. None completed -> not satisfied, with reasons.
            # XACA-1667-012: a completed closed CR counts only when it is bound to the CURRENT build
            # (cr_closed_bound_to_build); an earlier build's superseded CR must not satisfy this build's GAMMA exit.
            verdicts = []
            for c in all_linked:
                if c.get("crState") != "cr-closed":
                    continue
                ok, why = cr_closed_after_completion(c)
                if ok:
                    ok, why = cr_closed_bound_to_build(c, release)
                verdicts.append((ok, why))
            return _fail_closed_feed("every CR linked to this release is closed or rejected", ids,
                                     all_closed=bool(all_linked) and all(c.get("crState") == "cr-closed" for c in all_linked),
                                     closed_after_completion=any(ok for ok, _ in verdicts),
                                     closed_not_completed=[why for ok, why in verdicts if not ok])
        work = {"teamConfig": board.get("teamConfig"), "crs": copy.deepcopy(crs)}
        events, refusals = [], []
        stamped = stamp_assumed_approvals(work, now, actor=actor, cr_ids=ids, events=events,
                                          refusals=refusals)
        states = [c.get("crState") for c in work["crs"]]
        ranks = [_CR_RANK.get(st, -1) if isinstance(st, str) else -1 for st in states]
        low = min(range(len(ranks)), key=lambda i: ranks[i])
        state = states[low] if ranks[low] >= 0 else None
        if state is None:
            return _fail_closed_feed("a linked CR has an unknown or missing crState", ids)

        def _ts(key):
            return [cr_ts(c, key) for c in work["crs"]]

        def _latest(vals, require_all):
            if require_all and not all(vals):
                return None
            parsed = [(parse_iso(v, "timestamp"), v) for v in vals if v]
            return max(parsed, key=lambda t: t[0])[1] if parsed else None

        approved = _latest(_ts("cr_approved_at"), True)
        window = _latest([c.get("deploy_window_planned") for c in work["crs"]], True)
        # The authoritative SHA is release.stageSha.CR (what the gate reads).
        import release_gate as _rg  # noqa: PLC0415 -- XACA-2004: shape-safe (a malformed field reads as absent)
        sha = _rg.graded_sha(release, "CR")
        # XACA-1349 QA F1: an approval is bound to the code it approved. cr-stage stamps the SHA on the
        # CR record (cr_stage_sha); an open CR that carries an approval (rank >= cr-approved) but whose
        # stamp is ABSENT or != release.stageSha.CR is NOT approved for the CR exit (fail closed).
        # An ABSENT stamp failing closed is deliberate and safe: the engine is new on this branch, so
        # there are no in-flight engine CRs without a stamp. emergency-deployed is exempt: the 13.5 path
        # approves retroactively and never goes through cr-stage. Only while the release is at CR: the
        # GAMMA exit asks for cr-completed, not for an approval.
        if sha and _release_at_cr(release):
            for c in work["crs"]:
                st = c.get("crState")
                if st == "emergency-deployed" or _CR_RANK.get(st, -1) < _CR_RANK["cr-approved"]:
                    continue
                stamp = cr_stamped_sha(c)
                if stamp is None or stamp.lower() != str(sha).lower():
                    why = ("CR %s approved SHA %s != stageSha.CR %s: close it superseded "
                           "(kb-cr close %s --reason \"superseded by new SHA %s\" --force-close) and re-run cr-stage"
                           % (c.get("id"), (stamp[:12] if stamp else "<none stamped>"), str(sha)[:12], c.get("id"),
                              str(sha)[:12]))
                    return _fail_closed_feed(why, ids, stale=why)
        # XACA-1682: at GAMMA the exit accepts cr-completed, so an OPEN completed CR must be THIS build's (same
        # binding as a closed one). Scoped to GAMMA: the gate's only consumer of cr-completed is the GAMMA exit.
        if state == "cr-completed" and _release_at_gamma(release):
            unbound = []
            for c in work["crs"]:
                if c.get("crState") == "cr-completed":
                    ok, why = completed_cr_bound_to_build(c, release)
                    if not ok:
                        unbound.append(why)
            if unbound:
                return _fail_closed_feed("cr-completed CR is not bound to the current build: " + "; ".join(unbound),
                                         ids, completed_not_bound=unbound)
        return {"allClosed": False, "closedAfterCompletion": False, "closedNotCompleted": [],
                "completedNotBound": [], "state": state, "approvedAt": approved, "deployWindowPlanned": window,
                "crIds": ids, "crStatus": state, "cr_approved_at": approved,
                "cr_approval_expected_at": _latest(_ts("cr_approval_expected_at"), False),
                "stageSha": sha or None, "staleApproval": None,
                "approvalAssumed": any(c.get("approval_assumed") is True for c in work["crs"]),
                "stamped": stamped, "refusals": [list(r) for r in refusals], "error": None}
    except Exception as e:  # noqa: BLE001 - the gate must see "not approved", whatever went wrong
        return _fail_closed_feed("%s: %s" % (type(e).__name__, e))


# -- CLI ----------------------------------------------------------------------

def _json_arg(raw, label):
    try:
        return json.loads(raw)
    except (TypeError, ValueError) as e:
        raise ProviderError("%s: invalid JSON (%s)" % (label, e))


def _board_cli(args):
    try:
        with open(args.board, encoding="utf-8") as fh:
            board = json.loads(fh.read())
    except (OSError, ValueError) as e:
        raise ProviderError("cannot read board %s: %s" % (args.board, e))
    if args.mode == "set-expected":
        set_expected_approval(board, args.cr_id)
    else:
        evs = []
        refused = []
        ids = stamp_assumed_approvals(board, args.now, actor=args.actor, cr_ids=args.cr_id,
                                      events=evs, refusals=refused)
        for rid, why in refused:
            sys.stderr.write("approval_providers: REFUSED to stamp %s: %s\n" % (rid, why))
        if args.dry_run:                      # read-only probe: ids on stdout, board untouched
            sys.stdout.write(json.dumps(ids) + "\n")
            return 0
        if args.events_out:
            with open(args.events_out, "w", encoding="utf-8") as fh:
                fh.write(json.dumps([{"cr_id": c, "event": ev} for c, ev in evs]))
    sys.stdout.write(json.dumps(board, indent=2, ensure_ascii=False) + "\n")
    return 0


def _refresh_cr_stage_cli(args):
    """`refresh-cr-stage --board B` (XACA-1726-003): print the board with every release's stages.CR.status
    re-derived from its linked CRs. Run by the shell CR writers under the board lock (_kb_jq_atomic_write); prints
    NOTHING and exits 3 when no release changed, so the atomic write aborts and the board is not rewritten.
    Exit 2 on an unreadable board."""
    try:
        with open(args.board, encoding="utf-8") as fh:
            board = json.loads(fh.read())
        import release_gate as _rg  # noqa: PLC0415
        changed = _rg.refresh_all_cr_stage_status(board)
    except (OSError, ValueError, ImportError) as e:
        sys.stderr.write("approval_providers refresh-cr-stage: %s\n" % e)
        return 2
    if not changed:
        return 3
    sys.stdout.write(json.dumps(board, indent=2, ensure_ascii=False) + "\n")
    return 0


_RELEASE_ID_FILE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")


def _reconcile_closeout_archived(board_path, release_id, rg):
    """XACA-1812-002: a release absent from board['releases'] may be ARCHIVED -- LCARS moves the record to
    <kanban dir>/releases-archive/<id>.json (the dir that holds the board file; same derivation as the shell's
    pointer-clear path in kanban-helpers.sh). Never writes anything and never prints to stdout, so the shell's
    atomic write aborts. Exit 3 = archived and its close-out is complete (nothing to reconcile), 4 = archived but
    close-out incomplete (unarchive first), 2 = id unsafe as a filename / archive unreadable / not a release record /
    id mismatch / absent from both (fail closed)."""
    pre = "approval_providers reconcile-closeout: "
    rid = release_id if isinstance(release_id, str) else ""
    if not _RELEASE_ID_FILE_RE.match(rid) or ".." in rid:
        sys.stderr.write(pre + "release %r not found on the board (and the id is not a safe archive filename)\n"
                         % release_id)
        return 2
    archive_file = os.path.join(os.path.dirname(os.path.abspath(board_path)), "releases-archive", rid + ".json")
    if not os.path.exists(archive_file):
        sys.stderr.write(pre + "release %s not found on the board (and not in releases-archive/)\n" % rid)
        return 2
    try:
        with open(archive_file, encoding="utf-8") as fh:
            arec = json.loads(fh.read())
    except (OSError, ValueError) as e:
        sys.stderr.write(pre + "release %s: archive file %s is unreadable or unparseable: %s\n"
                         % (rid, archive_file, e))
        return 2
    if not isinstance(arec, dict):
        sys.stderr.write(pre + "release %s: archive file %s is not a JSON object\n" % (rid, archive_file))
        return 2
    if arec.get("id") != rid:
        sys.stderr.write(pre + "archive file %s holds id %r, not %s (id mismatch)\n"
                         % (archive_file, arec.get("id"), rid))
        return 2
    if rg.closeout_complete(arec):
        sys.stderr.write("already finished (archived): release %s is archived and its close-out is complete; "
                         "nothing to reconcile\n" % rid)
        return 3
    sys.stderr.write("not eligible: release %s is archived; unarchive it before reconciling\n" % rid)
    return 4


def _reconcile_closeout_cli(args):
    """`reconcile-closeout --board B --release-id R [--dry-run]` (XACA-1726-005). The pure rule is
    release_gate.reconcile_closeout. Exit 0 = changes planned (default: the new board on stdout, for
    _kb_jq_atomic_write, and the plan as JSON on stderr; --dry-run: the plan JSON on stdout, board untouched),
    3 = eligible but nothing to change (already reconciled; nothing on stdout, so the write aborts),
    4 = NOT eligible (reason on stderr), 2 = unreadable board / unknown release / usage."""
    try:
        with open(args.board, encoding="utf-8") as fh:
            board = json.loads(fh.read())
        import release_gate as _rg  # noqa: PLC0415
    except (OSError, ValueError, ImportError) as e:
        sys.stderr.write("approval_providers reconcile-closeout: %s\n" % e)
        return 2
    releases = board.get("releases") if isinstance(board, dict) else None
    rel = next((r for r in releases if isinstance(r, dict) and r.get("id") == args.release_id), None) \
        if isinstance(releases, list) else None
    if rel is None:
        return _reconcile_closeout_archived(args.board, args.release_id, _rg)
    changes, reason = _rg.reconcile_closeout(rel, board, apply=not args.dry_run)
    if reason is not None:
        sys.stderr.write("not eligible: %s\n" % reason)
        return 4
    if not changes:
        sys.stderr.write("already reconciled: no changes\n")
        return 3
    doc = {"release": args.release_id, "changes": changes}
    if not args.dry_run and any(c["field"] == "status" for c in changes):
        # XACA-2119: the release has just shipped, so its test records leave the board (records file first; the caller
        # holds the board lock and writes the board from our stdout). A failure keeps them inline, never blocks this.
        try:
            import release_test_archive  # noqa: PLC0415
            release_test_archive.archive(rel, os.path.dirname(os.path.abspath(args.board)))
        except (ImportError, ValueError) as e:
            doc["warning"] = "test records stay on the board: %s" % e
    plan = json.dumps(doc, indent=2, ensure_ascii=False)
    if args.dry_run:
        sys.stdout.write(plan + "\n")
        return 0
    if args.changes_out:   # the changes THIS evaluation applied (the shell logs these, not its pre-lock dry-run)
        with open(args.changes_out, "w", encoding="utf-8") as fh:
            fh.write(plan + "\n")
    sys.stderr.write(plan + "\n")
    sys.stdout.write(json.dumps(board, indent=2, ensure_ascii=False) + "\n")
    return 0


def _reconcile_closeout_log_cli(args):
    """`reconcile-closeout-log --team T --release-id R --actor A --changes JSON` (XACA-1726-005): the one
    per-release history entry (activity/<REL-ID>.json, the log every release action uses; releases carry no
    in-board history). Run by the shell AFTER a real board write, never inside it, so a failed write leaves no
    entry. Fire-and-forget: always exits 0."""
    try:
        import os as _os  # noqa: PLC0415
        from kanban_utils import log_activity  # noqa: PLC0415
        _os.environ["CLAUDE_AGENT_HANDLE"] = args.actor
        log_activity("release_reconcile_closeout", args.release_id, "release", field="status",
                     old_value=args.old_status, new_value="released",
                     context=json.dumps({"action": "reconcile-closeout", "actor": args.actor,
                                         "changes": _json_arg(args.changes, "--changes")}, sort_keys=True),
                     team=args.team)
    except Exception as e:  # noqa: BLE001
        sys.stderr.write("approval_providers reconcile-closeout-log: %s\n" % e)
    return 0


def _managed_cli(args):
    """Print `yes`/`no` (exit 0); any error exits 2 and the caller must treat it as engine-managed."""
    try:
        with open(args.board, encoding="utf-8") as fh:
            board = json.loads(fh.read())
        crs = board.get("crs")
        if not isinstance(crs, list):
            raise ValueError("board has no crs list")
        if args.cr_index is not None:
            cr = crs[args.cr_index] if 0 <= args.cr_index < len(crs) else None
        else:
            cr = next((c for c in crs if isinstance(c, dict) and args.cr_id in (c.get("id"), c.get("crId"))), None)
        if not isinstance(cr, dict):
            raise ValueError("CR not found on the board")
    except (OSError, ValueError, AttributeError) as e:
        sys.stderr.write("approval_providers: is-engine-managed: %s\n" % e)
        return 2
    sys.stdout.write("yes\n" if is_engine_managed(cr) else "no\n")
    return 0


def _linked_crs_cli(args):
    """`linked-crs --board B --release-id R` (XACA-1353-018): one line per CR linked to R under _linked_crs,
    `<id>\t<crState>`, then `<id>\t<missing>` per linkedCRs id with no CR on the board. The shell close-out
    (_kb_co_linked_crs: preflight + crClose) consumes THIS, so shell and server share one linkage implementation
    (id strip/str normalisation, duplicate ids, listed-but-reassigned CRs) instead of a jq re-implementation that
    drifted. Exit 0 ok; 2 on an unreadable board, a non-list releases/linkedCRs, or an id containing a tab/newline
    (which would corrupt the line format) -- callers fail closed on any non-zero."""
    try:
        with open(args.board, encoding="utf-8") as fh:
            board = json.load(fh)
        releases = board.get("releases") if isinstance(board, dict) else None
        if releases is None:
            releases = []
        if not isinstance(releases, list):
            raise TypeError("releases is not a list")
        release = next((r for r in releases if isinstance(r, dict) and r.get("id") == args.release_id),
                       {"id": args.release_id})
        crs, missing = _linked_crs(board, release)
        lines = []
        for cid, state in ([(c.get("id"), c.get("crState") or "") for c in crs]
                           + [(m, "<missing>") for m in missing]):
            cid = "" if cid is None else str(cid)
            if any(ch in cid for ch in "\t\n\r") or any(ch in str(state) for ch in "\t\n\r"):
                raise ValueError("CR id/state contains a tab or newline: %r" % cid)
            lines.append("%s\t%s" % (cid, state))
    except (OSError, ValueError, TypeError, AttributeError) as e:
        sys.stderr.write("approval_providers linked-crs: %s\n" % e)
        return 2
    for ln in lines:
        sys.stdout.write(ln + "\n")
    return 0


GAMMA_COMPLETABLE_STATES = ("deployed-prod", "emergency-deployed")
_CR_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
# The evidence `kb-cr complete` demands, one entry per line of scripts/kb-cr.sh `_kb_cr_state_required_evidence`'s
# cr-completed arm ("a|b" = OR-group: any one member satisfies the line). A hand-synced mirror; XACA-1703-014's parity
# test (tests/test_xaca1703_gamma_cr_complete.py) reads that arm and the `_kb_cr_is_v2` marker and fails if either drifts.
GAMMA_CR_COMPLETE_EVIDENCE = ("cr_deployed_prod_at|cr_emergency_deployed_at", "cr_approved_at")


def _gamma_cr_complete_blocker(cr):
    """Why `kb-cr complete` would refuse this CR (None when it would not). Mirrors scripts/kb-cr.sh
    _kb_cr_container_complete: the v2 marker (LIFECYCLE_MARKER), then _kb_cr_missing_evidence(cr-completed) =
    GAMMA_CR_COMPLETE_EVIDENCE, each line satisfied by any one non-empty member in .timestamps. Carries kb-cr's own
    remedy."""
    cid = str(cr.get("id"))
    if cr.get("cr_lifecycle") != LIFECYCLE_MARKER:
        return ("legacy CR (no v2 lifecycle marker); kb-cr complete refuses it by CR id, "
                "complete it by item-id (kb-cr complete <item-id>)")
    ts = cr.get("timestamps")
    ts = ts if isinstance(ts, dict) else {}

    def has(k):
        return ts.get(k) not in (None, False, "")

    missing = [line for line in GAMMA_CR_COMPLETE_EVIDENCE if not any(has(k) for k in line.split("|"))]
    if not missing:
        return None
    why = "missing evidence: %s" % " ".join(missing)
    if cr.get("crState") == "emergency-deployed" and "cr_approved_at" in missing:
        why += "; needs retroactive approval first: kb-cr approve %s --by <approver>" % cid
    return why


def gamma_cr_classify(board, release):
    """XACA-1703: every CR linked to `release`, as (kind, id, state, why) in board order.
      completable: deployed-prod / emergency-deployed, bound to the current build, kb-cr complete would accept it
      unbound:     deployed-prod / emergency-deployed but belongs to an earlier build (never completed)
      blocked:     kb-cr complete would refuse it (why carries kb-cr's remedy)
      invalid:     id fails ^[A-Za-z0-9][A-Za-z0-9._-]*$ (never handed to a shell command); id is the repr
      other:       any other state close-out's CR preflight does not accept (not cr-completed/cr-rejected/cr-closed)
      missing:     listed on the release but not on the board (the server's close-out preflight refuses these too)
    cr-completed / cr-rejected / cr-closed CRs are acceptable as-is and are not listed. Read-only; raises on a
    malformed board (callers fail closed)."""
    crs, missing = _linked_crs(board, release)
    out = []
    for c in crs:
        state = c.get("crState")
        if state in CLOSE_OUT_CR_CLOSABLE:
            continue
        raw = c.get("id")
        cid = str(raw)
        sdesc = state if isinstance(state, str) and state else "<none>"
        if not isinstance(raw, str) or not _CR_ID_RE.match(cid):
            out.append(("invalid", "%r" % cid, sdesc, ""))
        elif state not in GAMMA_COMPLETABLE_STATES:
            out.append(("other", cid, sdesc, ""))
        elif not cr_open_bound_to_build(c, release):
            out.append(("unbound", cid, state, ""))
        else:
            why = _gamma_cr_complete_blocker(c)
            out.append(("blocked", cid, state, " ".join(why.split())) if why else ("completable", cid, state, ""))
    for m in missing:
        out.append(("missing", str(m), "<not on board>", ""))
    return out


def _gamma_completable_crs_cli(args):
    """`gamma-completable-crs BOARD RELEASE_ID` (XACA-1703): the CRs `kb-release close-out` may `kb-cr complete`.
    stdout: one CR id per line for each linked CR whose crState is deployed-prod or emergency-deployed, which is
    bound to the release's current build (cr_open_bound_to_build) AND which kb-cr complete would accept (v2 marker +
    evidence). stderr, one line each, never on stdout: `unbound <CR-ID> <state>` (not the current build),
    `blocked <CR-ID> <state> <reason>` (kb-cr would refuse; the reason carries its remedy), `invalid <id-repr>`
    (id fails ^[A-Za-z0-9][A-Za-z0-9._-]*$, so it is never handed to a shell command), and (XACA-1703-015)
    `other <CR-ID> <state>` for a linked CR that is neither completable nor one the CR preflight accepts
    (cr-completed / cr-rejected / cr-closed), plus `missing <CR-ID>` for an id listed on the release but absent from
    the board: the shell refuses up-front when any of these exists beside a completable CR, so completion is
    all-or-nothing. Read-only. rc 0 (output may be empty); rc 2 on an unreadable board, a non-list releases/crs,
    or an unknown release."""
    try:
        with open(args.board, encoding="utf-8") as fh:
            board = json.load(fh)
        releases = board.get("releases") if isinstance(board, dict) else None
        if not isinstance(releases, list):
            raise TypeError("releases is missing or not a list")
        release = next((r for r in releases if isinstance(r, dict) and r.get("id") == args.release_id), None)
        if release is None:
            raise ValueError("release %s not found on the board" % args.release_id)
        out, notes = [], []
        for kind, cid, state, why in gamma_cr_classify(board, release):
            if kind == "completable":
                out.append(cid)
            elif kind == "invalid":
                notes.append("invalid %s" % cid)
            elif kind == "blocked":
                notes.append("blocked %s %s %s" % (cid, state, why))
            else:   # unbound | other | missing
                notes.append("%s %s %s" % (kind, cid, state) if kind != "missing" else "missing %s" % cid)
    except (OSError, ValueError, TypeError, AttributeError) as e:
        sys.stderr.write("approval_providers gamma-completable-crs: %s\n" % e)
        return 2
    for n in notes:
        sys.stderr.write(n + "\n")
    for cid in out:
        sys.stdout.write(cid + "\n")
    return 0


def main(argv=None):
    ap = argparse.ArgumentParser(prog="approval_providers.py")
    sub = ap.add_subparsers(dest="mode", required=True)
    c = sub.add_parser("compute")
    c.add_argument("--provider", required=True)
    c.add_argument("--submitted", required=True)
    c.add_argument("--profile-json", default="{}")
    s = sub.add_parser("should-stamp")
    s.add_argument("--cr-json", required=True)
    s.add_argument("--now", required=True)
    p = sub.add_parser("stamp-payload")
    p.add_argument("--cr-json", required=True)
    p.add_argument("--profile-json", required=True)
    p.add_argument("--now", required=True)
    b = sub.add_parser("stamp-board")
    b.add_argument("--board", required=True)
    b.add_argument("--now", required=True)
    b.add_argument("--cr-id", action="append", default=None)
    b.add_argument("--actor", default="kb-cr")
    b.add_argument("--events-out", default=None)
    b.add_argument("--dry-run", action="store_true")
    e = sub.add_parser("set-expected")
    e.add_argument("--board", required=True)
    e.add_argument("--cr-id", required=True)
    lk = sub.add_parser("linked-crs")   # XACA-1353-018: the shell close-out reads THE linkage from here
    lk.add_argument("--board", required=True)
    lk.add_argument("--release-id", required=True)
    cb = sub.add_parser("cr-close-block")   # XACA-1667-004: the shell close paths ask THE rule (cr_close_block)
    cb.add_argument("--board", required=True)
    cb.add_argument("--cr-id", required=True)
    rf = sub.add_parser("refresh-cr-stage")   # XACA-1726-003: shell CR writers refresh stages.CR.status after a write
    rf.add_argument("--board", required=True)
    rc = sub.add_parser("reconcile-closeout")   # XACA-1726-005: bring an already closed-out release to `released`
    rc.add_argument("--board", required=True)
    rc.add_argument("--release-id", required=True)
    rc.add_argument("--dry-run", action="store_true")
    rc.add_argument("--changes-out", default=None)
    rl = sub.add_parser("reconcile-closeout-log")
    rl.add_argument("--team", required=True)
    rl.add_argument("--release-id", required=True)
    rl.add_argument("--actor", required=True)
    rl.add_argument("--old-status", default=None)
    rl.add_argument("--changes", default="[]")
    gc = sub.add_parser("gamma-completable-crs")   # XACA-1703: close-out completes these via kb-cr complete
    gc.add_argument("board")
    gc.add_argument("release_id")
    r = sub.add_parser("is-engine-managed")
    r.add_argument("--board", required=True)
    g = r.add_mutually_exclusive_group(required=True)
    g.add_argument("--cr-id")
    g.add_argument("--cr-index", type=int)
    args = ap.parse_args(argv)
    try:
        if args.mode == "linked-crs":
            return _linked_crs_cli(args)
        if args.mode == "gamma-completable-crs":
            return _gamma_completable_crs_cli(args)
        if args.mode == "cr-close-block":
            return _cr_close_block_cli(args)
        if args.mode == "is-engine-managed":
            return _managed_cli(args)
        if args.mode == "refresh-cr-stage":
            return _refresh_cr_stage_cli(args)
        if args.mode == "reconcile-closeout":
            return _reconcile_closeout_cli(args)
        if args.mode == "reconcile-closeout-log":
            return _reconcile_closeout_log_cli(args)
        if args.mode in ("stamp-board", "set-expected"):
            return _board_cli(args)
        if args.mode == "compute":
            prov = get_provider(args.provider)
            cr = {"cr_submitted_at": args.submitted}
            profile = _json_arg(args.profile_json, "--profile-json")
            out = {"provider": prov.name,
                   "cr_approval_expected_at": prov.compute_expected(cr, profile)}
        elif args.mode == "should-stamp":
            out = {"should_stamp": should_stamp(_json_arg(args.cr_json, "--cr-json"), args.now)}
        else:
            cr = _json_arg(args.cr_json, "--cr-json")
            if not should_stamp(cr, args.now):
                raise ProviderError("should_stamp is false for this CR at now=%s; "
                                    "refusing to build payload" % args.now)
            out = stamp_payload(cr, _json_arg(args.profile_json, "--profile-json"))
    except ProviderError as e:
        sys.stderr.write("approval_providers: %s\n" % e)
        return 2
    sys.stdout.write(json.dumps(out) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
