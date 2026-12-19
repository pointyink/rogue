// @ts-check
//
// The v3 engine, behind the same surface `sync.js` uses for v2 (`src/v2/engine.js`),
// so `createRogueNode({ createEngine })` can take either. One document is one
// format — never mix engines within a doc.
//
// Shell vocabulary, all the way down: ids are `"r:s"` strings (v3 packs them to
// u64 BigInt at the ABI edge and back), local edits are a batch
// (`beginBatch` → `writeTextAt` + `insert` / `hide` → `commitBatch`), and errors
// come back as falsy/`null` plus `onError` instead of throwing — exactly what
// the shell's branches expect.

import wasmBase64 from './rogue.wasm.js'
import { CrdtErrorKind } from '../crdt_error.js'

// Keep in sync with `E_*` in crdt/v3/wasm.zig.
const E_MISSING_DEP = -2
const E_MISSING_ANCHOR = -3
const E_MISSING_TARGET = -4
const E_OOM = -5
const E_STATE = -6
const E_OVERFLOW = -7
const E_UNKNOWN_ID = -8
const E_INVALID_RANGE = -9
const E_OUT_OF_ORDER = -14

const PARKABLE = new Set([E_MISSING_DEP, E_MISSING_ANCHOR, E_MISSING_TARGET])

/**
 * Map a v3 status code onto the shell's cross-language error contract
 * (`CrdtErrorKind`): only `out_of_memory`, `unknown_id` and `out_of_bounds` get
 * special handling in the shell, everything else is an "invalid" op.
 * @param {number} code
 * @returns {{ type: number, name: string } | null}
 */
function errorOf(code) {
  if (code >= 0) return null
  if (code === E_OOM) return { type: CrdtErrorKind.out_of_memory, name: 'out_of_memory' }
  if (code === E_UNKNOWN_ID) return { type: CrdtErrorKind.unknown_id, name: 'unknown_id' }
  if (code === E_INVALID_RANGE) return { type: CrdtErrorKind.out_of_bounds, name: 'out_of_bounds' }
  if (code === E_OVERFLOW) return { type: CrdtErrorKind.render_overflow, name: 'render_overflow' }
  if (code === E_OUT_OF_ORDER) return { type: CrdtErrorKind.invalid_group, name: 'out_of_order' }
  return { type: CrdtErrorKind.parse_error, name: 'parse_error' }
}

/** @param {{ replica: number, seq: number }} id */
const formatId = (id) => `${id.replica}:${id.seq}`

/**
 * @param {string} id
 * @returns {{ replica: number, seq: number } | null}
 */
function parseId(id) {
  if (typeof id !== 'string') return null
  const colon = id.indexOf(':')
  if (colon <= 0) return null
  const replica = Number(id.slice(0, colon))
  const seq = Number(id.slice(colon + 1))
  if (!Number.isInteger(replica) || !Number.isInteger(seq)) return null
  if (replica <= 0 || seq <= 0) return null
  return { replica, seq }
}

/** @param {{ replica: number, seq: number }} id */
const packId = (id) => (BigInt(id.replica) << 32n) | BigInt(id.seq)

/**
 * @param {bigint} packed
 * @returns {{ replica: number, seq: number } | null}
 */
function unpackId(packed) {
  if (packed === 0n) return null
  return { replica: Number(packed >> 32n), seq: Number(packed & 0xffffffffn) }
}

/**
 * Create and initialize a v3 engine. Same options object as `createV2Engine`.
 *
 * @param {{
 *   replica: number,
 *   capacity?: number,
 *   onError?: (err: { type: number, name: string }) => void,
 * }} options
 */
export async function createEngine({ replica, capacity = 1 << 16, onError }) {
  const bytes = Uint8Array.from(atob(wasmBase64), (c) => c.charCodeAt(0))
  const { instance } = await WebAssembly.instantiate(bytes, {})
  const exp = /** @type {any} */ (instance.exports)
  if (!exp.memory) throw new Error('rogue_v3.wasm does not export memory')

  /** Fresh view: any call can grow (and therefore detach) the old one. */
  const u8 = () => new Uint8Array(exp.memory.buffer)
  const inPtr = exp.v3_in_ptr()
  const outPtr = exp.v3_out_ptr()
  const inCap = exp.v3_in_cap()
  const outCap = exp.v3_out_cap()

  const init = exp.v3_init(replica, capacity)
  if (init !== 0) throw new Error(`v3_init failed (${errorOf(init)?.name ?? init})`)

  /** events applied by each payload, in apply order — what revertTail counts. */
  /** @type {number[]} */
  const units = []
  /** events minted in the open batch. */
  let batchEvents = 0
  /** @type {{ type: number, name: string } | null} */
  let lastError = null

  /** @param {number} code @returns {false} */
  function fail(code) {
    lastError = errorOf(code)
    if (lastError) onError?.(lastError)
    return false
  }

  /** @param {Uint8Array} bytes */
  function writeIn(bytes) {
    if (bytes.length > inCap) throw new Error(`payload too large: ${bytes.length} > ${inCap}`)
    u8().set(bytes, inPtr)
  }

  /** @returns {Uint8Array} a copy of the last output. */
  function readOut() {
    const len = exp.v3_out_len()
    return u8().slice(outPtr, outPtr + len)
  }

  /** @param {number} bytes */
  function readUtf16(bytes) {
    return new TextDecoder('utf-16le').decode(u8().subarray(outPtr, outPtr + bytes))
  }

  const crdt = {
    /** @param {string} [startId] @param {string} [endId] @returns {string | null} */
    render(startId, endId) {
      const s = startId === undefined ? null : parseId(startId)
      const e = endId === undefined ? null : parseId(endId)
      const rc =
        s && e ? exp.v3_render_range(packId(s), packId(e)) : exp.v3_render()
      if (rc < 0) {
        if (rc === E_UNKNOWN_ID || rc === E_INVALID_RANGE) return null
        fail(rc)
        return ''
      }
      lastError = null
      return readUtf16(rc)
    },

    /** Core supports historical views; ABI wiring is not exposed yet, so callers fall back to a full render. */
    renderAt() {
      return null
    },

    /** No ABI content address yet: null tells the shell to undo from the top of the log. */
    head() {
      return null
    },

    addrOf() {
      return null
    },

    /** @param {Uint8Array} payload @returns {{ minIx: number, maxIx: number } | null} */
    visIxBounds(payload) {
      writeIn(payload)
      const rc = exp.v3_op_bounds(payload.length)
      if (rc < 0) {
        lastError = errorOf(rc)
        return null
      }
      const out = readOut()
      const v = new DataView(out.buffer, out.byteOffset, 8)
      return { minIx: v.getUint32(0, true), maxIx: v.getUint32(4, true) }
    },

    /** @param {number} ix @returns {string | null} */
    idAtVisIx(ix) {
      const id = unpackId(exp.v3_id_at(ix))
      return id ? formatId(id) : null
    },

    /** @param {string} id @returns {number | null} */
    visIxOf(id) {
      const p = parseId(id)
      if (!p) return null
      const ix = exp.v3_vis_ix(packId(p))
      return ix < 0 ? null : ix
    },

    /** @param {string} id @returns {string | null} */
    nextVisId(id) {
      const p = parseId(id)
      if (!p) return null
      const n = unpackId(exp.v3_next_vis(packId(p)))
      return n ? formatId(n) : null
    },

    /** @param {string} id @returns {string | null} */
    prevVisId(id) {
      const p = parseId(id)
      if (!p) return null
      const n = unpackId(exp.v3_prev_vis(packId(p)))
      return n ? formatId(n) : null
    },

    visLen() {
      return exp.v3_vis_len()
    },

    /** @param {Uint8Array} payload @returns {number} 1 applied, 0 park, -1 drop */
    merge(payload) {
      writeIn(payload)
      const rc = exp.v3_apply(payload.length)
      if (rc >= 0) {
        lastError = null
        units.push(rc)
        return 1
      }
      if (PARKABLE.has(rc)) return 0
      lastError = errorOf(rc)
      return -1
    },

    /** @param {number} k @returns {number} payload units reverted */
    revertTail(k) {
      if (k <= 0) return 0
      if (k > units.length) throw new Error(`revertTail(${k}) with ${units.length} units`)
      let events = 0
      for (let i = units.length - k; i < units.length; i++) events += units[i]
      if (events > 0) {
        const removed = exp.v3_unapply(events)
        if (removed < 0) {
          lastError = errorOf(removed)
          throw new Error(`v3_unapply(${events}) failed`)
        }
      }
      units.splice(units.length - k, k)
      return k
    },

    /** @param {{ startCrdtId: (string|null), endCrdtId: (string|null) }} region */
    contentRange(region) {
      const startId = region.startCrdtId
        ? crdt.nextVisId(region.startCrdtId)
        : crdt.idAtVisIx(0)
      const endId = region.endCrdtId
        ? crdt.prevVisId(region.endCrdtId)
        : crdt.idAtVisIx(crdt.visLen() - 1)
      if (!startId || !endId) return null
      const sp = crdt.visIxOf(startId)
      const ep = crdt.visIxOf(endId)
      if (sp === null || ep === null || sp > ep) return null
      return { startId, endId }
    },
  }

  return {
    ...crdt,
    idAt: crdt.idAtVisIx,
    visIx: crdt.visIxOf,
    prevVis: crdt.prevVisId,
    nextVis: crdt.nextVisId,

    renderText() {
      const rc = exp.v3_render()
      if (rc < 0) return ''
      return readUtf16(rc)
    },

    // ── batch local edit ────────────────────────────────────────────────────
    beginBatch() {
      batchEvents = 0
      if (exp.v3_begin_batch() !== 0) throw new Error('v3_begin_batch failed')
    },

    /** @param {number} byteOffset @param {string} text @returns {number} bytes */
    writeTextAt(byteOffset, text) {
      if (byteOffset + text.length * 2 > inCap) throw new Error('batch text too large')
      const view = new Uint16Array(exp.memory.buffer, inPtr + byteOffset, text.length)
      for (let i = 0; i < text.length; i++) view[i] = text.charCodeAt(i)
      return text.length * 2
    },

    /** @param {number} pos @param {number} bufOff @param {number} byteLen */
    insert(pos, bufOff, byteLen) {
      const rc = exp.v3_insert(pos, bufOff, byteLen)
      if (rc < 0) return fail(rc)
      batchEvents += 1
      return true
    },

    /** @param {number} pos @param {number} len */
    hide(pos, len) {
      const rc = exp.v3_hide(pos, len)
      if (rc < 0) return fail(rc)
      batchEvents += 1
      return true
    },

    /** @returns {Uint8Array | -1 | 0} */
    commitBatch() {
      const rc = exp.v3_commit_batch()
      if (rc === 0) return 0
      if (rc < 0) {
        lastError = errorOf(rc)
        batchEvents = 0
        return -1
      }
      const payload = readOut()
      units.push(batchEvents)
      batchEvents = 0
      lastError = null
      return payload
    },

    // ── lifecycle and the rest of the shell's calls ─────────────────────────
    readCrdtError() {
      return lastError
    },

    /**
     * The shell's payload id: the first frame's id and rank, read from the
     * fixed v3 header (replica u16 at byte 8, seq u32 at 10, rank u32 at 14).
     * The rank is the serialized order key the shell sorts payloads by.
     * @param {Uint8Array} payload
     */
    payloadGid(payload) {
      const v = new DataView(payload.buffer, payload.byteOffset, payload.byteLength)
      return {
        replica: v.getUint16(8, true),
        seq: v.getUint32(10, true),
        rank: v.getUint32(14, true),
      }
    },
    setDebugLogging() {
      // v3 has no debug log to gate.
    },
    setAuthor() {
      // The replica id is fixed at init; a shared server replica multiplexing
      // authors needs a dedicated v3 path (one doc per author, or an ABI call).
      throw new Error('v3 engine: setAuthor is not supported (replica is fixed at init)')
    },
    /** @param {number} nodes */
    reserve(nodes) {
      exp.v3_reserve(nodes)
    },
    usedBytes() {
      return exp.v3_used_bytes()
    },
    deinit() {
      exp.v3_deinit()
    },
    dispose() {
      exp.v3_deinit()
    },

    /**
     * Undo the newest op of this replica below `cursor` (null = from the top)
     * as a fresh compensating op. Returns its payload and the next cursor, or
     * null when there is nothing to undo.
     * @param {string | null} cursor
     * @returns {{ payload: Uint8Array, nextCa: string | null } | null}
     */
    undo(cursor) {
      let c = 0n
      if (cursor != null) {
        const p = parseId(cursor)
        if (!p) {
          lastError = errorOf(-1)
          return null
        }
        c = packId(p)
      }
      const rc = exp.v3_undo(c)
      if (rc === 0) {
        lastError = null
        return null
      }
      if (rc < 0) {
        lastError = errorOf(rc)
        if (lastError) onError?.(lastError)
        return null
      }
      const payload = readOut()
      const next = unpackId(exp.v3_cursor())
      lastError = null
      return { payload, nextCa: next ? formatId(next) : null }
    },

    /**
     * Redo the op named by `cursor` as a fresh op. Returns its payload and the
     * next cursor, or null when there is nothing to redo.
     * @param {string | null} cursor
     * @returns {{ payload: Uint8Array, nextCa: string | null } | null}
     */
    redo(cursor) {
      if (cursor == null) {
        lastError = null
        return null
      }
      const p = parseId(cursor)
      if (!p) {
        lastError = errorOf(-1)
        return null
      }
      const rc = exp.v3_redo(packId(p))
      if (rc === 0) {
        lastError = null
        return null
      }
      if (rc < 0) {
        lastError = errorOf(rc)
        if (lastError) onError?.(lastError)
        return null
      }
      const payload = readOut()
      const next = unpackId(exp.v3_cursor())
      lastError = null
      return { payload, nextCa: next ? formatId(next) : null }
    },
  }
}

export { formatId, parseId, packId, unpackId }
