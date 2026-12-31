# Troubleshooting Guide

**Problem solving guide for common AITeamForge issues**

---

## Table of Contents

- [Using aiteamforge doctor](#using-aiteamforge-doctor)
- [Installation Issues](#installation-issues)
- [Service Issues](#service-issues)
- [Shell Integration Issues](#shell-integration-issues)
- [Claude Code Issues](#claude-code-issues)
- [Kanban Issues](#kanban-issues)
- [Space Dock](#space-dock)
- [Fleet Monitor Issues](#fleet-monitor-issues)
- [Upgrade Issues](#upgrade-issues)
- [Reinstalling Without Losing Data](#reinstalling-without-losing-data)
- [Reporting Bugs](#reporting-bugs)

---

## Using aiteamforge doctor

The `aiteamforge doctor` command is your first tool for diagnosing issues.

```bash
# Standard health check
aiteamforge doctor

# Verbose diagnostics
aiteamforge doctor --verbose

# Check one component
aiteamforge doctor --check dependencies
aiteamforge doctor --check services
aiteamforge doctor --check config

# List all components and options
aiteamforge doctor --help
```

Each check passes (✓), warns (⚠) or fails (✗). The exit code is 0 when all pass, 1 for warnings and 2 for failures. `--fix` applies repairs.

---

## Installation Issues

### Issue: Homebrew Not Found

**Symptoms:** `brew: command not found`

Install Homebrew from <https://brew.sh>, then follow the installer's "Next steps" to add it to your `PATH`. Verify with `brew --version`.

### Issue: Homebrew Refuses the Tap

If Homebrew reports that the tap is not trusted:

```bash
brew trust --tap DoubleNode/aiteamforge
brew install aiteamforge
```

### Issue: Permission Denied During Installation

**Symptoms:** `Error: Permission denied @ apply2files`

```bash
brew doctor
```

Follow the ownership fix it suggests for the directory named in the error.

### Issue: Setup Wizard Exits or Skips a Feature

The yes/no questions about installing dependencies, the install location, features and the final confirmation accept only the full word `yes`. `y` counts as no: setup asks for a different directory, stops, or skips the feature.

Run `aiteamforge setup` again and type `yes`, or press Enter where the default is shown as yes.

If `aiteamforge` itself does not run:

```bash
which aiteamforge
brew reinstall aiteamforge
```

### Issue: Dependency Installation Fails

```bash
brew update
brew install python@3 node jq gh git tmux
brew doctor
aiteamforge setup
```

---

### Issue: Docs in ~/aiteamforge/docs Look Out of Date

**Where the docs live:**

- `$(brew --prefix aiteamforge)/libexec/docs/` is the canonical copy. Homebrew
  replaces it on every `brew upgrade aiteamforge`. (There is no `libexec/share/docs`.)
- `~/aiteamforge/docs/` is a working copy. Setup creates it, and every
  `aiteamforge upgrade` refreshes it from `libexec/docs`: a missing file is
  restored and a changed file is overwritten. Files you added yourself are
  never deleted.

**Solution:**
```bash
# See what upgrade would refresh, then refresh it
aiteamforge upgrade --dry-run
aiteamforge upgrade

# Anything still differing is a file you added
diff -r "$(brew --prefix aiteamforge)/libexec/docs" ~/aiteamforge/docs
```

---


## Service Issues

Each team has its own LCARS server and port. Find the port with:

```bash
aiteamforge status
```

### LCARS Server Won't Start

**Diagnosis:**

```bash
aiteamforge doctor --check services
aiteamforge doctor --check lcars-port-drift
aiteamforge doctor --check lcars-python-runtime
lsof -i :<port>
tail -50 ~/aiteamforge/logs/lcars-server-<team>.log
```

**Solutions:**

- **Another program holds the port:** identify it in the `lsof` output before you stop it.
- **Port assignments are wrong or collide:**

  ```bash
  aiteamforge-port-fix --check
  aiteamforge-port-fix --apply
  ```

- **Start it again:** `~/aiteamforge/<team>-startup.sh` starts one team. `aiteamforge restart lcars` restarts the servers for all teams.
- **Python too old:** LCARS needs Python 3.10 or later.

### LCARS Server Running But Not Accessible

**Symptoms:** `lsof -i :<port>` shows the server, but the browser cannot connect.

LCARS chooses which interfaces to bind at startup based on `LCARS_BIND_MODE`
(default: loopback plus the Tailscale IPv4 address if detected). Do not edit
`server.py` to force `0.0.0.0`; that is the exposure this control exists to
prevent. See [LCARS-NETWORK-BINDING.md](LCARS-NETWORK-BINDING.md) for the modes.

```bash
# See which addresses the server actually bound to
grep '\[LCARS\]\[bind\]' ~/aiteamforge/logs/lcars-server-<team>.log

# Loopback is bound in every mode except `all`, so this should work locally
curl http://127.0.0.1:<port>/api/status

# For tailnet access when the log shows loopback only, check Tailscale,
# or set the address explicitly and restart
export LCARS_TAILSCALE_IP=<address from: tailscale ip -4>
aiteamforge restart lcars
```

### Fleet Monitor Won't Start

See [Fleet Monitor Issues](#fleet-monitor-issues).

### LaunchAgents Not Running

**Symptoms:** backups or health checks are not happening.

```bash
aiteamforge doctor --check launchagents
launchctl list | grep -E "aiteamforge|devteam"
```

The files are `~/Library/LaunchAgents/com.aiteamforge.*.plist`. To load `kanban-backup`, `lcars-health` and `fleet-reporter`:

```bash
aiteamforge start agents
```

`start agents` loads only those three. Load any other agent by its file:

```bash
launchctl load ~/Library/LaunchAgents/com.aiteamforge.<agent>.plist
```

If launchd reports an agent as disabled, enable it first with `launchctl enable gui/$(id -u)/<label>`. Check a file's syntax with `plutil -lint <file>`.

---

## Shell Integration Issues

### Commands Not Loading

**Symptoms:** `kb-*` or `wt-*` commands not found

**Diagnosis:**

```bash
ls -la ~/aiteamforge/share/
grep -A3 "aiteamforge initialize" ~/.zshrc
```

The block in `~/.zshrc` loads the environment script in `~/aiteamforge/share/`.

**Solutions:**

```bash
source ~/.zshrc
type kb-help

# If the block or the script is missing
aiteamforge setup --upgrade
```

`kb-help` lists the commands. They are shell functions, so `alias` does not show them.

### kb-* Commands Missing or Old After an Upgrade

**Symptoms:**
- After `aiteamforge upgrade`, a long-lived team pane says `kb-terminals: command not found`, or `kb-run <REL-ID>` skips coordinator mode
- `⚠ kb-run: this shell's kb-* helpers are stale: ... changed on disk since it was loaded`
- `✗ kb-run: refusing a coordinator launch on stale helpers` (or `an orchestrated worker launch`)
- `kb-dispatch` reports `DISPATCH_FAILED STALE_HELPERS`

**Why:** a shell keeps the kb-* functions it loaded. The upgrade replaces `~/aiteamforge/kanban-helpers.sh` on disk, but every shell that loaded it earlier still runs the old copy until it reloads. A Claude Code session is worse off: it runs every command from a snapshot of the functions taken when claude started.

**Solutions:**

```bash
# In the stale pane, at a shell prompt
kb-reload

# A pane running claude: exit claude, then
kb-reload
# ...and relaunch claude

# A shell too old to have kb-reload
source ~/aiteamforge/kanban-helpers.sh

# Or restart the whole team session
```

`aiteamforge upgrade` ends with a **Team sessions running pre-upgrade helpers** list: each stale pane, what it is running and which of the commands above it needs. The upgrade never kills a session or types into a pane.

Only shells that loaded helpers from this release onward can detect that they are stale. Shells loaded before it have no check, so use the upgrade summary for those.

To launch anyway (not recommended, since the coordinator or worker runs the old code): `KB_ALLOW_STALE_HELPERS=1 kb-run ...`. A plain single-ticket `kb-run`, `kb-pr` and `kb-done` only warn.


### Prompt Not Showing

```bash
ls -la ~/aiteamforge/share/aiteamforge-prompt.sh
source ~/.zshrc
```

If the file is missing, run `aiteamforge upgrade`.

### Agent Panel Images Blank (imgcat not installed)

**Symptoms:**
- Agent panel in LCARS shows blank boxes where avatars/images should appear
- No error message — images simply do not render

**Diagnosis:**

```bash
# Check if imgcat is present and executable
ls -la ~/.iterm2/imgcat

# Verify it is non-empty
wc -c ~/.iterm2/imgcat
```

**Solution:**

Re-run setup or upgrade to trigger imgcat provisioning:

```bash
aiteamforge setup --upgrade
# or, for a full reinstall of shell components:
aiteamforge setup
```

**Remote host / cockpit connect case:**
If you use `<team>-connect.sh <host>` to SSH into a remote machine and run agents there, imgcat must be present on the **remote** host — not just your local laptop. The agent panel display script runs on whichever host is SSH'd into. Run `aiteamforge setup` (or upgrade) on each remote host to provision `~/.iterm2/imgcat` there.

---

### Team Window Is the Wrong Size (or Reverts After Connect)

**Symptoms:**
- Each team startup/connect resets the window to the same size, undoing a manual resize
- The agent panel is too narrow/wide, or snaps back to 30 columns a few seconds after you drag it

**Cause:** the agent-panel split sets the window geometry: main pane 195 columns, agent panel 30 columns, 60 rows by default. The agent panel has a **fixed** width: when the window is resized, the main pane takes all the extra or missing width and the panel is put back to exactly its target. A background `watch-panels` process does this within about a second of a resize, and the panel's own 30-second check is the fallback.

**Solution:** set the size you want in your shell profile (for example `~/.zshrc`), then start or connect the team again:

```bash
export ITERM2_TEAM_MAIN_COLS=195   # main pane width at split
export ITERM2_TEAM_PANEL_COLS=30   # agent panel width (also the panel's drift target)
export ITERM2_TEAM_ROWS=60         # window rows
```

- Values must be whole numbers from 10 to 1000. An invalid value prints a warning and uses the default.
- The main width only applies when a window is split; existing windows keep their current size until the next startup/connect.
- Keep the panel at about **24 columns or more**. Below that the usage bar and labels wrap.
- `python3 ~/aiteamforge/iterm2_window_manager.py --help` lists the variables and their defaults (use your install directory if it is not `~/aiteamforge`).

**Remote-desktop clients and other window resizes:**
A remote-desktop client resizes each iTerm2 window to fit the device screen, and iTerm2 scales split panes in proportion, so the panel briefly grows or shrinks with the window. `watch-panels` puts it back to its width within about a second; the main pane absorbs the difference and the window keeps the size the client gave it.

- **Each panel remembers its own width.** When a panel is created, the `ITERM2_TEAM_PANEL_COLS` value in effect is stored on that panel. The watcher and the panel's 30-second check both use the stored value, so changing the variable and restarting or reconnecting the team applies to the new panels without restarting the watcher. Panels with different widths can coexist. A panel made before this existed gets the first width either check uses stored on it, and both use that from then on. The 30-second check also takes the width `resize-pane` reports, so it stops re-checking a panel that is already right.
- To change the width of panels that already exist, run `python3 ~/aiteamforge/iterm2_window_manager.py -a reset-panels --target-cols 40` (all panels), or `-a resize-pane --target-cols 40` from inside one panel. An explicit `--target-cols` is stored too, so the new width sticks.

- `split-agent-panel` (run by every team startup/connect) starts one `watch-panels` process per machine. It logs to `/tmp/lcars-watch-panels.log` and holds `/tmp/lcars-watch-panels.lock` (mode 600, never opened through a symlink), so a second copy exits at once.
- It only touches panes made by `split-agent-panel` (or using the **Agent Panel** profile); your own split panes are left alone. To snap every 2-pane tab at once, run `python3 ~/aiteamforge/iterm2_window_manager.py -a reset-panels`.
- The panel is only pinned when the main pane keeps at least **60 columns** (or the panel's own width, if that is wider). A narrower window, such as a phone in portrait (about 45 columns), keeps iTerm2's proportional split, where the main pane gets most of the width, until the window grows again. Turning the phone to landscape pins the panel again.
- When a pin cannot work (window too narrow, or the layout will not settle), the panel's 30-second check stops retrying at that width. It tries again when the width changes, or after 10 minutes (`PANEL_PIN_RETRY_SECS`).
- After an upgrade, a running `watch-panels` notices that `iterm2_window_manager.py` changed on disk and restarts itself on the new code (after its next pass, within about 30 seconds). `/tmp/lcars-watch-panels.lock` holds its pid and the code mtime it runs.
- To turn the watcher off, set `export ITERM2_TEAM_PANEL_WATCH=0` before startup/connect and stop the running one (`pkill -f 'iterm2_window_manager.py --action watch-panels'`). The 30-second check in the panel still runs.

---


### PATH Issues

**Symptoms:** `aiteamforge` command not found after installation

```bash
echo $PATH
brew --prefix aiteamforge

# Add Homebrew to PATH (use /usr/local/bin/brew on an Intel Mac)
echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
source ~/.zprofile
which aiteamforge
```

---

## Claude Code Issues

### Claude Code Not Found

**Symptoms:** `claude: command not found`

```bash
npm install -g @anthropic-ai/claude-code
claude --version
```

If it is still not found, add the directory printed by `npm prefix -g`, plus `/bin`, to your `PATH`.

### Authentication Failed

```bash
claude auth logout
claude auth login
claude auth status
```

Do not delete `~/.claude/` to fix a login problem. It holds your settings, session history and memory.

### Agents Not Loading Persona

In a team tab, `cc` starts Claude Code with that tab's persona. **`cc` runs Claude Code with permission prompts bypassed** (`--permission-mode bypassPermissions`).

```bash
# Preview what cc would launch, without launching it
CC_DEBUG=1 cc

# List the launchers
cc-help

# Persona files for a team
ls ~/aiteamforge/<team>/personas/

# Refresh personas and settings
aiteamforge upgrade
```

### Kanban Hooks Not Firing

```bash
ls -la ~/aiteamforge/kanban-hooks/
jq .hooks ~/.claude/settings.json
aiteamforge upgrade
```

---

## Kanban Issues

A team's board is in `<team working directory>/kanban/`, for example `~/academy/kanban/academy-board.json`.

### Kanban Board Not Loading

**Diagnosis:**

```bash
curl http://localhost:<port>/api/status
jq . ~/academy/kanban/academy-board.json > /dev/null
python3 ~/aiteamforge/kanban-backup.py --status
tail -50 ~/aiteamforge/logs/lcars-server-<team>.log
```

**If the board file is damaged, restore it from backup.** The restore replaces the board with the latest backup, so keep a copy of the current file first:

```bash
cp ~/academy/kanban/academy-board.json ~/academy-board.damaged.json
python3 ~/aiteamforge/kanban-backup.py --restore academy
```

Do not write a board file by hand.

### kb- Commands Return Errors

**Symptoms:** "Kanban board not found" or similar

```bash
type kb-backlog
kb-context-show
source ~/aiteamforge/kanban-helpers.sh
```

Set the team with `kb-context-set <team>`, then try `kb-backlog list`. To create a board for a team that has none, use `kb-init-team`.

### Dual Kanban Board State

**Symptoms:**

- LCARS header shows only the organization name — no team segment
- Import dialog offers a destructive rename (e.g., "finance-personal → finance")
- LCARS server fails to start with a fatal error about template vs instance team IDs
- Server logs show: "Refusing to start — silent ID collisions are likely if both files coexist"

**What's Wrong:**

Two board files coexist for one team:
- A **legacy stub** (e.g., `~/finance/finance-board.json`)
- A **canonical profile-scoped board** (e.g., `~/finance/personal/kanban/finance-personal-board.json`)

This occurs when an older installation used a bare-template team ID (e.g., `finance`) before the installer learned to generate profile-scoped instances (e.g., `finance-personal`). The requirement is that each installed team have an **instance ID** (the full, specific team identifier) and that all runtime layers use this instance ID for board file lookup. When both files exist, different layers see different boards:

- The stub uses the template id → branding lookup falls back to defaults → LCARS header loses team info
- The canonical board uses the instance id → kanban logic works correctly
- The server refuses to start when it detects this state, rather than silently use the wrong board

**Fix:**

Run the `kb-quarantine-stub` command to move the stub aside without losing data. It refuses a stub that contains items unless you pass `--force`, so look at both files first:

```bash
kb-quarantine-stub finance-personal
```

Then restart LCARS:
```bash
aiteamforge restart lcars
```

Retry your action (import, dashboard load, etc.). The canonical board is now the sole source of truth.

**For Finance, Medical, Legal, and Freelance Teams:**

Instance IDs follow this pattern:
- **Finance:** `finance-<profile>` (e.g., `finance-personal`, `finance-business`)
- **Medical:** `medical-<specialty>` (e.g., `medical-general`, `medical-pediatric`)
- **Legal:** `legal-<case-type>` (e.g., `legal-default`)
- **Freelance:** `freelance-<client>-<project>` (e.g., `freelance-exampleco-app`)

**Verification:**

After quarantining, verify the fix:
```bash
kb-backlog list                           # items from the canonical board
curl http://localhost:<port>/api/status   # LCARS answers
```

**Advanced: Dry-Run and Inspection**

If you want to see what would be moved without actually moving it:
```bash
kb-quarantine-stub --dry-run finance-personal
```

To view the quarantine location and inspect the stub metadata:
```bash
kb-quarantine-stub --help
```

The quarantine destination is `${AITEAMFORGE_DIR}/quarantine/runtime-stub-stash/<timestamp>-<team>/`, which includes a `.meta.json` sidecar with the stub's SHA, modification time, and item count — preserving full provenance in case recovery is ever needed.


### Backup System Not Running

Backups are zip files in `~/aiteamforge-backups/kanban/<team>/`. They run every 15 minutes, and a new file is written only when the board changed, so an old newest file can be normal.

```bash
launchctl list com.aiteamforge.kanban-backup
python3 ~/aiteamforge/kanban-backup.py --status
tail -20 ~/aiteamforge-backups/kanban/backup.log
tail -20 ~/aiteamforge-backups/kanban/backup-error.log

# Back up now
python3 ~/aiteamforge/kanban-backup.py --backup

# Load the agent if it is not loaded
launchctl load ~/Library/LaunchAgents/com.aiteamforge.kanban-backup.plist
```

---

## Space Dock

Space Dock is the mandatory team for recovering and maintaining the Mac itself. `kb-spacedock` runs the existing diagnostics together.

```bash
kb-spacedock report          # diagnostics and a findings file; files no board items
kb-spacedock triage          # the same, and files problems as items on the Space Dock board
kb-spacedock verify-reboot   # read-only checks after a reboot
```

The exit code is 0 when all is well, 1 for warnings and 2 for failures or unknown results. Start the team with `~/aiteamforge/spacedock-startup.sh`.

---

## Fleet Monitor Issues

Fleet Monitor listens on port 3000 by default. Setup, access keys, logs and network diagnosis are in the [Multi-Machine Setup Guide](MULTI_MACHINE.md#troubleshooting-network-issues).

### Can't Connect to Server

```bash
# On the server
curl http://localhost:3000/api/health

# From the client
nc -zv <server-host> 3000
```

### Dashboard Shows Stale Data

On the Mac that is missing or out of date:

```bash
launchctl list com.aiteamforge.fleet-reporter
tail -20 ~/aiteamforge/logs/fleet-reporter.log
tail -20 ~/aiteamforge/logs/fleet-reporter.error.log

# Run the reporter now
launchctl kickstart -k gui/$(id -u)/com.aiteamforge.fleet-reporter
```

On the server, check `~/aiteamforge/logs/fleet-monitor.log` (or `/tmp/fleet-monitor.log` if you started it with `aiteamforge start fleet`).

---

## Upgrade Issues

```bash
aiteamforge doctor --verbose
aiteamforge upgrade --dry-run
aiteamforge upgrade
```

`aiteamforge upgrade` upgrades the framework and refreshes `~/aiteamforge`. Run `kb-reload` in shells that were already open. There is no command to roll back to an earlier version.

---

## Reinstalling Without Losing Data

Try `brew reinstall aiteamforge` followed by `aiteamforge upgrade` first. Neither removes boards or configuration.

### What uninstall deletes

`aiteamforge uninstall` stops the LCARS and Fleet Monitor processes, removes its LaunchAgents and the `~/.zshrc` block, and deletes these from `~/aiteamforge/`: `lcars-ui`, `fleet-monitor` (including the dashboard's data), `scripts`, `config`, `docs`, `skills`, `claude`, `.claude`, `templates`, `share/aliases`, the helper scripts, and the startup and shutdown scripts.

It leaves the `host-ready`, `fleet-monitor`, `tailscale-funnel`, `knowledge-sync` and `cr-confluence-poller.<team>` LaunchAgents in place. Unload and delete any of those you have from `~/Library/LaunchAgents/`. For Funnel, see [Tailscale Funnel](MULTI_MACHINE.md#tailscale-funnel-check-it-after-setup).

| Command | Boards in `~/aiteamforge` (`kanban`, `kanban-backups`) and `secrets.env` |
|---------|------------------------------------------|
| `aiteamforge uninstall` | Asks about boards and about `secrets.env`; the default is to keep both |
| `aiteamforge uninstall --keep-data` | Keeps `kanban` and `kanban-backups`, **deletes `secrets.env` without asking**, although its help says it is preserved |
| `aiteamforge uninstall --yes` | **Deletes `kanban`, `kanban-backups` and `secrets.env` without asking** |
| `aiteamforge uninstall --purge` | **Deletes `kanban`, `kanban-backups` and `secrets.env` without asking** (after the initial confirmation) |
| `aiteamforge setup --uninstall` | A different command. If you answer `yes` to removing the working directory, it **deletes all of `~/aiteamforge`, including `secrets.env` and any boards in it** |

Boards in team working directories (such as `~/academy/kanban`), `~/.aiteamforge/` and `~/aiteamforge-backups/` are not touched. `brew uninstall aiteamforge` removes only the framework.

### Back up first

Archive the install directory, the runtime configuration, and each team's `kanban` directory. Add one path per team you have:

```bash
tar -czf ~/aiteamforge-backup-$(date +%Y%m%d).tar.gz -C ~ .aiteamforge aiteamforge academy/kanban
tar -tzf ~/aiteamforge-backup-*.tar.gz | grep -E "board\.json|secrets"
```

The archive contains secrets, so keep it private. Also copy `~/.config/aiteamforge/` if you use the change-request workflow.

### Reinstall

```bash
aiteamforge uninstall        # answer y to keeping board data and secrets
brew uninstall aiteamforge
brew install aiteamforge
aiteamforge setup
```

You do not need to delete `~/aiteamforge` or `~/.aiteamforge` to reinstall.

---

## Reporting Bugs

### What to Include

```bash
sw_vers
brew --version
aiteamforge version
aiteamforge doctor --verbose > ~/diagnostic-report.txt
```

Add the relevant log (`~/aiteamforge/logs/lcars-server-<team>.log`, `~/aiteamforge/logs/fleet-reporter.log`), the steps to reproduce, and what you expected. Logs and reports can contain machine names, paths and addresses: review them before you post.

### Where to Report

<https://github.com/DoubleNode/homebrew-aiteamforge/issues>

---

## Getting More Help

```bash
aiteamforge help
aiteamforge doctor --help
aiteamforge setup --help
```

- [Quick Start](QUICK_START.md)
- [Installation Guide](INSTALLATION.md)
- [User Guide](USER_GUIDE.md)
- [Architecture](ARCHITECTURE.md)
