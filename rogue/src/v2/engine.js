// @ts-check
//
// The v2 engine (Fugue + rope), behind the same surface the editor shell uses
// for v3 (`src/v3/engine.js`). Extracted verbatim from `sync.js` so the shell
// can be constructed with either engine: the DOM/validation/cursor half does
// not change, and v2 stays the default until the v3 path is green on the
// existing suite.
//
// Boundary rules are v2's own, unchanged: bytes/text go through static `in_buf`
// / `out_buf`, nothing is allocated across, and every read copies.

import { CrdtErrorKind, parseCrdtError } from '../crdt_error.js'
import wasmBase64 from '../rogue.wasm.js'

/**
 * Create and initialize a v2 engine. Same options object as the v3 engine, so
 * `createRogueNode({ createEngine })` can be handed either.
 *
 * @param {{ onError?: (err: { type: number, name: string }) => void, replica: number, capacity?: number }} options
 */
export async function createV2Engine({ onError, replica, capacity = 1 << 16 }) {
  const wasmBytes = Uint8Array.from(atob(wasmBase64), (c) => c.charCodeAt(0))

  // mem is assigned after instantiation; jsLog is called only at runtime so the
  // reference is always valid by then.
  /** @type {WebAssembly.Memory} */
  let mem
  const { instance } = await WebAssembly.instantiate(wasmBytes, {
    env: {
      jsLog: (/** @type {number} */ ptr, /** @type {number} */ len) =>
        console.log('[wasm]', new TextDecoder().decode(new Uint8Array(mem.buffer, ptr, len))),
    },
  })

  // Destructure immediately so closures below don't close over a post-await const
  // (Vite's async transform creates a TDZ on const bindings captured by closures).
  const exp = /** @type {any} */ (instance.exports)
  mem = exp.memory
  const {
    rogue_init,
    rogue_in_ptr,
    rogue_out_ptr,
    rogue_out_len,
    rogue_render,
    rogue_render_range,
    rogue_render_at,
    rogue_render_at_range,
    rogue_addr_of_range,
    rogue_begin_batch,
    rogue_hide,
    rogue_insert,
    rogue_commit_batch,
    rogue_undo,
    rogue_redo,
    rogue_merge,
    rogue_revert_tail,
    rogue_deinit,
    rogue_op_bounds,
    rogue_vis_len,
    rogue_id_at,
    rogue_vis_ix,
    rogue_prev_vis,
    rogue_next_vis,
    rogue_head,
    rogue_ca_len,
    rogue_set_debug_logging,
    rogue_set_author,
    rogue_reserve,
    rogue_used_bytes,
    rogue_deinit: _deinit,
  } = exp
  void _deinit

  const inPtr = rogue_in_ptr()
  const outPtr = rogue_out_ptr()

  /** Write a UTF-8 string into in_buf. @param {string} str @returns {number} */
  function writeUtf8(str) {
    const bytes = new TextEncoder().encode(str)
    new Uint8Array(mem.buffer, inPtr, bytes.length).set(bytes)
    return bytes.length
  }

  /** Write a binary payload (multi_op_v0) into in_buf. @param {Uint8Array} bytes */
  function writeBytes(bytes) {
    new Uint8Array(mem.buffer, inPtr, bytes.byteLength).set(bytes)
    return bytes.byteLength
  }

  /** Read a binary payload from out_buf as a copy (a later call can detach the
   *  view, so callers never hold one). @returns {Uint8Array} */
  function readBytes() {
    const len = rogue_out_len()
    const out = new Uint8Array(len)
    out.set(new Uint8Array(mem.buffer, outPtr, len))
    return out
  }

  /** Write a UTF-16LE string into in_buf at a byte offset. @returns {number} */
  /** @param {number} byteOffset @param {string} str */
  function writeUtf16At(byteOffset, str) {
    const view = new Uint16Array(mem.buffer, inPtr + byteOffset, str.length)
    for (let i = 0; i < str.length; i++) view[i] = str.charCodeAt(i)
    return str.length * 2
  }

  /** @returns {string} */
  function readUtf8() {
    return new TextDecoder().decode(new Uint8Array(mem.buffer, outPtr, rogue_out_len()))
  }

  /** The content-address JSON that rogue_undo wrote back into in_buf. */
  function readCa() {
    return new TextDecoder().decode(new Uint8Array(mem.buffer, inPtr, rogue_ca_len()))
  }

  /** @returns {string} */
  function readUtf16() {
    return new TextDecoder('utf-16le').decode(
      new Uint8Array(mem.buffer, outPtr, rogue_out_len()),
    )
  }

  /** The document head as a content-address JSON string. */
  function head() {
    rogue_head()
    return readUtf8()
  }

  /** @returns {{ type: number, name: string } | null} */
  function readCrdtError() {
    return parseCrdtError(readUtf8())
  }

  function renderText() {
    rogue_render()
    return readUtf16()
  }

  const crdt = {
    /** Render the doc, or the inclusive range between two node ids. Returns
     *  null if a scoped render hits a stale fencepost id (caller should fall
     *  back to a full-doc diff) — an empty string on a real render failure. */
    /** @param {string} [startId] @param {string} [endId] */
    render(startId, endId) {
      const ok =
        startId === undefined
          ? rogue_render()
          : rogue_render_range(writeUtf8(`${startId}\n${endId}`))
      if (!ok) {
        const err = readCrdtError()
        if (err?.type === CrdtErrorKind.unknown_id) return null
        console.error('[sync] render failed', err)
        onError?.(err ?? { type: -1, name: 'unknown' })
        return ''
      }
      return readUtf16()
    },

    /** Render the doc (or a range) at a historical content address. */
    /** @param {string} addr @param {string} [startId] @param {string} [endId] */
    renderAt(addr, startId, endId) {
      const ok =
        startId === undefined
          ? rogue_render_at(writeUtf8(addr))
          : rogue_render_at_range(writeUtf8(`${addr}\n${startId}\n${endId}`))
      if (!ok) {
        const err = readCrdtError()
        if (err?.type === CrdtErrorKind.unknown_id || err?.type === CrdtErrorKind.out_of_bounds) {
          return null
        }
        console.error('[sync] renderAt failed', err)
        onError?.(err ?? { type: -1, name: 'unknown' })
        return ''
      }
      return readUtf16()
    },

    /** The content address of the doc or a range. */
    /** @param {string} [startId] @param {string} [endId] */
    addrOf(startId, endId) {
      if (startId === undefined) {
        rogue_head()
        return readUtf8()
      }
      if (!rogue_addr_of_range(writeUtf8(`${startId}\n${endId}`))) {
        const err = readCrdtError()
        if (err?.type === CrdtErrorKind.unknown_id || err?.type === CrdtErrorKind.out_of_bounds) {
          return null
        }
        console.error('[sync] addrOf failed', err)
        onError?.(err ?? { type: -1, name: 'unknown' })
        return null
      }
      return readUtf8()
    },

    /** The two visible neighbours bracketing a payload's content — valid before
     *  applying and after. @param {Uint8Array} payload */
    visIxBounds(payload) {
      if (rogue_op_bounds(writeBytes(payload)) === 0) return null
      const parts = readUtf8().split(',')
      return { minIx: parseInt(parts[0], 10), maxIx: parseInt(parts[1], 10) }
    },

    /** The node id at a vis index, as "r:s". @param {number} ix */
    /** @param {number} ix @returns {string | null} */
    idAtVisIx(ix) {
      if (!rogue_id_at(ix)) return null
      return readUtf8()
    },

    /** The vis index of a node id, or null if not visible. @param {string} id */
    /** @param {string} id @returns {number | null} */
    visIxOf(id) {
      const n = rogue_vis_ix(writeUtf8(id))
      return n < 0 ? null : n
    },

    /** The visible node id after `id`, or null past the end. */
    /** @param {string} id @returns {string | null} */
    nextVisId(id) {
      return rogue_next_vis(writeUtf8(id)) ? readUtf8() : null
    },

    /** The visible node id before `id`, or null past the start. */
    /** @param {string} id @returns {string | null} */
    prevVisId(id) {
      return rogue_prev_vis(writeUtf8(id)) ? readUtf8() : null
    },

    visLen() {
      return rogue_vis_len()
    },

    /** @param {Uint8Array} payload
     *  @returns {number} 1 = applied, 0 = parkable, -1 = permanently malformed */
    merge(payload) {
      return rogue_merge(writeBytes(payload))
    },

    /** @param {number} k @returns {number} groups actually reverted */
    /** @param {number} k @returns {number} */
    revertTail(k) {
      return rogue_revert_tail(k)
    },

    /** Step inward from a captured region's outside brackets to the ids of the
     *  region's *current* content (post-mutation). */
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

  // Initialized here, not by the caller: the factory owns the whole lifetime so
  // `createRogueNode` does not need to know an engine has a separate init step.
  if (!rogue_init(replica, capacity)) {
    throw new Error('rogue_init failed — out of memory allocating the CRDT')
  }

  return {
    // ── engine-level surface (the part v3 has to match) ─────────────────────
    deinit() {
      rogue_deinit()
    },
    /** @param {boolean} on */
    setDebugLogging(on) {
      rogue_set_debug_logging(on ? 1 : 0)
    },
    /** @param {number} author @returns {boolean} */
    setAuthor(author) {
      return !!rogue_set_author(author)
    },
    /** @param {number} nodes */
    reserve(nodes) {
      rogue_reserve(nodes)
    },
    usedBytes() {
      return rogue_used_bytes()
    },

    /** The document head as a content-address JSON string. */
    head,

    /** Invert the op at `ca`. @param {string | null} ca */
    undo(ca) {
      // Closure, not `this`: a detached call must not lose the head lookup.
      const frontier = ca ?? head()
      if (!rogue_undo(writeUtf8(frontier))) return null
      return { payload: readBytes(), nextCa: readCa() }
    },

    /** Invert the next op past `ca`. @param {string} ca */
    /** @param {string} ca */
    redo(ca) {
      if (!rogue_redo(writeUtf8(ca))) return null
      return { payload: readBytes(), nextCa: readCa() }
    },

    beginBatch() {
      rogue_begin_batch()
    },
    /** @param {number} pos @param {number} len @returns {boolean} */
    hide(pos, len) {
      return !!rogue_hide(pos, len)
    },
    /** Write UTF-16 text into in_buf for the next `insert`. */
    /** @param {number} byteOffset @param {string} text @returns {number} */
    writeTextAt(byteOffset, text) {
      return writeUtf16At(byteOffset, text)
    },
    /** @param {number} pos @param {number} byteOffset @param {number} byteLen @returns {boolean} */
    insert(pos, byteOffset, byteLen) {
      return !!rogue_insert(pos, byteOffset, byteLen)
    },
    /** @returns {Uint8Array | -1 | 0} the committed payload, -1 on merge
     *  failure, 0 when nothing was committed (falsy, as the shell expects). */
    commitBatch() {
      const committed = rogue_commit_batch()
      if (committed === -1 || !committed) return committed
      return readBytes()
    },

    readCrdtError,
    renderText,

    /**
     * The shell's payload id: v2's group header (replica u16 + seq u32 at the
     * start of the multi_op envelope).
     * @param {Uint8Array} payload
     */
    payloadGid(payload) {
      const v = new DataView(payload.buffer, payload.byteOffset, payload.byteLength)
      return { replica: v.getUint16(0, true), seq: v.getUint32(2, true) }
    },

    // ── the query surface the shell already speaks ─────────────────────────
    ...crdt,
    /** @param {number} ix @returns {string | null} */
    idAt(ix) {
      return crdt.idAtVisIx(ix)
    },
    /** @param {string} id @returns {number | null} */
    visIx(id) {
      return crdt.visIxOf(id)
    },
    /** @param {string} id @returns {string | null} */
    prevVis(id) {
      return crdt.prevVisId(id)
    },
    /** @param {string} id @returns {string | null} */
    nextVis(id) {
      return crdt.nextVisId(id)
    },
  }
}
