# Adding a New Team

There are two different tasks:

- **[Create a board for your own team](#create-a-board-for-your-own-team)** on an installed Mac.
- **[Add a team to the framework](#add-a-team-to-the-framework)** so that `aiteamforge setup` offers it. This changes AITeamForge itself.

---

## Create a board for your own team

`kb-init-team` is installed in `~/aiteamforge/scripts/`, which the shell environment puts on your PATH. Preview first:

```bash
kb-init-team --team-id qa --kanban-dir "$HOME/qa/kanban" --dry-run
```

Then run it without `--dry-run`. Run `kb-init-team` with no options to be asked for the team id and kanban directory.

On a Homebrew installation it creates the board file (`qa-board.json`) and the folders around it. It **does not**:

- register the team or give it an LCARS port,
- create startup, shutdown or connect scripts,
- add personas or terminals to `cc`.

The installation has no command that registers a brand-new team. If you need a complete team with its own terminals, add it to the framework as described below.

| Option | Meaning |
|--------|---------|
| `--team-id <id>` | Lowercase letters, digits and dashes (required) |
| `--kanban-dir <path>` | Absolute path for the board (required) |
| `--team-code <CODE>` | Three letters or digits, used in item ids |
| `--team-name <name>` | Display name |
| `--working-dir <path>` | Project directory; defaults to the parent of the kanban directory |
| `--series <CODE>` | Theme pack for the crew |
| `--lcars-port <port>` | Checked for validity; no port is registered on a Homebrew installation |
| `--non-interactive` | Fail instead of asking |
| `--dry-run` | Print the changes without making them |
| `--check-only` | Report whether the team is set up |
| `--help` | Full option list |

The ids `ios`, `android`, `firebase` and `mainevent` (and `mainevent-*`) are reserved and are refused.

---

## Add a team to the framework

Work in a clone of [the AITeamForge repository](https://github.com/DoubleNode/homebrew-aiteamforge) and submit the change as a pull request. Editing the copy that Homebrew installed does not last: the next upgrade replaces it.

### 1. Create `share/teams/<team-id>.conf`

Copy an existing file and change it. The main settings:

```bash
TEAM_ID="qa"
TEAM_NAME="Quality Assurance"
TEAM_DESCRIPTION="End-to-end testing"
TEAM_CATEGORY="platform"
TEAM_COLOR="#FF00FF"
TEAM_LCARS_PORT_BASE="8440"
TEAM_LCARS_PORT_RANGE="10"
TEAM_LCARS_PORT="8440"            # deprecated, but still read; use the base
TEAM_TMUX_SOCKET="qa"

TEAM_WORKING_DIR="$HOME/qa"
TEAM_HAS_PROJECTS="false"         # true if each project has its own board

TEAM_REPOS=()
TEAM_BREW_DEPS=()                 # installed with brew when the team is installed
TEAM_BREW_CASK_DEPS=()

# Terminal roles, one terminal per entry
TEAM_AGENTS=(
    "lead"
    "automation"
)

# Optional: tmux window names, terminal routing
AGENT_WINDOWS_lead="lead-cmd planning review notes"
AGENT_COORDINATOR="lead"          # never receives routed work
AGENT_ROLES_automation="test,code"  # any of code, test, docs, ui

TEAM_STARTUP_SCRIPT="qa-startup.sh"
TEAM_SHUTDOWN_SCRIPT="qa-shutdown.sh"

TEAM_THEME="Quality"
TEAM_SHIP="Test Lab"
```

`AGENT_TERMINAL_<persona>="<role>"` lines map each persona's `name:` to a terminal role. See `share/teams/academy.conf` and `share/teams/README.md`.

### 2. Pick a port band

Bands must not overlap. Shipped teams use:

| Team | Ports |
|------|-------|
| dns | 8180-8189 |
| academy | 8200-8209 |
| command | 8230-8239 |
| legal | 8320-8329 |
| medical | 8340-8349 |
| finance | 8360-8369 |
| spacedock | 8380-8389 |
| freelance | 8500-8599 |
| richmond | 8620-8629 |

Ports 8240-8249, 8260-8269, 8280-8289 and 8400-8419 are reserved for retired teams.

### 3. Add personas and prompts

Add the team's persona files under `share/personas/<team-id>/agents/`, and the terminal prompts (`<team-id>-<role>-prompt.txt`) under `share/personas/<team-id>/prompts/`.

### 4. Register it in `share/teams/registry.json`

```json
{
  "id": "qa",
  "name": "Quality Assurance",
  "category": "platform",
  "description": "End-to-end testing",
  "color": "#FF00FF",
  "theme": "Quality",
  "icon": "🧪",
  "order": 13,
  "recommended": false
}
```

Pick an `order` that no other team uses; lower numbers sort first.

### 5. Test

From the repository root:

```bash
jq empty share/teams/registry.json
./libexec/installers/test-install-team.sh
```

The test loads every `.conf` file and checks its required settings. To try a real installation, use a test Mac or account, because this installs Homebrew packages and writes to your home directory:

```bash
./libexec/installers/install-team.sh qa
```

Add `--project <id>` (and `--client <id>`) for a project-based team.

### 6. Verify

```bash
ls ~/aiteamforge/qa/
ls ~/qa/kanban/
~/aiteamforge/qa-startup.sh
~/aiteamforge/qa-connect.sh
```

In a team tab, run `cc` to start Claude Code. **`cc` runs with permission prompts bypassed** (`--permission-mode bypassPermissions`).
