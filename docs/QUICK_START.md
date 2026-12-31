# Quick Start Guide

This is the shortest path from nothing to an agent running in a team tab. It uses the `academy` team (infrastructure and tooling) as the example. For every option, see the [Installation Guide](INSTALLATION.md).

## You need

- macOS Big Sur (11.0) or later
- [Homebrew](https://brew.sh)
- An account you can sign in to Claude Code with

## 1. Install

```bash
brew tap DoubleNode/aiteamforge
brew trust --tap DoubleNode/aiteamforge   # where Homebrew requires tap trust
brew install aiteamforge
```

Homebrew also installs gh, git, jq, Node.js, Python and tmux.

## 2. Run setup

```bash
aiteamforge setup
```

- **Type the full word `yes`** at yes/no prompts, or press Enter where the prompt shows `[yes]`. `y` is not accepted.
- If setup offers to install missing tools (such as iTerm2 and Claude Code), type `yes`. Answering anything else stops setup.
- At "Use default location?", type `yes`.
- At the machine name, press Enter to use the Mac's host name.
- At the team list, type the number shown next to `academy`.
- At the feature prompts, press Enter to accept the defaults.
- At "Enable Change Request workflow", press Enter for no. It is asked for `academy` and again for `spacedock`, which is always installed.
- At "Proceed with installation?", type `yes`.
- During installation, type your organization's slug, name, short name and domain. Pressing Enter saves placeholders such as "Example Organization" in `~/.aiteamforge/organization.yaml`.
- If setup asks about Tailscale, it is optional. Type `no` to skip it.

See [Setup Wizard](SETUP_WIZARD.md) for every question.

## 3. Check the install

```bash
source ~/.zshrc          # or open a new terminal window
claude auth login        # sign in to Claude Code
aiteamforge doctor
```

## 4. Start the team

```bash
aiteamforge start                  # background services only; opens no windows
~/aiteamforge/academy-startup.sh   # creates the tmux sessions and the LCARS board
~/aiteamforge/academy-connect.sh   # opens the iTerm2 tabs
```

The first connect may enable the iTerm2 Python API and ask you to restart iTerm2.

## 5. Start an agent

In one of the academy tabs, type:

```bash
cc
```

`cc` starts Claude Code with that tab's persona. **It runs with permission prompts bypassed** (`--permission-mode bypassPermissions`), so the agent can run commands and edit files without asking. In interactive shells it also takes the place of the C compiler command `cc`.

## Next

```bash
aiteamforge status                      # teams, services, and each team's LCARS port
kb-backlog add "My first task" med      # add an item to the board
kb-backlog list                         # list items
kb-help                                 # all kanban commands
```

Open the board at `http://localhost:<port>`, using the port that `aiteamforge status` shows for the team.

To stop: `~/aiteamforge/academy-shutdown.sh` stops the team, and `aiteamforge stop` stops all services, including every team's LCARS server.

- [User Guide](USER_GUIDE.md): day-to-day use
- [Team Reference](TEAM_REFERENCE.md): the other teams
- [Multi-Machine](MULTI_MACHINE.md): more than one Mac
- [Troubleshooting](TROUBLESHOOTING.md): when something fails
- [Uninstalling](INSTALLATION.md#uninstalling): read this before you remove anything
