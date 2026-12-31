# User Guide

**Day-to-day usage of the AITeamForge environment**

---

## Table of Contents

- [Overview](#overview)
- [Main Commands](#main-commands)
- [Working with Teams](#working-with-teams)
- [LCARS Kanban System](#lcars-kanban-system)
- [Claude Code Agents](#claude-code-agents)
- [Git Worktrees](#git-worktrees)
- [Daily Workflow](#daily-workflow)
- [Release Orchestration](#release-orchestration)
- [PR Gates](#pr-gates)
- [CI Runners (Opt-In)](#ci-runners-opt-in)
- [Managing Services](#managing-services)
- [Upgrading and Maintenance](#upgrading-and-maintenance)
- [Advanced Usage](#advanced-usage)
- [Getting Help](#getting-help)

---

## Overview

AITeamForge provides:
- **Teams**, each with its own terminals, agent personas and kanban board (see [Team Reference](TEAM_REFERENCE.md))
- **LCARS**, a web view of each team's kanban board
- **Claude Code integration**, so a terminal tab starts an agent with that tab's role
- **Git worktree helpers** for working on several items at once
- **iTerm2 automation** that opens a tab per terminal
- **Fleet Monitor** (optional) for watching several machines

---

## Main Commands

```bash
aiteamforge setup      # Run the setup wizard
aiteamforge doctor     # Health check and diagnostics
aiteamforge status     # Show the current environment
aiteamforge start      # Start services
aiteamforge stop       # Stop services
aiteamforge restart    # Restart services
aiteamforge upgrade    # Upgrade the framework and working directory
aiteamforge uninstall  # Remove the environment
aiteamforge ci         # Opt-in CI runners
aiteamforge version    # Show version information
aiteamforge help       # Show help
```

### aiteamforge setup

```bash
aiteamforge setup                            # Interactive wizard
aiteamforge setup --non-interactive          # No questions
aiteamforge setup --dry-run                  # Preview, change nothing
aiteamforge setup --install-dir <directory>  # Use another working directory
aiteamforge setup --upgrade                  # Upgrade an existing install
aiteamforge setup --refresh-profiles         # See "Upgrading and Maintenance"
aiteamforge setup --cockpit-only             # Connect-only install (no local teams)
```

In the interactive wizard, type yes/no answers as the full word `yes`. `y` is not read as yes.

With `--non-interactive`, choose teams by their list numbers, for example `AITEAMFORGE_TEAMS="1 2"`. Without it, all teams are selected. See [Non-interactive installation](INSTALLATION.md#non-interactive-installation).

See [Setup Wizard](SETUP_WIZARD.md) for the questions it asks.

### aiteamforge doctor

```bash
aiteamforge doctor                      # Standard health check
aiteamforge doctor --verbose            # Detailed output
aiteamforge doctor --check services     # One component
aiteamforge doctor --fix                # Apply safe repairs
```

Exit codes: `0` passed, `1` warnings, `2` failures.

`--fix` applies safe repairs such as re-provisioning the Python environment or loading the LCARS keepalive agent. Team and board provisioning is only printed for you to run.

Components accepted by `--check`:

| Component | Component |
|---|---|
| `dependencies` | `connect` |
| `tap-trust` | `services` |
| `python-venv` | `lcars-port-drift` |
| `framework` | `lcars-python-runtime` |
| `version-drift` | `release-test-python` (slow) |
| `helpers-drift` | `launchagents` |
| `vault-drift` | `git` |
| `vault-readiness` | `network` |
| `plugin-binaries` | `disk` |
| `managed-policy` | `mandatory-teams` |
| `config` | `persona-orphans` |
| `board` | `ci-capability` |
| `terminal-routing` | `all` |

`aiteamforge doctor --help` prints the list for your installed version.

### aiteamforge status

```bash
aiteamforge status          # Full status
aiteamforge status --brief  # Short form
aiteamforge status --json   # JSON
```

The report covers the machine, configured teams and their LCARS ports, services, background services, active work, boards and storage.

### aiteamforge start, stop, restart

These control **services**, not teams. They open no terminal windows.

```bash
aiteamforge start              # All services
aiteamforge start all --open   # All services, then open the browser
aiteamforge start lcars        # One service
aiteamforge stop               # All services
aiteamforge stop all --persist # Stop services, leave LaunchAgents loaded
aiteamforge restart fleet
```

The services are `all`, `lcars`, `kanban`, `fleet` and `agents`, one per call. To use `--open` or `--persist`, name the service first, as above. `aiteamforge stop` stops the LCARS server of every team.

To start a team, run its startup script (next section).

---

## Working with Teams

The teams that ship, with their terminals and requirements, are listed in [Team Reference](TEAM_REFERENCE.md). You choose them during `aiteamforge setup`; re-run setup to add more. Unselecting a team on a later run does not remove it.

### Team Scripts

Each team has four scripts in `~/aiteamforge/`:

```bash
~/aiteamforge/academy-startup.sh     # Create the tmux sessions, start LCARS, print its URL
~/aiteamforge/academy-connect.sh     # Open an LCARS tab and one iTerm2 tab per terminal
~/aiteamforge/academy-disconnect.sh  # Close what connect opened
~/aiteamforge/academy-shutdown.sh    # Stop the team
```

Run startup before connect. Startup opens no windows. `connect` accepts a host name (`<team>-connect.sh <host>`) to attach to a team running on another machine; with no argument it uses this one.

Without iTerm2, attach with tmux: `tmux -L academy attach -t academy-<terminal>`. The startup script prints the session names.

Project teams take arguments. See [Team Reference](TEAM_REFERENCE.md#project-teams).

### Team Directory Structure

```
~/aiteamforge/<team-id>/
├── personas/     # Agent persona files and avatars
├── scripts/      # Team scripts
└── terminals/    # Terminal configuration
```

The team's kanban board lives in `<team working directory>/kanban/`, for example `~/academy/kanban/`.

---

## LCARS Kanban System

LCARS is a browser view of a team's kanban board. There is one server per team, each on its own port.

### Accessing LCARS

```bash
aiteamforge status   # Lists each team with its port
```

Then open `http://localhost:<port>`. `kb-ui` and `kb-browser` open it for you.

### Choosing a Board

`kb-` commands act on the board of the current team terminal. Outside a team terminal, set it:

```bash
kb-context-set academy
kb-context-show
```

### Working on Items

Item ids look like `XABC-0001` (the prefix depends on the team); subitems are `XABC-0001-001`.

```bash
kb-backlog add "Task description" med   # Priorities: low, med, high, crit, blocked
kb-backlog list                         # List items
kb-backlog show <ID>                    # One item
kb-backlog change <ID>                  # Edit an item
kb-show                                 # The board
kb-watch                                # Live board

kb-run <ID>                             # Worktree plus Claude Code on the item
kb-work <ID>                            # Claude Code on the item, no worktree
kb-quick <ID>                           # Lightweight path for small items
kb-pick <ID>                            # Make it the current work, launch nothing

kb-done <ID>                            # Complete
kb-cancel <ID>                          # Cancel
```

`kb-run` and `kb-work` need Claude Code. They start it the same way `cc` does, with permission prompts bypassed.

### Stages

The current work moves through planning, coding, testing, commit and PR review:

```bash
kb-plan "task"
kb-code
kb-test
kb-commit
kb-pr
kb-pause       # and kb-resume
kb-my-status   # This window's status
```

`kb-status <status>` **sets** this window's status; it does not report one.

### Subitems

```bash
kb-backlog sub add <ID> "Subtask description"
kb-backlog sub start <SUBITEM-ID>
kb-backlog sub done <SUBITEM-ID>
```

An item's card in LCARS lists its subitems.

Run `kb-help` for the full command list.

### Kanban Backups

Boards are backed up every 15 minutes, when their content has changed, to `~/aiteamforge-backups/kanban/<team>/` as zip archives. Retention is 24 hourly, 7 daily, 4 weekly and 6 monthly, pruned automatically.

```bash
python3 ~/aiteamforge/kanban-backup.py --status
python3 ~/aiteamforge/kanban-backup.py --restore <team>
```

Boards are not synchronized between machines.

### CR (Change Request) Schema — Opt-In Workflow

AITeamForge ships an optional CR (Change Request) lifecycle layer for teams operating under a Change Advisory Board (CAB) framework. The schema is shipped with the tap but **not deployed automatically** — each team opts in.

**Enabling CR during setup:** The setup wizard (STEP 3.5) asks per team whether to enable the CR workflow and, if any team opts in, captures shared Atlassian credentials once. See [SETUP_WIZARD.md — CR Workflow Setup](SETUP_WIZARD.md#change-request-cr-workflow-setup) for the full prompt flow, config file schemas, LaunchAgent behavior, and the migration path for existing installs.

**Files shipped with the tap (run them in place from the framework directory):**

```bash
# Locate the shipped CR templates
TAP_KANBAN_TEMPLATES="$(brew --prefix aiteamforge)/libexec/share/templates/kanban"
ls "$TAP_KANBAN_TEMPLATES"
# cr-schema.json          — canonical schema definition
# migrate-cr-schema.py    — idempotent migration script
```

**Opt-in steps** (per board — repeat for each team that needs CR support):

```bash
# 1. Back up the target board (REQUIRED — migration refuses without a fresh backup)
BOARD="<path-to-team-board.json>"
cp "$BOARD" "$BOARD.bak-cr-schema-$(date +%Y%m%d-%H%M%S)"

# 2. Dry-run the migration to preview what would change
python3 "$TAP_KANBAN_TEMPLATES/migrate-cr-schema.py" --board "$BOARD" --dry-run

# 3. Apply the migration (adds 10 crStates + teamConfig.crSupport={enabled:false})
python3 "$TAP_KANBAN_TEMPLATES/migrate-cr-schema.py" --board "$BOARD"

# 4. After migration, the flag defaults to FALSE — kb-cr is a clean no-op until enabled.
#    Enable per-board via: SETTINGS → TEAM CONFIG → "Enable CR (CAB) support" (LCARS UI),
#    OR by editing the board JSON directly: teamConfig.crSupport.enabled = true
```

**The kb-cr helper** (deployed automatically by the installer to `$AITEAMFORGE_DIR/scripts/kb-cr.sh` and sourced by `kanban-helpers.sh`):

```bash
kb-cr help                     # List all subcommands
kb-cr create                   # Create a change request (see help for arguments)
kb-cr list                     # List change requests
kb-cr attach                   # Attach an item to a change request
kb-cr draft <id> --type <t>    # Mark item as cr-drafted, write cr_created_at
kb-cr publish <id>             # cr-drafted → cr-published, write cr_published_at + cr_confluence_url
kb-cr submit <id>              # cr-published (or cr-drafted, legacy one-stage path) → cr-submitted, write cr_submitted_at
kb-cr approve <id> --by <l>    # → cr-approved, write cr_approved_at
kb-cr deploy-prod <id>         # → deployed-prod, write cr_deployed_prod_at
kb-cr emergency <id> --justification "..."   # → emergency-deployed
kb-cr show <id>                # Render CR lifecycle view
kb-cr backfill [--apply]       # Infer crState from existing timestamps (legacy data)
```

When `teamConfig.crSupport.enabled=false` (the default), every `kb-cr` subcommand exits 0 with a single informational message and performs zero side effects. Boards that have not opted in behave identically to their pre-migration state.

---

## Claude Code Agents

Claude Code must be installed and signed in (`claude auth login`). Boards, LCARS and `kb-backlog` work without it.

### Launching an Agent

In a team's terminal tab:

```bash
cc         # Start Claude Code with this tab's persona
ccc        # Resume
cc-help    # List launchers
```

**`cc` starts Claude Code with permission prompts bypassed** (`claude --permission-mode bypassPermissions`): the agent runs commands and edits files without asking. Preview the launch with `CC_DEBUG=1 cc`. In interactive shells, `cc` also replaces the C compiler command of the same name.

### Personas

Each terminal has a persona file that describes the agent's role. They are installed under `~/aiteamforge/<team-id>/personas/` and refreshed by `aiteamforge upgrade`, which backs up the old copies to `~/aiteamforge-backups/personas/`.

### Session Tracking

Claude Code hooks installed by setup (in `~/.claude/settings.json`) record session activity against the board.

---

## Git Worktrees

`kb-run <ID>` creates a worktree for the item in `<project repository>/worktrees/<name>` and links it to the item. For manual use:

```bash
wt-list                          # List worktrees
wt-create feature/my-feature     # Create one, based on develop
wt-create feature/my-feature main  # Use another base branch
wt-go feature/my-feature         # Change into it
wt-remove feature/my-feature     # Remove it
wt-cleanup                       # Clean up stale worktrees
wt-help                          # All worktree commands
```

When opening a pull request by hand, `kb-pr-base <ID>` prints the base branch for the item (its release branch, otherwise the team's integration branch) and fails rather than guesses:

```bash
gh pr create --base "$(kb-pr-base <ID>)"
```

---

## Daily Workflow

```bash
~/aiteamforge/academy-startup.sh    # Start the team
~/aiteamforge/academy-connect.sh    # Open its tabs

# In a team tab:
kb-backlog list                     # Pick an item
kb-run <ID>                         # Worktree plus agent
kb-pr                               # After opening the pull request
kb-done <ID>                        # After it merges
```

For parallel work, run `kb-run` for different items in different tabs; each gets its own worktree.

---

## Release Orchestration

Orchestration lets one coordinator session run several items, each in its own worker session. It does nothing until you start it.

```bash
kb-release help                      # Create releases and assign items
kb-run <REL-ID> --orchestrate        # Run a release
kb-run <ID>,<ID>                     # Run a set of items
kb-release-orchestrate watch <REL-ID>
kb-release-orchestrate status <REL-ID>
```

Options for `kb-run` include `--plan-only` (print the run plan and its hash, change nothing), `--approve-plan <PLAN-HASH>` (start exactly that plan without a terminal prompt), `--max-parallel N`, `--exclude <ID>` (releases only) and `--start-only`. A run stops for your approval of the plan.

Before the first run:

- Each item needs a plan document, subitems and an estimate. The run is refused otherwise.
- Start the team, so its worker terminals exist.
- Run `kb-run` inside a tmux pane whose terminal receives no work itself (no roles, or coordinator-only). Check with `kb-terminals status`.
- Workers open pull requests and use the [PR gates](#pr-gates), including that section's limitation.

---

## PR Gates

The gates are separate agent sessions that test and review a pull request, plus a monitor that merges it when they pass. Nothing runs unless you launch it.

```bash
kb-run-test <ID>                              # Test gate
kb-run-review <ID>                            # Code review gate
kb-run-ux <ID>                                # UX gate, for interface changes
kb-pr-monitor --pr <N> --item <ID>            # Wait, check, merge
kb-pr-monitor --pr <N> --item <ID> --no-merge # Check without merging
```

The launchers accept `--yes` (required without a terminal) and `--delta <sha>` for a re-review. The monitor also checks for unresolved protected subitems and that the branch is up to date. Add `--repo <owner>/<repo>` if the repository cannot be detected.

### Setup

The test and review gates post formal reviews as **GitHub Apps that you create and own**:

1. Create one GitHub App for testing and one for reviewing, and install both on your repository.
2. Put each App's private key in `~/.config/gh-tester-bot/` and `~/.config/gh-review-bot/`, readable only by you.
3. In each directory, create `config.json` with your App id and key path: `{"appId": <N>, "privateKeyPath": "<path>"}`. Without an `appId`, the scripts use a built-in default that is not your App.
4. Check with `gh-bot-test --list-installations`.

**Current limitation:** `kb-pr-monitor` only counts reviews from the logins `ds9-tester-bot[bot]` and `ai-security-review-bot[bot]`, and has no setting to change them. Apps you create have different logins, so the gate sessions can post reviews, but the monitor will not treat them as approvals. Merge such pull requests yourself after reading the reviews.

---

## CI Runners (Opt-In)

`aiteamforge ci` turns a Mac into a self-hosted GitHub Actions runner host, coordinated by Fleet Monitor. It is off on every install until you enable it.

You need:

- Your own GitHub App, installed on the repositories to serve
- A Fleet Monitor server reachable over HTTPS, with the repository allowlist and this machine registered
- A per-host dispatch key file and telemetry key file
- Lima (`brew install lima`), unless you use `--macos-only`

```bash
aiteamforge ci enable --help    # All flags
aiteamforge ci enable --github-app-install-id <id> --repo <owner/repo> \
  --agent-key-file <path> --telemetry-key-file <path> --dry-run
aiteamforge ci status
```

`ci enable` never runs `sudo` itself. It checks the machine, records its state and prints one `sudo` command for you to read and run; then `aiteamforge ci enable --confirm` verifies the result. After an upgrade, `aiteamforge ci refresh` brings an enabled host up to date, and `aiteamforge ci disable` tears it down, both by the same print-then-confirm method.

The command output mentions a "runbook"; that document is not included in this package.

---

## Managing Services

### LCARS

```bash
curl http://localhost:<port>/api/status       # Health of one team's server
aiteamforge doctor --check services
aiteamforge restart lcars
tail -f ~/aiteamforge/logs/lcars-server-<team>.log
```

### Fleet Monitor (Multi-Machine Only)

```bash
curl http://localhost:3000/api/health
aiteamforge start fleet
aiteamforge stop fleet
tail -f ~/aiteamforge/logs/fleet-monitor.log   # /tmp/fleet-monitor.log if started with 'aiteamforge start fleet'
```

The server listens on port 3000 (`FLEET_MONITOR_PORT` overrides it). See [Multi-Machine](MULTI_MACHINE.md).

### LaunchAgents (Background Services)

```bash
launchctl list | grep aiteamforge
launchctl kickstart -k gui/$(id -u)/com.aiteamforge.kanban-backup
```

| Agent | Job |
|---|---|
| `com.aiteamforge.kanban-backup` | Board backups |
| `com.aiteamforge.lcars-health` | LCARS start at login and health checks |
| `com.aiteamforge.host-ready` | Restores the Mac's configured team tmux sessions at login |
| `com.aiteamforge.lcars-watch` | LCARS watcher |
| `com.aiteamforge.auto-upgrade` | Daily upgrade |
| `com.aiteamforge.cellar-watch` | Updates the working directory after `brew upgrade` |
| `com.aiteamforge.fleet-reporter` | Reports to Fleet Monitor |
| `com.aiteamforge.cr-confluence-poller.<team>` | Change request poller, only for teams that opted in and have credentials |

Which agents are present depends on the features you chose. Some installs add others, such as `knowledge-sync`, `fleet-monitor` or `tailscale-funnel`.

---

## Upgrading and Maintenance

### Upgrading AITeamForge

```bash
aiteamforge upgrade --dry-run   # Preview
aiteamforge upgrade             # Upgrade the framework and the working directory
```

One command does both; you do not need `brew upgrade` first. If you run `brew upgrade aiteamforge` alone, the `cellar-watch` agent applies the working directory part. Options are `--dry-run`, `--force` and `--non-interactive`.

- **Refreshed:** templates, LCARS, hooks, helper and team scripts, aliases, skills, docs, personas, Claude Code settings and LaunchAgents. Modified template files get a `.backup-<timestamp>` copy.
- **Preserved:** boards and backups, team configuration, `secrets.env`, credentials, `lcars-ui/config`.
- The upgrade does not back up the whole working directory.

Afterwards, run `kb-reload` in shells that were already open, then `aiteamforge doctor`.

### Automatic Upgrades

The `com.aiteamforge.auto-upgrade` LaunchAgent runs daily at 03:15 and upgrades when a newer version is available. It logs to `~/aiteamforge/logs/auto-upgrade.log` and shows a macOS notification.

- **Pin:** write one version number on a line in `~/aiteamforge/version-pin`. The agent will not upgrade past it. A manual `aiteamforge upgrade` or `brew upgrade` ignores the pin (`aiteamforge upgrade` warns).
- **Quiet:** put the line `AITEAMFORGE_AUTO_UPGRADE_QUIET=1` in `~/aiteamforge/auto-upgrade.env` to turn off notifications. An export in `~/.zshrc` does not reach the daily job.
- **Unpin:** delete the file or empty it.

### Refreshing Dynamic Profiles

Setup does not overwrite an existing AITeamForge iTerm2 dynamic profile, so profile fixes in a new release do not reach it on their own. When release notes mention a profile change, run:

```bash
aiteamforge setup --refresh-profiles
```

This still runs the setup wizard; choose **Upgrade** when asked.

- **Refreshed (owned by AITeamForge):** `Name`, `Guid`, `Tags`, `Custom Command`, `Mouse Reporting`, `Dynamic Profile Parent Name`, `Background Color`, `Initial URL`
- **Preserved (yours):** every other key, such as fonts, foreground colors, window size, transparency, scrollback and key mappings
- **Rollback:** a backup is written first, as `~/Library/Application Support/iTerm2/DynamicProfiles/aiteamforge-lcars.json.bak-<timestamp>`. Copy it over the live file; iTerm2 reloads it.

Design details: [refresh-profiles-design.md](refresh-profiles-design.md).

### Updating Dependencies

```bash
brew upgrade python@3 node jq gh
npm update -g @anthropic-ai/claude-code
```

### Repairing an Installation

```bash
aiteamforge doctor --verbose
aiteamforge doctor --fix
aiteamforge setup              # Re-run setup
```

---

## Advanced Usage

### Environment Variables

`AITEAMFORGE_DIR` holds the working directory (by default `~/aiteamforge`):

```bash
echo $AITEAMFORGE_DIR
```

### Configuration Files

- `~/aiteamforge/.aiteamforge-config`: installation settings
- `~/.aiteamforge/`: team paths, organization, fleet settings and the Python environment
- `~/aiteamforge/secrets.env`: your secrets

Re-run `aiteamforge setup` to change settings.

### Adding Custom Teams

See [ADDING_A_TEAM.md](ADDING_A_TEAM.md).

### Scripting

```bash
aiteamforge status --json | jq '.teams'
aiteamforge status --json | jq '.services.lcars.teams'
```

---

## Getting Help

```bash
aiteamforge help
aiteamforge setup --help
aiteamforge doctor --help
kb-help
wt-help
cc-help
```

Installed documentation is in `~/aiteamforge/docs/`. For a diagnostic report:

```bash
aiteamforge doctor --verbose > ~/aiteamforge-diagnostic-report.txt
```

---

**Next Steps:**
- [Architecture](ARCHITECTURE.md): system design
- [Multi-Machine](MULTI_MACHINE.md): more than one machine
- [Troubleshooting](TROUBLESHOOTING.md): common problems
- [Team Reference](TEAM_REFERENCE.md): the shipped teams
