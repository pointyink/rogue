// @ts-check
import { defineConfig } from 'vitest/config'
import { readFileSync } from 'fs'

export default defineConfig({
  test: {
    environment: 'jsdom',
    // Full fuzz sweeps (ROGUE_FUZZ_FULL=1) run many more steps per case; give
    // them room instead of tripping the 5s per-test default.
    testTimeout: process.env.ROGUE_FUZZ_FULL === '1' ? 120_000 : 5_000,
  },
  plugins: [
    {
      name: 'wasm-base64',
      enforce: 'pre',
      load(id) {
        if (!id.endsWith('.wasm')) return null
        const buf = readFileSync(id)
        return { code: `export default '${buf.toString('base64')}'`, map: null }
      },
    },
  ],
})
