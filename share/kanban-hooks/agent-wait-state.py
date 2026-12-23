#!/usr/bin/env python3
"""agent-wait-state.py: the one record of what the Claude Code agent in each tmux pane is doing (XACA-2156, DR-003).

  agent-wait-state.py                               hook mode: one Claude Code hook event as JSON on stdin
  agent-wait-state.py read [--tmux NAME] [--pane %N]   the current state of every recorded pane, as a JSON list

STATES  working | waiting | idle | stopped | unknown. `unknown` is never written: `read` reports it for a record
        whose Claude process is gone without a SessionEnd (killed, crashed, pane closed).
FILE    ~/.aiteamforge/run/agent-state/<tmux socket name>.<pane number>.json (AGENT_WAIT_STATE_DIR overrides).
        Consumers call `read`, never the raw file: a raw `waiting` can be stale (see resolve()). The only change
        `read` makes is to save an approval it saw (see record_answer()).
CONTENT the state, the pane and times, plus what `read` needs to tell a live mark from a stale one (process id and
        start time, session id, opaque prompt ids). Never question text, tool input, tool names or terminal text.
CONTRACT this runs inside every Claude session: always exits 0, prints nothing, makes no network call, does nothing
        outside tmux. Why these events and not Notification, tmux hooks or a wrapper:
        docs/lcars-fleet-terminal/DR-003-prompt-detection-source.md.

Stdlib only, py3.9-safe.
"""
import calendar
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from claude_pane_patterns import is_claude, is_tool_shell  # noqa: E402

LOCK_WAIT_SECONDS = 1.5         # with ps's 3 s this stays inside the hook's 5 s limit; past it an event can be lost
PRUNE_AFTER_SECONDS = 7 * 86400
# Dialogs whose tool_input changes when the user answers, so only the tool can identify them.
DIALOG_TOOLS = ("AskUserQuestion", "ExitPlanMode")
# Tools that run as a tool shell under Claude, and how long after its PreToolUse such a shell may still be starting.
SHELL_TOOLS = ("Bash", "Monitor")
SHELL_START_SECONDS = 10


def state_dir():
    return os.environ.get("AGENT_WAIT_STATE_DIR") or os.path.expanduser("~/.aiteamforge/run/agent-state")


# ---------------------------------------------------------------- processes

def process_table():
    """{pid: (ppid, start time string, start epoch, command)}, or {} when ps fails. Start times are in UTC, so a
    writer and a reader in different time zones agree."""
    try:
        out = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,lstart=,command="], capture_output=True, timeout=3,
                             env={"LC_ALL": "C", "TZ": "UTC0", "PATH": "/bin:/usr/bin"}).stdout.decode("utf-8", "replace")
    except (OSError, subprocess.SubprocessError):
        return {}
    table = {}
    for line in out.splitlines():
        f = line.split(None, 7)
        if len(f) < 8:
            continue
        started = " ".join(f[2:7])
        try:
            table[int(f[0])] = (int(f[1]), started, calendar.timegm(time.strptime(started)), f[7])
        except ValueError:
            continue
    return table


def ancestors(table, pid):
    """pid and the processes above it, nearest first."""
    chain = []
    while pid in table and pid not in chain:
        chain.append(pid)
        pid = table[pid][0]
    return chain


# ---------------------------------------------------------------- transitions

def _digest(*parts):
    return hashlib.sha256("\0".join(parts).encode("utf-8", "replace")).hexdigest()[:16]


def prompt_id(event):
    """Opaque id of the prompt an event belongs to. PermissionRequest carries no tool_use_id, so the id is a digest of
    what the request and its PostToolUse share."""
    tool = str(event.get("tool_name") or "")
    if tool in DIALOG_TOOLS:
        return _digest(tool)
    return _digest(tool, json.dumps(event.get("tool_input"), sort_keys=True))


def transition(rec, event, now):
    """Pure: the record after one hook event. `base` is the state with no prompt open; any open prompt means waiting."""
    name = event.get("hook_event_name")
    agent = _digest(str(event["agent_id"])) if event.get("agent_id") else "main"
    base = rec.get("base", "idle")
    prompts = [dict(p) for p in rec.get("prompts", [])]
    starting = [c for c in rec.get("starting", []) if now - c["at"] < SHELL_START_SECONDS]

    def drop(match):
        prompts[:] = [p for p in prompts if not match(p)]

    if name == "SessionStart":
        if event.get("source") != "compact":            # compaction happens in the middle of a turn
            base, prompts = "idle", []
    elif name == "UserPromptSubmit":
        base = "working"
        drop(lambda p: p["agent"] == "main")
    elif name == "PermissionRequest":
        # "shell": a new tool shell proves this prompt was approved. True only while no other call can start one.
        own = prompt_id(event)
        alone = not prompts and all(c["id"] == own and c["agent"] == agent for c in starting)
        for p in prompts:
            p["shell"] = False
        prompts.append({"id": own, "agent": agent, "at": now, "shell": alone and event.get("tool_name") == "Bash"})
    elif name == "PreToolUse":
        if event.get("tool_name") in SHELL_TOOLS:
            for p in prompts:
                p["shell"] = False
            starting.append({"id": prompt_id(event), "agent": agent, "at": now})
    elif name == "Elicitation":
        prompts.append({"id": _digest("mcp", str(event.get("mcp_server_name"))), "agent": agent, "at": now, "shell": False})
    elif name == "ElicitationResult":
        drop(lambda p: p["id"] == _digest("mcp", str(event.get("mcp_server_name"))))
    elif name in ("PostToolUse", "PostToolUseFailure"):
        done = prompt_id(event)
        drop(lambda p: p["agent"] == agent and p["id"] == done)
        starting = [c for c in starting if (c["agent"], c["id"]) != (agent, done)]
        if agent == "main":
            base = "working"
    elif name in ("PostToolBatch", "SubagentStop"):     # every call in the batch is resolved, refused ones included
        drop(lambda p: p["agent"] == agent)
    elif name in ("Stop", "StopFailure"):
        drop(lambda p: p["agent"] == "main")
        tasks = event.get("background_tasks")
        running = isinstance(tasks, list) and any(
            isinstance(t, dict) and t.get("type") == "subagent" and t.get("status") == "running" for t in tasks)
        base = "working" if running else "idle"
    elif name == "Interrupt":                           # Escape or "No": the turn is over and its agents are gone
        base, prompts = "idle", []
    elif name == "SessionEnd":
        prompts = []
        base = "idle" if event.get("reason") in ("clear", "resume") else "stopped"
    else:
        return rec

    state = "waiting" if prompts else base
    since = rec.get("since", now) if state == rec.get("state") else now
    return dict(rec, state=state, since=since, base=base, prompts=prompts, starting=starting)


# ---------------------------------------------------------------- files

def load(path):
    try:
        with open(path, encoding="utf-8") as fh:
            rec = json.load(fh)
        return rec if isinstance(rec, dict) else {}
    except (OSError, ValueError):
        return {}


def save(path, rec):
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".tmp-")   # mkstemp creates it 0600
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(rec, fh)
        os.replace(tmp, path)
    except BaseException:
        os.unlink(tmp)
        raise


def lock(path):
    """Best effort: subagents of one session fire hooks at the same time. A stuck lock must not lose the event."""
    fh = open(path, "a")
    deadline = time.time() + LOCK_WAIT_SECONDS
    while True:
        try:
            fcntl.flock(fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fh
        except OSError:
            if time.time() > deadline:
                return fh
            time.sleep(0.01)


def prune(directory, table, now):
    """Drop week-old records whose process is gone, with their lock files."""
    for name in os.listdir(directory):
        path = os.path.join(directory, name)
        if name.endswith(".json") and now - os.path.getmtime(path) > PRUNE_AFTER_SECONDS \
                and load(path).get("pid") not in table:
            for old in (path, path[:-5] + ".lock"):
                try:
                    os.unlink(old)
                except OSError:
                    pass


def handle(event):
    pane = os.environ.get("TMUX_PANE", "")
    sock, server = (os.environ.get("TMUX", "").split(",") + [""])[:2]       # socket path, server pid, session
    sock = os.path.basename(sock)
    if not re.match(r"%\d+$", pane) or not re.match(r"[A-Za-z0-9._-]+$", sock) or not isinstance(event, dict):
        return
    directory = state_dir()
    os.makedirs(directory, mode=0o700, exist_ok=True)
    stem = os.path.join(directory, "%s.%s" % (sock, pane[1:]))
    path, now = stem + ".json", time.time()
    name, session = event.get("hook_event_name"), str(event.get("session_id") or "")

    # Whose event is this? Asked on every event, because a session id does not tell: a resumed session keeps its id in
    # a new process, and a `claude` run by the pane's agent inherits TMUX_PANE and can resume the agent's own session.
    # ps can be slow, so it runs before the lock that other hooks wait for only briefly.
    table = process_table()
    chain = ancestors(table, os.getppid())
    owners = [p for p in chain if is_claude(table[p][3])]
    if len(owners) > 1:
        return              # a `claude` run by the pane's agent; it must not speak for the pane
    if owners and server not in [str(p) for p in chain]:
        return              # the same, but its parent has exited: the pane's own agent descends from the tmux server
    with lock(stem + ".lock"):
        rec = load(path)
        if owners:
            pid, started = owners[0], table[owners[0]][1]
            same = (rec.get("pid"), rec.get("started")) == (pid, started)
            if name == "SessionEnd":
                # A goodbye can come late, when the pane already has a new session or a new process.
                recorded = table.get(rec.get("pid"))
                alive = recorded and recorded[1] == rec.get("started")
                if (same and rec.get("session") != session) or (not same and alive):
                    return
            rec = dict(rec if same else {}, v=1, pane=pane, tmux=sock, session=session, pid=pid, started=started)
            if name == "SessionStart":
                prune(directory, table, now)
        elif name == "SessionStart" or rec.get("session") != session:
            return          # ps failed and the id does not settle it: write nothing, the next event asks again
        new = transition(rec, event, now)
        if "state" in new and new != load(path):
            save(path, new)


# ---------------------------------------------------------------- reader

def resolve(rec, table):
    """The state to believe. A mark is only as good as the process behind it, and approving a prompt fires no hook."""
    state = rec.get("state")
    if state == "stopped":
        return "stopped"
    pid = rec.get("pid")
    proc = table.get(pid)
    if state not in ("working", "waiting", "idle") or not proc or proc[1] != rec.get("started") or not is_claude(proc[3]):
        return "unknown"
    if state == "waiting":
        # An approved command runs as a tool shell under Claude. One that started after the prompt opened means the
        # user has answered. Whole seconds only, so a start in the prompt's own second does not count.
        shells = [p[2] for p in table.values() if p[0] == pid and is_tool_shell(p[3])]

        def answered(prompt):
            return prompt.get("shell") and any(s > int(prompt["at"]) for s in shells)
        if all(answered(p) for p in rec.get("prompts", [])):
            return "working"
    return state


def record_answer(path, rec, now):
    """Keep an approval the reader saw. Its tool shell ends before PostToolUse is recorded; without this the pane would
    read `waiting` again in that gap. Skipped when a hook changed the record in the meantime."""
    try:
        with lock(path[:-5] + ".lock"):
            if load(path) == rec:
                save(path, dict(rec, state="working", since=now, prompts=[]))
                return now
    except OSError:
        pass                # the answer is still right for this call
    return rec.get("since")


def read(directory, tmux=None, pane=None):
    table, rows = process_table(), []
    try:
        names = sorted(os.listdir(directory))
    except OSError:
        names = []
    for name in names:
        if not name.endswith(".json") or name.startswith("."):
            continue
        path = os.path.join(directory, name)
        rec = load(path)
        if (tmux and rec.get("tmux") != tmux) or (pane and rec.get("pane") != pane) or not rec.get("pane"):
            continue
        try:
            state = resolve(rec, table)
        except (AttributeError, KeyError, TypeError, ValueError):
            state = "unknown"
        since = rec.get("since")
        if state == "working" and rec.get("state") == "waiting":
            since = record_answer(path, rec, time.time())
        rows.append({"tmux": rec.get("tmux"), "pane": rec["pane"], "state": state, "since": since})
    return rows


def main(argv):
    if argv[:1] == ["read"]:
        import argparse
        ap = argparse.ArgumentParser(prog="agent-wait-state.py read")
        ap.add_argument("--tmux", help="tmux socket name, e.g. academy")
        ap.add_argument("--pane", help="pane id, e.g. %%12")
        a = ap.parse_args(argv[1:])
        print(json.dumps(read(state_dir(), a.tmux, a.pane)))
        return 0
    try:
        handle(json.loads(sys.stdin.buffer.read().decode("utf-8", "replace")))
    except Exception:       # never hurt a session: a lost event is corrected by the next one
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
