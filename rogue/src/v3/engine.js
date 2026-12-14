// @ts-check
//
// The v3 engine, spoken to through crdt/v3/wasm.zig. This is the layer the
// editor shell talks to: a v2-shaped surface over a different engine, so the
// DOM/validation/cursor half of `sync.js` does not have to know which CRDT is
// underneath.
//
// Boundary rules (same as v2, see src/sync.js):
//   * bytes/text go into the module through `in_buf`, results come out of
//     `out_buf`; nothing is allocated across the boundary;
//   * a view into `memory.buffer` is only read in the same tick — any call that
//     grows memory detaches it — so every read copies;
//   * ids are packed u64 `(replica << 32) | seq`, exposed as BigInt; 0n = none.

import wasmBase64 from './rogue.wasm.js'

/** @typedef {{ type: number, name: string }} EngineError */

// Keep in sync with the `E_*` constants in crdt/v3/wasm.zig.
const E_MISSING_DEP = -2
const E_MISSING_ANCHOR = -3
const E_MISSING_TARGET = -4
const E_OOM = -5
const E_STATE = -6
const E_OVERFLOW = -7
const E_UNKNOWN_ID = -8
const E_INVALID_RANGE = -9
const E_TOO_MANY_DEPS = -10
const E_TOO_MANY_OPS = -11
const E_SEQ_OUT_OF_RANGE = -12
const E_BAD_UNWIND = -13

const E_NAMES = new Map([
  [-1, 'invalid'],
  [E_MISSING_DEP, 'missing_dep'],
  [E_MISSING_ANCHOR, 'missing_anchor'],
  [E_MISSING_TARGET, 'missing_target'],
  [E_OOM, 'out_of_memory'],
  [E_STATE, 'bad_state'],
  [E_OVERFLOW, 'overflow'],
  [E_UNKNOWN_ID, 'unknown_id'],
  [E_INVALID_RANGE, 'invalid_range'],
  [E_TOO_MANY_DEPS, 'too_many_deps'],
  [E_TOO_MANY_OPS, 'too_many_ops'],
  [E_SEQ_OUT_OF_RANGE, 'seq_out_of_range'],
  [E_BAD_UNWIND, 'bad_unwind'],
])

/** A parkable payload: a dependency has not arrived yet. */
const PARKABLE = new Set([E_MISSING_DEP, E_MISSING_ANCHOR, E_MISSING_TARGET])

/** @param {number} code */
function errorOf(code) {
  return { type: code, name: E_NAMES.get(code) ?? 'unknown' }
}

/**
 * @param {number} value
 * @returns {bigint}
 */
const big = (value) => BigInt(value)

/**
 * @param {bigint} id
 * @returns {{ replica: number, seq: number } | null}
 */
export function splitId(id) {
  if (id === 0n) return null
  return { replica: Number(id >> 32n), seq: Number(id & 0xffffffffn) }
}

/**
 * @param {number} replica
 * @param {number} seq
 * @returns {bigint}
 */
export function packId(replica, seq) {
  return (BigInt(replica) << 32n) | BigInt(seq >>> 0)
}

/**
 * @typedef {object} Engine
 * @property {number} replica
 * @property {(frames: Uint8Array) => { outcome: 'applied'|'park'|'drop', events: number, error?: EngineError }} apply
 * @property {(frames: Uint8Array) => number} merge v2 contract: 1 applied, 0 park, -1 drop
 * @property {(events: number) => number} unapplyEvents
 * @property {(units: number) => number} revertTail v2 contract, in payload units
 * @property {() => string} render
 * @property {(start: bigint, end: bigint) => string} renderRange
 * @property {() => number} visLen
 * @property {(ix: number) => bigint} idAt
 * @property {(id: bigint) => number | null} visIx
 * @property {(id: bigint) => bigint} prevVisId
 * @property {(id: bigint) => bigint} nextVisId
 * @property {(frames: Uint8Array) => { minIx: number, maxIx: number } | null} opBounds
 * @property {(at: number, text: string) => Uint8Array} insert
 * @property {(at: number, len: number) => Uint8Array} hide
 * @property {(targets: { id: bigint, len: number }[]) => Uint8Array} show
 * @property {() => number} usedBytes
 * @property {() => void} dispose
 */

/**
 * Same options object as `createV2Engine` so `createRogueNode({ createEngine })`
 * can be handed either engine. Returns an initialized engine.
 *
 * @param {{ replica: number, capacity?: number, wasmBase64?: string, onError?: (err: { type: number, name: string }) => void }} options
 * @returns {Promise<Engine>}
 */
export async function createEngine({
  replica,
  capacity = 1 << 12,
  wasmBase64: wasm = wasmBase64,
  onError,
}) {
  void onError
  const bytes = Uint8Array.from(atob(wasm), (c) => c.charCodeAt(0))
  const { instance } = await WebAssembly.instantiate(bytes, {})
  const exp = /** @type {any} */ (instance.exports)
  if (!exp.memory) throw new Error('rogue_v3.wasm does not export memory')

  /** Fresh view: any call can grow (and therefore detach) the old one. */
  const u8 = () => new Uint8Array(exp.memory.buffer)

  const inPtr = exp.v3_in_ptr()
  const outPtr = exp.v3_out_ptr()
  const inCap = exp.v3_in_cap()

  const init = exp.v3_init(replica, capacity)
  if (init !== 0) throw new Error(`v3_init failed: ${E_NAMES.get(init) ?? init}`)

  /** @type {number[]} events applied by each payload, in apply order — what revertTail counts. */
  const units = []

  /** @param {Uint8Array} frames */
  function writeFrames(frames) {
    if (frames.length > inCap) throw new Error(`payload too large: ${frames.length} > ${inCap}`)
    u8().set(frames, inPtr)
  }

  /** @returns {Uint8Array} a copy of the output the last call produced. */
  function readOut() {
    const len = exp.v3_out_len()
    return u8().slice(outPtr, outPtr + len)
  }

  /** @param {number} bytes */
  function readUtf16(bytes) {
    return new TextDecoder('utf-16le').decode(u8().subarray(outPtr, outPtr + bytes))
  }

  /** @type {Engine} */
  const engine = {
    replica,

    apply(frames) {
      writeFrames(frames)
      const rc = exp.v3_apply(frames.length)
      if (rc >= 0) {
        units.push(rc)
        return { outcome: /** @type {const} */ ('applied'), events: rc }
      }
      return {
        outcome: PARKABLE.has(rc) ? /** @type {const} */ ('park') : /** @type {const} */ ('drop'),
        events: 0,
        error: errorOf(rc),
      }
    },

    merge(frames) {
      const r = engine.apply(frames)
      if (r.outcome === 'applied') return 1
      return r.outcome === 'park' ? 0 : -1
    },

    unapplyEvents(events) {
      const removed = exp.v3_unapply(events)
      if (removed < 0) throw new Error(`v3_unapply(${events}) -> ${E_NAMES.get(removed) ?? removed}`)
      // Drop the unit bookkeeping for the events we just unwound.
      let left = removed
      while (left > 0 && units.length > 0) {
        const last = units[units.length - 1]
        if (last <= left) {
          left -= last
          units.pop()
        } else {
          units[units.length - 1] = last - left
          left = 0
        }
      }
      return removed
    },

    revertTail(count) {
      if (count <= 0) return 0
      if (count > units.length) throw new Error(`revertTail(${count}) with ${units.length} units`)
      let events = 0
      for (let i = units.length - count; i < units.length; i++) events += units[i]
      // unapplyEvents owns the unit bookkeeping; popping here as well would
      // drop a unit that was never unwound.
      engine.unapplyEvents(events)
      return count
    },

    render() {
      const n = exp.v3_render()
      if (n < 0) throw new Error(`v3_render -> ${E_NAMES.get(n) ?? n}`)
      return readUtf16(n)
    },

    renderRange(start, end) {
      const n = exp.v3_render_range(start, end)
      if (n === E_UNKNOWN_ID || n === E_INVALID_RANGE) return ''
      if (n < 0) throw new Error(`v3_render_range -> ${E_NAMES.get(n) ?? n}`)
      return readUtf16(n)
    },

    visLen() {
      return exp.v3_vis_len()
    },

    idAt(ix) {
      return big(exp.v3_id_at(ix))
    },

    visIx(id) {
      const ix = exp.v3_vis_ix(id)
      return ix < 0 ? null : ix
    },

    prevVisId(id) {
      return big(exp.v3_prev_vis(id))
    },

    nextVisId(id) {
      return big(exp.v3_next_vis(id))
    },

    opBounds(frames) {
      writeFrames(frames)
      if (exp.v3_op_bounds(frames.length) < 0) return null
      const out = readOut()
      const view = new DataView(out.buffer, out.byteOffset, out.byteLength)
      return { minIx: view.getUint32(0, true), maxIx: view.getUint32(4, true) }
    },

    insert(at, text) {
      if (text.length * 2 > inCap) throw new Error(`text too large: ${text.length}`)
      const view = new Uint16Array(exp.memory.buffer, inPtr, text.length)
      for (let i = 0; i < text.length; i++) view[i] = text.charCodeAt(i)
      const n = exp.v3_insert(at, text.length)
      if (n < 0) throw new Error(`v3_insert -> ${E_NAMES.get(n) ?? n}`)
      units.push(1)
      return readOut()
    },

    hide(at, len) {
      const n = exp.v3_hide(at, len)
      if (n < 0) throw new Error(`v3_hide -> ${E_NAMES.get(n) ?? n}`)
      units.push(1)
      return readOut()
    },

    show(targets) {
      const bytesLen = 4 + targets.length * 12
      if (bytesLen > inCap) throw new Error('too many show targets')
      const scratch = u8()
      const dv = new DataView(scratch.buffer, inPtr, bytesLen)
      dv.setUint32(0, targets.length, true)
      targets.forEach((t, i) => {
        dv.setBigUint64(4 + i * 12, t.id, true)
        dv.setUint32(12 + i * 12, t.len, true)
      })
      const n = exp.v3_show(bytesLen)
      if (n < 0) throw new Error(`v3_show -> ${E_NAMES.get(n) ?? n}`)
      units.push(1)
      return readOut()
    },

    usedBytes() {
      return exp.v3_used_bytes()
    },

    dispose() {
      exp.v3_deinit()
    },
  }

  return engine
}
