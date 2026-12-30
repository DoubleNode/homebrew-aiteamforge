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
- [Fleet Monitor Issues](#fleet-monitor-issues)
- [Migration Issues](#migration-issues)
- [Reporting Bugs](#reporting-bugs)

---

## Using aiteamforge doctor

The `aiteamforge doctor` command is your first tool for diagnosing issues.

### Basic Usage

```bash
# Standard health check
aiteamforge doctor

# Verbose diagnostics
aiteamforge doctor --verbose

# Check specific component
aiteamforge doctor --check dependencies
aiteamforge doctor --check services
aiteamforge doctor --check config
aiteamforge doctor --check permissions
```

### Interpreting Results

- **✓ (Green)** - Check passed, no action needed
- **⚠ (Yellow)** - Warning, non-critical issue
- **✗ (Red)** - Failed, requires attention

### Example Output

```
DEPENDENCIES
────────────────────────────────────────────────────────────────
  ✓ python3         3.11.6
  ✓ node            20.10.0
  ✓ jq              1.7.1
  ✓ gh              2.40.1
  ✓ git             2.43.0
  ✗ claude          not found

SERVICES
────────────────────────────────────────────────────────────────
  ✓ LCARS server running (port 8082)
  ✗ Fleet Monitor not running
```

---

## Installation Issues

### Issue: Homebrew Not Found

**Symptoms:**
```
brew: command not found
```

**Solution:**

1. **Install Homebrew:**
   ```bash
   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
   ```

2. **Add to PATH:**
   ```bash
   # For Apple Silicon
   echo 'eval "$(/opt/homebrew/bin/brew shellenv)"' >> ~/.zprofile
   source ~/.zprofile

   # For Intel
   echo 'eval "$(/usr/local/bin/brew shellenv)"' >> ~/.zprofile
   source ~/.zprofile
   ```

3. **Verify:**
   ```bash
   brew --version
   ```

### Issue: Python Version Too Old

**Symptoms:**
```
Python 3.8+ required, found 3.7.x
```

**Solution:**

```bash
# Update Python via Homebrew
brew upgrade python@3

# Verify version
python3 --version

# If still old, unlink and relink
brew unlink python@3
brew link python@3
```

### Issue: Permission Denied During Installation

**Symptoms:**
```
Error: Permission denied @ apply2files
```

**Solution:**

```bash
# Fix Homebrew permissions
sudo chown -R $(whoami) $(brew --prefix)/*

# Or fix specific directory
sudo chown -R $(whoami) /opt/homebrew/
```

### Issue: Setup Wizard Crashes

**Symptoms:**
- Wizard exits immediately
- Error: "AITEAMFORGE_HOME not set"

**Solution:**

1. **Verify aiteamforge is installed:**
   ```bash
   which aiteamforge
   ls -la $(brew --prefix)/opt/aiteamforge/
   ```

2. **Reinstall if needed:**
   ```bash
   brew reinstall aiteamforge
   ```

3. **Run with explicit path:**
   ```bash
   $(brew --prefix)/opt/aiteamforge/libexec/bin/aiteamforge-setup.sh
   ```

### Issue: Dependency Installation Fails

**Symptoms:**
```
Error: Failed to install <package>
```

**Solution:**

1. **Update Homebrew:**
   ```bash
   brew update
   ```

2. **Install dependencies manually:**
   ```bash
   brew install python@3 node jq gh git
   ```

3. **Check for conflicts:**
   ```bash
   brew doctor
   ```

4. **Retry setup:**
   ```bash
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

## Service Issues

### LCARS Server Won't Start

**Symptoms:**
- `curl http://localhost:8082/health` returns connection refused
- Error: "Port 8082 already in use"

**Diagnosis:**

```bash
# Check if port is in use
lsof -i :8082

# Check for python processes
ps aux | grep "server.py"
```

**Solutions:**

**If port is in use by another process:**
```bash
# Kill the process
kill -9 <PID>

# Or use different port
# Edit ~/aiteamforge/config.json
# Change lcars_port to 8083
# Restart LCARS
aiteamforge restart lcars
```

**If no process using port:**
```bash
# Start manually to see errors
cd ~/aiteamforge/lcars-ui
python3 server.py

# Check for missing dependencies
pip3 install -r requirements.txt  # if requirements.txt exists
```

**If python version mismatch:**
```bash
# Use system python3
which python3
/opt/homebrew/bin/python3 ~/aiteamforge/lcars-ui/server.py
```

### LCARS Server Running But Not Accessible

**Symptoms:**
- `lsof -i :8082` shows server running
- Browser shows "Connection refused" or "Can't connect"

**Diagnosis:**

```bash
# Check server binding
netstat -an | grep 8082

# Check server logs
tail -f ~/aiteamforge/logs/lcars.log
```

**Solutions:**

Since XACA-0161/XACA-0397, LCARS chooses which interfaces to bind at
startup based on `LCARS_BIND_MODE` (default: loopback + Tailscale IPv4 if
detected) — it no longer hardcodes `server_address` in the source, and
hand-editing `server.py` to force `0.0.0.0` is exactly the exposure this
control exists to prevent. See
[LCARS-NETWORK-BINDING.md](LCARS-NETWORK-BINDING.md) for the full mode
reference. Quick fixes:

```bash
# See which addresses the server actually bound to
grep '\[LCARS\]\[bind\]' ~/aiteamforge/logs/lcars.log

# If you need cross-machine (tailnet) access and the posture line shows
# loopback-only, either check Tailscale connectivity or pin the address
# explicitly, then restart:
export LCARS_TAILSCALE_IP=100.x.y.z   # from `tailscale ip -4` on this machine
aiteamforge restart lcars

# Try localhost explicitly — loopback is ALWAYS bound in every mode except
# `all`, so this should work even when tailnet access does not:
curl http://127.0.0.1:8082/health
```

### Fleet Monitor Won't Start

**Symptoms:**
- Fleet Monitor fails to start
- Error: "EADDRINUSE: address already in use"

**Diagnosis:**

```bash
# Check if port 3000 is in use
lsof -i :3000

# Check Fleet Monitor logs
tail -f ~/aiteamforge/logs/fleet-monitor.log
```

**Solutions:**

**If port in use:**
```bash
# Kill the process
kill -9 <PID>

# Or change port in config
# Edit ~/aiteamforge/fleet-monitor/config.json
# Change "port" to 3001
```

**If Node.js errors:**
```bash
# Reinstall dependencies
cd ~/aiteamforge/fleet-monitor/server
rm -rf node_modules package-lock.json
npm install

# Start manually to see errors
node server.js
```

### LaunchAgents Not Running

**Symptoms:**
- Kanban backups not happening
- LCARS health checks not running

**Diagnosis:**

```bash
# List aiteamforge LaunchAgents
launchctl list | grep aiteamforge

# Check specific agent
launchctl list com.devteam.kanban-backup
```

**Solutions:**

```bash
# Load LaunchAgent
launchctl load ~/Library/LaunchAgents/com.devteam.kanban-backup.plist

# Unload and reload
launchctl unload ~/Library/LaunchAgents/com.devteam.kanban-backup.plist
launchctl load ~/Library/LaunchAgents/com.devteam.kanban-backup.plist

# Check logs
cat ~/aiteamforge/logs/kanban-backup.log

# Verify plist syntax
plutil -lint ~/Library/LaunchAgents/com.devteam.kanban-backup.plist
```

---

## Shell Integration Issues

### Aliases Not Loading

**Symptoms:**
- `kb-list`, `wt-list`, etc. commands not found
- Shell helpers not available

**Diagnosis:**

```bash
# Check if shell-env.sh exists
ls -la ~/aiteamforge/shell-env.sh

# Check if sourced in .zshrc
grep "aiteamforge" ~/.zshrc
```

**Solutions:**

```bash
# Manually source shell environment
source ~/aiteamforge/shell-env.sh

# Add to .zshrc if missing
echo 'source ~/aiteamforge/shell-env.sh' >> ~/.zshrc

# Reload shell
source ~/.zshrc

# Verify aliases loaded
alias | grep "^kb-"
```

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

**Symptoms:**
- Terminal prompt doesn't show aiteamforge info
- Custom prompt disappeared

**Diagnosis:**

```bash
# Check prompt configuration
echo $PS1
echo $PROMPT

# Check if prompt script exists
ls -la ~/aiteamforge/scripts/prompt.sh
```

**Solutions:**

```bash
# Reload shell environment
source ~/.zshrc

# If prompt script missing, regenerate
aiteamforge setup --upgrade

# Manually set prompt
export PROMPT="%F{blue}[aiteamforge]%f %~ %# "
```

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
If you use cockpit connect (XACA-0607) to SSH into a remote machine and run agents there, imgcat must be present on the **remote** host — not just your local laptop. The agent panel display script runs on whichever host is SSH'd into. Run `aiteamforge setup` (or upgrade) on each remote host to provision `~/.iterm2/imgcat` there.

---

### Team Window Is the Wrong Size (or Reverts After Connect)

**Symptoms:**
- Each team startup/connect resets the window to the same size, undoing a manual resize
- The agent panel is too narrow/wide, or snaps back to 30 columns a few seconds after you drag it

**Cause:** the agent-panel split sets the window geometry: main pane 195 columns, agent panel 30 columns, 60 rows by default. The agent panel has a **fixed** width (XACA-1988): when the window is resized, the main pane takes all the extra or missing width and the panel is put back to exactly its target. A background `watch-panels` process does this within about a second of a resize, and the panel's own 30-second check is the fallback.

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

**Remote clients (Yosei on iPad/iPhone) and other window resizes:**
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

**Symptoms:**
- `aiteamforge` command not found after installation
- Other installed tools not found

**Diagnosis:**

```bash
# Check PATH
echo $PATH

# Find where aiteamforge is installed
brew --prefix aiteamforge
```

**Solutions:**

```bash
# Add Homebrew bin to PATH
export PATH="$(brew --prefix)/bin:$PATH"

# Make permanent
echo 'export PATH="$(brew --prefix)/bin:$PATH"' >> ~/.zshrc
source ~/.zshrc

# Verify
which aiteamforge
```

---

## Claude Code Issues

### Claude Code Not Found

**Symptoms:**
```
claude: command not found
```

**Solution:**

```bash
# Install Claude Code
npm install -g @anthropic-ai/claude-code

# Verify installation
claude --version

# If still not found, check PATH
echo $PATH | grep npm

# Add npm global bin to PATH
export PATH="$HOME/.npm-global/bin:$PATH"
```

### Authentication Failed

**Symptoms:**
- Claude Code prompts for login on every use
- Error: "Authentication required"

**Solution:**

```bash
# Re-authenticate
claude auth logout
claude auth login

# Verify authentication
claude auth status

# If issues persist, clear cache
rm -rf ~/.claude/
claude auth login
```

### Agents Not Loading Persona

**Symptoms:**
- Agent doesn't follow team-specific guidelines
- Agent asks about context repeatedly

**Diagnosis:**

```bash
# Check agent configuration
ls -la ~/aiteamforge/claude/agents/

# Verify settings.json
cat ~/aiteamforge/claude/settings.json | jq .
```

**Solutions:**

```bash
# Regenerate agent configs
aiteamforge setup --upgrade

# Manually verify agent path
ios-picard --debug

# Check persona files exist
ls ~/aiteamforge/claude/agents/iOS\ Development/picard/
```

### Kanban Hooks Not Firing

**Symptoms:**
- Agent work not tracked in kanban
- Session start/stop not recorded

**Diagnosis:**

```bash
# Check hook files exist
ls -la ~/aiteamforge/kanban-hooks/

# Check settings.json for hook paths
cat ~/aiteamforge/claude/settings.json | jq .hooks

# Test hook manually
python3 ~/aiteamforge/kanban-hooks/kanban-session-start.py
```

**Solutions:**

```bash
# Fix hook permissions
chmod +x ~/aiteamforge/kanban-hooks/*.py

# Verify Python can execute hooks
python3 ~/aiteamforge/kanban-hooks/kanban-session-start.py --test

# Check hook logs
cat ~/aiteamforge/logs/start-hook-debug.log

# Regenerate settings.json
aiteamforge setup --upgrade
```

---

## Kanban Issues

### Kanban Board Not Loading

**Symptoms:**
- LCARS shows "Loading..." forever
- Browser console shows errors

**Diagnosis:**

```bash
# Check LCARS server
curl http://localhost:8082/api/boards

# Check board file exists
ls -la ~/aiteamforge/kanban/ios-board.json

# Validate JSON syntax
jq . ~/aiteamforge/kanban/ios-board.json
```

**Solutions:**

**If JSON syntax error:**
```bash
# Restore from backup
cp ~/aiteamforge/kanban-backups/ios-board-*.json \
   ~/aiteamforge/kanban/ios-board.json

# Or create new board
cat > ~/aiteamforge/kanban/ios-board.json <<'EOF'
{
  "version": "1.0.0",
  "team": "ios",
  "items": [],
  "columns": ["backlog", "in_progress", "in_review", "testing", "done"]
}
EOF
```

**If LCARS server error:**
```bash
# Restart LCARS
aiteamforge restart lcars

# Check logs
tail -f ~/aiteamforge/logs/lcars.log
```

### kb- Commands Not Working

**Symptoms:**
- `kb-list`, `kb-add` return errors
- Error: "Kanban board not found"

**Diagnosis:**

```bash
# Check if kanban-helpers.sh is loaded
type kb-list

# Check if board files exist
ls ~/aiteamforge/kanban/

# Test command manually
bash -c "source ~/aiteamforge/scripts/kanban-helpers.sh && kb-list"
```

**Solutions:**

```bash
# Reload shell environment
source ~/aiteamforge/scripts/kanban-helpers.sh

# Create missing board file
kb-init ios

# Fix permissions
chmod 644 ~/aiteamforge/kanban/*.json

# Regenerate helpers
aiteamforge setup --upgrade
```

### Dual Kanban Board State

**Symptoms:**

- LCARS header shows only the organization name (e.g., "DOUBLENODE") — no team segment
- Import dialog offers a destructive rename (e.g., "finance-personal → finance")
- LCARS server fails to start with a fatal error about template vs instance team IDs
- Server logs show: "Refusing to start — silent ID collisions are likely if both files coexist"

**What's Wrong:**

Two board files coexist for one team:
- A **legacy stub** (e.g., `~/finance/finance-board.json`)
- A **canonical profile-scoped board** (e.g., `~/finance/personal/kanban/finance-personal-board.json`)

This occurs when an older installation used a bare-template team ID (e.g., `finance`) before the installer learned to generate profile-scoped instances (e.g., `finance-personal`). The architectural contract (see [team-id-contract.md](../architecture/team-id-contract.md)) requires that each installed team have an **instance ID** (the full, specific team identifier) and that all runtime layers use this instance ID for board file lookup. When both files exist, different layers see different boards:

- The stub uses the template id → branding lookup falls back to defaults → LCARS header loses team info
- The canonical board uses the instance id → kanban logic works correctly
- The server refuses to start when it detects this state, rather than silently use the wrong board

**Fix:**

Run the `kb-quarantine-stub` command to move the stub aside without losing data:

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
- **Legal:** `legal-<case-type>` (e.g., `legal-coparenting`)
- **Freelance:** `freelance-<client>-<project>` (e.g., `freelance-acme-app`)

**Verification:**

After quarantining, verify the fix:
```bash
kb-list  # Should use canonical board with full team name in header
curl http://localhost:8082/health  # LCARS should start cleanly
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

**Prevention:**

The XACA-0460 fix added pre-flight checks at LCARS startup and Import time, so this state will be caught loudly going forward rather than silently producing corrupted behavior. If you see this error, it indicates a legacy installation that predates the multi-instance team ID contract. Quarantine resolves it completely; the condition will not recur on fresh installations.

### Backup System Not Running

**Symptoms:**
- No files in `~/aiteamforge/kanban-backups/`
- Backups older than today

**Diagnosis:**

```bash
# Check LaunchAgent status
launchctl list com.devteam.kanban-backup

# Check backup script
ls -la ~/aiteamforge/scripts/kanban-backup.py

# Test backup manually
python3 ~/aiteamforge/scripts/kanban-backup.py
```

**Solutions:**

```bash
# Load LaunchAgent
launchctl load ~/Library/LaunchAgents/com.devteam.kanban-backup.plist

# Check LaunchAgent plist
cat ~/Library/LaunchAgents/com.devteam.kanban-backup.plist

# Verify schedule
launchctl list com.devteam.kanban-backup | grep StartCalendarInterval

# Check logs
cat ~/aiteamforge/logs/kanban-backup.log
```

### Board Conflicts After Sync

**Symptoms:**
- Kanban items duplicated
- Changes on one machine don't appear on others
- Sync errors in logs

**Diagnosis:**

```bash
# Check sync status
kb-sync status

# View sync log
tail -f ~/aiteamforge/logs/kanban-sync.log

# Check Fleet Monitor connection
curl http://server:3000/api/machines
```

**Solutions:**

```bash
# Pull latest from server (overwrites local)
kb-sync pull --force

# Or push local to server (overwrites server)
kb-sync push --force

# Resolve conflicts manually
kb-sync conflicts
# Follow prompts to choose versions
```

---

## Fleet Monitor Issues

### Can't Connect to Server

**Symptoms:**
- Client shows "Connection refused"
- Dashboard not accessible

**Diagnosis:**

```bash
# Test connection from client
ping macbook-pro-office

# Test Fleet Monitor port
nc -zv macbook-pro-office 3000

# Check Tailscale status
tailscale status
```

**Solutions:**

See [Multi-Machine Setup - Troubleshooting Network Issues](MULTI_MACHINE.md#troubleshooting-network-issues) for detailed network troubleshooting.

Quick fixes:
```bash
# Verify server is running
# On server:
curl http://localhost:3000/api/health

# Verify firewall allows connections
# System Settings → Network → Firewall

# Use IP address instead of hostname
# Edit client config.json, use: "http://100.64.0.1:3000"
```

### Dashboard Shows Stale Data

**Symptoms:**
- Machine status not updating
- Last seen timestamp old

**Diagnosis:**

```bash
# Check client heartbeat
# On client:
tail -f ~/aiteamforge/logs/fleet-monitor-client.log

# Check server receives heartbeats
# On server:
tail -f ~/aiteamforge/logs/fleet-monitor.log | grep heartbeat
```

**Solutions:**

```bash
# Restart client
# On client:
aiteamforge restart fleet-monitor

# Force heartbeat
# On client:
curl -X POST http://server:3000/api/heartbeat \
  -H "Content-Type: application/json" \
  -d '{"machine":"macbook-air-home"}'
```

---

## Migration Issues

### Migrating from Manual Installation

**Symptoms:**
- Have existing `~/aiteamforge/` with custom configs
- Want to switch to Homebrew version

**Solution:**

```bash
# 1. Backup existing installation
mv ~/aiteamforge ~/aiteamforge-backup-$(date +%Y%m%d)

# 2. Install via Homebrew
brew tap your-org/aiteamforge
brew install aiteamforge
aiteamforge setup

# 3. Migrate kanban boards
cp ~/aiteamforge-backup-*/kanban/*.json ~/aiteamforge/kanban/

# 4. Migrate customizations (review files first)
# Don't blindly copy - review and merge as needed
```

### Upgrade Broke My Installation

**Symptoms:**
- After `brew upgrade aiteamforge`, things stopped working
- Commands return errors

**Solution:**

```bash
# 1. Check what broke
aiteamforge doctor --verbose

# 2. Try repair
aiteamforge setup --upgrade

# 3. If still broken, rollback
brew switch aiteamforge <previous-version>

# 4. Restore from backup (if you made one)
cp ~/aiteamforge-backup.tar.gz ~
tar -xzf ~/aiteamforge-backup.tar.gz

# 5. Report bug (see Reporting Bugs section)
```

---

## Reporting Bugs

### Before Reporting

1. **Run diagnostics:**
   ```bash
   aiteamforge doctor --verbose > ~/diagnostic-report.txt
   ```

2. **Check logs:**
   ```bash
   ls ~/aiteamforge/logs/
   cat ~/aiteamforge/logs/*.log
   ```

3. **Try upgrading:**
   ```bash
   brew upgrade aiteamforge
   aiteamforge setup --upgrade
   ```

### What to Include

- **System info:**
  ```bash
  sw_vers
  uname -a
  brew --version
  ```

- **AITeamForge version:**
  ```bash
  aiteamforge --version
  brew info aiteamforge
  ```

- **Diagnostic report:**
  ```bash
  aiteamforge doctor --verbose
  ```

- **Relevant logs:**
  ```bash
  cat ~/aiteamforge/logs/lcars.log
  cat ~/aiteamforge/logs/fleet-monitor.log
  ```

- **Steps to reproduce**

- **Expected vs actual behavior**

### Where to Report

- **GitHub Issues:** Open an issue in your organization's aiteamforge tap repository
- **Include:** Diagnostic report, logs, steps to reproduce

---

## Emergency Recovery

### Nuclear Option: Complete Reinstall

If nothing else works:

```bash
# 1. Backup critical data
tar -czf ~/aiteamforge-backup.tar.gz \
  ~/aiteamforge/kanban/ \
  ~/aiteamforge/config.json

# 2. Completely remove aiteamforge
aiteamforge uninstall
brew uninstall aiteamforge
brew untap your-org/aiteamforge
rm -rf ~/aiteamforge
rm -rf ~/.aiteamforge

# 3. Clean reinstall
brew tap your-org/aiteamforge
brew install aiteamforge
aiteamforge setup

# 4. Restore data
tar -xzf ~/aiteamforge-backup.tar.gz -C ~/
```

---

## Getting More Help

### Built-in Help

```bash
aiteamforge help
aiteamforge doctor --help
aiteamforge setup --help
```

### Documentation

- [Quick Start](QUICK_START.md)
- [Installation Guide](INSTALLATION.md)
- [User Guide](USER_GUIDE.md)
- [Architecture](ARCHITECTURE.md)

### Community Support

- GitHub Discussions
- GitHub Issues (for bugs)

---

**Remember:** Most issues can be diagnosed with `aiteamforge doctor --verbose`. Start there!
