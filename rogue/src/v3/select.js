// @ts-check
//
// Test/dev switch for running the existing shell suites against the v3 engine:
// set ROGUE_ENGINE=v3 (or globalThis.__ROGUE_ENGINE = 'v3') and the fuzz tests
// pass v3's factory to createRogueNode; otherwise they get v2, the default.
// A dynamic import keeps the v3 wasm out of the default bundle.

export async function engineOption() {
  const on =
    (typeof process !== 'undefined' && process.env?.ROGUE_ENGINE === 'v3') ||
    (/** @type {any} */ (globalThis).__ROGUE_ENGINE === 'v3')
  if (!on) return /** @type {{ createEngine?: any }} */ ({})
  const { createEngine } = await import('./engine.js')
  return /** @type {{ createEngine?: any }} */ ({ createEngine })
}
