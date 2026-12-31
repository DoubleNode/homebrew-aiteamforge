# Architecture Overview

**Technical architecture of the AITeamForge system**

---

## Table of Contents

- [Design Philosophy](#design-philosophy)
- [Two-Layer Architecture](#two-layer-architecture)
- [Directory Structure](#directory-structure)
- [Component Relationships](#component-relationships)
- [Setup Wizard](#setup-wizard)
- [Lifecycle Commands](#lifecycle-commands)
- [Background Services](#background-services)
- [Configuration System](#configuration-system)
- [Install Profiles](#install-profiles)
- [Personas](#personas)
- [Extension Points](#extension-points)
- [Security Considerations](#security-considerations)

---

## Design Philosophy

- **Two layers.** Homebrew owns the product code. Your configuration and data live outside it, so upgrades do not remove them.
- **Data-driven teams.** Teams are defined in `.conf` files and a registry; installers read them.
- **Re-runnable setup.** Running setup again on an existing install offers to upgrade, leave it unchanged, or reconfigure.
- **Local first.** A single Mac works on its own. Multi-machine features are optional.

---

## Two-Layer Architecture

### Framework Layer

**Location:** `$(brew --prefix aiteamforge)/libexec/`

Executables, installers, templates, team definitions, personas, skills, the LCARS UI, the Fleet Monitor server and documentation. Homebrew installs and replaces it. Do not edit files here.

### Working Layer

**Location:** `~/aiteamforge/` (or the directory given with `--install-dir`)

Configuration, generated team scripts, copies of the templates and UI, and service logs. `aiteamforge setup` creates it and `aiteamforge upgrade` refreshes it.

Your boards are not in either layer: each team keeps them in its own working directory, for example `~/academy/kanban/`. Runtime state lives in `~/.aiteamforge/`, and backups in `~/aiteamforge-backups/`.

```
Framework (Homebrew)          setup / upgrade          Working layer
$(brew --prefix aiteamforge)  ─────────────────────>   ~/aiteamforge/
                                                       ~/.aiteamforge/
                                                       <team directory>/kanban/
```

---

## Python Dependencies

Python library dependencies are installed into a tap-owned virtual environment
at `$HOMEBREW_PREFIX/var/aiteamforge/venv`. The venv is provisioned by the
Formula's `post_install` step from the pinned dep list in
`share/requirements.txt`. All bin stubs and libexec scripts that require
third-party Python libraries invoke Python via the `$AITEAMFORGE_PYTHON`
environment variable, which `post_install` resolves to the venv interpreter.

- How to add a new dependency: [`docs/adding-a-python-dep.md`](adding-a-python-dep.md)
- Design rationale and channel selection: [`docs/python-dep-channel-design.md`](python-dep-channel-design.md)

---

## Directory Structure

### Framework Directory

```
$(brew --prefix aiteamforge)/libexec/
├── bin/                  # CLI and setup entry points
├── libexec/
│   ├── commands/         # doctor, status, start, stop, upgrade, uninstall, ci
│   ├── installers/       # install-team, install-shell, install-claude-config,
│   │                     # install-kanban, install-fleet-monitor
│   └── lib/              # shared libraries, including wizard-ui.sh
├── share/
│   ├── teams/            # <team>.conf and registry.json
│   ├── templates/        # templates rendered into the working layer
│   ├── lcars-ui/         # LCARS web UI and server
│   ├── kanban-hooks/     # Claude Code hooks and board tooling
│   ├── scripts/          # helper scripts
│   ├── skills/  personas/  claude-mods/
│   └── config/  iterm2/  terminals/  themes/
├── fleet-monitor/server/ # Fleet Monitor server
├── scripts/  tests/
└── docs/
```

### Working Directory

```
~/aiteamforge/
├── .aiteamforge-config     # installation configuration (JSON)
├── .install-profile        # "full" or "cockpit"
├── .installed-version
├── <team>-startup.sh       # also -shutdown, -connect, -disconnect
├── <team>/                 # personas/, scripts/, terminals/
├── share/                  # aiteamforge-env.sh, aiteamforge-prompt.sh, aliases/
├── kanban-helpers.sh       # kb-* commands
├── worktree-helpers.sh     # wt-* commands
├── kanban-backup.py
├── secrets.env.template
├── config/  scripts/  templates/  docs/  skills/  avatars/
├── kanban-hooks/  lcars-ui/  lcars-ports/  teams/
├── fleet-monitor/          # when Fleet Monitor or the reporter is installed
└── logs/                   # for example lcars-server-<team>.log
```

Git worktrees created by `kb-run` are placed in each project repository, under `<repository>/worktrees/`.

---

## Component Relationships

```
CLI dispatcher
├── commands (doctor, status, start, stop, upgrade, uninstall, ci)
│     read .aiteamforge-config and the runtime state in ~/.aiteamforge/
└── setup wizard
      reads share/teams/registry.json
      ├── install-team.sh            for each selected team
      │     reads share/teams/<team>.conf; creates team files and scripts
      ├── install-fleet-monitor.sh   optional server, and the reporter
      ├── install-shell.sh           environment script, helpers, ~/.zshrc block
      ├── install-claude-config.sh   ~/.claude/settings.json and hooks
      └── install-kanban.sh          boards, LCARS UI, LaunchAgents
```

At runtime, the `kb-*` commands and the Claude Code hooks write each team's board file. That team's LCARS server reads it and serves the web UI on the team's own port. A LaunchAgent copies changed boards to `~/aiteamforge-backups/`. If configured, the fleet reporter sends this Mac's status to a Fleet Monitor server.

---

## Setup Wizard

In order:

1. **Dependency check.** Offers to install what is missing.
2. **Install location.** `~/aiteamforge` by default. On an existing install it offers Upgrade, Preserve or Reconfigure.
3. **Machine name.** Defaults to the hostname.
4. **Teams.** A numbered list; Space Dock is always added. Project teams ask for their ids.
5. **Features.** Shell environment, Claude Code configuration, LCARS Kanban, and Fleet Monitor (skip, new server, or connect).
6. **Change-request workflow**, per team (off by default).
7. **Summary and confirmation**, then installation. Installer errors are counted and reported without stopping the others.

The yes/no questions about dependencies, location, features and confirmation need the full word `yes`. `aiteamforge setup --dry-run` stops at the summary.

---

## Lifecycle Commands

| Command | What it does |
|---------|--------------|
| `aiteamforge start [all\|lcars\|kanban\|fleet\|agents]` | Starts one LCARS server per configured team, Fleet Monitor if installed, and three LaunchAgents (`kanban-backup`, `lcars-health`, `fleet-reporter`). Opens no terminal windows |
| `aiteamforge stop [all\|lcars\|kanban\|fleet\|agents]` | Stops those services, for all teams. tmux sessions keep running |
| `aiteamforge status` | Shows machine, teams and their ports, services, background services, active work, boards and storage |
| `aiteamforge doctor` | Health checks; exit 0 pass, 1 warnings, 2 failures |
| `aiteamforge upgrade` | Upgrades the framework and refreshes the working layer |
| `aiteamforge uninstall` | Removes the working layer; see [what it deletes](TROUBLESHOOTING.md#what-uninstall-deletes) first |

Only one service can be named per call. To use `--open` or `--persist`, name the service: `aiteamforge start all --open`, `aiteamforge stop all --persist`.

Team environments are started separately:

- `~/aiteamforge/<team>-startup.sh` creates the tmux sessions, deploys personas and starts LCARS. It opens no windows
- `~/aiteamforge/<team>-connect.sh` opens the iTerm2 tabs
- `<team>-disconnect.sh` and `<team>-shutdown.sh` reverse them

### Upgrade behavior

`aiteamforge upgrade` refreshes templates, the LCARS UI, hooks, helper and team scripts, aliases, the environment script, skills, docs, personas, Claude settings and hooks, and LaunchAgents. Changed template files get a `.backup-<timestamp>` copy and personas are backed up to `~/aiteamforge-backups/personas/`. Boards, team configuration, `secrets.env` and credentials are preserved. It does not back up the whole working directory.

---

## Background Services

LaunchAgents are in `~/Library/LaunchAgents/` with the prefix `com.aiteamforge.`:

| Agent | Purpose |
|-------|---------|
| `kanban-backup` | Board backups every 15 minutes, when content changed |
| `lcars-health` | Starts LCARS servers at login, then checks and restarts them |
| `host-ready` | Restores the Mac's configured team tmux sessions at login |
| `lcars-watch` | Restarts LCARS when the installed UI files change |
| `cellar-watch` | Applies an upgrade after a plain `brew upgrade` |
| `auto-upgrade` | Daily upgrade at 03:15 |
| `fleet-reporter` | Status reporting and `kb-msg` delivery, every 60 seconds |

Depending on your choices there may also be `fleet-monitor`, `tailscale-funnel`, `knowledge-sync` and `cr-confluence-poller.<team>`.

To hold the current version, put a one-line version number in `~/aiteamforge/version-pin`.

---

## Configuration System

| File | Contents |
|------|----------|
| `~/aiteamforge/.aiteamforge-config` | Machine, teams, team directories, features, install profile |
| `~/.aiteamforge/team-paths.json` | Where each team's files and board are |
| `~/.aiteamforge/organization.yaml` | Organization settings ([details](ORGANIZATION_CONFIG.md)) |
| `~/.aiteamforge/fleet-config.json` | Fleet reporter mode, server URL and key |
| `~/.claude/settings.json` | Claude Code settings and hooks |
| `share/teams/<team>.conf` (framework) | Team definition |

A team definition contains, among other things:

```bash
TEAM_ID="academy"
TEAM_CATEGORY="infrastructure"
TEAM_LCARS_PORT_BASE="8200"    # first port of the team's band
TEAM_LCARS_PORT_RANGE="10"     # number of ports in the band
TEAM_WORKING_DIR="$HOME/academy"
TEAM_HAS_PROJECTS="false"
TEAM_AGENTS=("chancellor" "engineering" "medical" "training")   # terminals
```

### Templates

Files in `share/templates/` contain `{{NAME}}` placeholders that the installers fill in. For example, `team-startup.sh.template` becomes `~/aiteamforge/academy-startup.sh`.

---

## Install Profiles

`aiteamforge setup` supports two mutually exclusive install profiles: `full` (the
default) and `cockpit`. The profile controls which installer steps run and which
components are written to the working layer.

### Profile Selection

```bash
aiteamforge setup               # full profile (default)
aiteamforge setup --cockpit-only  # cockpit profile
aiteamforge setup --connect-only  # alias for --cockpit-only
```

### Profile Marker File

At the end of setup, the installer writes a single-word marker to
`$AITEAMFORGE_DIR/.install-profile` containing either `full` or `cockpit`. This
file is the authoritative record of how the working directory was provisioned.

```
~/aiteamforge/
└── .install-profile    # contains "cockpit" or "full"
```

### Component Matrix

The table below shows which components are installed by each profile.

| Component | full | cockpit |
|-----------|------|---------|
| `<team>-connect.sh` scripts (all teams) | Yes | Yes |
| Python venv with `iterm2` package | Yes | Yes |
| `iterm2_window_manager.py` | Yes | Yes |
| `aiteamforge-lcars.json` dynamic profile | Yes | Yes |
| `set-lcars-profile-browser.py` (iTerm2 plugin) | Yes | Yes |
| Team working directories (`~/aiteamforge/<team>/`) | Yes | No |
| Kanban boards and `kb-*` helpers | Yes | No |
| LCARS UI server | Yes | No |
| Persona markdown files and agent avatars | Yes | No |
| Shell aliases, cc-aliases, worktree-aliases | Yes | No |
| Statusline scripts | Yes | No |
| Knowledge base directories | Yes | No |
| Team zshrc fragments | Yes | No |
| Fleet Monitor | Yes | No |

The connect scripts for every available team are installed by both profiles. One exception to the cockpit column: a mandatory team (Space Dock) is still installed in full.

### Doctor Integration

`aiteamforge doctor` reads `.install-profile` before running its component checks.
When the profile is `cockpit`, checks for kanban boards, LCARS servers, team
directories, and other cockpit-excluded components are skipped entirely — they are
absent by design, not by error.

### Design Rationale

**Why cockpit exists:** some Macs only ever connect to teams running on another machine. They do not need local boards or servers. See [Cockpit Install](MULTI_MACHINE.md#cockpit-install) for how to use it.

**Changing profile:** run `aiteamforge setup` again, with `--cockpit-only` for a cockpit or without it for a full install. When changing to a full install, choose `R` (Reconfigure); the default, Upgrade, skips the team and feature questions. There is no in-place migration.

---

## Personas

Persona files define how each terminal's agent behaves. They ship with the framework in `share/personas/`, are installed per team under `~/aiteamforge/<team>/personas/`, and are deployed for Claude Code by the team's startup script, so a session loads only its own team's personas. `aiteamforge upgrade` refreshes them and keeps backups of the previous copies in `~/aiteamforge-backups/personas/`.

---

## Extension Points

### Adding Teams

For your own install, `kb-init-team` creates a kanban board only, not terminals, personas or startup scripts. To add a team to the tap itself, add `share/teams/<team>.conf`, an entry in `share/teams/registry.json` and its persona files. See [Adding a Team](ADDING_A_TEAM.md).

### CR (Change Request) Lifecycle Axis

The kanban schema supports an optional CR-lifecycle axis layered orthogonally to the existing `status` and `releaseAssignment` axes. CR support is **per-board opt-in** via `teamConfig.crSupport.enabled` (boolean, default `false`).

**Three orthogonal axes per item:**
1. **`status`** — kanban workflow state (`backlog`, `in_progress`, `pr_review`, `completed`, …). Pre-existing.
2. **`releaseAssignment`** — environment promotion track (`DEV`, `QA`, `BETA`, `PROD`, …). Pre-existing.
3. **`crState`** — CR lifecycle state (`cr-drafted`, `cr-published`, `cr-submitted`, `cr-approved`, `implementing`, `deployed-dev`, `deployed-prod`, `emergency-deployed`, `cr-closed`, …). `cr-published` (rank 5, between `cr-drafted`=0 and `cr-submitted`=10) splits "local draft, nothing published" from "Confluence page live, CR-Proper link not yet appended". `cr-closed` is a manual terminal archive state — reachable from any state via `kb-cr close`; does not increment `pushback_count`.

The three axes do not gate each other. An item can be `status=in_progress`, `releaseAssignment=PROD`, `crState=cr-approved` simultaneously. State transitions on one axis do not constrain the others.

**Cycle-time fields are derived, not stored.** All `cr_cycle_*_days` values and `deploy_estimate_delta_days` are computed at read time from the persisted `cr_*_at` timestamps. The schema document marks them with `derived: true` and a `formula` string. No code path persists derived values — preserves the single source of truth and avoids drift.

**Disabled-state invariant.** When `crSupport.enabled=false` (or absent), every `kb-cr` subcommand exits 0 with a single informational message and performs zero side effects. UI components that consume CR fields short-circuit symmetrically. The migration script adds `crStates` + `teamConfig.crSupport={enabled:false}` to a board without touching item-level data — the board behaves byte-for-byte like its pre-migration state until the flag is flipped. This is what makes the system safely reversible per board.

See `share/templates/kanban/cr-schema.json` in the framework for the canonical schema and the [CR Schema Opt-In Workflow](USER_GUIDE.md#cr-change-request-schema--opt-in-workflow) section of the User Guide for operator instructions.

---

### Adding Features (tap contributors)

Add an installer in `libexec/installers/`, a prompt and a call in `bin/aiteamforge-setup.sh`, and record the choice in `.aiteamforge-config`.

### Custom Commands

Add a script in `libexec/commands/` and a case label for it in `bin/aiteamforge-cli.sh`.

---

## Security Considerations

- **Claude Code permissions.** `cc` starts Claude Code with permission prompts bypassed (`--permission-mode bypassPermissions`), so the agent runs commands without asking.
- **Secrets on disk.** `~/aiteamforge/secrets.env`, `~/.aiteamforge/fleet-config.json` (access key) and `~/.config/aiteamforge/confluence-credentials.json` can hold secrets in plain text. Keep them private and out of version control.
- **Tool sign-in** for GitHub CLI, Claude Code and Tailscale is handled by those tools.
- **LCARS** binds loopback plus the Tailscale address when one is detected. See [LCARS Network Binding](LCARS-NETWORK-BINDING.md).
- **Fleet Monitor** listens on all interfaces over HTTP and accepts writes without a key unless one is set. Setup may also configure Tailscale Funnel, which is public. See [Securing the Server](MULTI_MACHINE.md#securing-the-server).

---

**Next Steps:**
- Review [User Guide](USER_GUIDE.md) for day-to-day usage
- Check [Installation](INSTALLATION.md) for setup details
- Explore [Team Reference](TEAM_REFERENCE.md) for team-specific information
