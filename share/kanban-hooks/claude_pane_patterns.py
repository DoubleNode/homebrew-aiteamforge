"""XACA-1990-001: THE table of Claude Code screen and process strings the orchestrator reads.

Stdlib only, py3.9-safe, pure (no tmux, no ps: callers pass the text). kanban-hooks/*.py is mirrored to the tap by
sync-tap.sh's glob.

ONE TABLE, TWO LANGUAGES. Every Claude Code pane string the orchestrator relies on lives here, and kb-nudge's zsh table
`_KB_NUDGE_PANE_PATTERNS` (kanban-helpers.sh and its tap template) holds the same dialog/busy rows.
tests/test_xaca1990_pane_probe.py fails if the three drift apart. A Claude Code UI change is one edit here plus the same
edit in that zsh array, caught by that test if only one moves. Users of this table:
  - orchestrator_state.pane_idle   (XACA-1875 window close: a dialog or a running turn keeps the window open)
  - orchestrator_monitor's probe   (XACA-1990: ITEM_AT_PROMPT, ITEM_HUNG_BACKGROUND, BUSY_BACKGROUND)
  - kb-nudge                       (XACA-1880-005: refuses a dialog or a busy pane, via its zsh copy)

VERSION PIN. CLAUDE_CODE_VERSION names the Claude Code release whose real screens the fixture
tests/fixtures/xaca-1990/claude-code-<version>/ was captured from (one file per screen, named <class>-<what>.txt, class
dialog | busy | idle). Both classifiers (classify_tail here and kb-nudge's _kb_nudge_pane_state) must agree with every
file. When Claude Code changes a screen, capture the new one into a new claude-code-<new version>/ directory, bump
CLAUDE_CODE_VERSION, and fix the rows until the test is green again.

CLASSES
  dialog  extended regexes, matched case-insensitively on the bottom SCAN_LINES lines of a pane: an interactive dialog is
          open and nothing moves until someone answers it (S4: permission, effort floor, damage-control confirmations).
          A damage-control `ask` renders as Claude Code's own permission dialog, so `Do you want to proceed?` and
          `Esc to cancel` catch it; the two reason rows (S12) also catch one whose footer has scrolled off.
  busy    extended regexes, same matching: a turn is running.
PROCESS STRINGS (ps -o command=)
  TOOL_SHELL_MARKER  a Bash-tool command: Claude Code runs every Bash call (foreground or run_in_background) as
                     `/bin/zsh -c source ~/.claude/shell-snapshots/snapshot-zsh-<id>.sh ...`, a direct child of the
                     `claude` process. MCP servers, also children of claude, never carry it.
  CLAUDE_COMMANDS    basenames of argv[0] that are the Claude Code CLI itself.
"""
import re

CLAUDE_CODE_VERSION = "2.1.346"

PANE_PATTERNS = {
    "dialog": ("Enter to select", "Esc to cancel", r"Do you want to proceed\?", "Do you want to (make this edit|create|allow)",
               "About to (merge|cut)", "at (low|medium) effort", "Permanently deletes a stash",
               "Discards uncommitted changes"),
    "busy": ("esc to interrupt",),
}

# = kb-nudge's marker / rule / chrome rows (the drift test compares them too)
PROMPT_MARKERS = ("❯", ">")          # literal prefix of the input line
RULE_CHARS = ("─", "━")              # repeated 3+ times: a full-width rule (the input box's borders, a dialog's top)
# literal prefixes of lines that are never part of a dialog, even inside the dialog region: the status line, the mode
# footer, the fleet mod band (agents / inbox / plan / ticket lamps) and transcript lines (PR #1493 test review)
CHROME_PREFIXES = ("└─[", "⏵⏵", "◎ ", "✉ ", "◔ ", "▣ ", "⏺", "⎿")
# literal prefixes of a dialog's footer row (the selection hint under a menu / permission prompt)
DIALOG_FOOTERS = ("Enter to select", "Esc to cancel")

SCAN_LINES = 12                      # = kb-nudge's _KB_NUDGE_SCAN_LINES: the bottom of the pane, not its scrollback
TOOL_SHELL_MARKER = "shell-snapshots/snapshot-"
CLAUDE_COMMANDS = ("claude",)
# an npm-installed CLI runs as `node <prefix>/bin/claude` or `node .../@anthropic-ai/claude-code/cli.js`
SCRIPT_HOSTS = ("node", "bun")
CLAUDE_PACKAGE = "@anthropic-ai/claude-code/"
_FRAME = "│╭╮╰╯  \t"


def strip_frame(line):
    """The line without box-drawing sides/corners, non-breaking spaces and surrounding whitespace."""
    return str(line).strip(_FRAME)


def bottom_lines(tail, n=SCAN_LINES):
    """The last n lines of a capture-pane tail, after dropping trailing blank (or frame-only) lines."""
    lines = str(tail).splitlines()
    while lines and not strip_frame(lines[-1]):
        lines.pop()
    return lines[-n:] if n else lines


def _is_rule(stripped):
    return any(stripped.startswith(c * 3) for c in RULE_CHARS)


def _is_input_line(stripped):
    """The input box's prompt line (`❯`, `❯ typed text`), NOT a dialog option (`❯ 1. Yes`)."""
    for m in PROMPT_MARKERS:
        if stripped == m or stripped.startswith(m + " ") or stripped.startswith(m + " "):
            return not re.match(r"\d+\.", strip_frame(stripped[len(m):]))
    return False


def _is_option_line(stripped):
    """A dialog menu's selected option (`❯ 1. Yes`): a prompt marker followed by `<digits>.`."""
    for m in PROMPT_MARKERS:
        if stripped.startswith(m) and re.match(r"\d+\.", strip_frame(stripped[len(m):])):
            return True
    return False


def dialog_region(bottom):
    """Pure -> the bottom lines a dialog row may match (PR #1493 test review: free text in the inbox lamp, the ticket
    band or the transcript must never read as a dialog).

    Claude Code draws a dialog BELOW a full-width rule and REPLACES the input box with it. So:
      - the last rule closes an input box (the first non-blank line after the rule before it is a prompt line): no
        dialog is open -> [] (everything above the box is transcript and mod band; below it, status line and footer);
      - two or more rules, not an input box: the dialog is what follows the rule before the last one (a framed
        dialog: its top border, body, bottom border);
      - ONE visible rule with non-chrome lines after it: it is a dialog's top border, the dialog follows it;
      - ONE visible rule with only chrome after it: it is a BOTTOM border whose top scrolled out of the scan window
        (a dialog taller than SCAN_LINES; PR #1493 test re-review). It closes a dialog only when the last non-blank
        line above it is a dialog STRUCTURE row: a selected option (`❯ 1.`) or a footer row (DIALOG_FOOTERS); the
        dialog body is then everything above it (advisory 018: anywhere-above let a draft line that merely starts
        with footer words count). Otherwise it closes the input box (its prompt line just above, or a tall unsent draft
        whose `❯` line scrolled off: PR #1493 review/test advisories 016/017) -> [];
      - no rule: the whole bottom (a dialog whose top scrolled off and that has no bottom border);
    and chrome lines (CHROME_PREFIXES) are dropped every time. kb-nudge's _kb_nudge_dialog_region is the zsh copy."""
    s = [strip_frame(x) for x in bottom]
    chrome = [x.startswith(CHROME_PREFIXES) for x in s]
    rules = [i for i, x in enumerate(s) if _is_rule(x)]
    lo, hi = 0, len(s)
    if len(rules) > 1:
        inner = [x for x in s[rules[-2] + 1:rules[-1]] if x]
        if inner and _is_input_line(inner[0]):
            return []
        lo = rules[-2] + 1
    elif rules:
        r = rules[0]
        if any(s[i] and not chrome[i] for i in range(r + 1, len(s))):
            lo = r + 1
        else:
            above = [x for x in s[:r] if x]
            if not above or _is_input_line(above[-1]):
                return []
            if not (_is_option_line(above[-1]) or above[-1].startswith(DIALOG_FOOTERS)):
                return []
            hi = r
    return [bottom[i] for i in range(lo, hi) if not chrome[i]]


def classify_tail(tail):
    """Pure -> (cls, line). cls: unreadable (tail None) | dialog | busy | quiet. line: for dialog, the FIRST line of the
    dialog region (dialog_region) that matches a dialog row (the dialog's first line on screen); for busy, the first
    bottom line that matches a busy row; else None.
    A dialog wins over busy: a running turn that opened a permission prompt is waiting on a human, not working.
    orchestrator_state.pane_idle deliberately still matches the dialog rows on the WHOLE tail: there a false dialog only
    keeps a window open, while a missed one would close a window that is waiting on a human."""
    if tail is None:
        return "unreadable", None
    bottom = bottom_lines(tail)
    for cls, lines in (("dialog", dialog_region(bottom)), ("busy", bottom)):
        regs = [re.compile(p, re.I) for p in PANE_PATTERNS[cls]]
        for line in lines:
            if any(r.search(line) for r in regs):
                return cls, strip_frame(line)
    return "quiet", None


def is_tool_shell(command):
    """ps command line of a Claude Code Bash-tool shell."""
    return TOOL_SHELL_MARKER in str(command or "")


def is_claude(command):
    """ps command line of the Claude Code CLI: argv[0] basename `claude` (native install), or an interpreter
    (node / bun) whose argv[1] is the CLI: basename `claude`, or a script under the @anthropic-ai/claude-code package
    (npm install; PR #1493 review). Any other node process (an MCP server) is not claude."""
    parts = str(command or "").split()
    if not parts:
        return False
    if parts[0].rsplit("/", 1)[-1] in CLAUDE_COMMANDS:
        return True
    if parts[0].rsplit("/", 1)[-1] in SCRIPT_HOSTS and len(parts) > 1:
        return parts[1].rsplit("/", 1)[-1] in CLAUDE_COMMANDS or CLAUDE_PACKAGE in parts[1]
    return False
