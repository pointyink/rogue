// @ts-check
//
// opaque_envelope_v0 — pass-through top-level frame for an opaque sync envelope.
// See opaque_envelope_v0.md. Disc 7 is distinct from v2's multi_op_v0 (disc 3);
// the transport parses the clear envelope metadata and treats the body as
// opaque (v3 frames or future ciphertext).

export const DISC = 7

/**
 * Identity. Provided for symmetry with the other codecs — encoders produce
 * the bytes that the outer wire frame will length-prefix.
 * @param {Uint8Array} payload
 * @returns {Uint8Array}
 */
export function encode(payload) {
  return payload
}

/**
 * Identity. The caller-supplied slice (already bounded by the outer wire
 * frame's length) is the payload.
 * @param {Uint8Array} buf
 * @returns {Uint8Array}
 */
export function decode(buf) {
  return buf
}
