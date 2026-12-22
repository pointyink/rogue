// Big-document load harness: build N one-char ops with each engine, then replay
// them into a fresh engine and measure load/render/memory. This is the
// standalone (non-CI) check for the "v3 should load big docs faster" claim;
// the tiny service loadtest exercises the wire, not the engine.
//
// By default payloads are **streamed through a temp file**: the author stage
// writes each op to disk and exits, and the load stage reads them in ~1 MB
// chunks, so peak RSS is the engine (plus a chunk buffer), not 1M retained JS
// objects. `--retain` keeps the old in-memory array path for comparison.
//
// Usage (from rogue/):
//   node scripts/bench-big.mjs                 # 1,000,000 one-char ops, v2+v3
//   node scripts/bench-big.mjs --ops 100000    # quicker
//   node scripts/bench-big.mjs --format v3
//   node scripts/bench-big.mjs --retain        # old retained-payload mode
//
// For v3 it also times snapshot creation + restore (v2 has no snapshot API).

import { performance } from 'node:perf_hooks'
import { spawnSync } from 'node:child_process'
import { fileURLToPath } from 'node:url'
import { closeSync, openSync, readSync, unlinkSync, writeSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createV2Engine } from '../src/v2/engine.js'
import { createEngine as createV3Engine } from '../src/v3/engine.js'

const args = process.argv.slice(2)
const arg = (name, fallback) => {
  const i = args.indexOf(name)
  return i >= 0 && i + 1 < args.length ? args[i + 1] : fallback
}
const ops = Number(arg('--ops', '1000000'))
const formatArg = arg('--format', 'both')
const retain = args.includes('--retain')
const stage = arg('--stage', '')
const payloadFile = arg('--payload-file', '')
if (!Number.isInteger(ops) || ops < 1) {
  console.error('usage: node scripts/bench-big.mjs [--ops N] [--format v2|v3|both] [--retain]')
  process.exit(1)
}

const engines = { v2: createV2Engine, v3: createV3Engine }
const CHUNK = 1 << 20

function ms(start) {
  return performance.now() - start
}

function rssMB() {
  return +(process.memoryUsage().rss / 1048576).toFixed(1)
}

function peakRssMB() {
  return +(process.resourceUsage().maxRSS / 1024).toFixed(1)
}

/** Length-prefixed payload writer: [u32 LE len][payload bytes], 1 MB buffers. */
function openPayloadWriter(path) {
  const fd = openSync(path, 'w')
  const buf = Buffer.allocUnsafe(CHUNK)
  let pos = 0
  const flush = () => {
    if (pos > 0) {
      writeSync(fd, buf, 0, pos)
      pos = 0
    }
  }
  return {
    /** @param {Uint8Array} p */
    write(p) {
      const need = 4 + p.byteLength
      if (need > CHUNK) {
        flush()
        const hdr = Buffer.allocUnsafe(4)
        hdr.writeUInt32LE(p.byteLength, 0)
        writeSync(fd, hdr)
        writeSync(fd, Buffer.from(p.buffer, p.byteOffset, p.byteLength))
        return
      }
      if (pos + need > CHUNK) flush()
      buf.writeUInt32LE(p.byteLength, pos)
      pos += 4
      Buffer.from(p.buffer, p.byteOffset, p.byteLength).copy(buf, pos)
      pos += p.byteLength
    },
    close() {
      flush()
      closeSync(fd)
    },
  }
}

/** Stream payloads back from the file, one Buffer view at a time. @param {string} path @param {(p: Uint8Array) => void} fn */
function forEachPayload(path, fn) {
  const fd = openSync(path, 'r')
  try {
    let carry = Buffer.allocUnsafe(0)
    const readBuf = Buffer.allocUnsafe(CHUNK)
    for (;;) {
      const n = readSync(fd, readBuf, 0, CHUNK, null)
      if (n <= 0) break
      const data = carry.length ? Buffer.concat([carry, readBuf.subarray(0, n)]) : readBuf.subarray(0, n)
      let off = 0
      while (data.length - off >= 4) {
        const len = data.readUInt32LE(off)
        if (data.length - off - 4 < len) break
        fn(data.subarray(off + 4, off + 4 + len))
        off += 4 + len
      }
      carry = off < data.length ? Buffer.from(data.subarray(off)) : Buffer.allocUnsafe(0)
    }
  } finally {
    closeSync(fd)
  }
}

async function authorOps(label, createEngine, outFile) {
  const capacity = Math.max(1 << 16, ops + 1024)
  const author = await createEngine({ replica: 1, capacity })
  const writer = outFile ? openPayloadWriter(outFile) : null
  const payloads = outFile ? null : new Array(ops)
  let payloadBytes = 0
  const authorStart = performance.now()
  for (let i = 0; i < ops; i++) {
    author.beginBatch()
    const n = author.writeTextAt(0, 'a')
    if (!author.insert(i, 0, n)) throw new Error(`${label}: author insert failed at ${i}`)
    const p = author.commitBatch()
    if (!p || p === -1) throw new Error(`${label}: author commit failed at ${i}`)
    if (writer) writer.write(p)
    else payloads[i] = p
    payloadBytes += p.byteLength
  }
  const authorMs = ms(authorStart)
  const authorVis = author.visLen()
  writer?.close()
  author.deinit()
  if (authorVis !== ops) throw new Error(`${label}: authorVis=${authorVis} ops=${ops}`)
  return { payloads, payloadBytes, payloadMB: +(payloadBytes / 1048576).toFixed(1), authorMs: +authorMs.toFixed(1), authorPeakRssMB: peakRssMB() }
}

async function loadOps(label, createEngine, source) {
  const capacity = Math.max(1 << 16, ops + 1024)
  const baselineRssMB = rssMB()
  const loader = await createEngine({ replica: 2, capacity })
  let rejected = 0
  const loadStart = performance.now()
  if (typeof source === 'string') {
    forEachPayload(source, (p) => {
      if (loader.merge(p) < 0) rejected++
    })
  } else {
    for (let i = 0; i < ops; i++) if (loader.merge(source[i]) < 0) rejected++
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

  const engineUsedMB = +(loader.usedBytes() / 1048576).toFixed(1)
  const rssAfterLoadMB = rssMB()
  const loadPeakRssMB = peakRssMB()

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
        snapshot = { error: `snapshot() returned null (${loader.readCrdtError?.()?.name ?? 'unknown'})` }
      }
    } catch (err) {
      snapshot = { snapshotError: err instanceof Error ? err.message : String(err) }
    }
  }
  loader.deinit()

  if (loadVis !== ops || rejected !== 0 || renderedChars !== ops || !editOk) {
    throw new Error(
      `${label}: bad state loadVis=${loadVis} rejected=${rejected} chars=${renderedChars} editOk=${editOk} ops=${ops}`,
    )
  }
  return {
    loadMs: +loadMs.toFixed(1),
    loadMsPerKOp: +(loadMs / (ops / 1000)).toFixed(2),
    renderMs: +renderMs.toFixed(1),
    editMs: +editMs.toFixed(2),
    engineUsedMB,
    baselineRssMB,
    rssAfterLoadMB,
    loadPeakRssMB,
    snapshot,
  }
}

async function runRetained(label, createEngine) {
  const author = await authorOps(label, createEngine, '')
  const load = await loadOps(label, createEngine, author.payloads)
  author.payloads = null
  const idleRssMB = rssMB()
  return {
    format: label,
    mode: 'retain',
    ops,
    payloadMB: author.payloadMB,
    authorMs: author.authorMs,
    loadMs: load.loadMs,
    loadMsPerKOp: load.loadMsPerKOp,
    renderMs: load.renderMs,
    editMs: load.editMs,
    // NOTE: v2's usedBytes is arena capacity/high-water while v3's is live
    // allocator bytes — do not compare these across formats. peakRssMB in
    // stream mode (the default) is the comparable payload-free figure.
    engineUsedMB: load.engineUsedMB,
    baselineRssMB: load.baselineRssMB,
    idleRssMB,
    peakRssMB: peakRssMB(),
    snapshot: load.snapshot,
  }
}

/** Run one stage in this process (used by the stream-mode child processes). */
async function runStage() {
  const createEngine = engines[formatArg]
  if (!createEngine) {
    console.error(`unknown format: ${formatArg}`)
    process.exit(1)
  }
  if (stage === 'author') {
    if (!payloadFile) throw new Error('--stage author needs --payload-file')
    const a = await authorOps(formatArg, createEngine, payloadFile)
    console.log(JSON.stringify({
      format: formatArg,
      ops,
      payloadMB: a.payloadMB,
      authorMs: a.authorMs,
      authorPeakRssMB: a.authorPeakRssMB,
    }))
    return
  }
  if (stage === 'load') {
    if (!payloadFile) throw new Error('--stage load needs --payload-file')
    const load = await loadOps(formatArg, createEngine, payloadFile)
    console.log(JSON.stringify({ format: formatArg, ops, ...load, peakRssMB: peakRssMB() }))
    return
  }
  if (retain) {
    console.log(JSON.stringify(await runRetained(formatArg, createEngine)))
    return
  }
  console.error('stream mode runs author/load stages in child processes; run without --stage')
  process.exit(1)
}

/** @param {string[]} argv @param {string} format */
function runChild(argv, format) {
  const child = spawnSync(process.execPath, [fileURLToPath(import.meta.url), ...argv, '--format', format], {
    encoding: 'utf8',
    maxBuffer: 16 * 1024 * 1024,
  })
  if (child.status !== 0) {
    console.error(child.stderr || child.stdout)
    process.exit(child.status ?? 1)
  }
  const out = child.stdout.trim()
  try {
    return JSON.parse(out)
  } catch {
    return JSON.parse(out.split('\n').pop() ?? '')
  }
}

async function runFormat(format) {
  if (retain) return runChild(['--ops', String(ops), '--retain'], format)
  // Author and load run in separate processes, each isolated for peak RSS.
  const file = join(tmpdir(), `rogue-bench-${process.pid}-${format}.bin`)
  try {
    const a = runChild(['--ops', String(ops), '--stage', 'author', '--payload-file', file], format)
    const l = runChild(['--ops', String(ops), '--stage', 'load', '--payload-file', file], format)
    return {
      format,
      mode: 'stream',
      ops,
      payloadMB: a.payloadMB,
      authorMs: a.authorMs,
      authorPeakRssMB: a.authorPeakRssMB,
      loadMs: l.loadMs,
      loadMsPerKOp: l.loadMsPerKOp,
      renderMs: l.renderMs,
      editMs: l.editMs,
      // v2's engineUsedMB is arena capacity; v3's is live allocator bytes —
      // not comparable. loadPeakRssMB is the payload-free comparable figure.
      engineUsedMB: l.engineUsedMB,
      baselineRssMB: l.baselineRssMB,
      rssAfterLoadMB: l.rssAfterLoadMB,
      loadPeakRssMB: l.loadPeakRssMB,
      peakRssMB: l.peakRssMB,
      snapshot: l.snapshot,
    }
  } finally {
    try {
      unlinkSync(file)
    } catch {
      // already gone
    }
  }
}

if (stage || (retain && formatArg !== 'both')) {
  await runStage()
} else {
  const formats = formatArg === 'both' ? ['v2', 'v3'] : [formatArg]
  for (const f of formats) {
    if (!engines[f]) {
      console.error(`unknown format: ${f}`)
      process.exit(1)
    }
  }
  const results = []
  for (const f of formats) {
    console.error(`running ${f} with ${ops.toLocaleString()} ops...`)
    results.push(await runFormat(f))
  }
  console.log(JSON.stringify(results.length === 1 ? results[0] : results, null, 2))
  if (results.length === 2) {
    const [v2, v3] = results
    const speedup = +(v2.loadMs / v3.loadMs).toFixed(2)
    console.log(
      `v3 vs v2 — load ${speedup}x faster (v2 ${v2.loadMs}ms -> v3 ${v3.loadMs}ms), ` +
        `payload ${v2.payloadMB}MB -> ${v3.payloadMB}MB, ` +
        `payload-free peak RSS ${v2.loadPeakRssMB}MB -> ${v3.loadPeakRssMB}MB`,
    )
  }
}
