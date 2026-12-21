// @ts-check
//
// Rogue v3 unit frame header (mirrors crdt/v3/codec.zig version 2). A payload
// body is one or more units; a unit is one event-graph node from one replica,
// sharing one rank and dense contiguous seqs. The first op's id is
// `{ replica, startSeq }` and its rank is the unit rank — enough for the shell
// to key/order cached payloads and map ack addresses without decoding the body.

export const MAGIC = 0x52 // 'R'
export const VERSION = 2
export const HEADER_SIZE = 14
export const MAX_DEPS = 64

/**
 * @typedef {{ replica: number, startSeq: number, rank: number, opCount: number, depsLen: number }} UnitHeader
 */

/**
 * Read the header of the unit at the start of `bytes`. Returns null when the
 * bytes are not a v3 unit header (wrong magic/version/flags, truncated, or
 * zeros in a required field). Does not decode ops; the engine does that.
 * @param {Uint8Array} bytes
 * @returns {UnitHeader | null}
 */
export function readUnitHeader(bytes) {
  if (!bytes || bytes.byteLength < HEADER_SIZE) return null
  if (bytes[0] !== MAGIC || bytes[1] !== VERSION) return null
  if (bytes[2] !== 0) return null // flags must be 0
  const depsLen = bytes[3]
  if (depsLen > MAX_DEPS) return null
  const v = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  const replica = v.getUint16(4, true)
  const startSeq = v.getUint32(6, true)
  const rank = v.getUint32(10, true)
  if (replica === 0 || startSeq === 0 || rank === 0) return null
  // op_count is an unsigned LEB128 varint at offset 14.
  let pos = HEADER_SIZE
  let opCount = 0
  let shift = 0
  let closed = false
  for (let i = 0; i < 5; i++) {
    if (pos >= bytes.byteLength) return null
    const b = bytes[pos++]
    opCount += (b & 0x7f) * 2 ** shift
    if ((b & 0x80) === 0) {
      closed = true
      break
    }
    shift += 7
  }
  if (!closed || opCount === 0 || opCount > 0xffffffff) return null
  return { replica, startSeq, rank, opCount, depsLen }
}

/**
 * First op's id and the unit rank; the shell's cache key and sort key.
 * @param {Uint8Array} bytes
 * @returns {{ replica: number, seq: number, rank: number } | null}
 */
export function unitGid(bytes) {
  const h = readUnitHeader(bytes)
  return h ? { replica: h.replica, seq: h.startSeq, rank: h.rank } : null
}
