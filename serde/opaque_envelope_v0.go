// opaque_envelope_v0 — pass-through top-level frame for an opaque sync envelope.
// See opaque_envelope_v0.md. Disc 7 is distinct from v2's multi_op_v0 (disc 3);
// the transport parses the clear envelope metadata and treats the body as
// opaque (v3 frames or future ciphertext).
package serde

const OpaqueEnvelopeV0Disc uint16 = 7

// OpaqueEnvelopeV0Encode is identity. Provided for symmetry with the other
// codecs — encoders produce the bytes that the outer wire frame will
// length-prefix.
func OpaqueEnvelopeV0Encode(payload []byte) []byte {
	return payload
}

// OpaqueEnvelopeV0Decode is identity. The caller-supplied slice (already
// bounded by the outer wire frame's length) is the payload.
func OpaqueEnvelopeV0Decode(buf []byte) []byte {
	return buf
}
