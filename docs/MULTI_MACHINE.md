# Multi-Machine Setup Guide

**Watch several Macs from one dashboard, and connect to a team running on another Mac**

---

## Table of Contents

- [Overview](#overview)
- [Tailscale Setup](#tailscale-setup)
- [Server Configuration](#server-configuration)
- [Client Configuration](#client-configuration)
- [Securing the Server](#securing-the-server)
- [Connecting to a Team on Another Mac](#connecting-to-a-team-on-another-mac)
- [Cockpit Install](#cockpit-install)
- [Fleet Monitor API](#fleet-monitor-api)
- [Fleet System Names](#fleet-system-names)
- [Troubleshooting Network Issues](#troubleshooting-network-issues)

---

## Overview

There are two independent multi-machine features:

| Feature | What it does |
|---------|--------------|
| **Fleet Monitor** | A web server on one Mac. Each Mac reports to it, and its dashboard shows machines, sessions and work in progress |
| **Remote connect** | `<team>-connect.sh <host>` opens a team that is running on another Mac, over SSH |

Neither one synchronizes kanban boards. Each board lives on the Mac that runs the team. Fleet Monitor shows what machines report to it; it does not merge boards or write them back.

### Fleet Monitor modes

The setup wizard offers three choices:

| Choice | Result on this Mac |
|--------|--------------------|
| 1. Skip (default) | No dashboard server and no status reporting |
| 2. New Server | Runs the dashboard server on port 3000 and reports to itself |
| 3. Connect | Reports to an existing server; runs no dashboard |

```
  Mac A (server)                      Mac B (connect)
  Fleet Monitor :3000  <── HTTP ───   fleet reporter, every 60 seconds
  fleet reporter (reports to itself)
```

The **fleet reporter** is a LaunchAgent (`com.aiteamforge.fleet-reporter`) that runs every 60 seconds. It is installed even when you choose Skip, because it also delivers cross-machine `kb-msg` messages.

---

## Tailscale Setup

Tailscale is one way to let your Macs reach each other without port forwarding. Any network in which they can reach each other also works.

1. Install Tailscale on each Mac: <https://tailscale.com/download>
2. Sign in on each Mac with the same account.
3. Check that they see each other:

   ```bash
   tailscale status
   ```

4. Optional: enable **MagicDNS** in the Tailscale admin console so you can use machine names instead of IP addresses.

Each team's LCARS dashboard has its own bind control. See [LCARS-NETWORK-BINDING.md](LCARS-NETWORK-BINDING.md) for how to reach a team dashboard from another machine.

### Tailscale Funnel: check it after setup

**Tailscale Funnel publishes a service to the public internet, not just to your tailnet.**

If Tailscale is installed when you choose New Server or Connect, setup writes `~/aiteamforge/tailscale-funnel-restore.sh` and a LaunchAgent (`~/Library/LaunchAgents/com.aiteamforge.tailscale-funnel.plist`) that runs it at login. When Tailscale is signed in and Funnel is enabled for your account, setup also configures Funnel without asking. The script can publish team LCARS dashboards as well.

After setup, look at what is published:

```bash
tailscale funnel status
```

To turn it off:

```bash
launchctl unload ~/Library/LaunchAgents/com.aiteamforge.tailscale-funnel.plist
rm ~/Library/LaunchAgents/com.aiteamforge.tailscale-funnel.plist
tailscale funnel reset
```

`tailscale funnel reset` removes all Funnel routes on the Mac, including any you added yourself.

---

## Server Configuration

Pick a Mac that is usually on.

### Set up

```bash
aiteamforge setup
```

At the Fleet Monitor question, choose **2) New Server**. Setup copies the server into `~/aiteamforge/fleet-monitor/server/`, installs its Node packages, and installs the LaunchAgent `~/Library/LaunchAgents/com.aiteamforge.fleet-monitor.plist`, which starts the server at login and restarts it if it dies.

Then [set an access key](#securing-the-server) before other machines can reach it.

### Verify

```bash
curl http://localhost:3000/api/health
```

The response contains `"status":"operational"`, the uptime, and the number of machines and teams tracked. Open the dashboard at `http://localhost:3000`, or from another Mac at `http://<server-host>:3000`.

### Manage

The launchd label inside the server's plist is `com.devteam.fleet-monitor`.

```bash
aiteamforge status
aiteamforge start fleet

# Restart the server
launchctl kickstart -k gui/$(id -u)/com.devteam.fleet-monitor

# Stop it until you load it again
launchctl unload ~/Library/LaunchAgents/com.aiteamforge.fleet-monitor.plist

# Start it again
launchctl load ~/Library/LaunchAgents/com.aiteamforge.fleet-monitor.plist
```

Use the `launchctl` commands to stop or restart: launchd restarts a server that is only killed.

Logs:

| Started by | Log |
|------------|-----|
| LaunchAgent | `~/aiteamforge/logs/fleet-monitor.log` and `fleet-monitor.error.log` |
| `aiteamforge start fleet` | `/tmp/fleet-monitor.log` |

To use another port, set `FLEET_MONITOR_PORT` when you run setup, and use that port in every client's server URL.

---

## Client Configuration

```bash
aiteamforge setup
```

At the Fleet Monitor question, choose **3) Connect** and enter the server URL without a path, for example `http://<server-host>:3000`.

Setup writes `~/.aiteamforge/fleet-config.json`:

```json
{
  "mode": "client",
  "centralServer": {
    "enabled": true,
    "apiEndpoint": "http://<server-host>:3000/api/status",
    "authToken": ""
  },
  "localServer": { "enabled": false, "port": 3000 },
  "reporting": { "interval": 60 },
  "dashboardGroup": ""
}
```

If the server has an access key, [give it to this Mac](#securing-the-server).

A client runs no server of its own. Check the reporter:

```bash
launchctl list com.aiteamforge.fleet-reporter
tail -20 ~/aiteamforge/logs/fleet-reporter.log
tail -20 ~/aiteamforge/logs/fleet-reporter.error.log
```

On the server, the Mac appears in the dashboard and in:

```bash
curl http://localhost:3000/api/machines/list
```

A machine is flagged after 2 minutes without a report and shown offline after 3 minutes.

---

## Securing the Server

**Without an access key, the server accepts writes from anyone who can reach its port.** This includes the reporting endpoint `POST /api/status` and the administrative routes (dashboards, epics, stored integration credentials, machine nicknames). The server listens on all network interfaces. Most read requests, including the dashboard, need no key even when one is set. Token reports, encrypted vault secrets, `kb-msg` messages, notification settings and CI fallback switches do need it. **The names and details of stored credentials can be read without a key**, though not the secret values.

Two environment variables on the **server** control this:

| Variable | Protects |
|----------|----------|
| `FLEET_AUTH_TOKEN` | Reporting and other machine-to-machine writes. Also the administrative routes while `FLEET_ADMIN_TOKEN` is unset |
| `FLEET_ADMIN_TOKEN` | Administrative routes, so that a reporting machine cannot use them |

A blank value counts as unset.

### Set the key on the server

Generate a key (`openssl rand -hex 32` produces a suitable one) and add it to the server's LaunchAgent. `read -rs` waits for you to paste the key and press Return, and keeps it out of your shell history:

```bash
read -rs FLEET_KEY
/usr/libexec/PlistBuddy \
  -c "Add :EnvironmentVariables:FLEET_AUTH_TOKEN string $FLEET_KEY" \
  ~/Library/LaunchAgents/com.aiteamforge.fleet-monitor.plist
unset FLEET_KEY
chmod 600 ~/Library/LaunchAgents/com.aiteamforge.fleet-monitor.plist
launchctl unload ~/Library/LaunchAgents/com.aiteamforge.fleet-monitor.plist
launchctl load ~/Library/LaunchAgents/com.aiteamforge.fleet-monitor.plist
```

The key is stored in that file in plain text. Running setup again rewrites the file, so add the key again afterwards. A server started with `aiteamforge start fleet` takes the variable from your shell instead.

### Give the key to each reporting Mac

Do this on every client, and on the server itself because it reports too. Copy the key to the clipboard, then:

```bash
pbpaste | ~/aiteamforge/scripts/kb-msg-provision --fleet-token-stdin
```

This stores it in `~/.aiteamforge/fleet-config.json` without putting it in your shell history. Keys must be 16 to 512 characters from `A-Z a-z 0-9 . _ ~ + / = -`.

---

## Connecting to a Team on Another Mac

The team runs on the remote Mac. Your Mac only opens windows onto it.

Requirements:

- SSH from your Mac to `<host>` works with a key, without a password prompt
- The team is already started on `<host>` (`~/aiteamforge/<team>-startup.sh` there)
- iTerm2 and the team's connect script on your Mac

```bash
~/aiteamforge/<team>-connect.sh <host>
```

This opens an iTerm2 window with the team's LCARS tab and one tab per terminal. For project teams the host comes first:

```bash
~/aiteamforge/freelance-connect.sh <host> <client> <project>
```

With no host, or with `--local`, the script connects to the team on this Mac. Close the connection with `~/aiteamforge/<team>-disconnect.sh <host>`.

The LCARS tab loads `http://<host>:<team port>`, so the team's dashboard must be bound where your Mac can reach it. See [LCARS-NETWORK-BINDING.md](LCARS-NETWORK-BINDING.md).

---

## Cockpit Install

A Mac that only connects to teams elsewhere does not need a full install:

```bash
aiteamforge setup --cockpit-only     # --connect-only is an alias
```

It installs the connect scripts for every team and the iTerm2 support they need. The mandatory Space Dock team is still installed in full. See [Install Profiles](ARCHITECTURE.md#install-profiles) for the component list.

Typical use:

1. On the main Mac, run a full install and start the team.
2. On the other Mac, run the cockpit install.
3. From the other Mac, run `~/aiteamforge/<team>-connect.sh <host>`.

To turn a cockpit Mac into a full install, run `aiteamforge setup` again without the flag and choose `R` (Reconfigure). The default, Upgrade, skips the team and feature questions.

---

## Fleet Monitor API

Commonly used endpoints on the server:

| Method and path | Purpose |
|-----------------|---------|
| `GET /api/health` | Server status |
| `GET /api/fleet` | Fleet data |
| `GET /api/machines/list` | Known machines |
| `GET /api/machine/:machineId/history` | History for one machine |
| `GET /api/registered-teams` | Registered teams |
| `GET /api/working-items` | Work in progress |
| `GET /api/kanban-stats` | Kanban statistics |
| `POST /api/status` | Machine status report, sent by the fleet reporter |

`/api/status` accepts `POST` only.

---

## Fleet System Names

Each Mac can carry a second, human-friendly **fleet system name** next to its technical
hostname. When a Mac has one, these surfaces show it:

| Surface | What it shows | Picked up |
|---------|---------------|-----------|
| Claude Code statusline | `user@<system name> · <host>` | Within about 10 minutes after `aiteamforge upgrade` (see the cache note below) |
| tmux status line (right side) of every team station | `<system name> · <host>` | When the team's tmux session next starts (restart the team after upgrading) |
| Fleet Monitor dashboard, MACHINES card | The system name, with the hostname beside it | On the Mac's next fleet-reporter run |

A Mac **without** a system name shows its hostname on all three surfaces. Nothing needs configuring.

- **Statusline cache:** the statusline caches the lookup for 10 minutes, including a "no name"
  answer. A Mac that gets its helper after that answer was cached can take up to 10 minutes to
  show the name. `KB_FLEET_IDENTITY_CACHE_TTL_MIN` changes the window.
- **Nicknames win on the dashboard:** if you set a nickname for a machine in Fleet Monitor,
  places that show one name per machine use it ahead of the system name. The order is
  nickname, then system name, then hostname.

### Where the name comes from

The name comes from a separate identity helper and name registry. They are **not shipped in
this tap**: a fleet's naming is its own and is installed on each Mac by hand. Without them, or
if the helper fails or returns the Mac's own hostname, every surface shows the hostname.

---

## Troubleshooting Network Issues

### A client does not appear on the dashboard

On the client:

```bash
ping <server-host>
nc -zv <server-host> 3000
curl http://<server-host>:3000/api/health
tail -20 ~/aiteamforge/logs/fleet-reporter.error.log
cat ~/.aiteamforge/fleet-config.json
```

The last command shows the access key if one is stored, so do not paste its output anywhere.

Check that:

- `centralServer.apiEndpoint` points at the server and ends in `/api/status`
- If the server has an access key, this Mac has the same one. Reports without it are rejected with status 401
- The reporter is loaded: `launchctl list com.aiteamforge.fleet-reporter`
- The server's macOS firewall allows incoming connections (System Settings, Network, Firewall)

If the name does not resolve, use the server's IP address in the URL. Run `aiteamforge setup` again to change it.

### The server does not start

```bash
lsof -i :3000
tail -50 ~/aiteamforge/logs/fleet-monitor.error.log
tail -50 /tmp/fleet-monitor.log
```

If another program holds port 3000, identify it from the `lsof` output before stopping it, or choose another port with `FLEET_MONITOR_PORT`.

### Connect cannot reach a team

```bash
ssh <host> true
curl http://<host>:<team-port>/api/status
```

Find the port with `aiteamforge status` on the remote Mac. If SSH works and the request fails, check that the team is started and see [LCARS-NETWORK-BINDING.md](LCARS-NETWORK-BINDING.md).

### General checks

```bash
aiteamforge doctor --check network
tailscale status
```

See also [Troubleshooting](TROUBLESHOOTING.md), [Architecture](ARCHITECTURE.md) and the [User Guide](USER_GUIDE.md).
