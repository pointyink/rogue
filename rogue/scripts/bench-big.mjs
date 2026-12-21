// Big-document load harness: build N one-char ops with each engine, then replay
// them into a fresh engine and measure load/render/memory. This is the
// standalone (non-CI) check for the "v3 should load big docs faster" claim;
// the tiny service loadtest exercises the wire, not the engine.
//
// Usage (from rogue/):
//   node scripts/bench-big.mjs                 # 1,000,000 one-char ops, v2+v3
//   node scripts/bench-big.mjs --ops 100000    # quicker
//   node scripts/bench-big.mjs --format v3
//
// For v3 it also times snapshot creation + restore (v2 has no snapshot API).

import { performance } from 'node:perf_hooks'
import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { createV2Engine } from '../src/v2/engine.js'
import { createEngine as createV3Engine } from '../src/v3/engine.js'

const args = process.argv.slice(2)
const arg = (name, fallback) => {
  const i = args.indexOf(name)
  return i >= 0 && i + 1 < args.length ? args[i + 1] : fallback
}
const ops = Number(arg('--ops', '1000000'))
const formatArg = arg('--format', 'both')
if (!Number.isInteger(ops) || ops < 1) {
  console.error('usage: node scripts/bench-big.mjs [--ops N] [--format v2|v3|both]')
  process.exit(1)
}

function ms(start) {
  return performance.now() - start
}

async function run(label, createEngine) {
  const capacity = Math.max(1 << 16, ops + 1024)
  const author = await createEngine({ replica: 1, capacity })
  const payloads = new Array(ops)
  let payloadBytes = 0

  const authorStart = performance.now()
  for (let i = 0; i < ops; i++) {
    author.beginBatch()
    const n = author.writeTextAt(0, 'a')
    if (!author.insert(i, 0, n)) throw new Error(`${label}: author insert failed at ${i}`)
    const p = author.commitBatch()
    if (!p || p === -1) throw new Error(`${label}: author commit failed at ${i}`)
    payloads[i] = p
    payloadBytes += p.byteLength
  }
  const authorMs = ms(authorStart)
  const authorVis = author.visLen()
  author.deinit()

  const loader = await createEngine({ replica: 2, capacity })
  const loadStart = performance.now()
  let rejected = 0
  for (let i = 0; i < ops; i++) {
    if (loader.merge(payloads[i]) < 0) rejected++
  }
  const loadMs = ms(loadStart)
  const loadVis = loader.visLen()

  const renderStart = performance.now()
  const rendered = loader.renderText()
  const renderMs = ms(renderStart)
  const renderedChars = rendered.length

  // One local edit on the loaded document: the typing-path check.
  const editStart = performance.now()
  loader.beginBatch()
  const eb = loader.writeTextAt(0, 'b')
  const editOk = !!loader.insert(loadVis, 0, eb) && loader.commitBatch() !== -1
  const editMs = ms(editStart)

  const usedBytes = loader.usedBytes()
  let snapshot = null
  if (typeof loader.snapshot === 'function') {
    try {
      const snapStart = performance.now()
      const bytes = loader.snapshot()
      const snapMs = ms(snapStart)
      if (bytes) {
        snapshot = { bytes: bytes.byteLength, snapMs }
        try {
          const restored = await createEngine({ replica: 3, capacity })
          const restoreStart = performance.now()
          const ok = restored.restore(bytes)
          const restoreMs = ms(restoreStart)
          const restoredVis = restored.visLen()
          restored.deinit()
          snapshot = { ...snapshot, restoreMs, restoredVis, ok }
        } catch (err) {
          snapshot.restoreError = err instanceof Error ? err.message : String(err)
        }
      } else {
        snapshot = {
          error: `snapshot() returned null (${loader.readCrdtError?.()?.name ?? 'unknown'})`,
        }
      }
    } catch (err) {
      snapshot = { snapshotError: err instanceof Error ? err.message : String(err) }
    }
  }
  loader.deinit()

  if (authorVis !== ops || loadVis !== ops || rejected !== 0 || renderedChars !== ops || !editOk) {
    throw new Error(
      `${label}: bad state authorVis=${authorVis} loadVis=${loadVis} rejected=${rejected} chars=${renderedChars} editOk=${editOk}`,
    )
  }
  return {
    format: label,
    ops,
    payloadMB: +(payloadBytes / 1048576).toFixed(1),
    authorMs: +authorMs.toFixed(1),
    loadMs: +loadMs.toFixed(1),
    loadMsPerKOp: +(loadMs / (ops / 1000)).toFixed(2),
    renderMs: +renderMs.toFixed(1),
    editMs: +editMs.toFixed(2),
    // NOTE: v2's usedBytes is arena capacity/high-water while v3's is live
    // allocator bytes — do not compare these across formats. peakRssMB is the
    // comparable whole-process figure (run each format in its own child).
    engineUsedMB: +(usedBytes / 1048576).toFixed(1),
    peakRssMB: +(process.resourceUsage().maxRSS / 1024).toFixed(1),
    snapshot,
  }
}

const formats = formatArg === 'both' ? ['v2', 'v3'] : [formatArg]
const engines = { v2: createV2Engine, v3: createV3Engine }
for (const f of formats) {
  if (!engines[f]) {
    console.error(`unknown format: ${f}`)
    process.exit(1)
  }
}
const results = []
for (const f of formats) {
  console.error(`running ${f} with ${ops.toLocaleString()} ops...`)
  if (formatArg === 'both') {
    // Isolate each engine's peak RSS in its own process.
    const child = spawnSync(process.execPath, [fileURLToPath(import.meta.url), '--ops', String(ops), '--format', f], {
      encoding: 'utf8',
      maxBuffer: 16 * 1024 * 1024,
    })
    if (child.status !== 0) {
      console.error(child.stderr || child.stdout)
      process.exit(child.status ?? 1)
    }
    results.push(JSON.parse(child.stdout))
  } else {
    results.push(await run(f, engines[f]))
  }
}
console.log(JSON.stringify(results.length === 1 ? results[0] : results, null, 2))
if (results.length === 2) {
  const [v2, v3] = results
  const speedup = +(v2.loadMs / v3.loadMs).toFixed(2)
  console.log(
    `v3 vs v2 — load ${speedup}x faster (v2 ${v2.loadMs}ms -> v3 ${v3.loadMs}ms), peak RSS ${v2.peakRssMB}MB -> ${v3.peakRssMB}MB`,
  )
}
