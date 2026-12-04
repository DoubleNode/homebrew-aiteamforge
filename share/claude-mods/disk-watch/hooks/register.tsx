import { atom, read, update } from 'claude-code'
import type { EngineInterface, PluginOptions, Register } from 'claude-code'

import type { Disk } from '../types'
import { createSwitch } from './switches'
import type { SwitchIo } from './switches'

export const VOLUME = '/System/Volumes/Data'
const DEFAULTS = { warnGb: 10, criticalGb: 3, intervalSec: 60 }
const MIN_INTERVAL_S = 10

const disk = atom({ plugin: 'disk-watch', key: 'disk' } as const, null)
// 0 fine, 1 warn (under warnGb), 2 critical (under criticalGb).
const level = atom({ plugin: 'disk-watch', key: 'level' } as const, 0)
// On/off and shown/hidden live in the shared switch file (hooks/switches.ts), read by every chat.
const sw = createSwitch('disk-watch')

// BEGIN switch-io (identical in every mod; tests/test-claude-mods-switches-sync.sh keeps it so)
const switchIo = ($: EngineInterface): SwitchIo => ({
  exists: path => $.fs.exists(path),
  read: path => $.fs.read(path),
  write: (path, text) => $.fs.write(path, text),
  run: argv => $.process.run(argv, { timeoutMs: 5000 }),
  home: () => $.env.get('HOME'),
  every: (ms, fn) => $.clock.every(ms, fn),
  root: $.plugin.root,
})
// END switch-io

const HELP = [
  '/disk           free space now and the largest folders in /private/tmp',
  '/disk on|off    turn disk-watch on or off in every chat (remembered)',
  '/disk hide|show hide the band but keep watching (toasts and notifications still fire), or show it again',
  '/disk help      this text',
  'disk-watch never deletes anything.',
].join('\n')

export type Limits = { warnGb: number; criticalGb: number; everyMs: number }

const positive = (v: unknown, fallback: number) => (typeof v === 'number' && Number.isFinite(v) && v > 0 ? v : fallback)

// userConfig values, made safe: a bad number falls back to its default, the
// critical line never sits above the warning line, and the interval has a floor.
export function limitsFrom(options: PluginOptions | undefined): Limits {
  const warnGb = positive(options?.warnGb, DEFAULTS.warnGb)
  const criticalGb = Math.min(positive(options?.criticalGb, DEFAULTS.criticalGb), warnGb)
  const seconds = Math.max(MIN_INTERVAL_S, positive(options?.intervalSec, DEFAULTS.intervalSec))

  return { warnGb, criticalGb, everyMs: Math.round(seconds * 1000) }
}

const gb = (kb: number) => kb / 1024 / 1024
export const fmt = (kb: number) =>
  gb(kb) >= 10 ? `${gb(kb).toFixed(0)} GB` : gb(kb) >= 1 ? `${gb(kb).toFixed(1)} GB` : `${Math.round(kb / 1024)} MB`

export function levelOf(freeKb: number, limits: Limits): number {
  return gb(freeKb) < limits.criticalGb ? 2 : gb(freeKb) < limits.warnGb ? 1 : 0
}

// `df -k <volume>`: the last row's 1024-blocks and Available columns. Null for
// anything that is not a clean read, so a bad run never changes the state.
export function parseDf(exitCode: number, stdout: string): { totalKb: number; freeKb: number } | null {
  if (exitCode !== 0) return null
  const row = stdout.trim().split('\n').pop() ?? ''
  const cols = row.trim().split(/\s+/)
  if (cols.length < 4) return null
  const totalKb = Number(cols[1])
  const freeKb = Number(cols[3])
  if (!/^\d+$/.test(cols[1] ?? '') || !/^\d+$/.test(cols[3] ?? '')) return null
  if (!Number.isFinite(totalKb) || !Number.isFinite(freeKb) || totalKb <= 0) return null

  return { totalKb, freeKb }
}

// alert false (a /disk while the mod is off) reads df only: the level, and so
// any toast or notification, waits until the mod is on again.
async function check($: EngineInterface, limits: Limits, alert: boolean): Promise<void> {
  const ran = await $.process.run(['df', '-k', VOLUME], { timeoutMs: 10_000 }).catch(() => null)
  const parsed = ran === null ? null : parseDf(ran.exitCode, ran.stdout)
  if (parsed === null) return

  const d: Disk = { ...parsed, checkedAt: await $.clock.now() }
  await update($, disk, () => d)
  if (!alert) return
  const was = await read($, level)
  const now = levelOf(d.freeKb, limits)
  if (now !== was) await update($, level, () => now)
  // Alert on the way down only, once per crossing: staying at a level, or
  // recovering, says nothing.
  if (now > was) {
    const msg = `${now === 2 ? 'Disk critical' : 'Disk low'}: ${fmt(d.freeKb)} free on ${VOLUME}. Run /disk to see what's using it.`
    $.ui.toast(msg, { timeoutMs: 10_000 })
    if (now === 2) await $.ui.notify(msg, { title: 'Disk critical' }).catch(() => undefined)
  }
}

// The limits register() read from userConfig; a reload runs register again.
let limits: Limits = limitsFrom(undefined)

// Checks run one at a time: a timer tick racing a /disk or a switch flip would
// otherwise both read the old level and alert twice for one crossing.
let queue: Promise<void> = Promise.resolve()

// One check that never throws: a failed df, toast or notify leaves the state as it was.
function safeCheck($: EngineInterface, alert = true): Promise<void> {
  queue = queue.then(() => check($, limits, alert)).catch(() => undefined)

  return queue
}

async function biggestTmp($: EngineInterface): Promise<string[]> {
  const du = await $.process
    .run(['/bin/sh', '-c', 'du -sk /private/tmp/* 2>/dev/null | sort -rn | head -8'], { timeoutMs: 60_000 })
    .catch(() => null)

  return (du?.stdout ?? '')
    .trim()
    .split('\n')
    .filter(Boolean)
    .map(l => {
      const [kb, ...p] = l.trim().split(/\s+/)
      const n = Number(kb)

      return Number.isFinite(n) ? `  ${fmt(n).padStart(8)}  ${p.join(' ')}` : `  ${l}`
    })
}

export const register: Register = (on, options) => {
  limits = limitsFrom(options)

  on('session.start', async ($, e, next) => {
    const started = await next(e)
    await $.command.register({
      name: 'disk',
      description: 'Free disk space and the biggest /private/tmp folders, or on | off | hide | show | help',
      argumentHint: '[on|off|hide|show|help]',
    })
    await sw.start(switchIo($), () => {
      if (!sw.off) void safeCheck($)
      $.ui.invalidate('ui.render')
    })
    $.clock.every(limits.everyMs, () => {
      if (!sw.off) void safeCheck($)
    })
    if (!sw.off) await safeCheck($)

    return started
  })

  on('command.run', { command: 'disk' }, async ($, e) => {
    const arg = e.args.trim().toLowerCase()
    if (arg === 'on' || arg === 'off' || arg === 'hide' || arg === 'show') {
      const patch = arg === 'on' ? { off: false, hidden: false } : arg === 'off' ? { off: true } : { hidden: arg === 'hide' }
      if (!(await sw.set(switchIo($), patch))) return { text: 'disk-watch: could not save the switch (switches.json is unreadable).' }

      const stillOff = sw.off && (arg === 'hide' || arg === 'show') ? ' (still off: /disk on to resume)' : ''

      return { text: `disk-watch ${arg}.${stillOff}` }
    }
    if (arg === 'help') return { text: HELP }
    if (arg !== '') return { text: `Unknown option "${arg}".\n${HELP}` }

    await safeCheck($, !sw.off)
    const d = await read($, disk)
    const head = d === null ? 'Could not read free space.' : `${fmt(d.freeKb)} free of ${fmt(d.totalKb)} on ${VOLUME}.`
    const rows = await biggestTmp($)
    const off = sw.off ? ['', 'disk-watch is off: no band, toasts or notifications. /disk on turns it back on.'] : []

    return { text: [head, '', 'Largest in /private/tmp:', ...(rows.length > 0 ? rows : ['  (nothing readable)']), ...off].join('\n') }
  })

  on('ui.render', { component: 'AbovePrompt' }, async ($, e, next) => {
    if (e.props.hasSurvey || sw.off || !sw.shown) return next(e)
    const d = await read($, disk)
    const lv = await read($, level)
    if (d === null || lv === 0) return next(e)

    const below = await next(e)
    const { Box, Text } = $.ui.resolve(e)

    return (
      <Box flexDirection="column">
        <Text color={lv === 2 ? 'error' : 'warning'} wrap="truncate-end">
          {lv === 2 ? '⛔' : '⚠'} Disk: {fmt(d.freeKb)} free · /disk for details
        </Text>
        {below}
      </Box>
    )
  })
}
