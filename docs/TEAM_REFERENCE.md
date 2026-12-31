# Team Reference

**The teams that ship with AITeamForge and how to run them**

---

## Table of Contents

- [Team Overview](#team-overview)
- [Terminals](#terminals)
- [Running a Team](#running-a-team)
- [Project Teams](#project-teams)
- [Space Dock](#space-dock)
- [Adding a Custom Team](#adding-a-custom-team)
- [Team Configuration Options](#team-configuration-options)

---

## Team Overview

Nine teams ship. Each has its own tmux terminals, agent personas, kanban board and LCARS server.

| Id | Function | LCARS port band | Requires |
|---|---|---|---|
| `academy` | Infrastructure and tooling (recommended) | 8200-8209 | nothing |
| `command` | Strategic planning and cross-team coordination | 8230-8239 | nothing |
| `dns` | DNSFramework development (iOS, Android and Firebase) | 8180-8189 | nothing |
| `freelance` | Full-stack client projects | 8500-8599 | client id and project id |
| `spacedock` | Recovery and maintenance of this machine (always installed) | 8380-8389 | nothing |
| `legal` | Legal research and documents | 8320-8329 | project id (default `default`) |
| `medical` | Medical documentation and research | 8340-8349 | project id (default `general`) |
| `finance` | Personal finance | 8360-8369 | project id (default `personal`) |
| `richmond` | Personal assistant | 8620-8629 | nothing |

The band is the range a team's port is taken from. Run `aiteamforge status` for the actual port, then open `http://localhost:<port>`.

You select teams in `aiteamforge setup`. Space Dock is added automatically and is not listed there.

---

## Terminals

| Team | Terminals | Lead terminal |
|---|---|---|
| `academy` | chancellor, engineering, medical (documentation), training (testing) | chancellor |
| `command` | admiral, communications, intelligence, operations, strategic | admiral |
| `dns` | command, bugbay, testing, build, refactor, apidesign, docs | command |
| `freelance` | command, comms, engineering, helm, science, sickbay, tactical | command |
| `spacedock` | dockmaster, repair, diagnostics, analysis | dockmaster |
| `legal` | chambers, discovery, filings, mediation, research, timeline | chambers |
| `medical` | diagnostics, emergency, immunology, neurology, oncology, surgery | diagnostics |
| `finance` | nagus, bar, vault, fca, workshop | nagus |
| `richmond` | office, tactics, operations, pressroom, training, clinic, pressbox | office |

In a team tab, `cc` starts Claude Code with that terminal's persona. **It does so with permission prompts bypassed**, so the agent acts without asking. Teams `academy`, `command`, `dns`, `finance` and `freelance` also have `cc-<team>-<terminal>` launchers; for the others, use `cc` in the tab. `cc-help` lists them.

---

## Running a Team

Each team has four scripts in `~/aiteamforge/`:

| Script | Action |
|---|---|
| `<team>-startup.sh` | Creates the tmux sessions, deploys personas, starts LCARS and prints its URL |
| `<team>-connect.sh` | Opens the LCARS tab and one iTerm2 tab per terminal |
| `<team>-disconnect.sh` | Closes what connect opened |
| `<team>-shutdown.sh` | Stops the team |

All accept `-h`. Run startup before connect.

```bash
~/aiteamforge/academy-startup.sh
~/aiteamforge/academy-connect.sh
```

`connect` takes an optional host first (`<team>-connect.sh <host>`, or `--local`). Without iTerm2, use `tmux -L <team> attach -t <team>-<terminal>`; the startup script prints the session names.

Each team's board is in `<team working directory>/kanban/`, for example `~/academy/kanban/`.

---

## Project Teams

`freelance`, `legal`, `medical` and `finance` are started once per project. The script belongs to the team and the project is an argument.

### Freelance

```bash
~/aiteamforge/freelance-startup.sh <client> <project>
~/aiteamforge/freelance-connect.sh --local <client> <project>
```

The project folder **must already exist** at exactly this path, or startup stops:

```
/Users/Shared/Development/<client>/<project>/develop
```

Setup does not create it. This is so even though the team's configured directory is `~/freelance`.

### Legal, Medical, Finance

```bash
~/aiteamforge/finance-startup.sh <project>
~/aiteamforge/finance-connect.sh --local <project>
```

The same form applies to `legal` and `medical`. The project directory is `~/<team>/<project>`; for `finance` and `medical`, create it first.

---

## Space Dock

Space Dock is the recovery team for the machine itself: stalled LCARS servers and LaunchAgents, orphaned board items, disk and log pressure, failed upgrades. It is mandatory, so every full or connect-only install has it.

```bash
kb-spacedock report          # Run diagnostics and report; files no board items
kb-spacedock triage          # Same, and file problems on the Space Dock board if one exists
kb-spacedock verify-reboot   # Read-only check of the machine after a reboot
kb-spacedock help
```

The exit code reflects the worst finding: `0` all fine, `1` warning, `2` failure or unknown. A tool that is missing or hangs is reported as unknown, not as passing.

To work in it, run `~/aiteamforge/spacedock-startup.sh` and `~/aiteamforge/spacedock-connect.sh`.

---

## Adding a Custom Team

Use `kb-init-team`. On a Homebrew install it creates only a kanban board, not terminals, personas or startup scripts; see [Adding a Team](ADDING_A_TEAM.md). It prompts for the details, or takes them as flags, and supports `--dry-run`:

```bash
kb-init-team
```

See [ADDING_A_TEAM.md](ADDING_A_TEAM.md). Files you add inside the Homebrew framework directory are replaced by the next upgrade.

---

## Team Configuration Options

Shipped teams are defined in `share/teams/<team>.conf` inside the framework. The main variables:

| Variable | Meaning |
|---|---|
| `TEAM_ID`, `TEAM_NAME`, `TEAM_DESCRIPTION`, `TEAM_CATEGORY`, `TEAM_COLOR` | Identity |
| `TEAM_LCARS_PORT_BASE`, `TEAM_LCARS_PORT_RANGE` | LCARS port band (`TEAM_LCARS_PORT` is deprecated) |
| `TEAM_TMUX_SOCKET` | tmux socket name |
| `TEAM_WORKING_DIR` | Team working directory |
| `TEAM_HAS_PROJECTS`, `TEAM_DEFAULT_PROJECT`, `TEAM_REQUIRES_CLIENT_ID` | Project teams |
| `TEAM_AGENTS` | Terminal names |
| `AGENT_WINDOWS_<terminal>`, `AGENT_ROLES_<terminal>` | Windows and roles per terminal |
| `AGENT_TERMINAL_<agent>`, `AGENT_COORDINATOR` | Agent-to-terminal mapping and lead terminal |
| `TEAM_REPOS`, `TEAM_BREW_DEPS`, `TEAM_BREW_CASK_DEPS` | Repositories and Homebrew packages |
| `TEAM_STARTUP_SCRIPT`, `TEAM_SHUTDOWN_SCRIPT` | Script names |

---

**Next Steps:**
- [User Guide](USER_GUIDE.md): daily workflow and commands
- [Troubleshooting](TROUBLESHOOTING.md): common problems
