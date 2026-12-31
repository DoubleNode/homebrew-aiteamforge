# AITeamForge Setup Wizard

`aiteamforge setup` configures AITeamForge after `brew install aiteamforge`. The command `aiteamforge-setup` runs the same wizard.

---

## Usage

```bash
aiteamforge setup [options]
```

| Option | Effect |
|--------|--------|
| `--install-dir DIR` | Install into `DIR` instead of `~/aiteamforge` |
| `--upgrade` | Refresh an existing installation, keeping its teams and settings |
| `--uninstall` | Removes two LaunchAgents and the `~/.zshrc` block, then asks whether to remove the working directory. **Answering `yes` deletes all of `~/aiteamforge`, including `secrets.env` and any boards in it, with no option to keep them.** Use [`aiteamforge uninstall`](INSTALLATION.md#uninstalling) instead |
| `--non-interactive` | Ask no wizard questions and use defaults |
| `--dry-run` | Show the choices and summary, then stop without installing |
| `--refresh-profiles` | Refresh the AITeamForge settings in the iTerm2 profile, keeping your colors, fonts and layout |
| `--cockpit-only` | Install only what is needed to connect to another machine (`--connect-only` is an alias); see [Cockpit Install](INSTALLATION.md#cockpit-install-remote-connect-only) |
| `-h`, `--help` | Show help |

---

## Answering Prompts

**At `(yes/no)` prompts, type the full word `yes`, or press Enter where the prompt shows `[yes]`.** `y` is not accepted. Typing `y` declines the default location, stops setup at the dependency and final confirmation steps, and skips a feature without saying so.

The exception is the Change Request prompt, which shows `[y/N]` and accepts `y`.

---

## What the Wizard Asks

### 1. Dependency check

It checks Python 3, Node.js, jq, GitHub CLI, Git, tmux, iTerm2, Fira Code Nerd Font and Claude Code.

- A missing Fira Code Nerd Font is installed without asking.
- If iTerm2 is installed but its Python API is off, it asks to enable it (default yes).
- If other tools are missing, it asks `Install missing dependencies now? (yes/no)`. Anything but `yes` stops setup.

### 2. Installation location

`Use default location? (yes/no)`. Only `yes` accepts `~/aiteamforge`; any other answer, including Enter, asks you for a directory.

### 3. Existing installation

If one is found:

```
[U] Upgrade     - refresh components, keep teams/config
[P] Preserve    - exit, change nothing
[R] Reconfigure - re-run the full wizard
```

The default is Upgrade. Choose Reconfigure to add teams or change features.

### 4. Machine name

Defaults to the Mac's host name. Fleet Monitor uses it to identify this machine.

### 5. Teams

A numbered list of the available teams. Type numbers separated by spaces (for example `1 3`), `all`, or `none`. The Space Dock team is mandatory: it is always added and is not listed.

Project-based teams then ask for more:

- **Freelance:** a client id and a project id
- **Finance, legal, medical:** a project id

See [Team Reference](TEAM_REFERENCE.md).

### 6. Features

| Prompt | Default |
|--------|---------|
| Shell environment | yes |
| Claude Code configuration | yes |
| LCARS Kanban | yes |
| Fleet Monitor: `1` Skip, `2` New Server, `3` Connect to an existing server | `1` |

Choosing `3` asks for the server URL.

### 7. Change Request workflow

Asked once for each selected team, default no. See [below](#change-request-cr-workflow-setup).

### 8. Summary and confirmation

`Proceed with installation? (yes/no)`. Only `yes` continues. With `--dry-run`, the wizard stops after this point.

### 9. During and after installation

- If `~/.aiteamforge/organization.yaml` does not exist, team installation asks for your organization's slug, name, short name and domain. Pressing Enter saves placeholders such as "Example Organization" in that file.
- If Tailscale is not set up, the wizard asks about it. It is optional.
- It ends with a validation check and the command to start a team.

Then reload your shell (`source ~/.zshrc`) and run `aiteamforge doctor`.

---

## Non-Interactive Mode

```bash
AITEAMFORGE_TEAMS="1 2" aiteamforge setup --non-interactive
```

`AITEAMFORGE_TEAMS` takes the numbers from the wizard's team list, not team ids. Without it, all teams are installed. Missing dependencies are not installed, and the Change Request workflow is not asked about. See [Non-interactive installation](INSTALLATION.md#non-interactive-installation).

---

## Change Request (CR) Workflow Setup

The CR workflow connects AITeamForge to your Atlassian Confluence so that change requests can be created and polled per team. It is optional and enabled team by team.

### Wizard Prompts

After feature selection, and only if you chose LCARS Kanban, the wizard asks for each selected team:

```
Enable Change Request workflow for team '<team>'? [y/N]
```

The default is **No**. If at least one team answers yes, it asks once for credentials shared by those teams:

```
Atlassian API credentials (shared across CR-enabled teams)
  Create an API token: https://id.atlassian.com/manage-profile/security/api-tokens
  Atlassian account email: you@example.com
  Atlassian API token (hidden):
  Confluence site [<built-in default>]: your-site.atlassian.net
  Confluence space key [<built-in default>]: SPACE
```

**Type your own site and space key.** Pressing Enter accepts built-in defaults that will not match your Atlassian account.

If the email or token is left blank, no credentials are written. Run `aiteamforge upgrade` interactively to finish.

The CR prompts are skipped in non-interactive, upgrade and cockpit modes.

### Configuration Files

Both files are in `~/.config/aiteamforge/`.

`cr-config.json` records which teams have CR enabled and decides which teams get a poller. It contains no secrets.

```json
{
  "version": 1,
  "prompted": true,
  "teams": {
    "academy": true,
    "command": false
  }
}
```

`prompted` stops later setup runs from asking again.

`confluence-credentials.json` holds the credentials, in plain text, with mode 600. Only enabled teams have an entry.

```json
{
  "teams": {
    "academy": {
      "site": "your-site.atlassian.net",
      "email": "you@example.com",
      "api_token": "your-atlassian-api-token",
      "space_key": "SPACE"
    }
  },
  "default": "academy"
}
```

A later run that adds a team keeps the existing entries.

### LaunchAgent Behavior

Each enabled team with credentials gets its own poller, `~/Library/LaunchAgents/com.aiteamforge.cr-confluence-poller.<team>.plist`. Pollers for teams that are not enabled are unloaded and removed on install and upgrade.

### Existing Installations

For an installation that has not yet recorded a CR choice, `aiteamforge upgrade` does this:

| Situation | What happens |
|---|---|
| `confluence-credentials.json` already has teams | Those teams are treated as enabled and `cr-config.json` is written without prompting |
| No credentials file, interactive terminal | You are asked per team, then for credentials if any team opts in |
| No credentials file, unattended run | Nothing changes, so a later interactive run can ask |

To enable or change the workflow later, run `aiteamforge upgrade` in a terminal. There are no separate enable or disable commands.

---

## What Setup Writes

| Location | Contents |
|----------|----------|
| `~/aiteamforge/` | Scripts, LCARS web files, documentation, team folders |
| `~/aiteamforge/.aiteamforge-config` | Your machine name, teams, features and paths |
| `~/aiteamforge/.install-profile` | `full` or `cockpit` |
| `~/.aiteamforge/` | Team registry and organization settings |
| `~/.claude/settings.json` | Claude Code settings |
| `~/.zshrc` | A block starting `# >>> aiteamforge initialize >>>` |
| `~/Library/LaunchAgents/com.aiteamforge.*` | Background jobs |

---

## If Something Fails

If an installer reports errors, the wizard continues with the rest. Fix the cause, run `aiteamforge setup` again and choose Upgrade or Reconfigure, then run `aiteamforge doctor`. See [Troubleshooting](TROUBLESHOOTING.md).
