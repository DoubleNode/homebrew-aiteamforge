// What disk-watch last read from df for the data volume.
export type Disk = { freeKb: number; totalKb: number; checkedAt: number }

declare module 'claude-code' {
  interface PluginState {
    // level: 0 fine, 1 warn, 2 critical.
    'disk-watch': { disk: Disk | null; level: number }
  }
}
