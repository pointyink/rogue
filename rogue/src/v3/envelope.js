// @ts-check
//
// Rogue v3 outer envelope codec (mirrors pointy server/internal/hub/v3env.go).
// This is the clear transport header; the body is opaque v3 frames (or future
// encrypted bytes). The server keys storage/acks/since by (replica, envSeq).
// On the wire it travels inside the opaque_envelope_v0 top-level frame (disc 7).

export const HEADER_SIZE = 32
export const MAGIC0 = 0x52 // R
export const MAGIC1 = 0x33 // 3
export const MAGIC2 = 0x45 // E
export const MAGIC3 = 0x31 // 1
export const ADDRESSING_BATCH = 'batch'

/**
 * @typedef {{ replica: number, envSeq: number, epoch?: number, body: Uint8Array }} EnvelopeInput
 * @typedef {{ replica: number, envSeq: number, epoch: number, body: Uint8Array }} Envelope
 */

/**
 * @param {EnvelopeInput} env
 * @returns {Uint8Array}
 */
export function encodeEnvelope({ replica, envSeq, epoch = 0, body }) {
  if (!Number.isInteger(replica) || replica <= 0 || replica > 0xffff) throw new Error('bad replica')
  if (!Number.isInteger(envSeq) || envSeq <= 0 || envSeq > 0xffffffff) throw new Error('bad envSeq')
  if (!Number.isSafeInteger(epoch) || epoch < 0) throw new Error('bad epoch')
  if (!body || body.byteLength === 0) throw new Error('empty envelope body')
  const out = new Uint8Array(HEADER_SIZE + body.byteLength)
  const v = new DataView(out.buffer)
  out[0] = MAGIC0; out[1] = MAGIC1; out[2] = MAGIC2; out[3] = MAGIC3
  v.setUint16(4, replica, true)
  v.setUint16(6, 0, true) // flags: batch addressing
  v.setUint32(8, envSeq, true)
  v.setUint32(12, body.byteLength, true)
  v.setUint32(16, 0, true) // inner_len
  v.setUint32(20, 0, true) // reserved
  v.setBigUint64(24, BigInt(epoch), true)
  out.set(body, HEADER_SIZE)
  return out
}

/**
 * @param {Uint8Array} bytes
 * @returns {Envelope | null}
 */
export function decodeEnvelope(bytes) {
  if (!bytes || bytes.byteLength < HEADER_SIZE) return null
  if (bytes[0] !== MAGIC0 || bytes[1] !== MAGIC1 || bytes[2] !== MAGIC2 || bytes[3] !== MAGIC3) return null
  const v = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  if (v.getUint16(6, true) !== 0) return null
  if (v.getUint32(16, true) !== 0 || v.getUint32(20, true) !== 0) return null
  const replica = v.getUint16(4, true)
  const envSeq = v.getUint32(8, true)
  const bodyLen = v.getUint32(12, true)
  if (replica === 0 || envSeq === 0 || bodyLen === 0) return null
  if (HEADER_SIZE + bodyLen !== bytes.byteLength) return null
  const epochBig = v.getBigUint64(24, true)
  if (epochBig > BigInt(Number.MAX_SAFE_INTEGER)) return null
  const epoch = Number(epochBig)
  return { replica, envSeq, epoch, body: bytes.subarray(HEADER_SIZE) }
}

/** @param {{ replica: number, envSeq: number }} env */
export function envelopeAddress(env) {
  return `${env.replica}:${env.envSeq}`
}

/** @param {string} addr @returns {{ replica: number, seq: number } | null} */
export function parseAddress(addr) {
  const colon = typeof addr === 'string' ? addr.indexOf(':') : -1
  if (colon <= 0) return null
  const replica = Number(addr.slice(0, colon))
  const seq = Number(addr.slice(colon + 1))
  if (!Number.isInteger(replica) || !Number.isInteger(seq) || replica <= 0 || seq <= 0) return null
  return { replica, seq }
}
