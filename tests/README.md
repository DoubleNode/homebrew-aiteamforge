# AITeamForge Homebrew Tap - Test Suite

Comprehensive end-to-end test suite for the aiteamforge Homebrew Tap system. Tests cover everything from CLI dispatch through setup wizard, installers, lifecycle commands, and migration tools.

## Quick Start

```bash
# Run all tests
cd /path/to/homebrew-tap/tests
./test-runner.sh

# Run with verbose output
./test-runner.sh --verbose

# Run specific test file
./test-runner.sh test-cli.sh

# Run multiple specific tests
./test-runner.sh test-cli.sh test-config.sh test-teams.sh
```

## Test Files

### Core Framework Tests

#### `test-cli.sh` - CLI Dispatcher Tests
Tests the main CLI entry point (`bin/aiteamforge-cli.sh`):
- Help and version commands
- Command routing (setup, doctor, status, etc.)
- Unknown command handling
- Configuration requirement checks
- All command flags and options

**Run:** `./test-runner.sh test-cli.sh`

#### `test-wizard-ui.sh` - UI Library Tests
Tests the wizard UI library (`libexec/lib/wizard-ui.sh`):
- Color function outputs
- Print functions (success, error, warning, info)
- Banner generation
- Progress indicators
- Status display functions

**Run:** `./test-runner.sh test-wizard-ui.sh`

#### `test-config.sh` - Configuration Tests
Tests the configuration loader (`libexec/lib/config.sh`):
- Config file reading and validation
- Value getters (nested and top-level)
- Missing file handling
- Invalid JSON detection
- Fallback behavior without jq

**Run:** `./test-runner.sh test-config.sh`

### Configuration Tests

#### `test-teams.sh` - Team Configuration Tests
Tests team definitions (`share/teams/`):
- Registry JSON validity
- All .conf files are parseable
- Required fields in each team definition
- No duplicate team IDs
- Registry ↔ .conf file consistency

**Run:** `./test-runner.sh test-teams.sh`

### Workflow Tests

#### `test-e2e-setup-launch.sh` - Setup Wizard E2E Tests
Tests the interactive setup wizard (`bin/aiteamforge-setup.sh`):
- Command-line flags (--help, --dry-run, etc.)
- Non-interactive mode
- Dry-run preview output
- Config generation
- Prerequisite checking

Replaces the earlier `test-setup-wizard.sh`, which targeted the now-deleted
`libexec/aiteamforge-setup.sh` architecture (removed in XACA-0173).

**Run:** `./test-runner.sh test-e2e-setup-launch.sh`

#### `test-lifecycle.sh` - Lifecycle Command Tests
Tests daily-use commands (`libexec/commands/`):
- Doctor (diagnostics)
- Status (--json, --brief modes)
- Start/Stop (graceful handling of missing services)
- Upgrade (--dry-run preview)
- Uninstall (confirmation requirement)

**Run:** `./test-runner.sh test-lifecycle.sh`

#### `test-migration.sh` - Migration Tests
Tests migration tools (`libexec/commands/aiteamforge-migrate*.sh`):
- Migration check (readiness assessment)
- Dry-run migration
- Backup creation
- Risk assessment
- Rollback detection

**Run:** `./test-runner.sh test-migration.sh`

### Installer Tests

#### `test-installers.sh` - Installer Module Tests
Tests all installer modules (`libexec/installers/`):
- Shell environment installer
- Kanban system installer
- Claude config installer
- Fleet monitor installer
- Team configuration installer
- Missing dependency handling
- Unknown team ID handling

**Run:** `./test-runner.sh test-installers.sh`

### End-to-End Tests

#### `test-integration.sh` - Integration Tests
Tests complete workflows:
- Setup → Doctor → Status → Stop → Uninstall flow
- Idempotency (running setup twice)
- Config file validation
- All commands work together
- Dry-run mode throughout

**Run:** `./test-runner.sh test-integration.sh`

## Test Framework

### Test Runner (`test-runner.sh`)

The test runner provides:
- **Test discovery** - Automatically finds `test-*.sh` files
- **Isolated environments** - Each test gets a clean temp directory
- **Assert functions** - Rich set of assertions for validation
- **Result reporting** - Clear pass/fail summary with colors
- **Cleanup** - Automatic cleanup even on test failure

### Assert Functions

```bash
# Equality
assert_equal <expected> <actual> [message]
assert_not_equal <unexpected> <actual> [message]

# String matching
assert_contains <haystack> <needle> [message]
assert_not_contains <haystack> <needle> [message]
assert_matches <string> <regex> [message]

# File system
assert_file_exists <path> [message]
assert_file_not_exists <path> [message]
assert_dir_exists <path> [message]
assert_dir_not_exists <path> [message]

# Exit codes
assert_exit_success <exit_code> [message]
assert_exit_failure <exit_code> [message]
assert_exit_code <expected> <actual> [message]

# Commands
assert_success <command>
assert_failure <command>

# Values
assert_empty <value> [message]
assert_not_empty <value> [message]

# JSON
assert_valid_json <json_string> [message]
assert_file_valid_json <file_path> [message]
```

### Writing a New Test

1. Create `test-yourfeature.sh`:

```bash
#!/bin/bash
# test-yourfeature.sh
# Tests for your feature

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TAP_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# Set up test environment
export AITEAMFORGE_DIR="$TEST_TMP_DIR/aiteamforge"
export AITEAMFORGE_HOME="$TAP_ROOT"

# Tests
test_start "Your feature works"
output=$(your_command)
assert_contains "$output" "expected text"
test_pass

test_start "Your feature handles errors"
your_command --invalid 2>&1 || exit_code=$?
assert_exit_failure $exit_code
test_pass

# Always exit 0 for test file
exit 0
```

2. Make it executable:
```bash
chmod +x test-yourfeature.sh
```

3. Run it:
```bash
./test-runner.sh test-yourfeature.sh
```

### Test Isolation

Every test gets a clean environment:
- `$TEST_TMP_DIR` - Isolated temp directory (auto-cleaned)
- `$AITEAMFORGE_DIR` - Points to test-specific directory
- `$AITEAMFORGE_HOME` - Points to tap root
- No modification of real system files

**Installer-test sandboxing rule (XACA-0564):** Tests that source `install-kanban.sh`
MUST `export AITEAMFORGE_DIR=$TEST_TMP_DIR/aiteamforge` BEFORE the source call.
If `kanban-helpers.sh` is also sourced (e.g. for `kb-*` helpers), it RESETS
`AITEAMFORGE_DIR` to the dev path — re-export after any such source. Rationale:
`install_kanban_helpers()` now hard-aborts if `$AITEAMFORGE_DIR` is a git work-tree
or the target `kanban-helpers.sh` is git-tracked, unless `AITEAMFORGE_ALLOW_DEV_OVERWRITE=1`
is set. Unsandboxed tests WILL trip this guard and abort. See
`test-xaca-0564-kanban-helpers-overwrite-guard.sh` for the regression-test coverage.

### Brew Guard (XACA-1222)

`test-runner.sh` installs a systemic backstop, `tests/lib/brew-guard.sh`, before any
suite runs. It puts a shim `brew` at the front of `PATH` and exports it, so every suite
the runner launches inherits it with no per-suite opt-in. A suite that `source`s
`test-runner.sh` gets it too. A suite run as a bare `bash tests/test-foo.sh` that never
sources the runner does **not**; run suites through the runner.

The shim passes a small allowlist of **read-only** calls through to the real brew
(`--prefix`, `--version`, `list`, `info`, `outdated`, `deps`, a bare `brew tap`, ...),
with `HOMEBREW_NO_AUTO_UPDATE=1` and `HOMEBREW_NO_ANALYTICS=1` set so even those stay
off the network. `HOMEBREW_NO_INSTALL_FROM_API` is deliberately **not** set: on a host
without homebrew/core tapped it turns a lookup of an unknown name (`brew info
aiteamforge`) into a full `git clone` of homebrew-core. It **blocks
everything else**: every mutating subcommand, `brew tap <name>` (any argument at all —
only the bare form is read-only), and anything it does not recognise. Unknown is treated
as mutating. Even an otherwise-allowlisted subcommand is blocked if it carries one of a
small set of flags that change what it actually does: `--github` and `--analytics` (both
reach the network), `--fetch-HEAD` (forces a live git fetch), and `--search` (`brew desc
--search` scans every formula's description, a much heavier operation than a plain
lookup) — see `tests/lib/brew-guard.sh` for the exact, commented list. A blocked call
prints a loud `XACA-1222 BREW GUARD` line, exits 97, and appends to a marker file the
runner checks after each suite (`brew_guard_assert`). A suite whose code swallows brew's
exit code (`brew install "$dep" || { warn ...; }`, as `install-team.sh` does) therefore
still fails.

The shim only protects calls that go through `PATH` resolution (a bare `brew ...`).
Code under test that invokes brew by its **absolute path** (e.g. `$(brew --prefix)/bin/
brew ...`) bypasses any PATH-based shim entirely, guard or suite-local alike — the only
shipped callers that do this today use it for `--prefix` and bare `tap`, both read-only.

On a host with **no** brew on `PATH` (the ubuntu CI runner) the guard installs nothing:
an unstubbed `brew install` already fails there, and a shim would make `command -v brew`
succeed where it used to fail.

This exists because `test-xaca-0463-port-allocation.sh` reached a real
`brew install --cask android-studio` during a full `test-runner.sh` run, from a suite
`ci-manifest` classifies `plain-shell`.

If your suite drives code that installs brew packages, stub `brew` yourself. For a suite
that needs a specific, controlled fixture (e.g. "every dep reports already installed"),
the recommended way is the shared `tests/lib/brew-stub.sh` helper (`brew_stub_install
<bin-dir> <log-file>` / `brew_stub_violations <log-file>`) — see that file's header
comment for the full contract, and `test-xaca-0463-port-allocation.sh` or
`test-xaca-1070-mandatory-install.sh` (SECTION T) for worked examples. A suite that just
needs to PREVENT a real brew mutation, with no need to fake specific output, is already
covered by the systemic guard above with zero per-suite code. Either way, a suite-local
stub prepended to `PATH` sits in front of the guard and wins (PATH is a stack) — see also
`test-xaca-1216-flat-persona-deploy.sh` for a stub written by hand rather than via the
shared helper. If a suite legitimately needs a read-only call the guard does not allow,
extend the allowlist in `tests/lib/brew-guard.sh`; do not add an opt-out.
`test-xaca-1222-brew-guard.sh` is the guard's own regression suite.

### Launchctl Guard (XACA-2115)

`tests/lib/launchctl-guard.sh` does for `launchctl` what the brew guard does for `brew`.
Read-only calls (`list`, `print`, `print-disabled`, ...) reach the real launchctl. Every
other subcommand is refused with exit 97, recorded, and **fails the suite**, even when the
caller swallows the exit code. A suite's own mock, on `PATH` or as a function, wins. An
absolute `/bin/launchctl` bypasses the shim, so tests must never use one to change state;
`test-xaca-2115-live-launchagents.sh` rejects it. On a host without launchctl nothing is
installed.

**The runner does not sandbox `HOME`.** It only creates `TEST_TMP_DIR`. A suite that runs
`stop`, `uninstall`, `restart` or `migrate` must export its own `HOME` **and** stub process
lookup, because `aiteamforge stop` kills every LCARS server on the machine whatever `HOME`
is:

```bash
export HOME="$TEST_TMP_DIR/home"; mkdir -p "$HOME/Library/LaunchAgents"
source "$SCRIPT_DIR/lib/live-state-stubs.sh" || exit 1
live_state_stubs_install "$TEST_TMP_DIR/live-stubs" || exit 1
```

launchd ignores `HOME` too, and the runner's guard is absent when a suite is run directly.
So a suite that can load LaunchAgents (`setup`, `start`, `upgrade`, `doctor`,
`install-kanban.sh`, `validate_installation`, ...) must also fake `launchctl` before the
first such call. If it needs the real `pgrep`, use `launchctl_stub_install <dir>` from the
same file. `test-xaca-2115-live-launchagents.sh` catches the usual forms of such a call,
not every one.

The product refuses to load a plist that lives in a temp folder (XACA-2086). The runner sets
`AITEAMFORGE_ALLOW_TEMP_LAUNCHAGENTS=1`, because sandboxed suites test loading against
fakes. Set it yourself when you run such a suite directly.

After each suite the leak guard compares real LaunchAgents with the state before it. It
boots out a new job only if launchd says the job was loaded from that suite's sandbox. A
job loaded from anywhere else is reported as `LEAK [launchctl:unattributed]` and left
alone. A job that disappeared always fails the suite.

## Test Coverage

| Component | Test File | Coverage |
|-----------|-----------|----------|
| CLI Dispatcher | `test-cli.sh` | ✓ All commands, flags |
| UI Library | `test-wizard-ui.sh` | ✓ All output functions |
| Config Loader | `test-config.sh` | ✓ Reading, validation, fallbacks |
| Team Definitions | `test-teams.sh` | ✓ All .conf files, registry |
| Setup Wizard | `test-e2e-setup-launch.sh` | ✓ Flags, dry-run, non-interactive, config generation |
| Lifecycle Commands | `test-lifecycle.sh` | ✓ Doctor, status, start, stop, upgrade, uninstall |
| Migration | `test-migration.sh` | ✓ Check, migrate, dry-run |
| Installers | `test-installers.sh` | ✓ All installer modules |
| Integration | `test-integration.sh` | ✓ Full workflows |
| XACA-0585 lcars-health lay-down | `test-xaca-0585-lcars-health-script-laydown.sh` | ✓ Tap ships script, installer seeds it +x, plist ordering, upgrade script_map, idempotent, missing-source graceful |
| XACA-0588 deploy-worktree-personas lay-down | `test-xaca-0588-deploy-worktree-personas-laydown.sh` | ✓ Tap ships script, installer seeds to scripts/ +x, hook guard path, upgrade script_map, idempotent, missing-source graceful |
| XACA-0608 team-script + runtime-helper upgrade refresh | `test-xaca-0608-team-script-refresh.sh` | ✓ Upgrade refreshes installed `<team>`-startup/shutdown + station scripts AND top-level `scripts/*` helpers (`lcars-launch-helpers.sh` regains `resolve_lcars_port`, `kb-init-team-guard.sh`) with ~/dev-team→WORKING_DIR rewrite; skips non-installed teams/helpers; aux-owned files not double-refreshed (exclusion set derived from aux map); preserves exec bits; dry-run no-op; missing-source graceful; both `update_team_scripts` + `update_runtime_helpers` wired into run sequence; `update_aux_scripts` rewrite-aware |

## CI/CD Integration

### GitHub Actions

```yaml
name: Test AITeamForge Tap

on: [push, pull_request]

jobs:
  test:
    runs-on: macos-latest
    steps:
      - uses: actions/checkout@v3

      - name: Install dependencies
        run: |
          brew install jq

      - name: Run test suite
        run: |
          cd homebrew-tap/tests
          ./test-runner.sh --verbose
```

### Pre-commit Hook

```bash
#!/bin/bash
# .git/hooks/pre-commit

cd "$(git rev-parse --show-toplevel)/homebrew-tap/tests"
./test-runner.sh

if [ $? -ne 0 ]; then
  echo "Tests failed. Commit aborted."
  exit 1
fi
```

## Troubleshooting

### Tests Fail with "jq not found"

Install jq:
```bash
brew install jq
```

Some tests skip JSON validation if jq is unavailable, but it's recommended for full coverage.

### Tests Fail with "zsh not found"

The setup wizard and UI library use zsh. On macOS, zsh is installed by default. If missing:
```bash
brew install zsh
```

### Temp Directory Not Cleaned Up

The test runner uses `trap` to ensure cleanup. If tests are interrupted (Ctrl+C), cleanup should still occur. If temp files remain:
```bash
rm -rf /tmp/aiteamforge-test.*
```

### Verbose Output Shows Nothing

The `--verbose` flag enables detailed per-test output. Without it, you get dots (`.`) for pass and `F` for fail, with a summary at the end.

### Test Hangs on Interactive Prompt

All tests use `--non-interactive` or `--dry-run` modes to avoid prompts. If a test hangs, it may be calling a script without these flags. Check the test file for proper flag usage.

### Bash 4+ Required for Some Test Files (XACA-0504)

`tests/test-multi-team.sh`, `tests/test-teams.sh`, and
`tests/test-xaca-0483-parametric.sh` use `declare -A` (associative arrays,
bash 4+). macOS-latest GitHub Actions runners ship `/bin/bash` 3.2 only, so
CI steps that invoke these test files MUST use Homebrew bash:

```yaml
- name: Install dependencies
  run: brew install jq bash

- name: Run multi-team tests
  run: |
    "$(brew --prefix)/bin/bash" tests/test-runner.sh tests/test-multi-team.sh
```

`$(brew --prefix)/bin/bash` resolves correctly on both arm64
(`/opt/homebrew`) and intel (`/usr/local`) runners. See
`.github/workflows/tests.yml` for the canonical pattern. Test files that
require bash 4+ carry a header note pointing back to this section.

### `bash -n` Produces False Positives on YAML Files (XACA-0504)

Do NOT use `bash -n` to lint GitHub Actions workflow YAML. Step names
containing parentheses (e.g. `Tap-Hygiene Guard (XACA-0361)`) trigger
bash parse errors that are not real defects — bash treats `(` as a
subshell delimiter. Use `yamllint` or `actionlint` for workflow files
instead. `bash -n` is only valid against actual `.sh`/`.bash` scripts.

## Performance

Expected runtime:
- Individual test file: **< 5 seconds**
- Full test suite: **< 60 seconds**

If tests run slower, check:
- Disk I/O (temp directory on slow filesystem)
- External command overhead (jq, zsh initialization)

## Test Philosophy

1. **No Real System Modification** - All tests use isolated temp directories
2. **Fast Feedback** - Tests run in under 60 seconds total
3. **Clear Failures** - Assert messages explain what went wrong
4. **Idempotent** - Tests can run multiple times without side effects
5. **Independent** - Each test file can run standalone
6. **Comprehensive** - Cover happy paths, edge cases, and error conditions

## Contributing

When adding new features to the tap:

1. **Write tests first** (TDD approach preferred)
2. **Update this README** if adding new test files
3. **Ensure < 60s runtime** for full suite
4. **Use existing assert functions** (don't reinvent)
5. **Test isolation** - Always use `$TEST_TMP_DIR`

## License

Same as aiteamforge project (MIT).

---

**Last Updated:** 2026-02-17
**Maintained By:** Academy Team (Lura Thok, Cadet Master - Testing & QA)
