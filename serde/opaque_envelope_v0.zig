//! opaque_envelope_v0 — pass-through top-level frame for an opaque sync envelope.
//! See opaque_envelope_v0.md. Disc 7 is distinct from v2's multi_op_v0 (disc 3);
//! the transport parses the clear envelope metadata and treats the body as
//! opaque (v3 frames or future ciphertext).

const std = @import("std");

pub const DISC: u16 = 7;

/// Identity. Provided for symmetry with the other codecs — encoders produce
/// the bytes that the outer wire frame will length-prefix.
pub fn encode(payload: []const u8) []const u8 {
    return payload;
}

/// Identity. The caller-supplied slice (already bounded by the outer wire
/// frame's length) is the payload.
pub fn decode(buf: []const u8) []const u8 {
    return buf;
}

test "round-trip: r3e1 envelope bytes are opaque" {
    const payload = [_]u8{ 'R', '3', 'E', '1', 1, 0, 0, 0, 9, 0, 0, 0 };
    const enc = encode(&payload);
    const dec = decode(enc);
    try std.testing.expectEqualSlices(u8, &payload, enc);
    try std.testing.expectEqualSlices(u8, &payload, dec);
}

test "discriminator is 7" {
    try std.testing.expectEqual(@as(u16, 7), DISC);
}

test "round-trip: empty payload" {
    const payload: []const u8 = "";
    const enc = encode(payload);
    const dec = decode(enc);
    try std.testing.expectEqualSlices(u8, payload, enc);
    try std.testing.expectEqualSlices(u8, payload, dec);
}
