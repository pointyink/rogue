// @ts-check
//
// Rogue v3 outer envelope codec (mirrors pointy server/internal/hub/v3env.go).
// This is the clear transport header; the body is opaque v3 units (or future
// encrypted bytes). The server keys storage/acks/since by (replica, envSeq).
// On the wire it travels inside the opaque_envelope_v0 top-level frame (disc 7).
//
// Layout `R3E2` (12-byte header, body runs to the end of the payload):
//   0  4  magic "R3E2"
//   4  2  replica u16 (nonzero)
//   6  2  flags u16 (0 = batch addressing; must be 0)
//   8  4  env_seq u32 (dense per replica, nonzero)
//  12  v  opaque body (non-empty)
//
// The epoch is not on the envelope: nothing bumps it today, and a snapshot's
// causal function (version vector) is the real fence. The document's epoch
// stays in sync.docs / sync_state / snapshot metadata for a future explicit
// generation boundary.

export const HEADER_SIZE = 12
export const MAGIC0 = 0x52 // R
export const MAGIC1 = 0x33 // 3
export const MAGIC2 = 0x45 // E
export const MAGIC3 = 0x32 // 2
export const ADDRESSING_BATCH = 'batch'

/**
 * @typedef {{ replica: number, envSeq: number, body: Uint8Array }} EnvelopeInput
 * @typedef {{ replica: number, envSeq: number, body: Uint8Array }} Envelope
 */

/**
 * @param {EnvelopeInput} env
 * @returns {Uint8Array}
 */
export function encodeEnvelope({ replica, envSeq, body }) {
  if (!Number.isInteger(replica) || replica <= 0 || replica > 0xffff) throw new Error('bad replica')
  if (!Number.isInteger(envSeq) || envSeq <= 0 || envSeq > 0xffffffff) throw new Error('bad envSeq')
  if (!body || body.byteLength === 0) throw new Error('empty envelope body')
  const out = new Uint8Array(HEADER_SIZE + body.byteLength)
  const v = new DataView(out.buffer)
  out[0] = MAGIC0; out[1] = MAGIC1; out[2] = MAGIC2; out[3] = MAGIC3
  v.setUint16(4, replica, true)
  v.setUint16(6, 0, true) // flags: batch addressing
  v.setUint32(8, envSeq, true)
  out.set(body, HEADER_SIZE)
  return out
}

/**
 * @param {Uint8Array} bytes
 * @returns {Envelope | null}
 */
export function decodeEnvelope(bytes) {
  if (!bytes || bytes.byteLength < HEADER_SIZE + 1) return null
  if (bytes[0] !== MAGIC0 || bytes[1] !== MAGIC1 || bytes[2] !== MAGIC2 || bytes[3] !== MAGIC3) return null
  const v = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  if (v.getUint16(6, true) !== 0) return null
  const replica = v.getUint16(4, true)
  const envSeq = v.getUint32(8, true)
  if (replica === 0 || envSeq === 0) return null
  return { replica, envSeq, body: bytes.subarray(HEADER_SIZE) }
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
