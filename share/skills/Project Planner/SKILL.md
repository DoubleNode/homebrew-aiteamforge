---
name: project-planner
description: Strategic project planning skill that creates kanban items, subitems, and plan documents WITHOUT executing any implementation. Enforces plan-and-delegate workflow with explicit handoff checkpoint.
version: 1.14.0
author: Captain Nahla Ake (Chancellor, Starfleet Academy)
company: Starfleet Academy - Chancellor's Office
project: Dev Team LCARS Infrastructure
terminals:
  - All terminals (auto-detects team)
supported_os:
  - macOS
  - Linux
dependencies:
  - Claude Code
  - Kanban board system
  - kanban-helpers.sh
  - Kanban Manager skill
tags:
  - planning
  - project-management
  - kanban
  - delegation
  - handoff
  - architecture
  - no-execution
command_shortcut: /plan-project
last_updated: 2026-07-13 (v1.12.0)
status: production-ready
model: opus
---

# Project Planner

## Skill Metadata

**Name:** Project Planner
**Version:** 1.12.0
**Author:** Captain Nahla Ake (Starfleet Academy Chancellor)
**Command:** `/plan-project`
**Platforms:** All dev-team platforms
**Last Updated:** July 13, 2026

---

## Purpose

This skill provides **planning-only** project management. It creates all planning artifacts (kanban items, subitems, plan documents) but **NEVER executes implementation**.

The skill enforces a deliberate handoff checkpoint, allowing work to be delegated to other agents or deferred for later.

### What This Skill Does

1. **Analyzes** the project/feature requirements
2. **Researches** the codebase to understand scope and impact
3. **Creates** a kanban backlog item with proper metadata
4. **Creates** all subitems (phased implementation steps)
5. **Creates** a plan document in the team's `kanban/` directory
6. **STOPS** with explicit handoff options

### What This Skill NEVER Does

- Start implementation
- Create or modify code files
- Run tests, builds, or linters
- Make commits or PRs
- Assume approval means "start working"

---

## Critical Behavior Rules

### MANDATORY: Plan Document Creation

**Every kanban item MUST have a corresponding plan document.** This is NOT optional.

```
═══════════════════════════════════════════════════════════════════════════════
 ⛔ MANDATORY REQUIREMENT: NO KANBAN ITEM WITHOUT A PLAN DOCUMENT
═══════════════════════════════════════════════════════════════════════════════

 Before displaying the handoff checkpoint, you MUST:

   1. Create the kanban backlog item (get ITEM-ID)
   2. Create all subitems
   3. Create the plan document at: <team-kanban>/<ITEM-ID>_<description>.md
   4. VERIFY the plan document was written successfully

 The handoff checkpoint CANNOT be displayed until the plan document exists.
 If document creation fails, report the error and retry.

═══════════════════════════════════════════════════════════════════════════════
```

**Why This Is Mandatory:**
- Plan documents provide implementation context for any agent
- They preserve design decisions and rationale
- They enable delegation to other agents/terminals
- They serve as historical record of project scope
- Other agents check for plan docs when starting work

**Plan Document Location:** `<TEAM_KANBAN>/<ITEM-ID>_<10-30_char_description>.md`

⚠️ **CRITICAL: Team-Specific Paths** - Each team's plan documents MUST be stored in that team's `kanban/` directory. See [Plan Document Path Resolution](#plan-document-path-resolution) below.

**Examples (each in the team's own kanban directory):**
- `~/dev-team/kanban/XACA-0031_dark_mode_support.md` (Academy)
- `<ios-repo>/kanban/XIOS-0042_payment_flow_refactor.md` (iOS)
- `<firebase-repo>/kanban/XFIR-0055_account_deletion_api.md` (Firebase)
- `.../Starwords/kanban/XFSW-0020_setup_wizard.md` (Starwords)

### STOP AFTER PLANNING

After creating all planning artifacts (including the plan document), the skill MUST:

1. **Verify plan document exists** (use Read tool to confirm)
2. Display the "PROJECT PLANNING COMPLETE" banner
3. List all created artifacts (including plan doc path)
4. Present handoff options
5. **WAIT for explicit user instruction**

### NEVER Auto-Execute

Even if the user approves the plan, DO NOT start implementation unless they explicitly choose option 2 ("Start working on subitem 1") or similar.

**Approval of a plan is NOT permission to execute.**

### Handoff Options Template

Always end with this exact format:

```
═══════════════════════════════════════════════════════════════════════════════
 PROJECT PLANNING COMPLETE - READY FOR HANDOFF
═══════════════════════════════════════════════════════════════════════════════

 Created Artifacts:
   Kanban Item:  <ITEM-ID> "<Title>"
   Subitems:     <count> implementation phases
   Plan Doc:     <team-kanban>/<ITEM-ID>_<description>.md
   Priority:     <priority>
   Tags:         <tags>

 How would you like to proceed?

   1. DELEGATE - Assign to another agent/terminal
      Specify which team or terminal should work on this

   2. START NOW - I'll begin working on the first subitem
      Only choose this if you want ME to implement

   3. TRACK ONLY - Add to backlog, work on it later
      Item is ready whenever you want to start

   4. MODIFY PLAN - Adjust subitems or scope before proceeding
      I can add, remove, or reorder implementation phases

═══════════════════════════════════════════════════════════════════════════════
```

### Review & Test Subitem Governance

#### Protected Subitem Classification

Subitems tagged with `[Review]` or `[Test]` are **protected subitems** with special governance rules:

| Tier | Tags | Agent Can Cancel? | User Approval Required? |
|------|------|-------------------|------------------------|
| Standard | (none) | Yes, with reason | No |
| **Protected** | `[Review]`, `[Test]` | **No** | **Yes** |
| Mandatory | Core implementation | No | Yes |

#### Rules for Protected Subitems

1. **Review subitems are real work.** When a PR reviewer creates a `[Review]` subitem, they are creating a mandatory pre-merge work item — NOT an optional suggestion. All `[Review]` subitems MUST be resolved before the PR can be merged.

2. **Test subitems are real work.** When a QA tester creates a `[Test]` subitem, they are flagging quality issues that MUST be addressed.

3. **Agents CANNOT cancel protected subitems.** The only valid outcomes are:
   - **Completed** — the agent did the work
   - **Cancelled by user** — the user explicitly approved cancellation

4. **If cancellation seems warranted:** The agent must STOP, present the subitem and reasoning to the user, and WAIT for explicit approval before cancelling.

5. **"Cancelled with a reason" is NOT equivalent to "completed."** Agents must not use cancellation as a shortcut to avoid doing review/test work.

#### Severity axis on protected findings (XACA-1276)

A reviewer/tester/UX-evaluator finding filed on a PR carries an optional severity tag
immediately after its class tag: `[Review][Blocking]` / `[Review][Advisory]` (same for
`[Test]`/`[UX]`). Only `[Advisory]` de-gates the **merge** — it never de-gates the ticket's
**close**: `kb-done` still refuses while the subitem is `todo`, exactly as for a blocking
finding. **Planner-emitted trailing subitems** (`Testing & Debugging`, `PR Creation & Test
Handoff`, `QA Testing & Code Review`, `[UX] UX/UI Evaluation`, `Retrospective`, `Sync Local
Release Branch`; legacy title `Sync Local Develop Branch` is equivalent) stay **unclassified** — the planner creates them before any PR exists, so
it cannot know a finding's severity at creation time, and unclassified resolves BLOCKING
by design (fail-closed). Only a reviewer/tester/UX-evaluator filing an actual finding
*after* inspecting a diff may write `[Advisory]`. Full grammar and disposition path:
`kanban/plans/XACA-1276/XACA-1276_severity_taxonomy.md`,
`kanban/plans/XACA-1276/XACA-1276_advisory_disposition.md`.

---

## Usage

### Basic Usage

```
/plan-project Add a settings panel to Fleet Monitor that allows users to configure refresh rates and theme colors
```

### With Priority

```
/plan-project [high] Implement user authentication with OAuth2 support
```

### With Team Specification

```
/plan-project [ios] [critical] Fix the payment flow crash when card is declined
```

---

## ATTACH MODE: Planning Against Existing Items

**When to use ATTACH MODE:**

When kb-run, kb-work, or kb-debug invoke the Project Planner skill against an EXISTING kanban item that currently has ZERO subitems. This prevents duplicate item creation and allows planning to be attached to an item that was auto-created by the planning gate.

**ATTACH MODE invocation:**

```
Invoke the Project Planner skill in ATTACH MODE against this EXISTING item:

/plan-project --attach XACA-0801
```

**What ATTACH MODE does (and does NOT do):**

| Phase | Action | ATTACH MODE | Reason |
|-------|--------|-------------|--------|
| **Phase 0** | Container Selection | **SKIP** | Container decision already made — the item exists |
| **Phase 1** | Requirements Analysis | **RUN** | Read the existing item's title/description as requirements input |
| **Phase 2** | Codebase Research | **RUN** | Understand scope and architectural impact |
| **Phase 3** | Kanban Item Creation | **⛔ FORBIDDEN** | Creating another item here produces a DUPLICATE (exact prohibition, not a suggestion) |
| **Phase 4** | Subitem Creation | **RUN** | Attach implementation subitems to the EXISTING item via `kb-backlog sub add <ITEM-ID> "..."` |
| **Phase 5** | Plan Document Creation | **RUN** | Create the canonical plan document for the existing item |
| **Handoff Checkpoint** | Display options | **STOP** | ATTACH MODE still stops here — plan approval is NOT execution approval |

**ATTACH MODE Protected Subitem Governance:**

ATTACH MODE MUST still emit the protected `[Review]`, `[Test]`, and `[UX]` subitems in the appropriate trailing positions (just as standard mode does). These subitems are precisely why the planning gate exists.

**Guard: Already Has Subitems**

If the item ALREADY has subitems when you invoke ATTACH MODE, STOP and report this to the user:

```
The item XACA-0801 already has subitems. ATTACH MODE is only for items with ZERO subitems.
Existing subitems:
  - [subitem-1]
  - [subitem-2]

ACTION: Either:
  1. Use the existing subitems (item already has a plan)
  2. Ask the user to approve cancellation of existing subitems before proceeding
```

Do NOT proceed in ATTACH MODE if subitems exist.

---

## Planning Process

### Phase 0: Container Selection (MANDATORY — DO THIS FIRST)

⚠️ **ATTACH MODE NOTE:** If you are planning against an EXISTING kanban item (e.g., from the auto-planning gate), skip Phase 0 and Phase 3. See [ATTACH MODE: Planning Against Existing Items](#attach-mode-planning-against-existing-items) for full details.

```
═══════════════════════════════════════════════════════════════════════════════
 🛑 STOP — DO NOT CALL kb-backlog add YET
═══════════════════════════════════════════════════════════════════════════════

 Before creating ANY kanban container, decide which TYPE of container fits.
 The most common planning failure is creating a regular backlog item titled
 "EPIC: ...", "RELEASE: ...", or "TODO: ..." instead of using the real
 first-class container that already exists in our system.

═══════════════════════════════════════════════════════════════════════════════
```

**Decision tree — answer in order, stop at the first YES:**

| # | Question | If YES → use | If NO → continue |
|---|----------|--------------|------------------|
| 1 | Does the work span **multiple kanban items, sprints, or teams** under one strategic theme? | **Kanban EPIC** — `kb-epic create "<title>" "<desc>" <priority> <category>` then `kb-epic add-item EPIC-xxxx <ITEM-ID>` for each child. Plan doc: `EPIC-xxxx_<description>.md`. | ↓ |
| 2 | Is the work a **coordinated deployment** to one or more platforms moving through environments (DEV→QA→PROD)? | **Kanban RELEASE** — `/release create "<name>" --platforms <list>` then `/release assign <ITEM-ID> <REL-ID>`. Plan doc: `REL-xxxx_<description>.md`. | ↓ |
| 3 | Is the work a **checklist of sequential steps** inside ONE piece of work that one agent will own? | **Subitems** of an existing parent — `kb-backlog sub add <PARENT-ID> "<step>"`. (Subitems ARE the kanban TODO list — do not invent a separate "TODO" item.) | ↓ |
| 4 | Is this a **single deliverable** that fits in one work session / PR? | **Plain backlog item** — `kb-backlog add "<title>" <priority> "<desc>"`. THIS is the only correct path to `kb-backlog add`. | Re-read the request — if you can't classify it, ask the user before creating anything. |

**FORBIDDEN naming patterns (immediate STOP if you're about to type these):**

```
❌  kb-backlog add "EPIC: <anything>"          →  use kb-epic create instead
❌  kb-backlog add "Release: <anything>"       →  use /release create instead
❌  kb-backlog add "RELEASE: <anything>"       →  use /release create instead
❌  kb-backlog add "REL-2026-Q2 something"     →  use /release create instead
❌  kb-backlog add "TODO: <anything>"          →  use kb-backlog sub add instead
❌  kb-backlog add "Checklist for <anything>"  →  use kb-backlog sub add instead
❌  kb-backlog add "<Initiative>: Phase 1"     →  use kb-epic + child items instead
```

**Attach-to-existing first:** Before creating any new container, check whether a matching epic or release already exists:

```bash
source ~/dev-team/kanban-helpers.sh
kb-epic list                                    # see existing epics for this team
kb-release list  # or:  /release list           # see active releases
```

If a parent exists, **attach** the new work to it (`kb-epic add-item` / `/release assign`) instead of creating a sibling container with a similar name.

**Why this matters:** Epic and Release are first-class containers in the LCARS UI with their own tabs, progress aggregation, environment promotion, and child-item rollups. A backlog item titled `"EPIC: Foo"` is a string — it doesn't aggregate progress, doesn't appear in the EPICS tab, doesn't link to children, and pollutes the regular backlog. Same for releases and TODO checklists.

**Only after Phase 0 is complete** — and you have selected the correct container type — proceed to Phase 1.

---

### Phase 1: Requirements Analysis

1. Parse the user's project description
2. Identify key features and requirements
3. Determine scope (single feature vs. multi-phase project)
4. Identify the target team from context

### Phase 2: Codebase Research

1. Search for related existing code
2. Identify files that will need modification
3. Understand current architecture patterns
4. Note dependencies and integration points
5. **Ground every count and inventory against the filesystem** (see below)

**Tools to use:** Glob, Grep, Read, Bash (read-only counting only — `find`/`ls`/`wc`), Task (with Explore agent)

**Tools NOT to use:** Edit, Write (for code), Bash (for builds/tests)

**⚠️ MANDATORY: Count it, don't assert it**

Every quantity that reaches the plan document — how many files, personas, skills, call sites, teams, config surfaces — MUST come from a command you actually ran, not from a prior document, a ticket description, or recall.

```bash
# Right: the number comes from the filesystem
find .claude/agents-master -name '*.md' | wc -l
find skills -name SKILL.md | wc -l
grep -rl "<pattern>" <dir> | wc -l
```

Then state the number **and** how you got it, so a reader can re-run it:

> 80 personas (`find .claude/agents-master -name '*.md' | wc -l`)

**Why this is mandatory.** An asserted count is a *grounding* failure, not a reasoning failure — it is not fixed by more thinking or a bigger model, only by looking. It is also self-concealing: a plausible number attracts no scrutiny, propagates into subitems, verification checklists, and the docs those subitems rewrite, and surfaces only when someone finally counts.

Real case (XACA-0867, 2026-07-25): a plan document asserted "16 skills" in four places — **including its own verification checklist** — when the filesystem had 15. The checklist could never have caught it, because it was written from the same unverified number it was meant to check. The plan's stated purpose was to fix stale counts in a document; left unchecked it would have replaced an old wrong number with a new one.

**Corollary — a checklist item must not restate the number it verifies.** Write "counts in the doc match `find ... | wc -l` output", not "counts are 16". A check that inherits the assumption it is testing cannot fail.

**When a source document disagrees with the filesystem, the filesystem wins** — and say so explicitly in the plan, naming the stale source, so the error is corrected rather than silently carried forward.

### Phase 3: Kanban Item Creation

Create the main backlog item using kanban-helpers:

```bash
source ~/dev-team/kanban-helpers.sh && kb-backlog add "<title>" <priority> "<description>" "<jira-id>" "<os>" --points <hours>
```

**`--points` is optional at creation but the item must be estimated before work begins.** Supply an estimate here when it is reasonably known (realistic normal-human developer hours, fractional OK — e.g. `--points 4` or `--points 0.5`). If the scope is unclear at planning time, omit it and set it with `kb-backlog points <id> <hours>` before the implementing agent runs `kb-pick` or `kb-run`.

### Phase 4: Subitem Creation

Break down into implementation phases:

```bash
source ~/dev-team/kanban-helpers.sh && kb-backlog sub add <item-id> "<subitem-title>"
```

**Subitem Guidelines:**
- 3-12 subitems per project (ideal: 5-8)
- Each subitem should be 1-4 hours of work
- Order by implementation dependency
- Group related work into phases
- Include documentation as explicit subitem when appropriate

**⚠️ MANDATORY: Testing/Debugging Subitem for Code Changes**

Any project that involves code changes MUST include a dedicated **"Testing & Debugging"** subitem. This is NOT optional.

```
┌─────────────────────────────────────────────────────────────────────────────┐
│  REQUIRED: Every code-related project MUST have a Testing/Debugging subitem │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                             │
│  Standard Testing/Debugging Subitem:                                        │
│  Title: "Testing & Debugging"                                               │
│                                                                             │
│  This subitem should include:                                               │
│  • Unit test creation/updates for new functionality                         │
│  • Integration testing across affected components                           │
│  • Manual testing of user-facing features                                   │
│  • Debugging and fixing issues found during testing                         │
│  • Lint validation (SwiftLint/ktlint/ESLint)                                │
│  • Performance verification if applicable                                   │
│                                                                             │
│  Position: Should be one of the LAST subitems (after implementation)        │
│                                                                             │
│  ⛔ DO NOT skip this subitem for "small" changes                            │
│  ⛔ DO NOT combine testing with implementation subitems                     │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

**When Testing/Debugging subitem is required:**
- New feature implementation
- Bug fixes
- Refactoring existing code
- API changes
- UI/UX modifications
- Performance improvements
- Any change that modifies `.swift`, `.kt`, `.ts`, `.js`, `.py`, or other code files

**When Testing/Debugging subitem may be skipped:**
- See [Project-Level Exceptions](#project-level-exceptions) below

**⚠️ MANDATORY: PR Creation & Test Handoff Subitem for Code Changes**

Any project that involves code changes MUST also include a dedicated **"PR Creation & Test Handoff"** subitem. This is NOT optional.

```
┌─────────────────────────────────────────────────────────────────────────────┐
│  REQUIRED: Every code-related project MUST have a PR Creation & Test       │
│  Handoff subitem                                                            │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                             │
│  Standard PR Creation & Test Handoff Subitem:                              │
│  Title: "PR Creation & Test Handoff"                                       │
│                                                                             │
│  This subitem should include:                                               │
│  • Create feature branch and push to remote                                │
│  • Create PR targeting `kb-pr-base <ID>` (NEVER master), full description  │
│  • Launch the TEST gate yourself: kb-run-test <ID> --yes                   │
│  • Launch the REVIEW gate yourself: kb-run-review <ID> --yes               │
│  • UI diff: also kb-run-ux <ID> --yes (else spawn the lal UX Agent gate)   │
│  • Launch them in PARALLEL; NEVER print paste-in handoff prompts           │
│  • Run kb-pr-monitor --pr <N> --item <ID> (never a hand-rolled loop)       │
│  • Address any requested changes from QA tester or reviewer                │
│  • Merge PR after both approvals (squash merge, delete branch)             │
│  • Update kanban status (kb-done)                                          │
│                                                                             │
│  Position: Third-to-last (after Testing & Debugging, before QA Testing     │
│  & Code Review, before Retrospective)                                      │
│                                                                             │
│  ⛔ DO NOT skip this subitem — all code changes require PR + QA testing    │
│  ⛔ DO NOT combine PR creation with testing or implementation subitems     │
│  ⛔ DO NOT merge without both QA and reviewer approval                     │
│                                                                             │
│  Follows the PR Review Handoff & Monitoring workflow in CLAUDE.md:         │
│  • PR targets the branch printed by `kb-pr-base <ID>`                      │
│  • Gates launched via kb-run-test / kb-run-review <ID> --yes               │
│  • Agent-tool gates ONLY if a launcher refuses (and say so)                │
│  • gh-bot-test/gh-bot-review used for formal approval (bot identity)       │
│  • Creating agent runs kb-pr-monitor (exit-code verdicts)                  │
│  • --admin flag required (GitHub Team plan limitation)                     │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

**When PR Creation & Test Handoff subitem is required:**
- Same criteria as Testing/Debugging — any project with code changes
- New feature implementation
- Bug fixes
- Refactoring existing code
- API changes
- UI/UX modifications
- Performance improvements

**When PR Creation & Test Handoff subitem may be skipped:**
- See [Project-Level Exceptions](#project-level-exceptions) below

**⚠️ MANDATORY: QA Testing & Code Review Subitem for Code Changes**

Any project that involves code changes MUST also include a dedicated **"QA Testing & Code Review"** subitem. This is NOT optional.

```
┌─────────────────────────────────────────────────────────────────────────────┐
│  REQUIRED: Every code-related project MUST have a QA Testing & Code        │
│  Review subitem                                                             │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                             │
│  Standard QA Testing & Code Review Subitem:                                │
│  Title: "QA Testing & Code Review"                                         │
│                                                                             │
│  This subitem covers what happens AFTER the PR is created:                 │
│  • QA tester runs unit tests, lint validation, and integration tests       │
│  • QA tester validates edge cases and regression scenarios                 │
│  • QA tester submits test result via gh-bot-test (APPROVE or              │
│    REQUEST_CHANGES)                                                         │
│  • Code reviewer performs standard review checklist (Security,             │
│    Architecture, Code Quality, Performance, Testing)                       │
│  • Code reviewer submits review via gh-bot-review (APPROVE or             │
│    REQUEST_CHANGES)                                                         │
│  • On both approvals, creating agent merges PR                             │
│                                                                             │
│  Position: Third-to-last (after PR Creation & Test Handoff, before         │
│  UX/UI Evaluation and Retrospective)                                       │
│                                                                             │
│  ⛔ DO NOT skip this subitem — all code changes require QA + code review   │
│  ⛔ DO NOT combine QA testing with PR creation or implementation subitems  │
│  ⛔ DO NOT merge without both QA tester and reviewer approval              │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

**When QA Testing & Code Review subitem is required:**
- Same criteria as Testing/Debugging — any project with code changes
- New feature implementation
- Bug fixes
- Refactoring existing code
- API changes
- UI/UX modifications
- Performance improvements

**When QA Testing & Code Review subitem may be skipped:**
- See [Project-Level Exceptions](#project-level-exceptions) below

**⚠️ MANDATORY: UX/UI Evaluation Subitem for UI-Touching Projects**

Any project that modifies a user-facing interface MUST include a dedicated **"[UX] UX/UI Evaluation"** subitem. This is a protected subitem (merge gate).

```
┌─────────────────────────────────────────────────────────────────────────────┐
│  REQUIRED: UI-touching projects MUST have a [UX] UX/UI Evaluation         │
│  protected subitem                                                          │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                             │
│  Standard UX/UI Evaluation Subitem:                                        │
│  Title: "[UX] UX/UI Evaluation"  ← The [UX] tag is REQUIRED (protected)    │
│                                                                             │
│  This subitem covers UX/UI design compliance:                              │
│  • The designated UX Expert for the team performs the evaluation           │
│  • Evaluation covers: design consistency, accessibility (WCAG),            │
│    interaction flows, visual polish, responsive layout, edge cases         │
│  • UX Expert submits verdict via PR comment (pending gh-bot-ux deployment) │
│  • On approval, PR merge proceeds; on REQUEST_CHANGES, address feedback    │
│                                                                             │
│  CRITICAL: UX/UI Evaluation is a MERGE GATE                                │
│  The [UX] tag makes this a protected subitem (same as [Review]/[Test])    │
│  It MUST be resolved before PR can merge via the kb-sweep gate.            │
│                                                                             │
│  UX Expert Routing (see docs/ux-eval-gate.md for full table):             │
│  • Freelance: mayweather                                                   │
│  • Academy: lal (substitute: emh)                                          │
│  • Command: n/a (non-UI team — auto-cancel without user approval)         │
│  • DNS: n/a (non-UI team — auto-cancel without user approval)             │
│  • Finance/Medical/Legal: n/a (non-UI teams — auto-cancel)                │
│                                                                             │
│  Position: Fourth-to-last (after QA Testing & Code Review,                 │
│  before Retrospective)                                                     │
│                                                                             │
│  ⛔ DO NOT skip this subitem for UI-touching projects                      │
│  ⛔ DO NOT combine UX evaluation with other subitems                       │
│  ⛔ This is a protected subitem — agents CANNOT cancel it                  │
│                                                                             │
│  EXCEPTION: If the project does NOT touch user-facing interface:           │
│  You MAY pre-cancel [UX] at creation with reason "no UX/UI surface in     │
│  diff" (see auto-cancel section below). This is the ONLY sanctioned       │
│  case where a protected subitem can be auto-cancelled. A backstop in      │
│  the PR auto-merge loop re-opens cancelled [UX] if the diff later         │
│  reveals UI-touching paths (XACA-0703 Layer 2 heuristic).                 │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

**When UX/UI Evaluation subitem is required:**
- New feature with user-facing interface
- UI/UX modifications or design changes
- Responsive layout updates
- Accessibility improvements
- Theme or styling changes
- Any project modifying files in: `lcars-ui/`, `*.html`, `*.css`, `*.scss`, `*View.swift`, `res/layout/`, `res/drawable/`, etc.
- See docs/ux-eval-gate.md § "UI Surface Diff Paths" for complete heuristic patterns

**When UX/UI Evaluation subitem may be skipped or pre-cancelled:**
- Backend/infrastructure code with NO user-facing changes
- Documentation updates only
- Non-code teams (Command, DNS, Finance, Medical, Legal)
- Configuration changes with NO UI impact
- **PRE-CANCEL CONDITION:** Add subitem but cancel it immediately with reason "no UX/UI surface in diff" when you are certain the project does NOT modify any user-facing interface

**CRITICAL: Protected Subitem Governance for [UX]**

The `[UX]` tag designates UX/UI Evaluation as a **protected subitem** — it is a merge gate, equivalent to `[Review]` and `[Test]` subitems. This means:

1. **Agents CANNOT cancel [UX] subitems** unless:
   - The subitem was created with reason "no UX/UI surface in diff" at planning time (pre-cancelled)
   - OR the user explicitly approves cancellation

2. **Why the exception exists for "no UX/UI surface":**
   - A bot cannot accurately judge UX impact at planning time without analyzing the full PR diff
   - However, deferring the judgment to PR creation would force all projects to include the subitem
   - Solution: pre-cancel at planning if you are confident (based on project description) that no UI surfaces will be touched
   - The PR auto-merge loop implements a Layer 2 backstop heuristic (XACA-0703) that re-opens the cancelled [UX] subitem if the diff matches known UI-touching patterns — preventing false negatives

3. **Why this is the ONLY sanctioned exception:**
   - `[Review]` and `[Test]` subitems represent committed work that agents MUST complete (no cancellation except user approval)
   - `[UX]` has a principled two-layer design: planner intent + heuristic backstop
   - Allowing agents to cancel [UX] subitems outside the "no UX/UI surface" class would undermine the merge gate
   - See docs/ux-eval-gate.md for the full two-layer design and heuristic backstop implementation

4. **When assigning the subitem:**
   - If UI-touching: assign to the team's UX Expert (from routing table above)
   - If pre-cancelled: mark it done with reason "no UX/UI surface in diff"
   - The backstop will re-open it if the diff later contradicts the cancellation

**When UX/UI Evaluation subitem may be skipped:**
- See [Project-Level Exceptions](#project-level-exceptions) below

**⚠️ MANDATORY: Retrospective and Knowledge Capture Subitem for All Projects**

Every project MUST include a dedicated **"Retrospective and Knowledge Capture"** subitem as the second-to-last step. This is NOT optional for code projects. Non-code teams and non-code projects are technically exempt but strongly encouraged to include it.

```
┌─────────────────────────────────────────────────────────────────────────────┐
│  REQUIRED: Every code-related project MUST have a Retrospective and        │
│  Knowledge Capture subitem as the SECOND-TO-LAST step                      │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                             │
│  Standard Retrospective and Knowledge Capture Subitem:                     │
│  Title: "Retrospective and Knowledge Capture"                              │
│                                                                             │
│  This subitem should include:                                               │
│  • Review kanban item, git history, and PR comments                        │
│  • Review all subagent Task outputs — locate and extract "Lessons Learned" │
│    sections from each subagent's output                                    │
│  • Create the retrospective document using kb-retro-path:                  │
│    RETRO_PATH=$(kb-retro-path <ITEM-ID>)                                  │
│    cp ~/knowledge/templates/retrospective_template.md \    │
│       "$RETRO_PATH"                                                        │
│    ⛔ Do NOT manually construct the path — always use kb-retro-path       │
│  • Fill in the Delegation Map — EVERY Task tool invocation during the     │
│    project MUST be logged (subagent_type, subitem, what they did)          │
│  • Categorize each lesson into knowledge tiers:                             │
│    - Agent tier    → ~/knowledge/agents/<persona>/                          │
│    - Subject tier  → ~/knowledge/subjects/<topic>/                          │
│    - Project tier  → resolved per project (configurable, see below)         │
│      • Default per SPEC.md §4.4: $KB_KNOWLEDGE_GLOBAL_ROOT/projects/<slug>/ │
│      • Override via .knowledge-config.yml `project_knowledge_path:` or      │
│        the KB_KNOWLEDGE_PROJECT_PATH env var                                │
│      • dev-team uses repo-local override: <repo>/kanban/knowledge/project/  │
│    - A lesson CAN go to multiple tiers if it spans domains                 │
│  • Use kb-knowledge-add to scaffold new entries:                           │
│    kb-knowledge-add agent <persona> "<title>"                             │
│    kb-knowledge-add subject "<topic>" "<title>"                           │
│    kb-knowledge-add project ["<optional-slug>"] "<title>"                 │
│  • Fill in the "Knowledge Entries Created" table in the retrospective doc  │
│  • Run cross-agent review: re-spawn each unique subagent type from the    │
│    Delegation Map to review the retrospective and extract knowledge to    │
│    their own directories (see Cross-Agent Review section below)           │
│  • Update the Cross-Agent Review table in the retrospective doc           │
│  • Mark this retrospective subitem done ONLY after all agents reviewed    │
│                                                                             │
│  For full schema details, see:                                             │
│    - ~/knowledge/SPEC.md — four-tier schema contract                       │
│    - ~/knowledge/docs/USAGE.md — daily operations and tools               │
│  Original planning context: XACA-0222 (Phase 9 completion)               │
│                                                                             │
│  Position: SECOND-TO-LAST subitem (after QA Testing & Code Review,         │
│  before Sync Local Release Branch)                                         │
│                                                                             │
│  ⛔ DO NOT skip this subitem for code-related projects                     │
│  ⛔ DO NOT combine retrospective with implementation or PR subitems        │
│  ⛔ DO NOT skip writing knowledge entries to ALL appropriate locations     │
│  ⛔ DO NOT skip creating the retrospective document                        │
│  ⛔ NEVER include secrets, credentials, or PII in knowledge entries or     │
│     retrospective documents                                                │
│  ⛔ NEVER claim "lessons captured inline in retrospective" as reason to    │
│     skip creating knowledge entries — inline lessons are effectively dead   │
│     because no agent reads retrospectives before starting work. Only       │
│     INDEX.md and knowledge entry files get consulted.                      │
│  ⛔ MINIMUM 1 knowledge entry per retrospective is REQUIRED. If a project │
│     truly taught nothing new, you MUST explicitly cite the existing         │
│     knowledge entries that already cover the lessons and verify they exist. │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

**🚨🚨🚨 CRITICAL: Retrospective File Naming & Location Rules 🚨🚨🚨**

These rules are absolute. Violations cause broken cross-references, polluted knowledge bases, and wasted cleanup effort.

```
┌─────────────────────────────────────────────────────────────────────────────┐
│  RETROSPECTIVE FILE NAMING                                                  │
│                                                                             │
│  Pattern:  <ITEM-ID>_<desc>_RETROSPECTIVE.md                              │
│                                                                             │
│  The <desc> MUST match the plan document's description slug exactly.       │
│                                                                             │
│  Example — if the plan document is:                                        │
│    XACA-0083_division_analytics_dashboards.md                              │
│  Then the retrospective MUST be:                                           │
│    XACA-0083_division_analytics_dashboards_RETROSPECTIVE.md                │
│                                                                             │
│  ❌ WRONG:  XACA-0083_RETROSPECTIVE.md          (missing <desc>)          │
│  ❌ WRONG:  xaca-0083-retro.md                   (wrong format entirely)   │
│  ❌ WRONG:  XACA-0083-RETROSPECTIVE.md           (hyphen instead of _)    │
│  ✅ RIGHT:  XACA-0083_division_analytics_dashboards_RETROSPECTIVE.md       │
│                                                                             │
├─────────────────────────────────────────────────────────────────────────────┤
│  RETROSPECTIVE FILE LOCATION                                                │
│                                                                             │
│  Retrospective documents live in ONE place only:                           │
│                                                                             │
│    <kanban-dir>/<ITEM-ID>_<desc>_RETROSPECTIVE.md                         │
│                                                                             │
│  For Academy:  ~/dev-team/kanban/                                          │
│  For iOS:      <ios-repo>/kanban/                                          │
│  For Android:  <android-repo>/kanban/                                      │
│  For Firebase: <firebase-repo>/kanban/                                     │
│                                                                             │
│  ⛔ NEVER copy retrospective documents into knowledge directories          │
│  ⛔ NEVER place retros in ~/dev-team/docs/kanban/                          │
│  ⛔ NEVER place retros in knowledge directories                             │
│                                                                             │
├─────────────────────────────────────────────────────────────────────────────┤
│  RETROSPECTIVE vs. KNOWLEDGE ENTRIES — THEY ARE DIFFERENT THINGS           │
│                                                                             │
│  Retrospective documents:                                                  │
│    → Live in kanban/ only                                                  │
│    → Are NOT knowledge entries                                             │
│    → Must NOT appear in any INDEX.md                                       │
│    → Must NOT be copied to knowledge directories                           │
│                                                                             │
│  Knowledge entries (extracted FROM retrospectives):                         │
│    → Live in FOUR-TIER schema directories                                  │
│    → AGENT tier: ~/knowledge/agents/<persona>/kNNN-<slug>.md              │
│    → SUBJECT tier: ~/knowledge/subjects/<topic>/sNNN-<slug>.md             │
│    → PROJECT tier: <repo>/kanban/knowledge/project/pNNN-<slug>.md          │
│    → ARE listed in INDEX.md in their tier directory                        │
│    → Use kb-knowledge-add to scaffold new entries                          │
│                                                                             │
│  The retrospective PROCESS creates knowledge entries.                      │
│  The retrospective DOCUMENT is not itself a knowledge entry.               │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

**Subagent Prompt Requirements for Knowledge Capture:**

When any project subitem is delegated to a subagent via the Task tool, the subagent
prompt MUST include the following sections in this order:

1. **Task Identity** (kanban item, subitem, goal)
2. **Worktree Context** (if applicable — with explicit "DO NOT switch branches" warning)
3. **Subitem Tracking Commands** (`kb-backlog sub start/done`)
4. **⛔ FORBIDDEN ACTIONS** — The load-bearing perimeter block
5. **Work Instructions** (clear steps and acceptance criteria)
6. **Lessons Learned** instruction (below)
7. **MANDATORY FINAL STEP** (crew avatar removal)

### ⛔ FORBIDDEN ACTIONS Block (MANDATORY for All Subagent Prompts)

Every subagent prompt MUST include a clearly-visible ⛔ FORBIDDEN ACTIONS block near the top (after task identity, before work instructions). This block has measurably reduced subagent scope drift and unsafe shortcuts (XACA-0222, XACA-0239).

**Universal Forbidden Actions (Always Include):**
```
⛔ FORBIDDEN ACTIONS — Do not do these:
  ⛔ Do not check out develop or master
  ⛔ Do not switch branches (worktree lock violation)
  ⛔ Do not run git worktree remove, git worktree prune, or delete worktree directories
  ⛔ Do not modify files outside the named scope for this subitem
  ⛔ Do not refactor unrelated code "while you're here" — expand scope only with explicit instruction
  ⛔ Do not skip lint or tests when the parent task includes them
  ⛔ Do not include secrets, credentials, API keys, or PII in any artifact (output, files, comments)
  ⛔ Do not bypass --no-verify, --no-gpg-sign, or skip git hooks
```

**Task-Specific Additions (Add 1–2 items per delegation):**
Examples:
- ⛔ Do not edit anything in `<team>/` directory (team boundary violation)
- ⛔ Do not modify `<unrelated-file>` — out of scope for this subitem
- ⛔ Do not run xcodegen (overwrites manual config; needs user approval)
- ⛔ Do not commit directly to develop (use feature branch, open PR)

**Why This Is Mandatory:** Subagents start cold and pattern-match the prompt. Without an explicit perimeter, they drift toward refactoring, shortcut commands, and scope expansion. The block must be visible (emoji + list form) and scannable — burying it reduces compliance. See XACA-0239 and `~/knowledge/templates/subagent_prompt_template.md` for complete guidance.

### Lessons Learned Instruction (MANDATORY for All Subagent Prompts)

The subagent prompt MUST include this instruction at the end (before the LCARS cleanup instruction):

```
Before returning your output, include a "Lessons Learned" section at the end with:
- Any technical lessons, gotchas, or surprising behaviors you encountered
- Mistakes you made or nearly made and how you caught them
- Patterns or approaches that worked particularly well
- Anything a future agent doing similar work should know
Keep it brief (3-7 bullet points). The implementing agent will extract these during
the retrospective step.
```

This is required so the implementing agent has source material for subagent lessons
when creating the retrospective document. Without it, subagent lessons are lost when
the Task completes.

**🚨 MANDATORY: Retrospective Subitem Delegation Prompt**

When delegating the "Retrospective and Knowledge Capture" subitem to a subagent via the Task tool, the delegation prompt MUST include:

1. The universal ⛔ FORBIDDEN ACTIONS block (from the section above)
2. Task-specific forbidden actions (e.g., "Do not edit knowledge-base entries that belong to other agents")
3. These specific retrospective-file creation instructions (in addition to the standard "Lessons Learned" instruction):

The instructions must include:

````
## CRITICAL: Retrospective File Creation (MANDATORY)

You MUST create a retrospective FILE. Knowledge entries alone are NOT sufficient.

Steps:
1. Get the retrospective file path:
   RETRO_PATH=$(source ~/dev-team/kanban-helpers.sh && kb-retro-path <ITEM-ID>)
2. Copy the template:
   cp ~/knowledge/templates/retrospective_template.md "$RETRO_PATH"
3. Fill in ALL sections of the retrospective document
4. Create knowledge entries (separate files in the knowledge directory)
5. The `kb-backlog sub done` command will BLOCK completion if the retro file is missing

⛔ DO NOT skip creating the retrospective file
⛔ DO NOT confuse knowledge entries with the retrospective document — they are DIFFERENT things
⛔ The retrospective file MUST exist at the path returned by kb-retro-path
````

**Why This Is Mandatory:**
Agents delegated the retrospective subitem have historically focused on knowledge entries (which they understand well) while skipping the retrospective file (which they don't realize is a separate, mandatory artifact). This explicit prompt template ensures the subagent knows both are required. The `kb-backlog sub done` command enforces this — it will refuse to mark the subitem complete if the retrospective file is missing.

**When Retrospective and Knowledge Capture subitem is required:**
- New feature implementation
- Bug fixes
- Refactoring existing code
- API changes
- UI/UX modifications
- Performance improvements
- Any project that involves code changes in a git repository

**When Retrospective and Knowledge Capture subitem may be skipped:**
- See [Project-Level Exceptions](#project-level-exceptions) below

**Note for non-code projects:** Even when technically exempt, non-code projects (planning, documentation, infrastructure design, strategy) are strongly encouraged to include the Retrospective subitem. Lessons about planning, communication, scope estimation, and coordination are just as valuable as technical lessons.

**🚨 MANDATORY: Cross-Agent Retrospective Review**

The retrospective is NOT a single-agent activity. Every agent who contributed to a project — planner, implementer, reviewer, subagent — should review the retrospective and extract knowledge relevant to their own domain.

```
┌─────────────────────────────────────────────────────────────────────────────┐
│  CROSS-AGENT RETROSPECTIVE REVIEW PROCESS                                  │
│                                                                             │
│  After the implementing agent creates the retrospective document:          │
│                                                                             │
│  1. IMPLEMENTING AGENT writes the retrospective document and extracts      │
│     their own knowledge entries (as already documented above)              │
│                                                                             │
│  2. ALL INVOLVED AGENTS must review the retrospective and extract          │
│     knowledge entries relevant to THEIR domain:                            │
│                                                                             │
│     • PLANNING AGENT (e.g., Nahla) — lessons about scope estimation,      │
│       phasing decisions, requirement gaps, plan-vs-reality divergence      │
│     • REVIEWING AGENT — lessons from PR feedback, review patterns          │
│     • TESTING AGENT (e.g., Thok) — lessons about test strategy, QA gaps   │
│     • SUBAGENTS (e.g., Reno) — lessons from implementation challenges     │
│       encountered during delegated subitems                                │
│                                                                             │
│  3. Each involved agent writes knowledge entries to THEIR OWN knowledge   │
│     directory (primary + backup) and updates THEIR OWN INDEX.md           │
│                                                                             │
│  WHO COUNTS AS "INVOLVED":                                                 │
│     ✅ Agent who planned the project (created the plan document)           │
│     ✅ Agent who implemented the project (wrote the code)                  │
│     ✅ Agent who reviewed the PR                                           │
│     ✅ Agents who were delegated subitems via the Task tool                │
│     ❌ Agents who were NOT part of the project in any capacity             │
│                                                                             │
│  IMPORTANT: Not every involved agent will have knowledge to extract.       │
│  If an agent reviews the retrospective and finds nothing relevant to      │
│  their domain, that is fine — do NOT create entries just to have entries.  │
│  Only create entries when there is a genuine lesson worth preserving.      │
│                                                                             │
│  The implementing agent's retrospective subitem is NOT complete until      │
│  all involved agents have had the opportunity to review.                   │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

**How to Run Cross-Agent Review for Subagents:**

Subagents spawned via the Task tool are ephemeral — they don't persist after returning.
To give them the opportunity to review the retrospective, the **implementing agent**
re-spawns each unique subagent type after writing the retrospective document:

```
For each unique subagent_type in the Delegation Map:

1. Spawn a Task with that subagent_type
2. Provide the full retrospective document content in the prompt
3. Tell the subagent:
   - "Review this retrospective for lessons relevant to YOUR domain"
   - "If you find genuine lessons, write knowledge entries to YOUR
     knowledge directory (primary + backup) and update YOUR INDEX.md"
   - "If nothing is relevant to your domain, reply with 'No entries —
     reviewed, nothing applicable' so I can mark you as reviewed"
   - Provide the agent's knowledge directory paths
4. Record the result in the Cross-Agent Review table
```

For **non-subagent involved parties** (planning agent, reviewer) who run in separate
terminals, the implementing agent should note their names in the Cross-Agent Review
table as "Pending" — those agents review the retrospective in their own sessions.

**Pre-Project Knowledge Review (reinforcement):** Before beginning work on any new project, agents SHOULD read both their personal `INDEX.md` and their team's `project/INDEX.md`. This is specified in each agent's persona under "Knowledge Base," and is reinforced here. Use the Tag Index in both files to surface entries relevant to the current work area. This review should happen before Phase 1 (Requirements Analysis) or at the very start of implementation — not after.

**⚠️ MANDATORY: Sync Local Release Branch Subitem**

Every code-related project MUST include a dedicated **"Sync Local Release Branch"** subitem as the very last step. Tickets merge into their release branch (the PR base from `scripts/kb-pr-base <ITEM-ID>`: the release branch when the item is in a branch-mode release, else the team integration branch, which is `develop` in trunk mode), so the sync targets that branch, not necessarily `develop`. This keeps the local copy of that branch current after the PR merges, preventing stale branch issues for subsequent work.

```
┌─────────────────────────────────────────────────────────────────────────────┐
│  REQUIRED: Every code-related project MUST have a Sync Local Release       │
│  Branch subitem as the FINAL step                                          │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                             │
│  Standard Sync Local Release Branch Subitem:                               │
│  Title: "Sync Local Release Branch"                                        │
│                                                                             │
│  This subitem MUST verify THREE GATES before calling kb-done:              │
│                                                                             │
│  GATE 1 — Worktree is clean                                                │
│  • From the worktree (or current working dir):                             │
│      git status --porcelain      # MUST be empty                           │
│  • If non-empty: STOP. Investigate and commit, stash, or restore.          │
│    Uncommitted work has been found stranded on develop in the main repo    │
│    (see XACA-0347). Do NOT proceed until the tree is clean.                │
│                                                                             │
│  GATE 2 — PR is fully merged (not just approved)                           │
│  • Confirm via the GitHub API:                                             │
│      gh pr view <N> --json state --jq '.state'   # MUST be "MERGED"        │
│  • If "OPEN" or "CLOSED" (without merge): STOP and resolve before syncing. │
│                                                                             │
│  GATE 3 — Local release branch is synced with the merge                    │
│  • Run from anywhere in the repo (worktree or main clone):                 │
│      kb-sync-branch --item <ITEM-ID> --pr <N>      # MUST exit 0           │
│    (in the dev-team repo itself: scripts/kb-sync-branch --item ...)        │
│  • The branch is the PR base from `scripts/kb-pr-base <ITEM-ID>`: the      │
│    release branch for an item in a branch-mode release, else the team      │
│    integration branch (develop in trunk mode — behaves exactly as before). │
│  • The tool works on the MAIN checkout, fetches the branch's real remote   │
│    (never assumes "origin" — this repo's remote is `dev-team`), and        │
│    fast-forwards ONLY. It never switches the main repo's branch: if the    │
│    main repo is on that branch it fast-forwards it; otherwise it moves the │
│    local branch ref in place without touching the working tree.            │
│  • --pr <N> requires the PR to be MERGED with base == the branch, then     │
│    verifies its merge commit is on the synced branch (--expect <commit>    │
│    verifies an explicit commit).                                           │
│  • Exit codes: 0 synced/already current · 1 error · 2 usage ·              │
│    3 STOPPED for a human (dirty tree on that branch, local branch          │
│    diverged, branch checked out in another worktree) · 4 expected/merge    │
│    commit NOT present after sync.                                          │
│  • On 3: STOP and report to the user. NEVER switch branches, stash,        │
│    reset or force. On 4: investigate before proceeding.                    │
│  • Submodules (XACA-1985): if the output says the fast-forward moved       │
│    submodule gitlink(s) (this repo's homebrew-tap), the submodule          │
│    checkout is left BEHIND (`git status` shows ' M homebrew-tap'; a        │
│    re-run then exits 3 on the dirty tree). Act on the HINT:                │
│    - main repo ON the branch: run the printed                              │
│      `git -C <main> submodule update --init -- <paths>`. Do NOT re-run     │
│      kb-sync-branch first: the moved submodule is now a local change, so   │
│      a re-run (with or without --update-submodules) exits 3. To have the   │
│      tool update them, pass --update-submodules on the FIRST sync (rc 3    │
│      if a submodule has local changes or the update fails: STOP, report).  │
│    - main repo on another branch: nothing to do now; the hint says to      │
│      run `git submodule update` after that branch is checked out.          │
│    The hint never changes the exit code.                                   │
│                                                                             │
│  Only after ALL THREE GATES pass:                                          │
│  • Mark the kanban item as done:                                           │
│      source ~/dev-team/kanban-helpers.sh && kb-done                        │
│                                                                             │
│  Position: ALWAYS the LAST subitem (after Retrospective)                   │
│                                                                             │
│  ⛔ DO NOT skip this subitem — stale local branches cause merge conflicts   │
│  ⛔ DO NOT mark the task complete without all three gates passing           │
│  ⛔ DO NOT hard-code `git checkout develop && git pull origin develop`      │
│  ⛔ DO NOT run `git worktree remove` — agents are forbidden from removing   │
│     or deleting worktrees (standing user rule)                             │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

**Release close-out rule (user decision 2026-11-17):** the per-ticket Sync subitem syncs ONLY the `kb-pr-base` branch, never `develop` in branch mode. The integration branch (`develop`) is synced locally only at release close-out: after `kb-release close-out` merges the release branch into the integration branch and promotes to PROD, it prints a LOCAL SYNC step, `kb-sync-branch <integration> --repo <repo> --expect <sha>`. Close-out itself never touches the local repo, so the operator runs that printed command (same real-remote, fast-forward-only, stop-on-local-changes rules).

**Backward compatibility:** existing subitems titled "Sync Local Develop Branch" (1,234 on the academy board) are NOT renamed. `kb-sweep` treats both titles as framework subitems, and a ticket carrying the old title follows the new gate above.

**Ordering of Mandatory Trailing Subitems:**
```
┌─────────────────────────────────────────────────────────────────────────────┐
│  For all code-related projects, the LAST SIX subitems must always be:    │
│                                                                             │
│  ... (implementation subitems) ...                                         │
│  N-5. Testing & Debugging                    ← Sixth-to-last (MANDATORY)  │
│  N-4. PR Creation & Test Handoff             ← Fifth-to-last (MANDATORY)  │
│  N-3. QA Testing & Code Review               ← Fourth-to-last (MANDATORY) │
│  N-2. [UX] UX/UI Evaluation                  ← Third-to-last (IF UI)      │
│  N-1. Retrospective and Knowledge Capture    ← Second-to-last (MANDATORY) │
│  N.   Sync Local Release Branch              ← Always LAST (MANDATORY)    │
│                                                                             │
│  Notes:                                                                    │
│  • [UX] is conditionally required only for UI-touching projects           │
│  • For non-UI projects: omit [UX], shift to N-2. Retrospective            │
│  • [UX] is a protected subitem (merge gate, like [Review]/[Test])         │
│                                                                             │
│  This order ensures:                                                       │
│  • All code is tested BEFORE the PR is created                             │
│  • Lint validation passes BEFORE the PR is opened                          │
│  • The PR contains fully tested, lint-clean code                           │
│  • A formal QA testing gate validates all tests pass after PR is open      │
│  • Code reviewers receive QA-validated code ready for review               │
│  • UX Expert evaluates UI changes for design/accessibility compliance      │
│  • Knowledge is captured AFTER the PR is merged and project is complete    │
│  • PR review feedback is available when writing the retrospective          │
│  • Local release branch (kb-pr-base) is fully synced after merge completes │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

### Project-Level Exceptions

Not all teams and projects produce code, and not all code projects touch user-facing interfaces. The mandatory trailing subitems (Testing & Debugging, PR Creation & Test Handoff, QA Testing & Code Review, UX/UI Evaluation, Retrospective and Knowledge Capture, Sync Local Release Branch) apply **only to projects that involve code changes in a git repository**. UX/UI Evaluation is conditional on touching a user-facing interface. The Retrospective and Sync subitems follow the same exception rules as Testing & PR, but even exempt projects are encouraged to include them.

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                   EXCEPTION RULES FOR MANDATORY SUBITEMS                    │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                             │
│  EXCEPTION 1: Non-Code Teams                                               │
│  ─────────────────────────────────────────────────────────────────────────  │
│  Teams that do NOT maintain a code repository are EXEMPT from all six      │
│  mandatory trailing subitems (Testing, PR, QA, UX, Retrospective, Sync).  │
│                                                                             │
│  Exempt teams:                                                              │
│  • Command (XCMD-)  — Strategic/planning documents only, no code           │
│  • Legal (XLCP-)    — Case management, no code repository                  │
│  • DNS (XDNS-)      — Infrastructure automation, no user-facing UI         │
│  • Finance (XFIN-)  — Personal finance tracking, no team UI                │
│  • Medical (XMED-)  — Personal health tracking, no team UI                 │
│                                                                             │
│  These teams have no codebase to test, no branches to PR, and no           │
│  CI/CD pipeline. Their deliverables are documents, plans, and strategy.    │
│  [UX] is auto-cancelled for non-UI teams at creation.                      │
│                                                                             │
│  ⚠️ ENCOURAGED: Even exempt teams benefit from retrospectives. Non-code   │
│  lessons about planning, communication, and coordination are valuable.     │
│                                                                             │
│  EXCEPTION 2: Non-Code Projects on Code Teams                              │
│  ─────────────────────────────────────────────────────────────────────────  │
│  Even on teams that normally produce code, some projects are non-code:     │
│                                                                             │
│  All six subitems may be skipped when the project involves ONLY:           │
│  • Documentation updates (README, guides, ADRs)                            │
│  • Asset updates (images, strings, localization files)                     │
│  • Planning/research tasks with no code output                             │
│  • Strategic initiatives or process changes                                │
│                                                                             │
│  ⚠️ ENCOURAGED: Even for non-code projects, a Retrospective subitem is    │
│  recommended. Lessons from planning and documentation work are valuable.   │
│                                                                             │
│  EXCEPTION 3: Non-UI Code Projects                                         │
│  ─────────────────────────────────────────────────────────────────────────  │
│  Projects that involve code changes but do NOT modify user-facing          │
│  interfaces may skip the [UX] UX/UI Evaluation subitem.                    │
│                                                                             │
│  Skip [UX] when the project involves ONLY:                                 │
│  • Backend APIs with no user-facing changes                                │
│  • Infrastructure/DevOps code                                              │
│  • Configuration changes with no UI impact                                 │
│  • Data model changes without UI effects                                   │
│                                                                             │
│  Pre-cancel [UX] when you are CERTAIN no UI surfaces will be touched:      │
│    Title: "[UX] UX/UI Evaluation"                                          │
│    Reason: "no UX/UI surface in diff"                                      │
│                                                                             │
│  ⚠️ IMPORTANT: A backstop heuristic in the PR auto-merge loop               │
│  (XACA-0703 Layer 2) will re-open [UX] if the diff later reveals          │
│  UI-touching paths — preventing false negatives.                           │
│                                                                             │
│  EXCEPTION 4: Direct-to-Develop Changes                                    │
│  ─────────────────────────────────────────────────────────────────────────  │
│  The PR Creation & Test Handoff and QA Testing & Code Review subitems      │
│  (only) may be skipped when:                                               │
│  • Changes are minor and committed directly to develop                     │
│  • Agent is NOT in a worktree (main repo, on develop branch)              │
│  • Changes are config files, RELNOTES, or small fixes                      │
│  • Testing & Debugging subitem STILL APPLIES if code was changed          │
│  • [UX] subitem STILL APPLIES if UI was modified (even direct-to-dev)     │
│  • Retrospective subitem STILL APPLIES                                     │
│  • Sync Local Release Branch subitem STILL APPLIES                        │
│                                                                             │
│  ⚠️ NOTE: This exception does NOT exempt Testing, UX, Retrospective, or  │
│  Sync — tested code can be committed directly, UX evaluation still needed  │
│  for UI changes, and the local branch must still be synced after commits. │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

**Quick Reference — Which Subitems Does My Project Need?**

| Scenario | Testing & Debugging | PR Creation & Test Handoff | QA Testing & Code Review | [UX] UX/UI Eval | Retrospective | Sync Develop |
|----------|:-------------------:|:--------------------------:|:------------------------:|:---------------:|:-------------:|:------------:|
| Code project on code team (UI-touching, worktree) | **REQUIRED** | **REQUIRED** | **REQUIRED** | **REQUIRED** | **REQUIRED** | **REQUIRED** |
| Code project on code team (non-UI, worktree) | **REQUIRED** | **REQUIRED** | **REQUIRED** | Skip/Cancel | **REQUIRED** | **REQUIRED** |
| Code project on code team (UI-touching, direct to develop) | **REQUIRED** | Skip | Skip | **REQUIRED** | **REQUIRED** | **REQUIRED** |
| Code project on code team (non-UI, direct to develop) | **REQUIRED** | Skip | Skip | Skip | **REQUIRED** | **REQUIRED** |
| Non-code project on code team (docs, assets) | Skip | Skip | Skip | Skip | Encouraged | Skip |
| Command team (XCMD) — any project | Skip | Skip | Skip | Skip | Encouraged | Skip |
| Legal team (XLCP) — any project | Skip | Skip | Skip | Skip | Encouraged | Skip |
| Config-only changes (non-code) | Skip | Skip | Skip | Skip | Encouraged | Skip |
| Planning/research with no code output | Skip | Skip | Skip | Skip | Encouraged | Skip |

**Decision Flow:**

```
Is this a code-related project?
├── NO → Skip Testing, PR, QA, UX, and Sync mandatory subitems
│         (docs, assets, planning, strategy, Command/Legal/DNS teams)
│         → Retrospective is encouraged but not required
│
└── YES → Does the team maintain a code repository?
    ├── NO → Skip Testing, PR, QA, UX, and Sync mandatory subitems
    │         (Command/XCMD, Legal/XLCP, DNS/XDNS, etc.)
    │         → Retrospective is encouraged but not required
    │
    └── YES → Will changes go through a PR?
        ├── YES → ALL SIX subitems required (UI-touching projects)
        │          (Testing + PR Handoff + QA Review + UX + Retrospective + Sync)
        │          (worktree work, feature branches, UI changes)
        │
        ├── SOME UI → Testing + PR Handoff + QA Review REQUIRED
        │              UX subitem REQUIRED (if UI-touching)
        │              Retrospective + Sync REQUIRED
        │
        └── NO (direct-to-develop) → Testing subitem REQUIRED
                  PR Handoff and QA Review skipped
                  UX subitem REQUIRED (if UI-touching, even direct-to-develop)
                  Retrospective subitem REQUIRED
                  Sync Local Release Branch subitem REQUIRED
                  (minor fixes direct to develop, not in worktree)
```

### Phase 5: Plan Document Creation (MANDATORY)

**⚠️ This phase is REQUIRED. Do NOT skip to the handoff checkpoint without completing this phase.**

Create a comprehensive plan document following the template below.

**Location:** `<team-kanban>/<ITEM-ID>_<10-30_char_description>.md`

⚠️ **CRITICAL: Use the correct team kanban directory based on the item prefix!**
- See [Plan Document Path Resolution](#plan-document-path-resolution) for the full mapping
- NEVER put non-Academy (non-XACA) plan docs in `~/dev-team/kanban/`

**Naming Convention:**
- Use the ITEM-ID exactly as assigned (e.g., `XACA-0031`)
- Description should be 10-30 characters, lowercase, underscores for spaces
- Determine the correct team directory from the prefix

**Examples by Team (each in their OWN kanban directory):**
- Academy: `~/dev-team/kanban/XACA-0031_dark_mode_support.md`
- iOS: `<ios-repo>/kanban/XIOS-0042_payment_refactor.md`
- Firebase: `<firebase-repo>/kanban/XFIR-0055_account_api.md`
- Freelance: `.../Starwords/kanban/XFSW-0020_setup_wizard.md`

**Minimum Content Requirements:**

Every plan document MUST include:
0. ✅ **Canonical marker** (HTML comment `<!-- plan_doc: canonical -->` on line 1, above the H1)
1. ✅ **Header metadata** (Status, Priority, Tags, Created date, Team)
2. ✅ **Summary** (2-4 sentences describing the project)
3. ✅ **Requirements** (numbered list of what must be accomplished)
4. ✅ **Design Decisions** (at least one architectural/implementation decision)
5. ✅ **Files to Modify** (specific file paths, not generic descriptions)
6. ✅ **Implementation Order** (phased steps matching subitems)
7. ✅ **Subitems Table** (all subitems with IDs and status)
8. ✅ **Verification Checklist** (testable acceptance criteria)
9. ✅ **Wiring** (every call-site hookup as a discrete, named step — see below)

> **Wiring is mandatory, not optional (XACA-0297).** A Phase 6 retrospective (XACA-0296) found that pseudocode showing a new function being called is not the same as a step that says *do the hookup*. Two subagents wrote fully correct, self-contained code that nothing ever called — the audit-assembler hookup for a new view generator, and the dispatcher line for a new shell subcommand — because the plan's pseudocode implied the call but never listed it as its own step. The plan document MUST enumerate each integration point explicitly: which function, in which file, called from where. A pseudocode snippet showing `foo() calls bar()` does not satisfy this — `bar()`'s registration into `foo()` needs its own numbered line in Implementation Order (or its own Wiring subsection) naming the exact call site.

> **Marker Convention (XACA-0478):** The `<!-- plan_doc: canonical -->` marker on line 1 lets `kb-retro-path` distinguish the canonical plan doc from side-docs (audit reports, SPECs, instruction files, feasibility notes) when `kanban/plans/<ID>/` contains multiple plan-adjacent files. The marker is invisible in GitHub Markdown, Confluence, and the LCARS UI plan viewer (per CommonMark HTML-comment stripping). **Side-docs MUST NOT carry this marker** — that is what makes the resolver pick correctly. Only the one canonical plan doc per item gets the marker.

**Template:**

```markdown
<!-- plan_doc: canonical -->
# <ITEM-ID>: <Title>

**Status:** Planning Complete
**Priority:** <Critical | High | Medium | Low>
**Tags:** <comma-separated tags>
**Created:** <YYYY-MM-DD>
**Team:** <Team Name>

---

## Summary

<2-4 sentence description of the project/feature>

## Requirements

<Numbered list of requirements>

---

## Design Decisions

### <Decision Area 1>
<Explanation of architectural choice>

### <Decision Area 2>
<Explanation of implementation approach>

---

## Files to Modify

### New Files to Create

| File | Purpose |
|------|---------|
| `path/to/file.ext` | Description |

### Existing Files to Modify

| File | Changes |
|------|---------|
| `path/to/existing.ext` | Description of changes |

---

## Implementation Order

### Phase 1: <Phase Name>
1. <Step description>
2. <Step description>

### Phase 2: <Phase Name>
3. <Step description>
4. <Step description>

---

## Wiring

<For every new function/generator/handler introduced above, name the exact call site that invokes it — file, calling function, and line/location. A pseudocode line showing the call is not sufficient; the hookup itself must appear here as a discrete step.>

- `<new_function()>` in `<file>` → called from `<calling_function()>` in `<file>`, at `<where in that function's flow>`.

---

## Subitems

| ID | Title | Status |
|----|-------|--------|
| <ITEM-ID>-001 | <Subitem 1 title> | todo |
| <ITEM-ID>-002 | <Subitem 2 title> | todo |
| ... | ... | ... |
| <ITEM-ID>-00(N-5) | Testing & Debugging | todo |
| <ITEM-ID>-00(N-4) | PR Creation & Test Handoff | todo |
| <ITEM-ID>-00(N-3) | QA Testing & Code Review | todo |
| <ITEM-ID>-00(N-2) | [UX] UX/UI Evaluation | todo |
| <ITEM-ID>-00(N-1) | Retrospective and Knowledge Capture | todo |
| <ITEM-ID>-00N | Sync Local Release Branch | todo |

> ⚠️ **Note:** Testing & Debugging, PR Creation & Test Handoff, QA Testing & Code Review, [UX] UX/UI Evaluation, Retrospective and Knowledge Capture, and Sync Local Release Branch subitems are MANDATORY for code-related projects.
> [UX] is conditionally required: required for UI-touching projects, may be skipped or pre-cancelled for non-UI projects.
> When present, these six subitems must always be the last six, in this order.

> **Split implementation from wiring (XACA-0297).** On XACA-0296 Phase 6, two implementation subagents stream-timed-out mid-integration with their core logic complete but never hooked up (see the Wiring note above). Both had been handed one subitem covering "write the logic AND wire it in." As a guideline drawn from that one phase's observation — not a hard measured ceiling — keep each implementation subitem to roughly 300 lines of focused logic, and give its wiring step(s) a separate subitem. Smaller, single-purpose subitem scopes reduce the risk of a subagent stalling before it reaches the integration step.

---

## Verification Checklist

- [ ] <Test case 1>
- [ ] <Test case 2>
- [ ] <Test case 3>

---

## Notes

<Additional context, dependencies, risks, or considerations>

---

*Plan created by <Agent Name> - <Role>*
```

### Phase 5b: Plan Document Verification (MANDATORY)

After writing the plan document, you MUST verify it was created successfully:

```bash
# Get the correct team directory for this item
PLAN_DIR=$(get_plan_doc_dir "<ITEM-ID>")

# Verify the plan document exists in the CORRECT team directory
ls "$PLAN_DIR/<ITEM-ID>_"*.md
```

**Verification Checklist (internal - do not display to user):**
- [ ] File exists at the CORRECT team-specific kanban/ path
- [ ] File contains all 8 required sections
- [ ] Subitems table matches created subitems
- [ ] File paths are specific (not generic placeholders)
- [ ] Verification checklist has at least 3 testable items

**If verification fails:**
1. Report the specific failure to the user
2. Attempt to create/fix the plan document
3. Re-verify before proceeding

**DO NOT display the handoff checkpoint until verification passes.**

### Phase 6: Handoff Checkpoint

Display the completion banner and wait for user instruction.

**DO NOT proceed to implementation without explicit user choice.**

---

## Example Workflow

### User Request

```
/plan-project Add dark mode support to the LCARS Fleet Monitor
```

### Agent Response

```
I'll create a comprehensive plan for dark mode support.

**Researching codebase...**

Found relevant files:
- public/lcars/css/lcars-fleet-theme.css (main theme)
- public/lcars/js/lcars-fleet-core.js (theme switching logic)
- server/server.js (user preference storage)

**Creating kanban item...**

✓ Created XACA-0031 "LCARS Fleet Monitor Dark Mode"

**Creating subitems...**

✓ XACA-0031-001: Define dark mode color palette
✓ XACA-0031-002: Create CSS custom properties for theme switching
✓ XACA-0031-003: Add theme toggle UI component
✓ XACA-0031-004: Implement localStorage preference persistence
✓ XACA-0031-005: Update all component styles to use CSS variables
✓ XACA-0031-006: Add system preference detection (prefers-color-scheme)
✓ XACA-0031-007: Testing & Debugging (MANDATORY for code changes)
✓ XACA-0031-008: PR Creation & Test Handoff (MANDATORY for code changes)
✓ XACA-0031-009: QA Testing & Code Review (MANDATORY for code changes)
✓ XACA-0031-010: Retrospective and Knowledge Capture (MANDATORY for code changes)
✓ XACA-0031-011: Sync Local Release Branch (MANDATORY for code changes)

**Creating plan document...**

Resolving plan doc path for XACA-0031 → ~/dev-team/kanban/ (Academy team)

Writing ~/dev-team/kanban/XACA-0031_dark_mode_support.md with:
- Summary and requirements
- Design decisions (CSS custom properties approach)
- Files to modify (3 files identified)
- Implementation order (11 phases)
- Subitems table (11 items, including mandatory Testing, PR Handoff, QA Review, Retrospective, and Sync subitems)
- Verification checklist (5 test cases)

✓ Created ~/dev-team/kanban/XACA-0031_dark_mode_support.md

**Verifying plan document...**

✓ Plan document exists and contains all required sections

═══════════════════════════════════════════════════════════════════════════════
 PROJECT PLANNING COMPLETE - READY FOR HANDOFF
═══════════════════════════════════════════════════════════════════════════════

 Created Artifacts:
   Kanban Item:  XACA-0031 "LCARS Fleet Monitor Dark Mode"
   Subitems:     11 implementation phases
   Plan Doc:     ~/dev-team/kanban/XACA-0031_dark_mode_support.md
   Priority:     Medium
   Tags:         feature, ui, accessibility

 How would you like to proceed?

   1. DELEGATE - Assign to another agent/terminal
      Specify which team or terminal should work on this

   2. START NOW - I'll begin working on the first subitem
      Only choose this if you want ME to implement

   3. TRACK ONLY - Add to backlog, work on it later
      Item is ready whenever you want to start

   4. MODIFY PLAN - Adjust subitems or scope before proceeding
      I can add, remove, or reorder implementation phases

═══════════════════════════════════════════════════════════════════════════════
```

---

## Integration with Kanban Manager

This skill uses the Kanban Manager skill commands:

| Action | Command |
|--------|---------|
| Create item | `kb-backlog add` |
| Add subitem | `kb-backlog sub add` |
| Set priority | `kb-backlog priority` |
| Set effort estimate | `kb-backlog points <id> <hours>` (required before start) |
| List unestimated | `kb-backlog unestimated` |
| Add tags | `kb-backlog tag` |
| Set due date | `kb-backlog due` |
| Link JIRA | `kb-backlog jira` |

**Always source helpers first:**
```bash
source ~/dev-team/kanban-helpers.sh && <command>
```

---

## Team Detection

The skill auto-detects the target team from:

1. Explicit specification: `/plan-project [ios] ...`
2. Environment variable: `$LCARS_TEAM`
3. Terminal name mapping
4. Working directory context

**Valid teams:** `academy`, `command`, `dns`, `freelance` (the ios, android and firebase teams are retired and reserved; their XIOS/XAND/XFIR item prefixes still route for history)

---

## Plan Document Path Resolution

⚠️ **CRITICAL: Each team has its OWN kanban directory in their repository.**

Plan documents MUST be stored in the owning team's `kanban/` directory, NOT in a central location or subdirectory of another team's repo.

### Repository-Based Path Mapping

Each project has its own git repository. The item ID prefix determines which repo's kanban/ directory to use:

#### Dev Teams

| Prefix | Team | Kanban Directory |
|--------|------|------------------|
| `XACA-` | Academy | `~/dev-team/kanban/` |
| `XIOS-` | iOS | `<ios-repo>/kanban/` |
| `XAND-` | Android | `<android-repo>/kanban/` |
| `XFIR-` | Firebase | `<firebase-repo>/kanban/` |
| `XCMD-` | Command | `<command-repo>/kanban/` |
| `XDNS-` | DNS | `/Users/Shared/Development/DNSFramework/kanban/` |

#### Freelance Projects (Each project has its own repo)

| Prefix | Project | Kanban Directory |
|--------|---------|------------------|
| `XFSW-` | Starwords | `/Users/Shared/Development/DoubleNode/Starwords/kanban/` |
| `XFAP-` | AppPlanning | `/Users/Shared/Development/DoubleNode/appPlanning/kanban/` |
| `XFWS-` | WorkStats | `/Users/Shared/Development/DoubleNode/WorkStats/kanban/` |

#### Legal Projects

| Prefix | Project | Kanban Directory |
|--------|---------|------------------|
| `XLCP-` | CoParenting | `~/legal/coparenting/kanban/` |

### Key Principle

```
┌─────────────────────────────────────────────────────────────────────────────┐
│  EVERY team has its own kanban directory in their repository:              │
│                                                                             │
│  <repo-root>/                                                               │
│  └── kanban/               ← All kanban files go HERE                       │
│      ├── <team>-board.json                                                  │
│      ├── <ITEM-ID>_<description>.md  (plan docs)                            │
│      └── releases/<release-id>/manifest.json                                │
│                                                                             │
│  ⛔ NEVER put another team's files in YOUR repo's kanban/                   │
│  ⛔ NEVER create team subdirectories (ios/, firebase/, etc.) in kanban/     │
└─────────────────────────────────────────────────────────────────────────────┘
```

### Path Resolution Logic

When creating a plan document:

1. **Extract the prefix** from the ITEM-ID (e.g., `XIOS-0042` → `XIOS`)
2. **Look up the team's kanban directory** using the mapping table above
3. **Construct the full path**: `<team-kanban>/<ITEM-ID>_<description>.md`
4. **Ensure directory exists** before writing (create if needed)

### Bash Helper for Path Resolution

```bash
# Function to get plan doc directory from item ID
get_plan_doc_dir() {
    local item_id="$1"
    local prefix="${item_id%%-*}"  # Extract prefix before first hyphen

    case "$prefix" in
        # Dev Teams (set IOS_REPO, ANDROID_REPO, FIREBASE_REPO env vars for your layout)
        XACA) echo "$HOME/dev-team/kanban" ;;
        XIOS) echo "${IOS_REPO:-/path/to/ios-repo}/kanban" ;;
        XAND) echo "${ANDROID_REPO:-/path/to/android-repo}/kanban" ;;
        XFIR) echo "${FIREBASE_REPO:-/path/to/firebase-repo}/kanban" ;;
        XCMD) echo "${COMMAND_REPO:-/path/to/command-repo}/kanban" ;;
        XDNS) echo "/Users/Shared/Development/DNSFramework/kanban" ;;

        # Freelance Projects (each project has its own repo)
        XFSW) echo "/Users/Shared/Development/DoubleNode/Starwords/kanban" ;;
        XFAP) echo "/Users/Shared/Development/DoubleNode/appPlanning/kanban" ;;
        XFWS) echo "/Users/Shared/Development/DoubleNode/WorkStats/kanban" ;;

        # Legal Projects
        XLCP) echo "$HOME/legal/coparenting/kanban" ;;

        *) echo "$HOME/dev-team/kanban" ;;  # Default fallback to Academy
    esac
}

# Usage example
ITEM_ID="XIOS-0042"
PLAN_DIR=$(get_plan_doc_dir "$ITEM_ID")
mkdir -p "$PLAN_DIR"
echo "Plan doc path: $PLAN_DIR/${ITEM_ID}_description.md"
```

### Why Separate Repositories?

1. **Team ownership** - Each team manages their own git history and planning documents
2. **Independent deployments** - Teams can release without affecting others
3. **Access control** - Repository permissions are per-team
4. **Code reviews** - PRs stay within team boundaries
5. **Scalability** - Each repo stays focused and manageable

### Directory Creation

If a team's `kanban/` directory doesn't exist, create it before writing:

```bash
PLAN_DIR=$(get_plan_doc_dir "$ITEM_ID")
mkdir -p "$PLAN_DIR"
```

---

## Error Handling

### No Clear Requirements

If the project description is too vague:

```
I need more information to create a comprehensive plan.

Please clarify:
- What specific functionality should this include?
- Are there any constraints or requirements?
- What's the expected scope (small fix vs. large feature)?
```

### Cross-Team Work

If the project spans multiple teams:

```
This project involves multiple teams:
- iOS: <component>
- Firebase: <component>

I'll create the plan for the [primary team] board.
Cross-team coordination items will be noted in the plan document.
```

---

## Retroactive Plan Document Creation

If a kanban item was created WITHOUT a plan document (e.g., via direct `kb-backlog add`), you should create the plan document retroactively.

**When to Create Retroactive Plan Docs:**
- Item exists in backlog but no plan doc exists in the team's `kanban/` directory
- Item has subitems but no plan document
- User asks to "document" or "plan" an existing item

**Process:**
1. Read the existing item details: `kb-backlog show <item-id>`
2. List existing subitems: `kb-backlog sub list <item-id>`
3. **Determine the correct team directory** using [Plan Document Path Resolution](#plan-document-path-resolution)
4. **Determine whether the item is closed with zero board subitems** — see [Historical Banner for Closed Items](#mandatory-historical-banner-for-closed-items-xaca-0951) below. This decides whether the Subitems section you write in step 6 is a normal forward-looking table or a banner-carrying historical reconstruction.
5. Research the codebase for context
6. Create the plan document in the **team-specific directory**
7. Verify document creation

**Command to check for missing plan docs (project-aware):**
```bash
# Function to get plan doc directory from item ID
get_plan_doc_dir() {
    local item_id="$1"
    local prefix="${item_id%%-*}"

    case "$prefix" in
        # Dev Teams (set IOS_REPO, ANDROID_REPO, FIREBASE_REPO env vars for your layout)
        XACA) echo "$HOME/dev-team/kanban" ;;
        XIOS) echo "${IOS_REPO:-/path/to/ios-repo}/kanban" ;;
        XAND) echo "${ANDROID_REPO:-/path/to/android-repo}/kanban" ;;
        XFIR) echo "${FIREBASE_REPO:-/path/to/firebase-repo}/kanban" ;;
        XCMD) echo "${COMMAND_REPO:-/path/to/command-repo}/kanban" ;;
        XDNS) echo "/Users/Shared/Development/DNSFramework/kanban" ;;

        # Freelance Projects
        XFSW) echo "/Users/Shared/Development/DoubleNode/Starwords/kanban" ;;
        XFAP) echo "/Users/Shared/Development/DoubleNode/appPlanning/kanban" ;;
        XFWS) echo "/Users/Shared/Development/DoubleNode/WorkStats/kanban" ;;

        # Legal Projects
        XLCP) echo "$HOME/legal/coparenting/kanban" ;;

        *) echo "$HOME/dev-team/kanban" ;;
    esac
}

# List all backlog items without plan documents (checks correct project repo)
for id in $(kb-backlog list --ids-only); do
  plan_dir=$(get_plan_doc_dir "$id")
  if ! ls "$plan_dir/${id}_"*.md 2>/dev/null; then
    echo "Missing plan doc: $id (should be in $plan_dir)"
  fi
done
```

---

### ⛔ MANDATORY: Historical Banner for Closed Items (XACA-0951)

> **MANDATORY.** When creating a plan document retroactively, you MUST determine the item's board
> status **before** writing the Subitems section. If the item is in a **terminal state** and has
> **zero board subitems**, the document MUST carry the historical banner (below) and the retitled
> Subitems heading. This is not optional and is not a judgement call.

**Terminal state** means the board record's `status` field is one of:

| `status` | Terminal? | Why |
|---|---|---|
| `completed` | **yes** | Work is closed; nothing listed can still be scheduled. |
| `cancelled` | **yes** | Work was abandoned; a subitems table implies a plan that will never run. |
| `todo`, `in_progress`, `blocked`, `pending`, `active`, `testing`, `planning`, `backlog` | no | Item is live; a normal forward-looking plan doc is correct. |
| *(field absent)* | no | An absent `status` means `todo`, not closed. |

`cancelled` is included deliberately. A cancelled item's reconstructed subitems table describes work
that was consciously dropped, and a reader who assumes those rows were tracked will assume they were
tracked *and then closed for a reason* — exactly backwards.

**Zero board subitems** is the other required half of the trigger, not a convenience. If the item has
real board subitems, the table is truthful — it reflects rows that exist and that `kb-sweep` can gate
on. Banner it anyway and you've lied in the other direction.

#### Determining status — do NOT use `kb-backlog show`

⚠️ **`kb-backlog show <ID>` resolves only against the current terminal context's board.** Run from
Academy context against a Firebase id, it prints `Error: Item not found: XFIR-0039` and exits **1** —
but the usual idiom hides that: in `kb-backlog show "$ID" | grep -q 'Status: COMPLETED'` the pipeline
reports *grep's* status, not the command's, so the failure is invisible. The grep returns *no match* for every
cross-team item, and the check silently concludes "not completed," omitting the banner in exactly the
case that needs it. `kb-backlog show` also does not print `completedAt`, which the banner requires.

Use this instead — it resolves the item's own team from the id prefix, so it works correctly from any
terminal context:

```bash
source ~/dev-team/kanban-helpers.sh
ITEM_ID="<ITEM-ID>"
BOARD=$(_kb_get_board_file "$(_kb_get_team_from_code "$ITEM_ID")")

python3 - "$BOARD" "$ITEM_ID" <<'PY'
import json, sys
board, item_id = sys.argv[1], sys.argv[2]
hit = next((e for e in json.load(open(board)).get('backlog', [])
            if e.get('id') == item_id), None)
if hit is None:
    print('RESOLVE_FAILED'); sys.exit(3)
status = (hit.get('status') or 'todo').lower()          # absent status == todo
closed = (hit.get('completedAt') or hit.get('cancelledAt') or '')[:10] or 'unknown'
nsub   = len(hit.get('subitems') or [])
print('STATUS=%s'          % status)
print('CLOSED_ON=%s'       % closed)
print('SUBITEM_COUNT=%d'   % nsub)
print('BANNER_REQUIRED=%s' % ('yes' if status in ('completed','cancelled') and nsub == 0 else 'no'))
PY
```

**On `RESOLVE_FAILED` (exit 3), or any output you cannot parse: STOP.** Do not write the document.
Exit 3 is not the only failure signature: an id whose prefix is not a known team resolves to an
empty board path and the snippet dies with a `FileNotFoundError` traceback and **exit 1** instead.
Both mean the same thing — the item's status was not established — and both mean stop.
Report to the user and ask — neither default is safe to guess. Assuming "not closed" omits a required
banner; assuming "closed" stamps a live plan as historical, telling implementers their tracked work is
a dead record.

#### The banner — three parts, all mandatory

Two machine anchors and one human-facing block. Stripping any one of the three leaves the document
flagged by the detection check below.

**A. Sentinel** (machine) — preamble, line 2, directly under `<!-- plan_doc: canonical -->`:

```
<!-- plan_doc: retroactive-historical item=<ITEM-ID> closed=<YYYY-MM-DD|unknown> subitems=untracked -->
```

Exactly one space between fields, in this order, no trailing spaces, on its own line. `<ITEM-ID>` is
the board id verbatim; `closed=` is the `CLOSED_ON` value from the check above, or the literal
`unknown` only when the board record genuinely carries no `completedAt`/`cancelledAt`.

> ⚠️ **Keep this sentinel on its own line — never merge it into the canonical marker** (e.g.
> `<!-- plan_doc: canonical, historical -->`). A retroactive doc for a closed item is still *the*
> canonical plan doc for that item — `kb-retro-path` must keep finding it — and the detection check's
> match is exact. A merged marker fails to match, so the doc stays flagged — correct, but it will read as a
> mystery to whoever hits it.

**B. Banner**, immediately after the header metadata block, before `## Summary`. **C. Banner,
repeated**, immediately under the retitled `## Subitems …` heading, above the table. The duplication
is the point, not redundancy: a GitHub `#subitems` anchor link, the LCARS plan viewer's section
navigation, a `grep` hit quoted into a chat or subagent prompt, and a scroll that starts mid-file all
skip the document head. A top-only banner is defeated by all four routes — C is the copy that actually
guards the failure this section exists to fix; B is the courtesy copy.

Literal text for both B and C — substitute the four `<…>` fields, change nothing else:

```markdown
> ⛔ **HISTORICAL RECORD — NOT TRACKED WORK.** This plan document was written on **<DOC-DATE>**,
> after item **<ITEM-ID>** had already been closed (**<STATUS>**, <CLOSED_ON>). The subitems listed
> below were **never created on the board** and were **never worked**. They are a reconstruction of
> the plan this item would have had, recorded for the historical record only.
>
> Do not read any row below as done, in progress, or scheduled. No workflow reads this table:
> `kb-sweep` cannot gate on it, because the item has zero board subitems. If a row still describes
> work worth doing, file it as a **new kanban item through the Project Planner** — it will not be
> picked up from this document by anything.
```

Also replace the header's `**Status:** Planning Complete` — on a closed item it reads as "this plan is
ready to execute," which is itself part of the deception:

```markdown
**Status:** Historical record — item closed (<STATUS>) <CLOSED_ON>
```

#### Section retitle

```markdown
## Subitems (Historical Reconstruction — Never Created)
```

And the column headers:

| From | To |
|---|---|
| `\| ID \| Title \| Status \|` | `\| ID (never issued) \| Title \| Board State \|` |
| per-row `todo` | per-row `never created` |

`Status` → `Board State`, plus the fixed `never created` value, removes the last place a skimmer could
read a lifecycle value (`todo` implies queued; `never created` cannot).

⛔ **Do NOT decorate or strike the subitem ids** — no `~~XFIR-0039-001~~`, no backticks, no
`(unissued)` prefix, no `x-` prefix. **This is the edit most likely to be made in good faith, as
"extra caution" — and it is the most dangerous one in this whole section.** The detection check keys
on `^\|\s*<ITEM-ID>-\d+\s*\|`; decorating the id makes the row stop matching, so the document stops
being *detected at all* — and a document that is never detected is never checked for a valid banner
either. Sanitizing the ids would feel like extra safety and would in fact create a silent, permanent
blind spot. The disclosure belongs in the banner, the heading, and the `Board State` column; the id
column belongs to the guard.

Omit the six mandatory trailing subitems (Testing & Debugging, PR Creation & Test Handoff, QA Testing
& Code Review, `[UX]` UX/UI Evaluation, Retrospective and Knowledge Capture, Sync Local Release
Branch) and the `⚠️ Note:` block that declares them MANDATORY — they were never created either, and on
a historical doc that note reads as a live instruction. Reconstruct only the substantive subitems.

#### Worked example — XFIR-0039 "Security Rules Audit"

XFIR-0039 closed `completed` on 2026-01-15 with zero board subitems. Its plan doc, authored
2026-01-26 — eleven days after closure — reconstructed seven subitems that were never created on the
board, and every row carried a `todo` status:

**BEFORE (the defect — what the planner would emit without this section):**

```markdown
# XFIR-0039: Security Rules Audit

**Status:** Planning Complete
**Priority:** High
**Tags:** security, firestore, audit, rules
**Created:** 2026-01-26
**Team:** Firebase (DS9)
**Epic:** EPIC-0002 (Security Audit Remediation)

---

## Summary

Conduct comprehensive audit of Firebase Security Rules for Firestore, Storage, and Realtime
Database. …

## Subitems

| ID | Title | Status |
|----|-------|--------|
| XFIR-0039-001 | Audit Firestore security rules | todo |
| XFIR-0039-002 | Audit Storage security rules | todo |
| XFIR-0039-003 | Identify overly permissive rules | todo |
| XFIR-0039-004 | Define authorization helper functions | todo |
| XFIR-0039-005 | Update rules with least privilege | todo |
| XFIR-0039-006 | Test rules with emulator | todo |
| XFIR-0039-007 | Deploy and validate | todo |
```

That table does not merely imply tracked work — it displays **seven open todos on an item that had
already been closed for over seven months**. One of them, `XFIR-0039-005 Update rules with least
privilege`, is a real security decision that sat unactioned for seven months because the document
looked like it had been tracked. `kb-sweep` could not catch it: the item has zero board subitems, so
the protected-subitem gate had nothing to gate on.

**AFTER (correct output under this section):**

```markdown
<!-- plan_doc: canonical -->
<!-- plan_doc: retroactive-historical item=XFIR-0039 closed=2026-01-15 subitems=untracked -->
# XFIR-0039: Security Rules Audit

**Status:** Historical record — item closed (completed) 2026-01-15
**Priority:** High
**Tags:** security, firestore, audit, rules
**Created:** 2026-01-26
**Team:** Firebase (DS9)
**Epic:** EPIC-0002 (Security Audit Remediation)

> ⛔ **HISTORICAL RECORD — NOT TRACKED WORK.** This plan document was written on **2026-01-26**,
> after item **XFIR-0039** had already been closed (**completed**, 2026-01-15). The subitems listed
> below were **never created on the board** and were **never worked**. They are a reconstruction of
> the plan this item would have had, recorded for the historical record only.
>
> Do not read any row below as done, in progress, or scheduled. No workflow reads this table:
> `kb-sweep` cannot gate on it, because the item has zero board subitems. If a row still describes
> work worth doing, file it as a **new kanban item through the Project Planner** — it will not be
> picked up from this document by anything.

---

## Summary

Conduct comprehensive audit of Firebase Security Rules for Firestore, Storage, and Realtime
Database. …

## Subitems (Historical Reconstruction — Never Created)

> ⛔ **HISTORICAL RECORD — NOT TRACKED WORK.** This plan document was written on **2026-01-26**,
> after item **XFIR-0039** had already been closed (**completed**, 2026-01-15). The subitems listed
> below were **never created on the board** and were **never worked**. They are a reconstruction of
> the plan this item would have had, recorded for the historical record only.
>
> Do not read any row below as done, in progress, or scheduled. No workflow reads this table:
> `kb-sweep` cannot gate on it, because the item has zero board subitems. If a row still describes
> work worth doing, file it as a **new kanban item through the Project Planner** — it will not be
> picked up from this document by anything.

| ID (never issued) | Title | Board State |
|-------------------|-------|-------------|
| XFIR-0039-001 | Audit Firestore security rules | never created |
| XFIR-0039-002 | Audit Storage security rules | never created |
| XFIR-0039-003 | Identify overly permissive rules | never created |
| XFIR-0039-004 | Define authorization helper functions | never created |
| XFIR-0039-005 | Update rules with least privilege | never created |
| XFIR-0039-006 | Test rules with emulator | never created |
| XFIR-0039-007 | Deploy and validate | never created |
```

Note what is preserved: every row, every title, the numbering, the Design Decisions, and any Notes
content. Nothing is thrown away. `XFIR-0039-005` is still legible as an open security concern — and
now legible as one that was *never filed*, which is the sentence that gets it filed.

#### Why banner instead of refuse (read this before deleting any of it)

> **The settled decision.** When a retroactive plan document is written for an already-closed item,
> the planner emits the subitems table **with** a historical banner and a machine-readable sentinel.
> It does **not** refuse to emit the table. This was decided explicitly, with refusal on the table as
> the alternative.
>
> **What refusal would have cost.** Refusing to emit the table is the stricter rule and the tempting
> one: nothing untrue gets written. But the reconstruction is the only place the intended decomposition
> of a closed item is ever recorded. On XFIR-0039 the reconstruction is what surfaced *Update rules
> with least privilege* — a live security concern that had never been filed. Refuse, and that line is
> not "prevented from misleading anyone"; it is deleted. The failure being fixed here is **an
> unlabelled record**, not the record. Deleting evidence to avoid mislabelling it trades a fixable
> presentation bug for permanent information loss, in the exact class of document that exists to
> preserve information.
>
> **What the banner preserves.** Both halves at once: the reader cannot mistake the rows for tracked
> work, and the rows survive to be re-filed. It is the only option that does both.
>
> **Why a prose-only banner is not enough.** The original defect was a document that reads plausibly
> and that no workflow inspects. A human-readable warning that no workflow inspects repeats that
> defect one level up: it degrades silently, and the degradation is invisible precisely because the
> artifact still looks right. The sentinel exists so a check can tell a correctly-bannered historical
> doc from a deceptive one — that is what lets the detection check stay quiet on good docs instead of
> crying wolf on every historical doc forever, which is how a check gets turned off.
>
> **What specifically goes wrong if you strip any part of this:**
> - **Strip the visible banner, keep the sentinel** → readers are deceived again, and because the
>   sentinel is invisible the document *looks* clean to everyone who opens it. This is the worst
>   state: the original bug, now with a marker asserting it was handled.
> - **Strip the sentinel, keep the banner** → the doc is honest to humans and indistinguishable from a
>   deceptive one to the guard. It gets flagged forever, someone gets tired of the noise, and the check
>   is disabled — taking the real detections with it.
> - **Decorate or remove the subitem ids to make them "look less real"** → the rows stop matching the
>   detection regex, the document falls out of scope entirely, and it is never checked again. This is
>   the most dangerous edit in the list because it presents as extra caution.
> - **Relax the sentinel match to a substring or a bare token** → any pasted or leftover fragment
>   whitelists a genuinely deceptive document. The exactness is not pedantry; it is the whole guarantee.
>
> **The invariant, if you change nothing else:** the marker must only ever be able to *earn* a green
> result, never *grant* one. Any malformed, partial, mismatched or stale marker must leave the document
> **flagged**. If an edit makes some failure mode silently pass, that edit reintroduces XACA-0951.
>
> **Precedent.** XFIR-0039 "Security Rules Audit" closed 2026-01-15; its plan doc was authored
> 2026-01-26 listing seven subitems that were never created. `kb-sweep` could not catch it — the item
> has zero board subitems, so the protected-subitem gate had nothing to gate on. A real security
> decision sat unactioned for seven months.

#### Detection contract (automated guard, outside this skill)

A separate automated check scans plan documents for undisclosed historical subitems tables — this
skill does not run it, but writes correctly *for* it. It fires when a doc has at least one row
matching `^\|\s*<ITEM-ID>-\d+\s*\|`, the resolved board `status` is `completed` or `cancelled`
(absent `status` counts as `todo` and does not fire), and the board subitem count is `0`.

It suppresses the finding only when **all three** of the following hold — a conjunction, no partial
credit:

| # | Requirement | Test |
|---|---|---|
| W1 | Bound sentinel present | A line matching, exactly and anchored: `^<!-- plan_doc: retroactive-historical item=<ITEM-ID> closed=(\d{4}-\d{2}-\d{2}\|unknown) subitems=untracked -->[ \t]*$`, where `<ITEM-ID>` is the **board** id compared literally |
| W2 | Sentinel date agrees with the board | If the board record has `completedAt`/`cancelledAt`, the sentinel's `closed=` MUST equal its first 10 characters. If the board has neither, `closed=unknown` is accepted; `closed=unknown` against a board that *has* a date is a **mismatch → flagged** |
| W3 | Visible disclosure present | The doc contains the literals `HISTORICAL RECORD` **and** `NOT TRACKED WORK` **and** `## Subitems (Historical Reconstruction` (all ASCII, all case-sensitive) |

**Fail direction: any deviation → FLAGGED, never whitelisted.** A sentinel that is absent, misspelled,
reordered, missing `subitems=untracked`, id-mismatched, date-mismatched, present but with the visible
banner removed, or present but with the section heading un-retitled is explicitly flagged rather than
silently passed. The one relaxation the check allows is trailing whitespace on the sentinel line —
whitespace cannot smuggle a claim. Every other field in W1–W3 is exact and load-bearing; do not loosen
any of it to reduce noise.

The guard reports; it does not create, cancel, or rewrite anything — remediation is a human or
planner action.

> **Scope limit — what this guard does NOT catch (as of XACA-0951).** Only Check A above is
> implemented. The guard reaches a document ONLY for an item that is already terminal AND has zero
> board subitems; for anything else it skips the item before opening any file. Two consequences,
> both verified rather than assumed:
>
> - A **stale sentinel on a now-live item** (the copy-as-template failure mode — a banner carried
>   into a doc for an item that is still open) is **not flagged**. Confirmed for `in_progress`,
>   for absent-status, and for a terminal item that *does* have board subitems.
> - A sentinel whose `item=` names a different item is caught only on a doc the guard already
>   reaches. On a doc it skips, a mismatched `item=` is never examined.
>
> This is stated rather than quietly omitted because an earlier revision of this section claimed
> both cases were covered when neither was — a contract asserting coverage it does not have is the
> same defect this guard exists to catch, one level up. Extending to these cases is a real
> follow-up; until then, do not read a clean audit as evidence that no stale banners exist.

---

## Best Practices

### Subitem Granularity

**Too coarse (bad):**
- "Implement the feature"
- "Write all the code"

**Too fine (bad):**
- "Create file header"
- "Add import statement"
- "Define first variable"

**Just right (good):**
- "Create data model and schema"
- "Implement API endpoints"
- "Build UI components"
- "Add error handling"
- "Write unit tests"

### Plan Document Quality

Include enough detail that:
- Another developer can implement without asking questions
- Design decisions are documented with rationale
- File paths are specific and accurate
- Verification checklist covers all requirements

---

## Quick Reference: Mandatory Requirements

```
┌─────────────────────────────────────────────────────────────────────────────┐
│                    PROJECT PLANNER - MANDATORY CHECKLIST                   │
├─────────────────────────────────────────────────────────────────────────────┤
│                                                                             │
│  Before showing handoff checkpoint, ALL of these MUST be complete:         │
│                                                                             │
│  □ Kanban item created with kb-backlog add                                 │
│  □ Effort estimate set (--points at creation OR kb-backlog points after)  │
│  □ All subitems created with kb-backlog sub add                            │
│  □ Testing/Debugging subitem included (unless exempt — see Exceptions)     │
│  □ PR Creation & Test Handoff subitem included (unless exempt)             │
│  □ QA Testing & Code Review subitem included (unless exempt)               │
│  □ [UX] UX/UI Evaluation subitem included (if UI-touching; may pre-cancel) │
│  □ Retrospective and Knowledge Capture subitem included (unless exempt)    │
│  □ Sync Local Release Branch subitem included (unless exempt)             │
│  □ Mandatory subitems are last six (UI projects): Testing, PR Handoff,    │
│    QA Review, [UX], Retrospective, Sync (in this order)                    │
│  □ Exceptions verified (non-code teams, non-UI projects, direct-develop)   │
│  □ Plan document written to CORRECT TEAM KANBAN DIRECTORY:                 │
│      XACA-* → ~/dev-team/kanban/                                           │
│      XIOS-* → <ios-repo>/kanban/                                           │
│      XAND-* → <android-repo>/kanban/                                       │
│      XFIR-* → <firebase-repo>/kanban/                                      │
│      XCMD-* → <command-repo>/kanban/                                       │
│      XDNS-* → .../DNSFramework/kanban/                                     │
│      XFSW-* → .../Starwords/kanban/                                        │
│      XFAP-* → .../appPlanning/kanban/                                      │
│      XFWS-* → .../WorkStats/kanban/                                        │
│      XLCP-* → ~/legal/coparenting/kanban/                                  │
│  □ Plan document verified (exists + has all 8 required sections)           │
│                                                                             │
│  ⛔ NEVER put another project's plan docs in YOUR repo                     │
│  ⛔ Each Freelance project has its OWN repository                          │
│                                                                             │
│  Plan Document Required Sections:                                          │
│  0. Canonical marker `<!-- plan_doc: canonical -->` on line 1 (XACA-0478)  │
│  1. Header metadata (Status, Priority, Tags, Created, Team)                │
│  2. Summary (2-4 sentences)                                                │
│  3. Requirements (numbered list)                                           │
│  4. Design Decisions (at least one)                                        │
│  5. Files to Modify (specific paths)                                       │
│  6. Implementation Order (phased steps)                                    │
│  7. Subitems Table (matching created subitems)                             │
│  8. Verification Checklist (3+ testable items)                             │
│                                                                             │
│  ⛔ DO NOT display handoff checkpoint if plan document is missing          │
│                                                                             │
└─────────────────────────────────────────────────────────────────────────────┘
```

---

## Version History

**v1.14.0** (December 24, 2026) — XACA-1985
- Gate 3 acts on `kb-sync-branch`'s new submodule hint: when a fast-forward moves a gitlink (homebrew-tap), run the printed `git -C <main> submodule update --init -- <paths>`, or pass `--update-submodules` on the FIRST sync (a re-run after a hint-only sync exits 3 on the now-dirty submodule; on-branch only; rc 3 on a dirty submodule or failed update). Off-branch the hint is deferred to checkout. Exit codes are unchanged by the hint

**v1.13.0** (November 24, 2026) — XACA-1851
- **Sync Local Develop Branch is now "Sync Local Release Branch"** - tickets merge into their release branch (`scripts/kb-pr-base <ID>`), so syncing `develop` synced the wrong branch (REL-2026-Q4-071: six tickets marked Sync done, main clone 7 commits behind; the old gate also hard-coded the `origin` remote, but this repo's remote is `dev-team`)
- Gate 3 rewritten around `kb-sync-branch --item <ITEM-ID> --pr <N>` (real remote, fast-forward only, never switches the main repo's branch; exit 3 stops for a human, exit 4 means the merge commit is missing)
- Release close-out rule: per-ticket Sync never syncs `develop` in branch mode; close-out prints a LOCAL SYNC `kb-sync-branch <integration> --repo <repo> --expect <sha>` step for the operator
- Existing "Sync Local Develop Branch" subitems are not renamed; `kb-sweep` accepts both titles

**v1.11.0** (June 15, 2026)
- **XACA-0703 UX/UI Evaluation quality gate (third merge gate)** - Added `[UX] UX/UI Evaluation` as a new protected subitem (merge gate, same as `[Review]`/`[Test]`)
- Added conditional UX subitem requirement: REQUIRED for UI-touching projects, MAY be skipped or pre-cancelled for non-UI projects
- Implemented two-layer UX gate design: Layer 1 (planner intent at creation), Layer 2 (PR auto-merge backstop heuristic to re-open prematurely cancelled [UX])
- Added sanctioned auto-cancel exception: `[UX]` is the ONLY protected subitem agents may pre-cancel (with reason "no UX/UI surface in diff"), all others require user approval
- Updated mandatory trailing subitem ordering from 5 to 6: Testing, PR Handoff, QA Review, **[UX] UX/UI Evaluation**, Retrospective, Sync
- Added UX Expert routing table (wesley/uhura/quark/paris-me/mayweather/lal per team) with routing guidance
- Updated exception rules with new EXCEPTION 3 (Non-UI Code Projects) to clarify when [UX] can be skipped or pre-cancelled
- Updated Project-Level Exceptions section to explain auto-cancel condition and Layer 2 backstop
- Added explicit governance section on protected subitem rules for [UX], clarifying it is NEVER cancelled except by user approval (except the no-UI-surface pre-cancel condition)
- Updated quick reference table to show [UX] requirement per UI-touching scenarios
- Updated decision flow to incorporate UI/non-UI branching
- Updated plan document template subitems table to include [UX] in mandatory trailing subitems
- Updated mandatory checklist to include [UX] verification
- See docs/ux-eval-gate.md for complete design, routing table, UI surface heuristic patterns, and two-layer detection

**v1.12.0** (July 13, 2026)
- **ATTACH MODE: Planning against existing items** - Added explicit mode for planning against items that already exist but have zero subitems, preventing duplicate item creation
- **ATTACH MODE skips Phase 0 and Phase 3** - Container selection and kanban item creation are skipped (item already exists); Phases 1, 2, 4, 5 run normally
- **ATTACH MODE guard condition** - Reports and stops if the item already has subitems (plan already exists or item was modified externally)
- **Protected subitem governance in ATTACH MODE** - Mandatory `[Review]`, `[Test]`, `[UX]` trailing subitems still emit, preserving merge gate dependencies
- **ATTACH MODE preserves handoff checkpoint** - Still stops at the explicit handoff option display (plan approval ≠ execution approval)
- Added [ATTACH MODE](#attach-mode-planning-against-existing-items) section with full mode documentation, phase-by-phase decisions, invocation syntax, and guard conditions
- Added cross-reference from Phase 0 Container Selection to ATTACH MODE section
- Invoked via: `/plan-project --attach <ITEM-ID>` or from auto-planning-gate prompts

**v1.10.1** (April 26, 2026)
- **XACA-0222 Four-Tier Knowledge Schema Integration** - Updated all knowledge path references to reflect the new portable four-tier schema (agent/team/subject/project tiers)
- Replaced legacy `<repo-kanban>/knowledge/<codename>/` paths with agent-tier: `~/knowledge/agents/<persona>/`
- Replaced legacy team-domain guidance with subject-tier (`~/knowledge/subjects/<topic>/`) and project-tier (`<repo>/kanban/knowledge/project/`)
- Updated Retrospective subitem box to use `kb-knowledge-add` tool for scaffolding entries instead of manual mkdir
- Replaced XACA-0084 design doc reference with authoritative sources: `~/knowledge/SPEC.md` (schema contract) and `~/knowledge/docs/USAGE.md` (daily operations)
- Updated knowledge entry naming to reflect new prefixes: `k###` (agent), `s###` (subject), `p###` (project)
- Team tier (`t###`) is reserved for future use; currently all team-domain knowledge maps to subject or project tiers per context

**v1.10.0** (March 18, 2026)
- **MANDATORY Retrospective delegation prompt template** - Added explicit delegation prompt template for the "Retrospective and Knowledge Capture" subitem that agents MUST include when delegating via the Task tool
- Ensures subagents create the retrospective FILE (not just knowledge entries)
- Addresses root cause: delegation prompts previously lacked explicit retrospective file creation requirements, causing subagents to skip the mandatory retrospective document
- `kb-backlog sub done` now blocks completion if retro file is missing (enforced in kanban-helpers.sh)

**v1.9.0** (March 2, 2026)
- **Review & Test Subitem Governance** - Added protected subitem classification rules for `[Review]` and `[Test]` tagged subitems
- Agents CANNOT cancel `[Review]` or `[Test]` subitems without explicit user approval — these represent real committed work items, not optional suggestions
- Three-tier classification table added: Standard (agent can cancel with reason), Protected (requires user approval), Mandatory (requires user approval)
- Clarifies that "cancelled with a reason" is NOT equivalent to "completed" — cancellation cannot be used as a shortcut to avoid review/test work
- Section added to Critical Behavior Rules to ensure agents encounter this governance early in the skill

**v1.8.0** (February 26, 2026)
- **MANDATORY Sync Local Develop Branch subitem** - All code-related projects now require a Sync Local Develop Branch subitem as the very last step, ensuring local develop is fully up-to-date after PR merge
- **Mandatory trailing subitem ordering updated** - Now FIVE trailing subitems: Testing & Debugging, PR Creation & Test Handoff, QA Testing & Code Review, Retrospective and Knowledge Capture, Sync Local Develop Branch
- Updated ordering box, quick reference table, decision flow, example workflow (11 subitems), plan document template, and mandatory checklist to reflect five trailing subitems
- Exception rules updated: direct-to-develop changes still require Sync subitem; non-code projects exempt from Sync

**v1.7.0** (February 26, 2026)
- **MANDATORY QA Testing & Code Review subitem** - All code-related projects now require a dedicated QA Testing & Code Review subitem as a formal testing gate between PR creation and retrospective
- **Renamed "PR Creation & Review" to "PR Creation & Test Handoff"** - The PR creation subitem now focuses on creating the PR, generating the test handoff prompt, and entering the test + review monitoring loops
- **QA Testing & Code Review subitem** covers: QA tester runs unit tests, lint validation, integration tests, and validates edge cases; QA tester submits via gh-bot-test; code reviewer performs standard checklist and submits via gh-bot-review; creating agent merges on both approvals
- **Mandatory trailing subitem ordering updated** - Now FOUR trailing subitems: Testing & Debugging (fourth-to-last), PR Creation & Test Handoff (third-to-last), QA Testing & Code Review (second-to-last), Retrospective and Knowledge Capture (always last)
- Updated ordering box from three to four mandatory trailing subitems
- **Exception rules updated** - Direct-to-develop exception now skips BOTH PR Handoff AND QA Review subitems (not just PR); non-code team/project exceptions updated to reference "four" subitems
- Updated plan document template subitems table to include all four mandatory trailing subitems
- Updated example workflow to show 10 subitems (including all four mandatory trailing subitems)
- Updated Quick Reference table to include QA Testing & Code Review column
- Updated decision flow to incorporate QA Testing & Code Review requirement
- Updated quick reference checklist to include QA Testing & Code Review subitem verification

**v1.6.0** (February 20, 2026)
- **Knowledge directory migration** - Updated all knowledge path references to reflect XACA-0089 migration: knowledge directories moved from `~/dev-team/<team>/knowledge/` to `<repo-kanban>/knowledge/`. `~/.claude/knowledge/<codename>/` entries are now symlinks to primary locations — no dual-write or backup mirroring required
- **Removed backup mirror instructions** - Retrospective subitem no longer instructs agents to mirror entries to `~/.claude/knowledge/`. The symlinks created by XACA-0089 handle this automatically
- **Updated TEMPLATES path** - Template reference updated from `~/dev-team/academy/knowledge/TEMPLATES/` to `~/knowledge/templates/`

**v1.5.3** (February 19, 2026)
- **Security: NO SECRETS in knowledge files** - Added explicit prohibition in Retrospective subitem box: never include secrets, credentials, or PII in knowledge entries or retrospective documents
- **Corrected claude backup paths** - Fixed backup location references from `~/dev-team/claude/knowledge/` to `~/.claude/knowledge/` throughout (including version history entries and subitem box)

**v1.5.2** (February 19, 2026)
- **Retrospective document creation** - The Retrospective subitem now requires creating a project retrospective document at `<kanban-dir>/<ITEM-ID>_<desc>_RETROSPECTIVE.md` using the template at `~/knowledge/templates/retrospective_template.md`
- **Subagent knowledge extraction** - Retrospective subitem now explicitly covers reviewing all subagent Task outputs for "Lessons Learned" sections and extracting lessons during the retrospective step
- **Subagent prompt requirements** - Added mandatory "Lessons Learned" instruction that must be included in every subagent prompt when delegating subitems via the Task tool
- **Multi-role categorization guidance** - Retrospective subitem references Section 12 of the design doc for how to categorize subagent-sourced lessons (agent vs. team knowledge)
- **Retrospective doc knowledge table** - Added step to fill in the "Knowledge Entries Created" table in the retrospective doc after writing all entries
- Updated retrospective subitem box with new steps and prohibition line for skipping the retro doc
- References updated design document Sections 12 (Subagent Knowledge) and 13 (Retrospective Document)

**v1.5.1** (February 19, 2026)
- **Team-level knowledge categorization in Retrospective subitem** - Agents now categorize each lesson as agent-specific or team domain during the retrospective process
- Agent-specific lessons go to `<repo-kanban>/knowledge/<codename>/`; team domain lessons go to `<repo-kanban>/knowledge/TEAM/`; a single lesson CAN be written to both if it has both personal and team-wide implications
- **Claude backup updated for team entries** - Team domain entries mirror to `~/.claude/knowledge/team-<teamname>/` (not just the agent backup) (Note: as of v1.6.0, these are symlinks — no dual-write required)
- **Pre-project knowledge review reinforced** - Added explicit note that agents SHOULD read both their personal INDEX.md and the team project/INDEX.md before beginning any new project
- Updated Retrospective subitem box with categorization step and new backup paths
- Updated prohibition line to cover all appropriate locations (not just "BOTH")
- References updated design document sections (Sections 10 and 11) for team knowledge and curation guidance

**v1.5.0** (February 19, 2026)
- **MANDATORY Retrospective and Knowledge Capture subitem** - All code-related projects now require a dedicated Retrospective and Knowledge Capture subitem as the final step
- Retrospective subitem covers: reviewing kanban item and git history, reviewing PR comments, writing a knowledge entry to primary knowledge dir (`<repo-kanban>/knowledge/<codename>/`), updating INDEX.md, and marking the subitem done
- References `~/dev-team/kanban/XACA-0084_knowledge_base_design.md` for full process details, file templates, and agent-to-directory mapping
- **Mandatory trailing subitem ordering updated** - Now THREE trailing subitems: Testing & Debugging (third-to-last), PR Creation & Review (second-to-last), Retrospective and Knowledge Capture (always last)
- Updated ordering box from two to three mandatory trailing subitems
- **Exception rules updated** - Retrospective follows the same exception rules as Testing & PR. Non-code teams (Command/XCMD, Legal/XLCP) and non-code projects are technically exempt. However, even exempt projects are encouraged to include retrospectives since lessons about planning and coordination are valuable regardless of whether code was produced
- Updated plan document template subitems table to include Retrospective as mandatory last subitem
- Updated example workflow to show 9 subitems (including all three mandatory trailing subitems)
- Updated quick reference checklist to include Retrospective subitem verification
- Updated Quick Reference table to include Retrospective column
- Updated decision flow to incorporate Retrospective requirement

**v1.4.0** (February 14, 2026)
- **MANDATORY PR Creation & Review subitem** - All code-related projects now require a dedicated PR Creation & Review subitem
- PR subitem covers: branch push, PR creation targeting the base printed by `kb-pr-base <ID>` (release branch, else team integration branch), review handoff prompt generation, bot approval monitoring, merge after approval, kanban status update
- Follows the full PR Review Workflow defined in CLAUDE.md (gh-bot-review, --admin merge, cross-terminal review)
- **Mandatory trailing subitem ordering** - Testing & Debugging is second-to-last, PR Creation & Review is always last
- Ensures all code is tested and lint-clean before PR is opened
- **Project-Level Exceptions** - Clear exception rules for when mandatory subitems may be skipped:
  - Non-code teams (Command/XCMD, Legal/XLCP) exempt from both subitems
  - Non-code projects on code teams (docs, assets, planning) exempt from both subitems
  - Direct-to-develop changes exempt from PR subitem only (Testing still required for code)
- Added decision flow chart and quick-reference table for subitem requirements
- Updated plan document template to include both mandatory trailing subitems
- Updated example workflow to show 8 subitems (including both mandatory subitems)
- Updated quick reference checklist with PR subitem verification and exception check

**v1.3.0** (February 2, 2026)
- **MANDATORY Testing/Debugging subitem** - All code-related projects now require a dedicated Testing & Debugging subitem
- Added detailed guidance on what testing subitem should include (unit tests, integration, lint validation, etc.)
- Updated mandatory checklist to include testing subitem verification
- Updated example workflow to show testing subitem as standard practice
- Updated plan document template to include testing subitem note
- Clarified when testing subitem can be skipped (docs-only, config, assets)

**v1.2.0** (January 26, 2026)
- **Repository-based plan document storage** - Each project has its own kanban/ directory
- Added [Plan Document Path Resolution](#plan-document-path-resolution) section with project-to-repo mapping
- Added bash helper function `get_plan_doc_dir()` for repo path resolution
- Updated all examples to show correct repository paths
- Updated verification commands to check correct project repository
- Updated quick reference checklist with repository mapping
- ⚠️ **CRITICAL**: Plan docs go in the PROJECT'S REPOSITORY, not subdirectories of another repo
- **Retired teams**: iOS, Android, Firebase (XACA-2015) no longer have team definitions; their item prefixes still route
- **Freelance**: Each project (Starwords, AppPlanning, etc.) has its OWN repo
- **Legal**: CoParenting has its own repo with XLCP-* prefix

**v1.1.0** (January 26, 2026)
- **MANDATORY plan document enforcement** - Every kanban item must have a plan doc
- Added verification step (Phase 5b) before handoff checkpoint
- Added minimum content requirements (8 required sections)
- Added retroactive plan document creation guidance
- Added quick reference checklist
- Strengthened enforcement language throughout

**v1.0.0** (January 20, 2026)
- Initial release
- Planning-only workflow enforcement
- Handoff checkpoint with explicit options
- Integration with Kanban Manager skill
- Plan document template
- Team auto-detection

---

## Support

**Skill Author:** Captain Nahla Ake (Chancellor, Starfleet Academy)

**Related Skills:**
- Kanban Manager (`kb-backlog`)
- Team Mission Status (`/team-missions`)

---

*"Let's design this for the future, not just today." - Captain Nahla Ake*
