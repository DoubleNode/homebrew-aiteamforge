import { expect, mock, test } from 'claude-code/testing'
import type { Engine, TestBody } from 'claude-code/testing'

import { limitsFrom, parseDf } from '../hooks/register'
import { switchFiles } from './switch-fixture'

type On = Parameters<TestBody>[1]

const SURFACES = ['terminal', 'desktop'] as const
const NOW = Date.parse('2026-12-01T20:00:00Z')
const GB = 1024 * 1024
const TOTAL_KB = 500 * GB

const BAND = {
  plugin: 'disk-watch',
  component: 'AbovePrompt',
  props: {
    hasSurvey: false,
    isCollapsed: false,
    isWorking: false,
    maxRows: 10,
    bodyColumns: 160,
    scroll: { offset: 0, bodyRows: 10 },
    view: {},
  },
} as const

const dfOut = (freeKb: number) =>
  `Filesystem     1024-blocks      Used Available Capacity iused ifree %iused  Mounted on\n` +
  `/dev/disk3s5   ${TOTAL_KB} ${TOTAL_KB - freeKb} ${freeKb}    90% 1 2 3%   /System/Volumes/Data\n`

type Df = { exitCode: number; stdout: string } | 'throw'

// Nothing sits beneath the plugin: these hooks stand for the engine, df and du.
function engine(on: On, firstFreeGb: number) {
  const clock = mock.clock(on, { now: NOW })
  mock.store(on)
  mock.env(on, { HOME: '/home/me' })
  const fx = switchFiles()
  const toasts: string[] = []
  const notes: { text: string; title?: string }[] = []
  const argvs: string[][] = []
  const state: { df: Df } = { df: { exitCode: 0, stdout: dfOut(firstFreeGb * GB) } }
  const setFree = (gb: number) => {
    state.df = { exitCode: 0, stdout: dfOut(Math.round(gb * GB)) }
  }

  on('command.register', () => ({ value: { command: 'disk' } }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('fs.exists', (_, e) => ({ value: fx.owns(e.path) ? fx.exists(e.path) : false }))
  on('fs.read', (_, e) => ({ value: fx.read(e.path) }))
  on('fs.write', (_, e) => {
    fx.write(e.path, e.text)

    return { value: undefined }
  })
  on('ui.toast', (_, e) => {
    toasts.push(e.text)

    return { value: undefined }
  })
  on('ui.notify', (_, e) => {
    notes.push({ text: e.text, title: e.title })

    return { value: { isSent: true, channel: 'client' } as const }
  })
  on('process.run', (_, e) => {
    const moved = fx.run(e.argv)
    if (moved) return { value: moved }
    argvs.push([...e.argv])
    const res = (exitCode: number, stdout: string) => ({
      value: { exitCode, stdout, stderr: '', isStdoutTruncated: false, isStderrTruncated: false },
    })
    if (e.argv[0] === 'df') {
      if (state.df === 'throw') throw new Error('spawn failed')

      return res(state.df.exitCode, state.df.stdout)
    }
    if (e.argv[0] === '/bin/sh') return res(0, `${3 * GB}\t/private/tmp/claude-502\n${200 * 1024}\t/private/tmp/scratch\n`)

    return res(127, '')
  })
  // Another mod's band line, beneath this one.
  on('ui.render', { component: 'AbovePrompt' }, ($, e) => {
    const { Text } = $.ui.resolve(e)

    return <Text>other mod line</Text>
  })

  return { clock, fx, toasts, notes, argvs, state, setFree }
}

async function start($: Engine, surface: (typeof SURFACES)[number] = 'terminal') {
  await $.session.start({ cwd: '/', surface, isInteractive: true })
}

async function band($: Engine, surface: (typeof SURFACES)[number] = 'terminal') {
  const ui = await $.ui.mount({ ...BAND, surface })
  const texts = (await ui.findAll({ type: 'Text' })).map(t => t.text)
  const line = await ui.find({ type: 'Text', text: /Disk:/ })
  await ui.unmount()

  return { line: line?.text, color: line?.props.color, texts }
}

function command($: Engine, args = '') {
  return $.command.run({
    command: 'disk',
    args,
    origin: { kind: 'composer' },
    presentation: { isFullscreen: true, columns: 200 },
  })
}

test('plenty of space: no band, no toast, the other mod line stays', async ($, on) => {
  const { clock, toasts, notes } = engine(on, 120)
  for (const surface of SURFACES) {
    await start($, surface)
    await clock.settle()
    const { line, texts } = await band($, surface)

    expect(line).toBeUndefined()
    expect(texts).toContain('other mod line')
  }
  expect(toasts).toEqual([])
  expect(notes).toEqual([])
})

test('crossing the warning line: yellow band above the other mod and one toast, no notification', async ($, on) => {
  const { clock, toasts, notes } = engine(on, 8)
  for (const surface of SURFACES) {
    await start($, surface)
    await clock.settle()
    const { line, color, texts } = await band($, surface)

    expect(line).toBe('⚠ Disk: 8.0 GB free · /disk for details')
    expect(color).toBe('warning')
    expect(texts.indexOf('other mod line')).toBeGreaterThan(texts.findIndex(t => t.includes('Disk:')))
  }
  expect(toasts).toHaveLength(1)
  expect(toasts[0]).toContain('Disk low: 8.0 GB free')
  expect(notes).toEqual([])
})

test('falling to critical: red band, one more toast and exactly one notification', async ($, on) => {
  const { clock, toasts, notes, setFree } = engine(on, 8)
  await start($)
  await clock.settle()
  expect(toasts).toHaveLength(1)

  setFree(2)
  await clock.advance(60_000)
  const { line, color } = await band($)
  expect(line).toContain('⛔ Disk: 2.0 GB free')
  expect(color).toBe('error')
  expect(toasts).toHaveLength(2)
  expect(toasts[1]).toContain('Disk critical: 2.0 GB free')
  expect(notes).toEqual([{ text: expect.stringContaining('Disk critical: 2.0 GB free'), title: 'Disk critical' }])

  // Staying critical says nothing more.
  await clock.advance(5 * 60_000)
  expect(toasts).toHaveLength(2)
  expect(notes).toHaveLength(1)
})

test('recovery says nothing; a fresh crossing alerts again', async ($, on) => {
  const { clock, toasts, notes, setFree } = engine(on, 2)
  await start($)
  await clock.settle()
  expect(toasts).toHaveLength(1)
  expect(notes).toHaveLength(1)

  setFree(6)
  await clock.advance(60_000)
  setFree(50)
  await clock.advance(60_000)
  expect(toasts, 'recovering is quiet').toHaveLength(1)
  expect(notes).toHaveLength(1)
  expect((await band($)).line, 'band gone once space is back').toBeUndefined()
  await clock.advance(5 * 60_000)
  expect(toasts).toHaveLength(1)

  setFree(1)
  await clock.advance(60_000)
  expect(toasts).toHaveLength(2)
  expect(notes).toHaveLength(2)
})

test('a failed df changes nothing and throws nothing', async ($, on) => {
  const { clock, toasts, state } = engine(on, 8)
  await start($)
  await clock.settle()
  expect((await band($)).line).toContain('8.0 GB')

  for (const bad of [
    { exitCode: 1, stdout: dfOut(1 * GB) },
    { exitCode: 0, stdout: 'df: /System/Volumes/Data: No such file or directory' },
    { exitCode: 0, stdout: '' },
    { exitCode: 0, stdout: 'Filesystem 1024-blocks Used Available\n/dev/x abc def ghi\n' },
    'throw' as const,
  ]) {
    state.df = bad
    await clock.advance(60_000)
    expect((await band($)).line, `bad df ${JSON.stringify(bad)}`).toContain('8.0 GB')
  }
  expect(toasts).toHaveLength(1)
})

test('parseDf reads the Available column and refuses anything else', () => {
  expect(parseDf(0, dfOut(5 * GB))).toEqual({ totalKb: TOTAL_KB, freeKb: 5 * GB })
  expect(parseDf(1, dfOut(5 * GB))).toBeNull()
  expect(parseDf(0, '')).toBeNull()
  expect(parseDf(0, '/dev/x 100 50')).toBeNull()
  expect(parseDf(0, '/dev/x 100 50 -5 50%')).toBeNull()
  expect(parseDf(0, '/dev/x 0 0 0 0%')).toBeNull()
})

test('limits: defaults, bad values fall back, critical never above warning, interval floor', () => {
  expect(limitsFrom(undefined)).toEqual({ warnGb: 10, criticalGb: 3, everyMs: 60_000 })
  expect(limitsFrom({ warnGb: -1, criticalGb: 0, intervalSec: 'x' })).toEqual({ warnGb: 10, criticalGb: 3, everyMs: 60_000 })
  expect(limitsFrom({ warnGb: 5, criticalGb: 8 })).toMatchObject({ warnGb: 5, criticalGb: 5 })
  expect(limitsFrom({ intervalSec: 1 }).everyMs).toBe(10_000)
})

test('userConfig thresholds and interval are honoured', { options: { warnGb: 50, criticalGb: 20, intervalSec: 30 } }, async ($, on) => {
  const { clock, toasts, notes, setFree, argvs } = engine(on, 40)
  await start($)
  await clock.settle()
  expect((await band($)).line).toContain('40 GB free')
  expect(toasts).toHaveLength(1)

  const dfCalls = () => argvs.filter(a => a[0] === 'df').length
  const before = dfCalls()
  setFree(15)
  await clock.advance(30_000)
  expect(dfCalls()).toBe(before + 1)
  expect(notes).toHaveLength(1)
})

test('/disk shows free space and the largest /private/tmp folders', async ($, on) => {
  const { clock } = engine(on, 120)
  await start($)
  await clock.settle()
  const { text } = await command($)

  expect(text).toContain('120 GB free of 500 GB on /System/Volumes/Data.')
  expect(text).toContain('Largest in /private/tmp:')
  expect(text).toMatch(/3\.0 GB\s+\/private\/tmp\/claude-502/)
  expect(text).toMatch(/200 MB\s+\/private\/tmp\/scratch/)
})

test('/disk with df failing says it could not read, and help lists the switches', async ($, on) => {
  const { clock, state } = engine(on, 120)
  state.df = { exitCode: 1, stdout: '' }
  await start($)
  await clock.settle()

  expect((await command($)).text).toContain('Could not read free space.')
  expect((await command($, 'help')).text).toContain('/disk on|off')
  expect((await command($, 'bogus')).text).toContain('Unknown option "bogus"')
})

test('off hides the band, stops df and silences alerts; on brings it back', async ($, on) => {
  const { clock, fx, toasts, notes, argvs, setFree } = engine(on, 8)
  await start($)
  await clock.settle()
  expect((await band($)).line).toContain('8.0 GB')

  expect((await command($, 'off')).text).toBe('disk-watch off.')
  expect(fx.json()).toEqual({ 'disk-watch': false })
  expect((await band($)).line).toBeUndefined()
  const before = argvs.filter(a => a[0] === 'df').length
  setFree(1)
  await clock.advance(5 * 60_000)
  expect(argvs.filter(a => a[0] === 'df').length, 'no df while off').toBe(before)
  expect(toasts).toHaveLength(1)

  // show/hide while off say it is still off.
  expect((await command($, 'show')).text).toBe('disk-watch show. (still off: /disk on to resume)')
  // /disk while off reads df for its reply but raises no alert.
  const reply = (await command($)).text
  expect(reply).toContain('1.0 GB free')
  expect(reply).toContain('disk-watch is off')
  expect(toasts, '/disk while off is silent').toHaveLength(1)
  expect(notes).toHaveLength(0)

  expect((await command($, 'on')).text).toBe('disk-watch on.')
  expect(fx.json()).toEqual({})
  await clock.settle()
  expect((await band($)).line).toContain('⛔')
  expect(toasts, 'the crossing made while off alerts once on').toHaveLength(2)
  expect(notes).toHaveLength(1)
})

test('hidden hides the band but keeps watching and alerting; show brings it back', async ($, on) => {
  const { clock, fx, toasts, notes, setFree } = engine(on, 8)
  fx.put({ 'disk-watch:hidden': true })
  await start($)
  await clock.settle()
  expect((await band($)).line, 'hidden by the file').toBeUndefined()
  expect(toasts).toHaveLength(1)

  setFree(2)
  await clock.advance(60_000)
  expect(notes).toHaveLength(1)
  expect((await band($)).line).toBeUndefined()

  await command($, 'show')
  expect(fx.json()).toEqual({})
  expect((await band($)).line).toContain('⛔')
  await command($, 'hide')
  expect(fx.json()).toEqual({ 'disk-watch:hidden': true })
  expect((await band($)).line).toBeUndefined()
})

test('another chat (or /mods) turning it off is picked up within the switch poll', async ($, on) => {
  const { clock, fx } = engine(on, 8)
  await start($)
  await clock.settle()
  expect((await band($)).line).toContain('8.0 GB')

  fx.put({ 'disk-watch': false })
  await clock.advance(3100)
  expect((await band($)).line).toBeUndefined()
})

test('a survey above the prompt hides the band', async ($, on) => {
  const { clock } = engine(on, 2)
  await start($)
  await clock.settle()
  const ui = await $.ui.mount({ ...BAND, props: { ...BAND.props, hasSurvey: true }, surface: 'terminal' })
  const texts = (await ui.findAll({ type: 'Text' })).map(t => t.text)
  await ui.unmount()

  expect(texts.some(t => t.includes('Disk:'))).toBe(false)
  expect(texts).toContain('other mod line')
})

test('concurrent checks (a /disk racing a tick) alert once, not twice', async ($, on) => {
  const { clock, toasts, notes, setFree } = engine(on, 50)
  await start($)
  await clock.settle()
  expect(toasts).toHaveLength(0)

  setFree(2)
  await Promise.all([command($), command($), clock.advance(60_000)])
  expect(toasts, 'one critical crossing, one toast').toHaveLength(1)
  expect(notes, 'one critical crossing, one notification').toHaveLength(1)
})
