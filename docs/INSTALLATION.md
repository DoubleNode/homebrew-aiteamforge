# Installation Guide

How to install, check, and remove AITeamForge. For the short version, see the [Quick Start](QUICK_START.md).

---

## Table of Contents

- [System Requirements](#system-requirements)
- [Fresh Installation](#fresh-installation)
- [Cockpit Install (Remote Connect Only)](#cockpit-install-remote-connect-only)
- [Moving from a Manual Installation](#moving-from-a-manual-installation)
- [Verifying Installation](#verifying-installation)
- [Post-Installation Configuration](#post-installation-configuration)
- [Common Installation Issues](#common-installation-issues)
- [Uninstalling](#uninstalling)
- [Advanced Installation Options](#advanced-installation-options)

---

## System Requirements

- macOS Big Sur (11.0) or later
- [Homebrew](https://brew.sh)
- About 350 MB of disk space for the framework, plus its dependencies and your own data
- Internet access

### Tools

| Tool | How it gets installed |
|------|-----------------------|
| gh, git, jq, Node.js, Python 3, tmux | Homebrew installs them with `aiteamforge` |
| iTerm2, Claude Code | `aiteamforge setup` offers to install them |
| Fira Code Nerd Font | `aiteamforge setup` installs it if it is missing |
| Tailscale (remote access) | Optional; setup asks, default no |

**Claude Code** is needed to run agents (`cc`, `kb-run`, `kb-work` and the gate commands). Boards, the LCARS web page and `kb-backlog` work without it. Sign in with:

```bash
claude auth login
```

**iTerm2** is needed for the `<team>-connect.sh` scripts, which open the team's tabs. Without it, attach to a session with `tmux -L <team> attach -t <team>-<terminal>`; the startup script prints the session names.

---

## Fresh Installation

### Step 1: Add the Homebrew tap

```bash
brew tap DoubleNode/aiteamforge
```

### Step 2: Trust the tap

```bash
brew trust --tap DoubleNode/aiteamforge
```

Recent Homebrew versions refuse to load formulae from third-party taps when `HOMEBREW_REQUIRE_TAP_TRUST` is set (`Error: Refusing to load formula … from untrusted tap`). Trusting the tap is safe to repeat, and is needed both for the first install and for later `brew upgrade` and automatic upgrade runs. `aiteamforge setup` and the automatic upgrade job also trust the tap, but on a Mac that enforces trust, the first `brew install` needs it beforehand. If upgrades appear to do nothing, run `aiteamforge doctor`; its `tap-trust` check reports this.

### Step 3: Install AITeamForge

```bash
brew install aiteamforge
```

This installs the framework under `$(brew --prefix aiteamforge)/libexec/` and puts the `aiteamforge` command on your PATH.

### Step 4: Run the setup wizard

```bash
aiteamforge setup
```

The wizard checks tools, asks where to install (default `~/aiteamforge`), which teams and features you want, and then installs them. **Type the full word `yes`** at yes/no prompts, or press Enter where the prompt shows `[yes]`; `y` is not accepted. See [Setup Wizard](SETUP_WIZARD.md) for every question.

To see the choices and the summary without installing:

```bash
aiteamforge setup --dry-run
```

### Step 5: Reload your shell and check

```bash
source ~/.zshrc      # or open a new terminal window
aiteamforge doctor
```

### Step 6: Start services and a team

```bash
aiteamforge start                  # services only; opens no windows
~/aiteamforge/academy-startup.sh   # creates the team's tmux sessions and LCARS server
~/aiteamforge/academy-connect.sh   # opens the iTerm2 tabs
```

Replace `academy` with a team you installed. Project-based teams take extra arguments; run a script with `-h` to see them.

In a team tab, `cc` starts Claude Code. **It runs with permission prompts bypassed** (`--permission-mode bypassPermissions`).

---

## Cockpit Install (Remote Connect Only)

A cockpit install is for a laptop or second Mac that connects to teams running on another machine, without hosting them.

```bash
aiteamforge setup --cockpit-only     # --connect-only is an alias
```

The wizard skips team and feature selection and installs connect scripts for every team.

**Installed:** `<team>-connect.sh` scripts, the Python environment with the `iterm2` package, the iTerm2 window manager, the LCARS iTerm2 profile and its profile-browser plugin.

**Not installed:** team directories, kanban boards and `kb-*` helpers, the LCARS web server, personas, and shell aliases.

**Exception:** the Space Dock team (`spacedock`, for recovering and maintaining this Mac) is mandatory and still gets a full local install, including its board and LCARS server.

Then connect to a team that is already started on the other machine. `<host>` is its Tailscale name or another name you can reach over SSH:

```bash
~/aiteamforge/academy-connect.sh <host>
```

For project-based teams the host comes first, then the client and project arguments.

A cockpit install is recorded in `~/aiteamforge/.install-profile`, so `aiteamforge doctor` does not report the missing boards, servers and team directories as errors.

To change to a full install, run `aiteamforge setup` without `--cockpit-only` and choose `R` (Reconfigure).

---

## Moving from a Manual Installation

If `~/aiteamforge/` already holds an installation you built by hand, move it aside and install fresh. There is no migration command.

```bash
mv ~/aiteamforge ~/aiteamforge-old
brew tap DoubleNode/aiteamforge
brew trust --tap DoubleNode/aiteamforge
brew install aiteamforge
aiteamforge setup
```

Then copy each old board file into the `kanban/` folder of that team's working directory (for example `~/academy/kanban/`), and merge any settings you had customized by hand.

---

## Verifying Installation

```bash
aiteamforge version
aiteamforge doctor
aiteamforge doctor --verbose
```

`aiteamforge doctor` exits with `0` when everything passes, `1` when there are warnings, and `2` when there are failures. A missing iTerm2 or Claude Code counts as a failure on a workstation.

To run one check:

```bash
aiteamforge doctor --check dependencies
aiteamforge doctor --check services
aiteamforge doctor --check config
aiteamforge doctor --help               # lists every component
```

---

## Post-Installation Configuration

### Shell integration

With the shell environment feature, setup adds a block to `~/.zshrc` that starts with `# >>> aiteamforge initialize >>>` and loads `~/aiteamforge/share/aiteamforge-env.sh`.

```bash
grep -A 3 "aiteamforge initialize" ~/.zshrc
```

### LCARS boards

Each team has its own LCARS server and port. `aiteamforge status` lists the port for each team.

```bash
aiteamforge status
curl http://localhost:<port>/api/status
```

Open `http://localhost:<port>` in a browser to see the board.

### Claude Code settings

Setup writes Claude Code settings to `~/.claude/settings.json`.

### Fleet Monitor (multi-machine only)

If you set this machine up as a Fleet Monitor server:

```bash
aiteamforge start fleet
curl http://localhost:3000/api/health
open http://localhost:3000
```

See [Multi-Machine](MULTI_MACHINE.md), including how to protect the server.

### Upgrading

```bash
aiteamforge upgrade
```

This upgrades both the Homebrew formula and your working directory.

---

## Common Installation Issues

### Homebrew not found (`brew: command not found`)

Install Homebrew from [brew.sh](https://brew.sh) and follow its instructions for adding it to your PATH.

### Homebrew refuses the formula (untrusted tap)

```bash
brew trust --tap DoubleNode/aiteamforge
```

### Setup stops with "Cannot continue without required dependencies"

You did not type `yes` at "Install missing dependencies now?". Run `aiteamforge setup` again and type the full word, or install the listed tools yourself.

### A port is already in use

```bash
aiteamforge-port-fix --check     # report port conflicts
aiteamforge-port-fix --apply     # fix them
```

### Claude Code sign-in fails

```bash
claude auth logout
claude auth login
claude auth status
```

### The setup wizard does not start

```bash
which aiteamforge
brew reinstall aiteamforge
```

See [Troubleshooting](TROUBLESHOOTING.md) for more.

---

## Uninstalling

> **Warning:** `aiteamforge uninstall` removes most of `~/aiteamforge`, not only services. It deletes the scripts, LCARS web files, documentation, skills, templates, configuration, and startup and shutdown scripts.

### 1. Back up first

Copy `~/aiteamforge/secrets.env`, if you have one, somewhere outside `~/aiteamforge`. Also copy anything else there that you edited yourself.

### 2. Remove the services and files

```bash
aiteamforge uninstall
```

It asks you to confirm, then asks whether to keep kanban board data and `secrets.env` (both default to keep).

| Command | Effect on your data |
|---------|---------------------|
| `aiteamforge uninstall` | Asks about boards and about `secrets.env`; the default is to keep both |
| `aiteamforge uninstall --keep-data` | Keeps board data. **Currently deletes `secrets.env`**, although its help says it is kept |
| `aiteamforge uninstall --yes` | No questions; **deletes `~/aiteamforge/kanban`, `~/aiteamforge/kanban-backups` and `secrets.env`** |
| `aiteamforge uninstall --purge` | **Deletes `~/aiteamforge/kanban`, `~/aiteamforge/kanban-backups` and `secrets.env`**, then removes the directory only if it is empty |
| `aiteamforge setup --uninstall` | A different command. If you answer `yes` to removing the working directory, it **deletes all of `~/aiteamforge`, including `secrets.env` and any boards in it**, and never offers to keep them |

It also removes its `~/.zshrc` block (after backing up the file) and its main LaunchAgents.

It does **not** remove:

- connect and disconnect scripts, team folders, hooks and logs left in `~/aiteamforge`
- boards in team working directories, such as `~/academy/kanban`
- `~/.aiteamforge/` and `~/aiteamforge-backups/`
- its entries in `~/.claude/settings.json`
- `~/.config/aiteamforge/`, which can hold an Atlassian API token in plain text
- the `host-ready` LaunchAgent and any optional ones; see [what uninstall deletes](TROUBLESHOOTING.md#what-uninstall-deletes)

### 3. Remove the framework and tap

```bash
brew uninstall aiteamforge
brew untap DoubleNode/aiteamforge
```

Delete `~/aiteamforge` and `~/.aiteamforge` by hand if you no longer want what is left.

### Keeping everything

To remove only the framework and leave `~/aiteamforge` as it is, run `brew uninstall aiteamforge` alone. Services and LaunchAgents are not removed this way.

### Removing one team or feature

There is no command for this. Re-running setup and leaving a team out does not delete what was installed for it.

---

## Advanced Installation Options

### Custom installation directory

```bash
aiteamforge setup --install-dir ~/tools/aiteamforge
```

The directory must be writable. With a directory other than `~/aiteamforge`, the Claude Code configuration is only staged in `<directory>/.claude-staging` and is not applied to `~/.claude`.

### Non-interactive installation

```bash
aiteamforge setup --non-interactive --dry-run     # prints the numbered team list
AITEAMFORGE_TEAMS="1 2" aiteamforge setup --non-interactive
```

- `AITEAMFORGE_TEAMS` takes the **numbers** from that list, or `all` or `none`. Team ids such as `academy` are skipped as invalid. The default is all teams. Space Dock is always added.
- Features use the defaults: shell environment, Claude Code configuration and LCARS Kanban on; Fleet Monitor off.
- Missing tools are not installed.
- Team installation may still ask for your organization's name. To avoid that, create `~/.aiteamforge/organization.yaml` first, or point `AITEAMFORGE_ORG_CONFIG` at such a file. An example ships at `$(brew --prefix aiteamforge)/libexec/share/config/organization.yaml.example`.

---

## Next Steps

- [Quick Start](QUICK_START.md)
- [User Guide](USER_GUIDE.md)
- [Team Reference](TEAM_REFERENCE.md)
- [Multi-Machine](MULTI_MACHINE.md)
