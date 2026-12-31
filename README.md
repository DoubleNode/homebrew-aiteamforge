# AITeamForge

[![Latest tag](https://img.shields.io/github/v/tag/DoubleNode/homebrew-aiteamforge?sort=semver&label=latest)](https://github.com/DoubleNode/homebrew-aiteamforge/tags)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)

AITeamForge runs teams of [Claude Code](https://claude.com/claude-code) agents on a Mac. Each team has its own tmux terminals with an agent persona for each, a kanban board, and a web view of that board called LCARS. This repository is the Homebrew tap that installs it.

## Is it for you?

It may be, if you:

- use a Mac and are comfortable in zsh and tmux
- want several Claude Code sessions working from a shared board, in separate git worktrees
- are willing to let those agents run commands and edit files without asking first

It is not for you if you need Linux or Windows, or if every agent action must be approved by hand. The command that starts agents, `cc`, bypasses Claude Code's permission prompts.

## What you need

- macOS Big Sur (11.0) or later
- [Homebrew](https://brew.sh)
- An account you can sign in to Claude Code with
- iTerm2, to open a team's tabs (setup offers to install it)

Homebrew installs gh, git, jq, Node.js, Python and tmux. Setup offers to install other missing tools, including Claude Code.

Setup changes your environment. It creates `~/aiteamforge/`, adds a block to `~/.zshrc`, and can write Claude Code settings and hooks to `~/.claude/` and install background services (LaunchAgents). With the kanban feature, one of those services upgrades AITeamForge daily; see [Automatic upgrades](docs/USER_GUIDE.md#automatic-upgrades).

## First session

This uses the `academy` team (infrastructure and tooling).

**1. Install.**

```bash
brew tap DoubleNode/aiteamforge
brew trust --tap DoubleNode/aiteamforge   # where Homebrew requires tap trust
brew install aiteamforge
```

**2. Run setup.**

```bash
aiteamforge setup
```

Answer yes/no questions with the full word `yes`; `y` is not accepted. At the team list, type the number next to `academy`. [Setup Wizard](docs/SETUP_WIZARD.md) covers every question.

**3. Open a new shell, sign in to Claude Code, and check the install.**

```bash
claude auth login
aiteamforge doctor
```

If `doctor` reports problems, see [Troubleshooting](docs/TROUBLESHOOTING.md).

**4. Start the team.**

```bash
aiteamforge start                  # background services only; opens no windows
~/aiteamforge/academy-startup.sh   # creates the tmux sessions and the LCARS board
~/aiteamforge/academy-connect.sh   # opens the iTerm2 tabs
```

**5. Start an agent.** In one of the academy tabs:

```bash
cc
```

> **`cc` runs Claude Code with permission prompts bypassed** (`--permission-mode bypassPermissions`). The agent can run commands and edit files without asking. In interactive shells, `cc` also takes the place of the C compiler command.

To add work to the board and find its web view:

```bash
kb-backlog add "My first task" med
kb-backlog list
aiteamforge status                 # shows each team's LCARS port
```

The [Quick Start](docs/QUICK_START.md) has the same steps with more detail.

## Teams

<!-- team-table:begin -->
| Team | What it does |
|------|--------------|
| `academy` | Infrastructure and tooling; the recommended first team |
| `command` | Strategic planning and coordination across teams |
| `dns` | Development of the DNSFramework libraries (iOS, Android and Firebase) |
| `freelance` | Full-stack client projects; needs a client id, a project id and a fixed folder layout |
| Space Dock | Recovery and maintenance of the Mac itself; always installed |
<!-- team-table:end -->

More teams ship. See the [Team Reference](docs/TEAM_REFERENCE.md).

## Features

**Kanban board and LCARS.** Each team keeps a board of items and subitems. Manage it with `kb-*` commands and watch it in the LCARS web UI, served on the team's own port. [User Guide](docs/USER_GUIDE.md#lcars-kanban-system)

**Worktrees.** `kb-run <ID>` creates a git worktree for an item and starts Claude Code in it, so items can be worked on in parallel. It also bypasses permission prompts. [User Guide](docs/USER_GUIDE.md#git-worktrees)

**Release orchestration.** `kb-run <REL-ID> --orchestrate` lets one coordinator session run a release's items, each in its own worker session, after you approve the plan. [User Guide](docs/USER_GUIDE.md#release-orchestration)

**PR gates.** Separate agent sessions test and review a pull request. They post reviews as two GitHub Apps that you create. The merge monitor does not yet work with your own Apps: it counts reviews only from two fixed bot accounts, so read the reviews and merge yourself. [User Guide](docs/USER_GUIDE.md#pr-gates)

**CI runners (opt-in).** `aiteamforge ci` turns a Mac into a self-hosted GitHub Actions runner host. It needs your own GitHub App, a Fleet Monitor server reachable over HTTPS, and key files. [User Guide](docs/USER_GUIDE.md#ci-runners-opt-in)

**Space Dock.** `kb-spacedock report` runs diagnostics on the Mac and reports problems such as stalled services, disk and log pressure, and failed upgrades. [Team Reference](docs/TEAM_REFERENCE.md#space-dock)

**Fleet Monitor (optional).** A web dashboard showing what several Macs are doing. It does not synchronize boards. [Multi-Machine](docs/MULTI_MACHINE.md)

**Cockpit install.** For a Mac that only connects to teams running on another Mac, use `aiteamforge setup --cockpit-only`. [Cockpit Install](docs/MULTI_MACHINE.md#cockpit-install)

## Before you use it on a network

- **Fleet Monitor accepts writes from anyone who can reach its port until you set a key.** See [Securing the Server](docs/MULTI_MACHINE.md#securing-the-server).
- **If you choose a Fleet Monitor option in setup and Tailscale is installed, setup can turn on Tailscale Funnel without asking. Funnel is public on the internet**, and can publish team dashboards as well. [Check it after setup](docs/MULTI_MACHINE.md#tailscale-funnel-check-it-after-setup).

## Upgrade and uninstall

```bash
aiteamforge upgrade
```

Before removing anything, read [Uninstalling](docs/INSTALLATION.md#uninstalling): `aiteamforge uninstall` deletes most of `~/aiteamforge/`.

## Documentation

- [Quick Start](docs/QUICK_START.md)
- [Installation](docs/INSTALLATION.md)
- [User Guide](docs/USER_GUIDE.md)
- [Team Reference](docs/TEAM_REFERENCE.md)
- [Multi-Machine](docs/MULTI_MACHINE.md)
- [Architecture](docs/ARCHITECTURE.md)
- [Troubleshooting](docs/TROUBLESHOOTING.md)
- [Contributing](CONTRIBUTING.md)

## Issues and license

Report problems at [GitHub Issues](https://github.com/DoubleNode/homebrew-aiteamforge/issues). AITeamForge is released under the [MIT License](LICENSE).
