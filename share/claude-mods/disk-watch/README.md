# disk-watch

Part of the AITeamForge mods marketplace (`aiteamforge-mods`). Sources live in `claude-mods/disk-watch/`.

Watches free space on the macOS data volume (`/System/Volumes/Data`). Test sessions tend to fill `/private/tmp` with scratch folders; this says so before the disk runs out.

- **Draws:** one band above the prompt, only while space is low: yellow `⚠ Disk: 8.0 GB free · /disk for details` under the warning level, red `⛔` under the critical level. Nothing at all while space is fine.
- **Alerts:** a `Disk low:` toast when free space crosses the warning level, and a `Disk critical:` toast plus a native notification when it crosses the critical level. Once per crossing: staying low, or recovering, says nothing; falling again alerts again.
- **Command:** `/disk` shows free space and the eight largest folders in `/private/tmp`; `/disk on|off|hide|show|help`.
- **Settings (`userConfig`, `/config`):** `warnGb` (default 10), `criticalGb` (default 3, held at or below `warnGb`), `intervalSec` (default 60, at least 10). A value that is not a positive number falls back to its default.
- **Calls on the host:** `df -k /System/Volumes/Data` each interval; `/bin/sh -c 'du -sk /private/tmp/* | sort -rn | head -8'` only when you run `/disk`. Read-only: it never deletes anything.
- **Turn it off:** `/disk off` (no checks, band, toasts or notifications), or the `/mods` switchboard (shared `~/.claude/mods/switches.json`). `/disk hide` hides the band only; toasts and notifications still fire. `/disk` while off still prints the reading but raises no alert; a crossing made while off alerts once the mod is on again.
- **Degrades to:** no change when `df` fails, exits non-zero or prints a row it cannot read; the last good reading stands and nothing throws.
- **Tests:** `claude plugin test claude-mods/disk-watch`; validate with `claude plugin validate claude-mods/disk-watch`.

Ported from the hand-installed `disk-watch@fleet-local-mods` (XACA-2022). After the tap release that ships this mod, retire the old copy on each Mac that had it: uninstall `disk-watch@fleet-local-mods`, remove the `fleet-local-mods` marketplace (`claude plugin marketplace remove fleet-local-mods`), then delete the `~/.claude/local-mods` folder.
