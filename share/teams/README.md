# Team Definitions Directory

This directory contains team configuration files and the team registry.

## Files

### Team Configuration Files (*.conf)

Each `.conf` file defines a team's properties:
- Metadata (name, description, category, color)
- Repository associations
- Homebrew dependencies
- Agent personas
- Startup/shutdown scripts
- LCARS port assignments
- Star Trek theme

**Format:** Shell-sourceable key-value pairs

#### Terminal routing defaults (XACA-1865)

Two optional keys give a team's boards working release-orchestrator seats
(`kanban-hooks/orchestrator_routing.py` only routes to a terminal with
non-empty `roles`; coordinator mode needs a terminal that is never routed to):

```bash
AGENT_COORDINATOR="chancellor"        # seeded coordinatorOnly:true, roles:[]
AGENT_ROLES_engineering="code,ui"     # roles: any of code, test, docs, ui
```

- `<terminal>` must be a `TEAM_AGENTS` entry; the coordinator never has
  `AGENT_ROLES_`. A malformed key fails the seeder loudly, never silently.
- `kanban-hooks/terminal_roles.py` is the single reader. It seeds new boards
  (`kb-init-team`, `kb-freelance`, the installer) and `aiteamforge upgrade`
  back-fills existing ones, **only** when no terminal on the board has a
  `roles` or `coordinatorOnly` key yet. A value someone set is never
  overwritten, not even on the board's other terminals.
- A board is matched to the template whose `TEAM_ID` is its team id or the
  id's prefix before a `-` (`freelance-acme-ios` -> `freelance.conf`), else to
  the one template whose `TEAM_AGENTS` set equals the board's terminals (a
  `kb-init-team --series LD` board gets `dns.conf`'s map).
- A template without these keys (`command.conf`) ships role-less on purpose;
  `aiteamforge doctor` then WARNs about the board.
- Change a live board with `kb-terminals set <terminal> --roles a,b`, not here.

**Current Teams:**
(XACA-2015 retired the ios / android / firebase / mainevent team definitions; their crews are theme packs, selectable with `kb-init-team --series TNG|TOS|DS9|VOY`. Their ids, codes and LCARS port bands stay reserved.)

- `academy.conf` - Starfleet Academy (infrastructure)
- `command.conf` - Starfleet Command (strategic)
- `dns.conf` - DNS Framework (infrastructure)
- `freelance.conf` - Freelance Projects (project)
- `legal.conf` - JAG Legal (strategic)
- `medical.conf` - Starfleet Medical (strategic)

### Team Registry (registry.json)

JSON metadata for team selection UI:
- Display order
- Categories
- Icons
- Recommendations
- Mandatory-install flag
- Themes

**Used by:** Setup wizard, team selection interface

#### The `"mandatory"` flag (XACA-1070)

Each entry in `.teams[]` may carry an optional boolean `"mandatory"` key:

```json
{
  "id": "example-team",
  "...": "...",
  "mandatory": true
}
```

- **Omitting the key defaults to `false`.** Only a team explicitly marked
  `"mandatory": true` is treated as mandatory — there is no implicit
  mandatory team. `spacedock` is the first team to carry the flag, as of
  XACA-1070's activation commit. An empty mandatory-teams list remains a
  normal, expected state rather than an error — reachable on any consumer
  whose registry declares none.
- **A mandatory team is suppressed from the wizard's selectable list and
  force-installed instead.** The install wizard (`bin/aiteamforge-setup.sh`)
  does not present it as a checkbox choice — it is force-appended to every
  install's selection regardless of what the user picks.
- **It is backfilled on upgrade.** `aiteamforge upgrade`
  (`libexec/commands/aiteamforge-upgrade.sh`) installs any mandatory team
  that is missing from an already-provisioned machine, so existing installs
  converge onto the same mandatory set as fresh ones.
- **Its absence is a fault.** `aiteamforge doctor`
  (`libexec/commands/aiteamforge-doctor.sh`) reports a mandatory team that
  is not provisioned on the current host as a failing check, not a warning.
- **Do not confuse this with `"recommended"`.** `"recommended"` is a
  wizard-UI-only hint (pre-ticks a checkbox the user can still uncheck) with
  no enforcement anywhere in the installer — confirmed by
  `grep -rn "recommended" libexec/ bin/` returning zero functional
  consumers (XACA-1070-001). `"mandatory"` is enforced: it removes the
  choice rather than merely suggesting one.

**Single source of truth for reading this flag:**
`libexec/lib/mandatory-teams.sh` — every consumer (wizard, upgrade backfill,
doctor check) sources this lib rather than re-parsing `registry.json`
independently, so they cannot silently disagree about which teams are
mandatory or what "provisioned on this host" means. See that file's header
comment for the full contract (`atf_mandatory_teams`, `atf_is_mandatory_team`,
`atf_team_provisioned`).

**Adding a mandatory team:** set `"mandatory": true` on its `registry.json`
entry. Do not hard-code the team's id anywhere else — every consumer of the
mandatory set is expected to go through `mandatory-teams.sh` and treat the
list as data, not as a known, enumerable set of ids.

## Usage

### Install a Team

```bash
../../libexec/installers/install-team.sh <team-id>
```

### List Available Teams

```bash
../../libexec/installers/install-team.sh
```

### Validate Team Definitions

```bash
../../libexec/installers/test-install-team.sh
```

## Adding a New Team

See: `../../docs/ADDING_A_TEAM.md`

**Quick Steps:**
1. Create `<team-id>.conf` in this directory
2. Add entry to `registry.json`
3. Run `test-install-team.sh`
4. Install with `install-team.sh <team-id>`

## Team Categories

| Category | Description |
|----------|-------------|
| `platform` | Platform and framework teams (DNS) |
| `infrastructure` | Infrastructure and frameworks (Academy, DNS) |
| `project` | Project-based full-stack teams (Freelance) |
| `strategic` | Planning, legal, research (Command, Legal, Medical) |

## Design Principles

- **Data-driven**: Teams are configuration, not code
- **Simple format**: Shell-sourceable .conf files
- **Generic installer**: Same logic for all teams
- **Easy to add**: Just create a .conf file and registry entry
- **Testable**: Validate all teams without installing

---

For detailed documentation, see `../../docs/TEAM_CONFIGURATION.md`
