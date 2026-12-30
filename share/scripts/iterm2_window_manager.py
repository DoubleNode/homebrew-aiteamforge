#!/usr/bin/env python3
"""
iTerm2 Window Manager - Python API for managing iTerm2 windows and tabs.

This script uses the iTerm2 Python API to:
- Find or create windows with specific titles
- Create tabs with specific profiles
- Execute commands in tabs

Usage:
    python3 iterm2_window_manager.py --window-title "Team Name" --action create-window
    python3 iterm2_window_manager.py --window-title "Team Name" --action create-tab --profile "Default" --tab-name "terminal" --command "tmux attach"
    python3 iterm2_window_manager.py --window-title "Team Name" --action set-title

Note: Requires the 'iterm2' Python package. The dep is provisioned in the
    tap-owned venv at $HOMEBREW_PREFIX/var/aiteamforge/venv by the Formula
    post_install. If it is missing, run: brew postinstall aiteamforge
"""

import argparse
import asyncio
import collections
import os
import re
import subprocess
import sys

# XACA-1673: team window geometry defaults, overridable via environment.
# Precedence for resize-pane / reset-panels: CLI flag > env var > default.
DEFAULT_MAIN_COLS = 195
DEFAULT_PANEL_COLS = 30
DEFAULT_ROWS = 60
GEOMETRY_MIN = 10
GEOMETRY_MAX = 1000  # inclusive bounds
ENV_MAIN_COLS = "ITERM2_TEAM_MAIN_COLS"
ENV_PANEL_COLS = "ITERM2_TEAM_PANEL_COLS"
ENV_ROWS = "ITERM2_TEAM_ROWS"
# XACA-1988: set to 0/false/no/off to stop split-agent-panel auto-starting the
# watch-panels daemon (the 30s watchdog in agent-panel-display.sh still runs).
ENV_PANEL_WATCH = "ITERM2_TEAM_PANEL_WATCH"
AGENT_PANEL_PROFILE = "Agent Panel"
AGENT_PANEL_MARK_VAR = "user.agent_panel"
AGENT_PANEL_COLS_VAR = "user.agent_panel_cols"  # the panel's own target width
WATCH_LOCK_PATH = "/tmp/lcars-watch-panels.lock"
WATCH_LOG_PATH = "/tmp/lcars-watch-panels.log"
# resize-pane prints this + the width it pinned to; agent-panel-display.sh's
# watchdog adopts it (panel_target_from_resize_output).
TARGET_COLS_REPORT = "target_cols="
# resize-pane also prints this + the pin_agent_panel result ("ok", "pinned",
# "too-narrow", "unconverged", or "unpinned" for a non-2-pane tab). The
# watchdog backs off after anything but ok/pinned (XACA-2027).
PIN_RESULT_REPORT = "pin_result="
# XACA-2027: the main pane must keep at least this many columns (or the
# panel's own width, if wider) for a pin to go ahead. On a phone-width window
# (~45 cols) pinning a 30-col panel would leave the main pane ~15 cols; below
# the floor pin_agent_panel returns "too-narrow" and iTerm2's proportional
# split (main ~87%) stays. Deliberately higher than GEOMETRY_MIN, which only
# validates configured widths.
PIN_MAIN_MIN_COLS = 60

WindowGeometry = collections.namedtuple("WindowGeometry", ["main_cols", "panel_cols", "rows"])

_DIGITS_RE = re.compile(r"^[0-9]+$", re.ASCII)


def _resolve_dim(env_name, default, environ=None):
    """Return the int value of env var `env_name`, or `default`.

    Unset/blank silently yields the default. A non-integer or out-of-range
    value (outside GEOMETRY_MIN..GEOMETRY_MAX) warns once on stderr and yields
    the default. Never raises.
    """
    if environ is None:
        environ = os.environ
    raw = environ.get(env_name)
    if raw is None or not str(raw).strip():
        return default
    text = str(raw).strip()
    if _DIGITS_RE.match(text):
        value = int(text)
        if GEOMETRY_MIN <= value <= GEOMETRY_MAX:
            return value
    print(
        f"Warning: ignoring {env_name}={raw!r} (need an integer "
        f"{GEOMETRY_MIN}-{GEOMETRY_MAX}); using default {default}",
        file=sys.stderr,
    )
    return default


def resolve_window_geometry(environ=None):
    """Resolve the team window geometry from the environment (call-time)."""
    return WindowGeometry(
        main_cols=_resolve_dim(ENV_MAIN_COLS, DEFAULT_MAIN_COLS, environ),
        panel_cols=_resolve_dim(ENV_PANEL_COLS, DEFAULT_PANEL_COLS, environ),
        rows=_resolve_dim(ENV_ROWS, DEFAULT_ROWS, environ),
    )


# XACA-0652: Use shared venv bootstrap instead of an inline probe (k501 drift fix).
# Path resolution must cover two layouts:
#   Dev source: iterm2_window_manager.py at dev-team root; bootstrap at dev-team/scripts/
#   Tap-installed: iterm2_window_manager.py at $AITEAMFORGE_DIR/scripts/;
#                  bootstrap also at $AITEAMFORGE_DIR/scripts/ (sibling, same dir)
# We probe both: script-sibling dir first (tap layout), then scripts/ subdir (dev layout).
_wm_dir = os.path.dirname(os.path.abspath(__file__))
_bootstrap_candidates = [
    _wm_dir,                                                   # tap: bootstrap is a sibling
    os.path.join(_wm_dir, "scripts"),                          # dev-source: bootstrap is in scripts/
]
for _d in _bootstrap_candidates:
    if _d not in sys.path:
        sys.path.insert(0, _d)
try:
    import iterm2_venv_bootstrap  # noqa: F401 — side-effect: re-exec under venv if needed
except ImportError:
    pass  # dev machine: iterm2 installed globally, bootstrap not required

# After the bootstrap above we should be running under the venv python.
# If iterm2 is STILL missing, emit a clear diagnostic and exit.
try:
    import iterm2
except ImportError:
    print("Error: iterm2 module not installed.", file=sys.stderr)
    print(
        "The iterm2 package is provisioned in the tap-owned venv by the Formula.\n"
        "Fix: brew postinstall aiteamforge",
        file=sys.stderr,
    )
    sys.exit(1)


def check_iterm2_python_api():
    """Check if iTerm2's Python API is enabled.

    Returns True if enabled, False if disabled or unset.
    When disabled, iterm2.Connection will fail with a connection error.
    """
    try:
        result = subprocess.run(
            ["defaults", "read", "com.googlecode.iterm2", "EnableAPIServer"],
            capture_output=True, text=True, timeout=3
        )
        return result.stdout.strip() == "1"
    except (subprocess.TimeoutExpired, FileNotFoundError):
        return False


def is_iterm2_running():
    """Check if iTerm2 is currently running via pgrep.

    Returns True if iTerm2 process is found, False otherwise.
    This check prevents hanging on iterm2.Connection.async_create() when
    iTerm2 is not running or is in a restart loop.

    Uses `-a -x iTerm2` (XACA-1340/1341). `-x iTerm2` matches the process
    name exactly (not an argv substring like the old `-f "iTerm.app"`, which
    passed on incidental matches such as MCP servers carrying iTerm's
    utilities dir in an inline PATH). `-a` is load-bearing: macOS pgrep
    EXCLUDES the calling process's ancestors unless -a is given, and this
    check often runs from a script launched INSIDE an iTerm2 pane — a
    descendant of iTerm2 — so without -a it could never see the very iTerm2
    that hosts it and would report "not running" while it plainly was. (A
    previous version of this comment attributed that same failure to
    `pgrep -x` being unreliable "in some macOS terminal contexts"; the real
    cause was this ancestor exclusion, not -x itself.)
    """
    try:
        result = subprocess.run(
            ["pgrep", "-a", "-x", "iTerm2"],
            capture_output=True,
            timeout=3
        )
        return result.returncode == 0
    except (subprocess.TimeoutExpired, FileNotFoundError):
        return False


async def find_window_by_title(app, title):
    """Find a window by its title."""
    for window in app.windows:
        # Get the window's current title
        try:
            # Try to match by checking tabs/sessions
            if window.current_tab and window.current_tab.current_session:
                # Check if window has our title set
                pass
        except Exception:
            pass

    # iTerm2 doesn't expose window title directly in a searchable way
    # We'll use a user variable to track our windows
    for window in app.windows:
        try:
            var_title = await window.async_get_variable("user.window_title")
            if var_title == title:
                return window
        except Exception:
            continue

    return None


async def create_window_with_title(connection, title, profile=None):
    """Create a new window and set its title."""
    app = await iterm2.async_get_app(connection)

    # Create window with specified profile or default
    if profile:
        window = await iterm2.Window.async_create(connection, profile=profile)
    else:
        window = await iterm2.Window.async_create(connection)

    if window:
        # Set the window title
        await window.async_set_title(title)
        # Store title in user variable for later lookup
        await window.async_set_variable("user.window_title", title)
        print(f"Created window with title: {title}")
        print(f"Window ID: {window.window_id}")
        return window
    else:
        print("Failed to create window", file=sys.stderr)
        return None


async def find_or_create_window(connection, title, profile=None):
    """Find an existing window by title or create a new one."""
    app = await iterm2.async_get_app(connection)

    # Try to find existing window
    window = await find_window_by_title(app, title)
    if window:
        print(f"Found existing window: {title}")
        print(f"Window ID: {window.window_id}")
        return window

    # Create new window
    return await create_window_with_title(connection, title, profile)


async def _create_tab_applescript(connection, window, profile, tab_name=None, command=None, window_title=None):
    """Fallback: create a tab via AppleScript when the Python API returns None.

    The Python API's async_create_tab can return None for browser-mode profiles
    and sometimes for regular profiles. AppleScript's `create tab with profile`
    works reliably in both cases.

    Targets a specific window by name to avoid creating tabs in the wrong window.
    """
    import subprocess as _sp

    # Build the profile clause
    if profile:
        safe_profile = profile.replace('\\', '\\\\').replace('"', '\\"')
        profile_clause = f'create tab with profile "{safe_profile}"'
    else:
        profile_clause = 'create tab with default profile'

    # Target window: by name if available, otherwise current window
    if window_title:
        safe_title = window_title.replace('\\', '\\\\').replace('"', '\\"')
        window_target = (
            f'    set targetWindow to missing value\n'
            f'    repeat with w in windows\n'
            f'        if name of w contains "{safe_title}" then\n'
            f'            set targetWindow to w\n'
            f'            exit repeat\n'
            f'        end if\n'
            f'    end repeat\n'
            f'    if targetWindow is missing value then\n'
            f'        set targetWindow to current window\n'
            f'    end if\n'
            f'    tell targetWindow'
        )
    else:
        window_target = '    tell current window'

    # Build AppleScript
    lines = [
        'tell application "iTerm2"',
        window_target,
        f'        {profile_clause}',
    ]
    if tab_name or command:
        lines.append('        tell current session')
        if tab_name:
            safe_tab = tab_name.replace('\\', '\\\\').replace('"', '\\"')
            lines.append(f'            set name to "{safe_tab}"')
        if command:
            safe_cmd = command.replace('\\', '\\\\').replace('"', '\\"')
            lines.append(f'            write text "{safe_cmd}"')
        lines.append('        end tell')
    lines += ['    end tell', 'end tell']

    script = "\n".join(lines)
    result = _sp.run(
        ["osascript", "-e", script],
        capture_output=True, text=True, timeout=10
    )

    if result.returncode != 0:
        print(f"AppleScript error: {result.stderr.strip()}", file=sys.stderr)
        return None

    # If we have a connection, set tab title via API for later lookup
    if connection:
        try:
            app = await iterm2.async_get_app(connection)
            if app.current_window and app.current_window.current_tab:
                new_tab = app.current_window.current_tab
                if tab_name:
                    await new_tab.async_set_title(tab_name)
                    try:
                        await new_tab.async_set_variable("user.tab_name", tab_name)
                    except Exception:
                        pass
                print(f"Created tab via AppleScript: {tab_name or profile}")
                return new_tab
        except Exception:
            pass

    # Pure AppleScript mode (no API connection) — tab was created, return sentinel
    print(f"Created tab via AppleScript (no API): {tab_name or profile}")
    return True  # Sentinel — caller just needs to know it succeeded


def _warn_loud(msg):
    """Print to stdout AND stderr: callers often send stderr to a log file."""
    print(msg)
    print(msg, file=sys.stderr)


async def _verify_tab_initial_url(tab, url):
    """Read the new session's own profile back; warn loudly on a mismatch.

    Returns True only on a positive match. Never raises: the tab exists, so
    a failed check must not make the caller retry and open a duplicate.
    """
    try:
        session = tab.current_session
        got = (await session.async_get_profile()).all_properties.get("Initial URL")
    except Exception as e:  # noqa: BLE001 -- any API failure = unverified
        _warn_loud(f"⚠️  LCARS tab URL UNVERIFIED (expected {url}): {type(e).__name__}: {e}")
        return False
    if got == url:
        print(f"verified: tab Initial URL = {url}")
        return True
    _warn_loud(
        f"🚨 LCARS tab URL MISMATCH: expected {url}, the new tab has {got}. "
        "It may show the WRONG team's board."
    )
    return False


async def _push_shared_initial_url(connection, profile, url):
    """Best-effort: set the shared profile's in-memory 'Initial URL' (XACA-1707).

    Only used when a tab must be created WITHOUT per-tab customizations (the
    AppleScript fallback). Never raises; warns loudly when it cannot.
    """
    if not profile:
        return
    try:
        profs = await iterm2.PartialProfile.async_query(connection)
        partial = next((p for p in profs if p.name == profile), None)
        if partial is None:
            raise LookupError(f"profile {profile!r} not found")
        full = await partial.async_get_full_profile()
        await full._async_simple_set("Initial URL", url)
    except Exception as e:  # noqa: BLE001
        _warn_loud(
            f"⚠️  AppleScript fallback: could not point shared profile {profile!r} at {url} "
            f"({type(e).__name__}: {e}); the tab URL is UNVERIFIED."
        )


async def create_tab_in_window(connection, window_title, profile=None, tab_name=None, command=None,
                               initial_url=None):
    """Create a new tab in the specified window.

    Logic:
    1. First, look for an existing window with the title
    2. If not found, rename the CURRENT window to that title (instead of creating new)
    3. ALWAYS create a new tab (never reuse the startup tab)

    initial_url (XACA-1638): give THIS tab its own 'Initial URL' through
    profile_customizations instead of relying on the shared profile's URL.
    The shared profile (e.g. 'LCARS Web') is never mutated on this path, so
    two teams starting at once cannot hand each other their board, and no
    reload wait is needed. Measured on iTerm2 3.7.6: the session's profile
    reports the custom URL, the browser requests it, and the shared profile
    keeps its own URL.
    """
    app = await iterm2.async_get_app(connection)

    # Find the window by title
    window = await find_window_by_title(app, window_title)

    if not window:
        # No window with this title exists - rename the CURRENT window
        window = app.current_window
        if window:
            print(f"Renaming current window to: {window_title}")
            await window.async_set_title(window_title)
            await window.async_set_variable("user.window_title", window_title)
            # Rename the startup tab so it's clear what it is
            if window.current_tab:
                await window.current_tab.async_set_title("Startup")
                if window.current_tab.current_session:
                    await window.current_tab.current_session.async_set_name("Startup")
        else:
            # No current window, create a new one
            print(f"No current window, creating new: {window_title}")
            window = await create_window_with_title(connection, window_title, profile)
            if not window:
                return None

    # ALWAYS create a new tab (never reuse the startup tab)
    customizations = None
    if initial_url:
        customizations = iterm2.LocalWriteOnlyProfile()
        customizations._simple_set("Initial URL", initial_url)
    try:
        if profile or customizations is not None:
            tab = await window.async_create_tab(
                profile=profile, profile_customizations=customizations
            )
        else:
            tab = await window.async_create_tab()
    except Exception as e:
        print(f"Failed to create tab in window '{window_title}': {e}", file=sys.stderr)
        return None

    if not tab:
        # Python API can return None for browser-mode profiles and sometimes
        # after plist modifications. Fall back to AppleScript.
        print(f"Python API returned None, trying AppleScript fallback...")
        if initial_url:
            # AppleScript cannot carry per-tab customizations: the tab takes
            # the shared profile's URL, so point that at ours first.
            await _push_shared_initial_url(connection, profile, initial_url)
        tab = await _create_tab_applescript(connection, window, profile, tab_name, command, window_title)
        if tab:
            if initial_url:
                # The shared profile may have been changed again by a
                # concurrent start between our push and the AppleScript tab:
                # verify the tab we actually got, never assume it.
                if tab is True:
                    _warn_loud(f"⚠️  LCARS tab URL UNVERIFIED (expected {initial_url}): "
                               "AppleScript fallback tab has no API handle.")
                else:
                    await _verify_tab_initial_url(tab, initial_url)
            return tab
        print(f"AppleScript fallback also failed for '{tab_name or profile}'", file=sys.stderr)
        return None

    if tab_name:
        await tab.async_set_title(tab_name)
        # Store tab name as a user variable so select_tab_by_name can find
        # browser-mode tabs (LCARS Web profile) even after the page title
        # overrides titleOverride.
        try:
            await tab.async_set_variable("user.tab_name", tab_name)
        except Exception:
            pass

    if initial_url:
        await _verify_tab_initial_url(tab, initial_url)

    if command and tab.current_session:
        session = tab.current_session
        if tab_name:
            await session.async_set_name(tab_name)
        await session.async_send_text(command + "\n")

    print(f"Created tab in window: {window_title}")
    if tab_name:
        print(f"Tab name: {tab_name}")

    return tab


async def get_window_by_id(app, window_id):
    """Find a window by its ID."""
    for window in app.windows:
        if window.window_id == window_id:
            return window
    return None


async def init_team_window(connection, window_title):
    """Initialize the team window by capturing current window and renaming it.

    This should be called FIRST in startup scripts to capture the window
    before the user can switch to a different window.

    Returns the window ID that should be used for all subsequent operations.
    """
    app = await iterm2.async_get_app(connection)

    # Check if window with this title already exists
    existing = await find_window_by_title(app, window_title)
    if existing:
        print(f"WINDOW_ID={existing.window_id}")
        return existing.window_id

    # Capture the current window RIGHT NOW
    window = app.current_window
    if not window:
        print("ERROR: No current window", file=sys.stderr)
        return None

    # Rename the window immediately
    await window.async_set_title(window_title)
    await window.async_set_variable("user.window_title", window_title)

    # Rename the current tab to "Startup" so it's preserved
    if window.current_tab:
        await window.current_tab.async_set_title("Startup")
        if window.current_tab.current_session:
            await window.current_tab.current_session.async_set_name("Startup")

    print(f"WINDOW_ID={window.window_id}")
    return window.window_id


async def set_window_title(connection, window_id, title):
    """Set the title of an existing window by ID."""
    app = await iterm2.async_get_app(connection)

    for window in app.windows:
        if window.window_id == window_id:
            await window.async_set_title(title)
            await window.async_set_variable("user.window_title", title)
            print(f"Set window title to: {title}")
            return True

    print(f"Window not found: {window_id}", file=sys.stderr)
    return False


async def set_current_window_title(connection, title):
    """Set the title of the current/frontmost window."""
    app = await iterm2.async_get_app(connection)

    window = app.current_window
    if window:
        await window.async_set_title(title)
        await window.async_set_variable("user.window_title", title)
        print(f"Set current window title to: {title}")
        return True
    else:
        print("No current window found", file=sys.stderr)
        return False


async def select_tab_by_name(connection, window_title, tab_name):
    """Select/activate a tab by name within the specified window.

    This brings the tab to focus and optionally brings the window to front.
    """
    app = await iterm2.async_get_app(connection)

    # Find the window by title
    window = await find_window_by_title(app, window_title)
    if not window:
        print(f"Window not found: {window_title}", file=sys.stderr)
        return False

    # Find the tab by name — three strategies in order of reliability:
    # 1. user.tab_name variable (set at creation time, immune to page-title overrides)
    # 2. titleOverride (set via async_set_title — browser tabs may lose this)
    # 3. session name (fallback for shell-mode tabs without a user variable)
    for tab in window.tabs:
        # Strategy 1: user variable set at creation — works for browser-mode tabs
        try:
            user_tab_name = await tab.async_get_variable("user.tab_name")
            if user_tab_name == tab_name:
                await tab.async_activate(order_window_front=True)
                print(f"Selected tab (by user.tab_name): {tab_name} in window: {window_title}")
                return True
        except Exception:
            pass

        # Strategy 2: titleOverride — may be overwritten by browser page title
        try:
            current_title = await tab.async_get_variable("titleOverride")
            if current_title == tab_name:
                await tab.async_activate(order_window_front=True)
                print(f"Selected tab: {tab_name} in window: {window_title}")
                return True
        except Exception:
            pass

        # Strategy 3: session name — shell-mode tabs without user variable
        if tab.current_session:
            try:
                session_name = await tab.current_session.async_get_variable("name")
                if session_name == tab_name:
                    await tab.async_activate(order_window_front=True)
                    print(f"Selected tab (by session name): {tab_name} in window: {window_title}")
                    return True
            except Exception:
                pass

    print(f"Tab not found: {tab_name} in window: {window_title}", file=sys.stderr)
    return False


async def split_agent_panel(connection, window_title, tab_name, command):
    """Split a tab's session to add an Agent Panel pane on the right side.

    Creates a narrow terminal pane that runs a display script showing the
    agent's avatar (via imgcat) and info. No browser chrome.
    """
    app = await iterm2.async_get_app(connection)

    # Find the window
    window = await find_window_by_title(app, window_title)
    if not window:
        print(f"Window not found: {window_title}", file=sys.stderr)
        return None

    # Find the tab by name
    target_tab = None
    for tab in window.tabs:
        try:
            current_title = await tab.async_get_variable("titleOverride")
            if current_title == tab_name:
                target_tab = tab
                break
        except Exception:
            pass
        # Fallback: check session name
        if tab.current_session:
            try:
                session_name = await tab.current_session.async_get_variable("name")
                if session_name == tab_name:
                    target_tab = tab
                    break
            except Exception:
                pass

    if not target_tab or not target_tab.current_session:
        print(f"Tab not found: {tab_name}", file=sys.stderr)
        return None

    # Use Agent Panel profile (Antonio font) with fallback to Default
    panel_profile = await ensure_agent_panel_profile(connection)

    # Split the session vertically (agent panel on the right)
    session = target_tab.current_session
    agent_session = await session.async_split_pane(
        vertical=True,
        profile=panel_profile
    )

    if agent_session:
        # Resize: make the agent panel narrow (default 30 cols) and terminal wide
        # (default 195 cols), at the configured row height (XACA-1673).
        g = resolve_window_geometry()
        agent_session.preferred_size = iterm2.util.Size(g.panel_cols, g.rows)
        session.preferred_size = iterm2.util.Size(g.main_cols, g.rows)
        await target_tab.async_update_layout()

        # XACA-1988: the window can't always grow to main+panel (screen edge,
        # remote client), and then iTerm2 splits in proportion. Pin the panel
        # to its exact width inside whatever frame the window ended up with.
        # Mark the panel and record ITS width BEFORE pinning: the pin fires a
        # `columns` event, and the shared watch-panels daemon must pin this
        # panel to its own width, not to whatever env the daemon started
        # with (PR #1463 review: two actors with different targets fight).
        try:
            await agent_session.async_set_variable(AGENT_PANEL_MARK_VAR, "1")
            await agent_session.async_set_variable(AGENT_PANEL_COLS_VAR, str(g.panel_cols))
        except Exception:
            pass  # markers are an optimisation for watch-panels, never fatal
        # Refresh first: grid sizes from the split response can be stale.
        try:
            await app.async_refresh()
        except Exception:
            pass
        await pin_agent_panel(app, window, target_tab, agent_session, session,
                              g.panel_cols, g.rows)
        ensure_panel_watcher()

        # Run the display command in the agent panel pane.
        # Prefix with "stty -echo" so the command string is not echoed to the
        # terminal when async_send_text simulates typing it.  The display
        # script runs as a long-lived process that occupies the pane, so there
        # is no interactive shell prompt where echo state would matter.
        if command:
            await agent_session.async_send_text("stty -echo; " + command + "\n")

        print(f"Created agent panel pane in tab: {tab_name}")
        # Activate the original (left) session so the terminal is focused
        await session.async_activate()
    else:
        print(f"Failed to create agent panel pane", file=sys.stderr)

    return agent_session


async def ensure_agent_panel_profile(connection, font_spec="FiraCodeNFM-Light 8"):
    """Ensure the 'Agent Panel' iTerm2 profile exists and has the correct font.

    If the profile doesn't exist, falls back to 'Default'.
    Returns the profile name to use for splits.
    """
    all_profiles = await iterm2.PartialProfile.async_query(connection)
    for p in all_profiles:
        if p.name == "Agent Panel":
            # Ensure font is set correctly
            full = await p.async_get_full_profile()
            if full.normal_font != font_spec:
                await full.async_set_normal_font(font_spec)
            return "Agent Panel"
    return "Default"  # Fallback if profile doesn't exist


def extract_session_uuid(env_id):
    """Extract UUID from ITERM_SESSION_ID (format: 'w0t0p0:UUID' or just 'UUID')."""
    if ":" in env_id:
        return env_id.split(":", 1)[1]
    return env_id


def _stable_height(session, min_rows):
    """Preferred row count for a pane without the XACA-0340/0352 feedback loop.

    Only grow to min_rows when the pane is shorter. Otherwise keep the stable
    preferred height: round-tripping grid_size.height into preferred_size
    inflates the window every cycle (chrome padding). `preferred_size.height
    or current`: a fresh session reports preferred height 0 until the layout
    settles, so fall back to the grid height there instead of pinning 0 rows.
    """
    current = session.grid_size.height
    if current < min_rows:
        return min_rows
    return session.preferred_size.height or current


def split_panes(tab):
    """Return (agent, main) for a 2-pane tab, else (None, None).

    The agent panel is the narrower pane (ties go to the first session).
    """
    sessions = tab.sessions
    if len(sessions) != 2:
        return None, None
    s0, s1 = sessions[0], sessions[1]
    if s0.grid_size.width <= s1.grid_size.width:
        return s0, s1
    return s1, s0


def pin_main_floor(target_cols):
    """Fewest main-pane columns a pin may leave: max(PIN_MAIN_MIN_COLS, target).

    XACA-2027. The main pane is where the work happens, so it never ends up
    narrower than the panel, and never below PIN_MAIN_MIN_COLS.
    """
    return max(PIN_MAIN_MIN_COLS, target_cols)


async def pin_agent_panel(app, window, tab, agent, main, target_cols, min_rows,
                          max_attempts=2):
    """Hold the agent panel at exactly target_cols; the main pane takes the rest.

    XACA-1988. Remote clients (Yosei on iPad/iPhone) resize the whole iTerm2
    window, and iTerm2 rescales split panes IN PROPORTION, so a 30-col panel
    becomes 40+ on a wide screen. The old fix set only the panel's
    preferred_size, ran async_update_layout, then restored the window frame;
    restoring the frame re-applies the proportional split, so the panel never
    came back (verified on a scratch window: [181, 55] stayed [181, 55]).

    The fix gives BOTH panes a preferred width that sums to the columns the
    tab already has: panel = target, main = main_now + panel_now - target. The
    layout pass then lands on the size the window already is, so restoring
    the frame changes nothing (scratch window: [181, 55] -> [206, 30]).

    Feedback-loop guards kept from XACA-0340/0352:
      * the frame is still captured before and restored after the layout pass,
        so the window can never drift, whatever the preferred sizes say;
      * the column budget is the tab's current grid widths (cells), never a
        frame-pixel division, so no rounding error feeds back in;
      * heights go through _stable_height (no grid->preferred round trip);
      * at most max_attempts passes, each recomputed from fresh grid sizes.

    Returns "ok" (already at target), "pinned", "too-narrow" (pinning would
    leave the main pane below pin_main_floor(target_cols), so the layout is
    left as iTerm2 split it: a phone-width window keeps its proportional
    split, XACA-2027), or "unconverged".
    """
    if agent.grid_size.width == target_cols:
        return "ok"
    for _attempt in range(max_attempts):
        agent_w = agent.grid_size.width
        main_w = main.grid_size.width
        if agent_w == target_cols:
            return "pinned"
        main_target = main_w + agent_w - target_cols
        if main_target < pin_main_floor(target_cols):
            return "too-narrow"
        agent.preferred_size = iterm2.util.Size(target_cols, _stable_height(agent, min_rows))
        main.preferred_size = iterm2.util.Size(main_target, _stable_height(main, min_rows))
        saved_frame = await window.async_get_frame()
        await tab.async_update_layout()
        await window.async_set_frame(saved_frame)
        try:
            await app.async_refresh()  # sessions are updated in place
        except Exception:
            break  # cannot re-read sizes; report what we know
    return "pinned" if agent.grid_size.width == target_cols else "unconverged"


async def resize_pane_by_env(connection, target_cols=None, min_rows=None):
    """Resize the current pane (identified by ITERM_SESSION_ID env var) to a fixed column width.

    Called by agent-panel-display.sh when pane width drifts from target.
    In a 2-pane tab this pins the panel exactly (XACA-1988, pin_agent_panel);
    any other layout only gets the panel's own preferred width.

    Width precedence (XACA-1988, PR #1463 review): an explicit target_cols
    (--target-cols) wins AND is stored on the panel, so the watch-panels
    daemon keeps it instead of reverting it; otherwise the width the panel
    stored at split time; otherwise env > default (XACA-1673). The watchdog
    calls this WITHOUT --target-cols, because its own env may not match the
    env the panel was split with (e.g. a per-launch override).
    """
    g = resolve_window_geometry()
    explicit = target_cols is not None
    if min_rows is None:
        min_rows = g.rows
    app = await iterm2.async_get_app(connection)
    env_session_id = os.environ.get("ITERM_SESSION_ID", "")
    if not env_session_id:
        print("No ITERM_SESSION_ID set", file=sys.stderr)
        return False

    session_uuid = extract_session_uuid(env_session_id)

    for window in app.windows:
        for tab in window.tabs:
            for session in tab.sessions:
                if session.session_id == session_uuid:
                    if explicit:
                        await _store_panel_target_cols(session, target_cols)
                    else:
                        target_cols = await _panel_target_cols(
                            session, g.panel_cols, store_default=True)
                    # The watchdog adopts this as its own target (PR #1463
                    # advisory): without it a watchdog whose env differs from
                    # the stored width spawns a no-op resize every 30s.
                    print(f"{TARGET_COLS_REPORT}{target_cols}")
                    current_width = session.grid_size.width
                    if current_width == target_cols:
                        print(f"{PIN_RESULT_REPORT}ok")
                        return True  # already correct

                    others = [s for s in tab.sessions if s is not session]
                    if len(others) == 1:
                        result = await pin_agent_panel(
                            app, window, tab, session, others[0],
                            target_cols, min_rows)
                        print(f"{PIN_RESULT_REPORT}{result}")
                        print(f"Pinned pane {session.session_id}: "
                              f"{current_width} -> {session.grid_size.width} "
                              f"cols (target {target_cols}, {result})")
                        return True

                    # Not a plain 2-pane split: only set the panel's preferred
                    # size and keep the frame (the pre-XACA-1988 behaviour).
                    session.preferred_size = iterm2.util.Size(
                        target_cols, _stable_height(session, min_rows))
                    saved_frame = await window.async_get_frame()
                    await tab.async_update_layout()
                    await window.async_set_frame(saved_frame)
                    print(f"{PIN_RESULT_REPORT}unpinned")
                    print(f"Resized pane {session.session_id}: "
                          f"{current_width} -> {target_cols} cols "
                          f"({len(tab.sessions)}-pane tab, not pinned)")
                    return True
    print(f"Session not found: {env_session_id} (uuid: {session_uuid})", file=sys.stderr)
    return False


async def reset_all_agent_panels(connection, target_cols=None, min_rows=None):
    """Reset ALL agent panel panes across all windows to the target width.

    Iterates through every tab in every window. For tabs with exactly 2 panes,
    pins the narrower pane (the agent panel) to target_cols and gives the wider
    pane the rest (pin_agent_panel). Processes one tab at a time to avoid
    cascading. Width precedence matches resize-pane: an explicit target_cols
    wins and is stored on each pinned pane; otherwise each pane's stored
    width; otherwise env > default (XACA-1673).
    """
    g = resolve_window_geometry()
    explicit = target_cols is not None
    if min_rows is None:
        min_rows = g.rows
    app = await iterm2.async_get_app(connection)
    fixed = 0
    skipped = 0
    failed = 0

    for window in app.windows:
        for tab in window.tabs:
            agent, main = split_panes(tab)
            if agent is None:
                continue  # skip tabs without a 2-pane split
            if explicit:
                await _store_panel_target_cols(agent, target_cols)
                tab_target = target_cols
            else:
                tab_target = await _panel_target_cols(agent, g.panel_cols)
            result = await pin_agent_panel(app, window, tab, agent, main,
                                           tab_target, min_rows)
            if result == "ok":
                skipped += 1
                continue
            if result == "pinned":
                fixed += 1
            else:
                failed += 1
            # Small delay between tabs to let iTerm2 settle
            await asyncio.sleep(0.1)

    print(f"Reset {fixed} panels, {skipped} already correct, {failed} not pinned")


async def _is_agent_panel(session):
    """True when a session is a known agent panel (watch-panels only).

    watch-panels runs unattended, so unlike the manual reset-panels it does not
    trust "the narrower pane of any 2-pane tab". It needs the marker variable
    split-agent-panel sets, or the Agent Panel profile (panels made before the
    marker existed).
    """
    for name, wanted in ((AGENT_PANEL_MARK_VAR, "1"),
                         ("profileName", AGENT_PANEL_PROFILE)):
        try:
            if await session.async_get_variable(name) == wanted:
                return True
        except Exception:
            pass
    return False


async def _panel_target_cols(session, default, store_default=False):
    """The width THIS panel should be pinned to.

    split-agent-panel stores the width it resolved from its own environment
    in AGENT_PANEL_COLS_VAR. The panel's watchdog resolves the same variable
    from the same profile, so the shared watcher must use the per-panel value:
    a watcher-wide target would fight any panel whose
    ITERM2_TEAM_PANEL_COLS differs from the env the watcher started with.
    Panels without a valid stored width (profile-only, made before the marker)
    fall back to the caller's default. With store_default the fallback is
    then stored (PR #1463 advisory): otherwise the watchdog (panel env) and
    the watcher (its own default) could each fall back to a different width
    and re-pin the same unstored panel back and forth. The first one to run
    decides; everyone after reads the same stored value.
    """
    try:
        raw = await session.async_get_variable(AGENT_PANEL_COLS_VAR)
    except Exception:
        return default
    text = str(raw).strip() if raw is not None else ""
    if _DIGITS_RE.match(text) and GEOMETRY_MIN <= int(text) <= GEOMETRY_MAX:
        return int(text)
    if store_default:
        await _store_panel_target_cols(session, default)
    return default


async def _store_panel_target_cols(session, cols):
    """Record the panel's target width on the panel. Never raises."""
    try:
        await session.async_set_variable(AGENT_PANEL_COLS_VAR, str(cols))
    except Exception:
        pass


async def pin_marked_agent_panels(app, target_cols, min_rows, stuck):
    """One watch-panels pass: pin every marked agent panel. Returns #pinned.

    Each panel is pinned to its own stored width (_panel_target_cols);
    target_cols is only the fallback for panels without one.
    `stuck` maps tab_id -> the (agent, main) widths a pin last failed at, so a
    layout that cannot converge is not retried until its size changes again
    (no event storm from our own failed attempts).
    """
    pinned = 0
    for window in list(app.windows):
        for tab in list(window.tabs):
            agent, main = split_panes(tab)
            if agent is None:
                continue
            if not await _is_agent_panel(agent):
                # The narrower pane may not be the panel (e.g. panel grew wide).
                if await _is_agent_panel(main):
                    agent, main = main, agent
                else:
                    continue
            panel_target = await _panel_target_cols(agent, target_cols,
                                                    store_default=True)
            if agent.grid_size.width == panel_target:
                stuck.pop(tab.tab_id, None)
                continue
            widths = (agent.grid_size.width, main.grid_size.width)
            if stuck.get(tab.tab_id) == widths:
                continue
            result = await pin_agent_panel(app, window, tab, agent, main,
                                           panel_target, min_rows)
            if result == "pinned":
                pinned += 1
                stuck.pop(tab.tab_id, None)
            else:
                stuck[tab.tab_id] = (agent.grid_size.width, main.grid_size.width)
                print(f"watch-panels: tab {tab.tab_id} {result} at {widths}",
                      file=sys.stderr)
    return pinned


def _open_watch_lock(path):
    """Open the lock file without following a symlink (fixed /tmp path).

    O_NOFOLLOW makes a pre-planted symlink fail with OSError instead of
    letting the truncate below clobber its target; 0o600 keeps it private.
    """
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    return os.fdopen(fd, "r+")


def _script_mtime(path=None):
    """mtime_ns of this script (or path); None when it cannot be read."""
    try:
        return os.stat(path or os.path.abspath(__file__)).st_mtime_ns
    except OSError:
        return None


def watcher_code_changed(started_mtime, path=None):
    """True when the script changed on disk since the watcher started.

    XACA-2027 (from XACA-1988-020): the singleton lock kept a watch-panels
    daemon running the old code after a tap upgrade, for as long as iTerm2
    stayed up. An unreadable file (mid-upgrade, or removed) is NOT a change:
    the watcher keeps running rather than exec'ing into nothing.
    """
    current = _script_mtime(path)
    return started_mtime is not None and current is not None and current != started_mtime


def _restart_watcher(lock):
    """Replace this process with a fresh watch-panels on the new code.

    The lock is closed first so the new image can take it (Python fds are
    not inherited across exec anyway, PEP 446). argv is rebuilt from this
    process's own flags, so --target-cols/--min-rows survive the restart.
    """
    print("watch-panels: script changed on disk, restarting on the new code",
          flush=True)
    try:
        lock.close()
    except Exception:
        pass
    os.execv(sys.executable,
             [sys.executable, os.path.abspath(__file__)] + sys.argv[1:])


def _acquire_watch_lock(path=WATCH_LOCK_PATH):
    """Take the watch-panels singleton lock; return the open file or None."""
    import fcntl
    try:
        fh = _open_watch_lock(path)
    except OSError as e:
        print(f"watch-panels: cannot open lock {path}: {e}", file=sys.stderr)
        return None
    try:
        fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        fh.close()
        return None
    fh.seek(0)
    fh.truncate()
    # pid, then the code mtime it runs (XACA-2027: shows a stale daemon).
    fh.write(f"{os.getpid()}\n{_script_mtime()}\n")
    fh.flush()
    return fh


def panel_watcher_running(path=WATCH_LOCK_PATH):
    """True when some process holds the watch-panels lock."""
    import fcntl
    try:
        fh = _open_watch_lock(path)
    except OSError:
        return False
    try:
        fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return True
    else:
        fcntl.flock(fh, fcntl.LOCK_UN)
        return False
    finally:
        fh.close()


def ensure_panel_watcher(environ=None):
    """Start `--action watch-panels` detached unless one is running (XACA-1988).

    Called from split-agent-panel, which every team startup/connect script
    runs on the machine whose iTerm2 shows the window, so the watcher comes up
    with the first panel and needs no per-script wiring. Opt out with
    ITERM2_TEAM_PANEL_WATCH=0. Never raises: a missing watcher only means the
    30s watchdog in agent-panel-display.sh is the fallback.
    """
    if environ is None:
        environ = os.environ
    if str(environ.get(ENV_PANEL_WATCH, "1")).strip().lower() in ("0", "false", "no", "off"):
        return False
    try:
        if panel_watcher_running():
            return False
        with open(WATCH_LOG_PATH, "a") as log:
            subprocess.Popen(
                [sys.executable, os.path.abspath(__file__), "--action", "watch-panels"],
                stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                start_new_session=True, close_fds=True)
        return True
    except Exception as e:
        print(f"Warning: could not start watch-panels: {e}", file=sys.stderr)
        return False


async def watch_agent_panels(connection, target_cols=None, min_rows=None,
                             debounce=0.5, sweep_interval=30.0):
    """Keep every agent panel at target_cols as windows resize (XACA-1988).

    Event-driven: a VariableMonitor on every session's `columns` wakes the
    loop when any pane changes width (a Yosei client resizing the window,
    a manual drag, a new split). Events are debounced until quiet for
    `debounce` seconds, then one pass pins every marked panel. A sweep also
    runs every `sweep_interval` seconds in case an event is missed.

    Our own pins change `columns` too; the pass after them finds every panel
    at target and does nothing, so the loop settles. Singleton via flock on
    WATCH_LOCK_PATH; returns False if another watcher holds it. Exits when
    iTerm2 closes the API connection. Re-execs itself when this script
    changes on disk (a tap upgrade, XACA-2027), checked after every pass.
    """
    g = resolve_window_geometry()
    if target_cols is None:
        target_cols = g.panel_cols
    if min_rows is None:
        min_rows = g.rows
    lock = _acquire_watch_lock()
    if lock is None:
        print("watch-panels: already running")
        return False
    code_mtime = _script_mtime()
    app = await iterm2.async_get_app(connection)
    stuck = {}
    print(f"watch-panels: pid {os.getpid()} holding panels at {target_cols} cols",
          flush=True)
    async with iterm2.VariableMonitor(
            connection, iterm2.VariableScopes.SESSION, "columns", "all") as mon:
        while True:
            await pin_marked_agent_panels(app, target_cols, min_rows, stuck)
            if watcher_code_changed(code_mtime):
                _restart_watcher(lock)
            try:
                await asyncio.wait_for(mon.async_get(), timeout=sweep_interval)
                got_event = True
            except asyncio.TimeoutError:
                got_event = False  # periodic sweep
            while got_event:  # debounce: wait for the resize to finish
                try:
                    await asyncio.wait_for(mon.async_get(), timeout=debounce)
                except asyncio.TimeoutError:
                    break
            # Refresh on the sweep path too, so a missed event does not
            # leave the sweep reading stale grid sizes.
            try:
                await app.async_refresh()
            except Exception:
                pass


async def set_default_profile_font(connection, font_spec):
    """Set the Normal Font on iTerm2's built-in 'Default' profile.

    Team agent tabs are created without an explicit --profile, so they inherit
    Default. Calling this once at install time ensures every future agent tab
    uses the intended font/size without per-tab overrides.
    """
    all_profiles = await iterm2.PartialProfile.async_query(connection)
    for p in all_profiles:
        if p.name == "Default":
            full = await p.async_get_full_profile()
            if full.normal_font != font_spec:
                await full.async_set_normal_font(font_spec)
                print(f"Set Default profile font to '{font_spec}'")
            else:
                print(f"Default profile font already '{font_spec}'")
            return True
    print("Default profile not found", file=sys.stderr)
    return False


async def set_session_font(connection, font_spec):
    """Set the font for the current session (identified by ITERM_SESSION_ID env var).

    font_spec: Font name and size, e.g. "FiraCodeNFM-Light 8"
    """
    import os
    app = await iterm2.async_get_app(connection)
    env_session_id = os.environ.get("ITERM_SESSION_ID", "")
    if not env_session_id:
        print("No ITERM_SESSION_ID set", file=sys.stderr)
        return False

    session_uuid = extract_session_uuid(env_session_id)

    for window in app.windows:
        for tab in window.tabs:
            for session in tab.sessions:
                if session.session_id == session_uuid:
                    profile = await session.async_get_profile()
                    await profile.async_set_normal_font(font_spec)
                    print(f"Set font to '{font_spec}' for session {session.session_id}")
                    return True
    print(f"Session not found: {env_session_id} (uuid: {session_uuid})", file=sys.stderr)
    return False


async def main_async(args):
    """Main async function."""
    # Pre-flight check: verify iTerm2 is actually running before attempting
    # API connection. Without this, async_create() hangs indefinitely when
    # iTerm2 is not running, which can cascade into a runaway process loop.
    if not is_iterm2_running():
        print("Error: iTerm2 is not running. Start iTerm2 and try again.", file=sys.stderr)
        sys.exit(1)

    if not check_iterm2_python_api():
        print("Error: iTerm2 Python API is not enabled.", file=sys.stderr)
        print("Enable via: iTerm2 → Settings → General → Magic → Enable Python API", file=sys.stderr)
        print("Or run: defaults write com.googlecode.iterm2 EnableAPIServer -bool true", file=sys.stderr)
        print("Then restart iTerm2.", file=sys.stderr)
        sys.exit(1)

    # Establish connection with a 5-second timeout. If iTerm2 is running but
    # its API socket is not ready (e.g. mid-restart), we exit cleanly rather
    # than hanging indefinitely.
    connection = None
    try:
        connection = await asyncio.wait_for(
            iterm2.Connection.async_create(),
            timeout=5.0
        )
    except asyncio.TimeoutError:
        print("Warning: Timed out connecting to iTerm2 API (5s).", file=sys.stderr)
    except Exception as e:
        print(f"Warning: iTerm2 API connection failed: {e}", file=sys.stderr)

    # If the API is unavailable, fall back to pure AppleScript for create-tab
    if not connection:
        if args.action == "create-tab":
            print("Using AppleScript-only fallback for tab creation...")
            if args.initial_url:
                _warn_loud(
                    f"⚠️  iTerm2 API unavailable: the tab uses the shared {args.profile!r} "
                    f"profile URL, not {args.initial_url} (UNVERIFIED)."
                )
            tab = await _create_tab_applescript(None, None, args.profile, args.tab_name, args.command, args.window_title)
            if tab is None:
                sys.exit(1)

            # AppleScript succeeded.  Try to reconnect the Python API so we can
            # back-fill user.tab_name on the newly created tab — this lets later
            # select-tab and split-agent-panel calls find the tab by name.
            # Simple retry: up to 5 attempts, 1 s apart.  Give up silently if
            # the API is still unavailable (the tab still exists, lookups will
            # fall back to titleOverride / session-name strategies).
            if args.tab_name:
                reconnected = None
                for _retry in range(5):
                    await asyncio.sleep(1)
                    try:
                        reconnected = await asyncio.wait_for(
                            iterm2.Connection.async_create(),
                            timeout=3.0
                        )
                        break
                    except Exception:
                        pass

                if reconnected:
                    try:
                        app = await iterm2.async_get_app(reconnected)
                        # Walk all tabs in all windows to find the newly created one.
                        # We identify it by titleOverride or session name matching
                        # args.tab_name (AppleScript set the session name above).
                        # Skip tabs that already have user.tab_name set — they are
                        # pre-existing tabs with the same display name, not the new one.
                        # Collect all candidates first, then pick the last one (newest).
                        candidates_found = []
                        for window in app.windows:
                            for candidate in window.tabs:
                                matched = False
                                already_labelled = False
                                try:
                                    existing = await candidate.async_get_variable("user.tab_name")
                                    if existing == args.tab_name:
                                        already_labelled = True
                                except Exception:
                                    pass
                                if already_labelled:
                                    continue
                                try:
                                    ov = await candidate.async_get_variable("titleOverride")
                                    if ov == args.tab_name:
                                        matched = True
                                except Exception:
                                    pass
                                if not matched and candidate.current_session:
                                    try:
                                        sn = await candidate.current_session.async_get_variable("name")
                                        if sn == args.tab_name:
                                            matched = True
                                    except Exception:
                                        pass
                                if matched:
                                    candidates_found.append(candidate)
                        # Use the last match — iTerm2 appends new tabs at the end.
                        if candidates_found:
                            target = candidates_found[-1]
                            try:
                                await target.async_set_variable("user.tab_name", args.tab_name)
                                print(f"Back-filled user.tab_name='{args.tab_name}' after AppleScript tab creation")
                            except Exception as _e:
                                print(f"Warning: could not back-fill user.tab_name: {_e}", file=sys.stderr)
                    except Exception as _e:
                        print(f"Warning: API reconnect succeeded but backfill failed: {_e}", file=sys.stderr)
                else:
                    print(f"Warning: iTerm2 API unavailable after AppleScript tab creation — user.tab_name not set", file=sys.stderr)
            return
        else:
            print("Error: iTerm2 API unavailable and no fallback for this action.", file=sys.stderr)
            sys.exit(1)

    if args.action == "create-window":
        await find_or_create_window(connection, args.window_title, args.profile)

    elif args.action == "init-team-window":
        # Initialize team window - call this FIRST in startup scripts
        await init_team_window(connection, args.window_title)

    elif args.action == "create-tab":
        await create_tab_in_window(
            connection,
            args.window_title,
            args.profile,
            args.tab_name,
            args.command,
            initial_url=args.initial_url,
        )

    elif args.action == "set-title":
        if args.window_id:
            await set_window_title(connection, args.window_id, args.window_title)
        else:
            await set_current_window_title(connection, args.window_title)

    elif args.action == "select-tab":
        await select_tab_by_name(connection, args.window_title, args.tab_name)

    elif args.action == "split-agent-panel":
        await split_agent_panel(connection, args.window_title, args.tab_name, args.command)

    elif args.action == "resize-pane":
        target = int(args.target_cols) if args.target_cols else None
        min_rows = int(args.min_rows) if args.min_rows else None
        await resize_pane_by_env(connection, target, min_rows)

    elif args.action == "set-font":
        font_name = args.font or "FiraCodeNFM-Light 8"
        await set_session_font(connection, font_name)

    elif args.action == "set-default-font":
        font_name = args.font or "FiraCodeNFM-Reg 10"
        await set_default_profile_font(connection, font_name)

    elif args.action == "reset-panels":
        target = int(args.target_cols) if args.target_cols else None
        min_rows = int(args.min_rows) if args.min_rows else None
        await reset_all_agent_panels(connection, target, min_rows)

    elif args.action == "watch-panels":
        target = int(args.target_cols) if args.target_cols else None
        min_rows = int(args.min_rows) if args.min_rows else None
        await watch_agent_panels(connection, target, min_rows)

    elif args.action == "list-windows":
        app = await iterm2.async_get_app(connection)
        print("Windows:")
        for window in app.windows:
            user_title = None
            try:
                user_title = await window.async_get_variable("user.window_title")
            except Exception:
                pass
            tabs = len(window.tabs) if window.tabs else 0
            print(f"  ID: {window.window_id}, User Title: {user_title}, Tabs: {tabs}")


def main():
    parser = argparse.ArgumentParser(
        description="iTerm2 Window Manager",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Team window geometry (XACA-1673):\n"
            f"  {ENV_MAIN_COLS:<24} main pane width at split   (default {DEFAULT_MAIN_COLS})\n"
            f"  {ENV_PANEL_COLS:<24} agent panel width          (default {DEFAULT_PANEL_COLS})\n"
            f"  {ENV_ROWS:<24} window rows                (default {DEFAULT_ROWS})\n"
            f"  Integers {GEOMETRY_MIN}-{GEOMETRY_MAX}; an invalid value warns and uses the default.\n"
            "  Main width applies when a window is split; existing windows keep theirs.\n"
            "  Panels narrower than ~24 cols wrap the usage bar and labels.\n"
            "  Precedence for resize-pane/reset-panels/watch-panels: --target-cols/--min-rows > env > default.\n"
            "\n"
            "Fixed-width agent panel (XACA-1988):\n"
            f"  The panel stays at exactly ${ENV_PANEL_COLS} cols; the main pane takes any\n"
            "  extra width when a window is resized (e.g. a Yosei iPad/iPhone client).\n"
            "  split-agent-panel starts one detached watch-panels daemon that re-pins\n"
            f"  panels within ~1s of a resize. {ENV_PANEL_WATCH}=0 disables the auto-start."
        ),
    )
    parser.add_argument("--window-title", "-t", help="Window title to find or set")
    parser.add_argument("--window-id", "-i", help="Window ID (for set-title action)")
    parser.add_argument("--profile", "-p", help="iTerm2 profile to use")
    parser.add_argument("--tab-name", "-n", help="Name for the new tab")
    parser.add_argument("--command", "-c", help="Command to execute in the tab")
    parser.add_argument("--url", "-u", help="(deprecated) URL for agent panel")
    parser.add_argument(
        "--initial-url",
        help="create-tab: per-tab 'Initial URL' override for a browser profile "
             "(XACA-1638; the shared profile is not modified)",
    )
    parser.add_argument("--target-cols", help=f"Target column width for resize-pane action (default: {DEFAULT_PANEL_COLS}, override with ${ENV_PANEL_COLS})")
    parser.add_argument("--min-rows", help=f"Minimum row height; only grows pane if shorter (default: {DEFAULT_ROWS}, override with ${ENV_ROWS})")
    parser.add_argument("--font", "-f", help="Font spec for set-font action (e.g. 'FiraCodeNFM-Light 8')")
    parser.add_argument(
        "--action", "-a",
        choices=["create-window", "init-team-window", "create-tab", "set-title", "select-tab", "split-agent-panel", "resize-pane", "reset-panels", "watch-panels", "set-font", "set-default-font", "list-windows"],
        default="create-window",
        help="Action to perform (init-team-window should be called FIRST in startup scripts, select-tab after all tabs created)"
    )

    args = parser.parse_args()

    if args.action in ["create-window", "init-team-window", "create-tab", "set-title", "select-tab", "split-agent-panel"] and not args.window_title:
        parser.error("--window-title is required for this action")

    if args.action in ["select-tab", "split-agent-panel"] and not args.tab_name:
        parser.error("--tab-name is required for this action")

    if args.action == "split-agent-panel" and not args.command:
        parser.error("--command is required for split-agent-panel action")

    try:
        asyncio.run(main_async(args))
    except Exception as e:
        print(f"Error: {e}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
