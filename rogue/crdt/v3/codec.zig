const std = @import("std");
const ids = @import("ids.zig");
const doc_mod = @import("doc.zig");

pub const EventId = ids.EventId;
pub const Op = doc_mod.Op;
pub const Target = doc_mod.Target;

/// Wire kind discriminator. Stable: never renumber.
pub const Kind = enum(u8) { insert = 0, hide = 1, show = 2 };

// Fixed 64-byte header, little-endian. Variable sections follow, aligned so a
// decoder can produce typed-array views with no copy:
//
//   64 ..            deps[].replica   u16  (2-byte aligned)
//   align4 ..        deps[].seq       u32  (4-byte aligned)
//   align4 ..        text[]           u16  (2-byte aligned)   insert only
//   align4 ..        targets[].replica u16                   vis only
//   align4 ..        targets[].seq     u32
//   align4 ..        targets[].len     u32
const header_size: usize = 64;

const off_magic0: usize = 0;
const off_magic1: usize = 1;
const off_version: usize = 2;
const off_kind: usize = 3;
const off_deps_len: usize = 4;
const off_flags: usize = 5;
const off_id_replica: usize = 8;
const off_id_seq: usize = 10;
const off_rank: usize = 14;
const off_anchor_replica: usize = 18;
const off_anchor_seq: usize = 20;
const off_deps_rep: usize = 24;
const off_deps_seq: usize = 28;
const off_text: usize = 32;
const off_text_len: usize = 36;
const off_targets_rep: usize = 40;
const off_targets_seq: usize = 44;
const off_targets_len: usize = 48;
const off_targets_count: usize = 52;
const off_total: usize = 56;

const magic0: u8 = 'R';
const magic1: u8 = '3';
const version: u8 = 1;
const flag_anchor: u8 = 1;

fn readU16(bytes: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, bytes[off..][0..2], .little);
}

fn readU32(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}

fn writeU16(bytes: []u8, off: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[off..][0..2], value, .little);
}

fn writeU32(bytes: []u8, off: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[off..][0..4], value, .little);
}

fn align4(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

fn viewU16(bytes: []const u8, off: usize, n: usize) []const u16 {
    const p: [*]const u16 = @ptrCast(@alignCast(bytes.ptr + off));
    return p[0..n];
}

fn viewU32(bytes: []const u8, off: usize, n: usize) []const u32 {
    const p: [*]const u32 = @ptrCast(@alignCast(bytes.ptr + off));
    return p[0..n];
}

/// A decoded op that borrows the input buffer. `text` and the target arrays are
/// zero-copy views; no allocation happens in `decode`.
pub const View = struct {
    kind: Kind,
    id: EventId,
    rank: u32,
    anchor: ?EventId,
    deps_replica: []const u16,
    deps_seq: []const u32,
    text: []const u16,
    targets_replica: []const u16,
    targets_seq: []const u32,
    targets_len: []const u32,

    pub fn depsLen(self: View) usize {
        return self.deps_replica.len;
    }

    pub fn depsAt(self: View, i: usize) EventId {
        return .{ .replica = self.deps_replica[i], .seq = self.deps_seq[i] };
    }

    pub fn targetsCount(self: View) usize {
        return self.targets_replica.len;
    }

    pub fn targetAt(self: View, i: usize) Target {
        return .{
            .id = .{ .replica = self.targets_replica[i], .seq = self.targets_seq[i] },
            .len = self.targets_len[i],
        };
    }
};

pub const DecodeError = error{
    Truncated,
    BadMagic,
    BadVersion,
    BadKind,
    TooManyDeps,
    BadLength,
    Unaligned,
    OutOfRange,
    BadFlags,
    BadShape,
    BadId,
};

/// Encode one op. Layout is deterministic; all padding bytes are zero.
pub fn encode(allocator: std.mem.Allocator, op: Op) ![]align(8) u8 {
    const deps = op.deps();
    if (deps.len > doc_mod.MAX_DEPS or deps.len > 255) return error.TooManyDeps;
    const deps_len: u8 = @intCast(deps.len);

    const kind: Kind = switch (op) {
        .insert => .insert,
        .hide => .hide,
        .show => .show,
    };
    const text: []const u16 = switch (op) {
        .insert => |o| o.text,
        else => &[_]u16{},
    };
    const targets: []const Target = switch (op) {
        .hide => |o| o.targets,
        .show => |o| o.targets,
        else => &[_]Target{},
    };
    const anchor: ?EventId = switch (op) {
        .insert => |o| o.anchor,
        else => null,
    };

    if (kind == .insert and text.len == 0) return error.BadShape;
    if (kind != .insert and targets.len == 0) return error.BadShape;

    var off: usize = header_size;
    const deps_rep_off = off;
    off = align4(off + deps.len * 2);
    const deps_seq_off = off;
    off = align4(off + deps.len * 4);
    const text_off = off;
    off = align4(off + text.len * 2);
    const targets_rep_off = off;
    off = align4(off + targets.len * 2);
    const targets_seq_off = off;
    off = align4(off + targets.len * 4);
    const targets_len_off = off;
    off = align4(off + targets.len * 4);
    const total = off;
    if (total > std.math.maxInt(u32)) return error.OutOfRange;

    const buf = try allocator.alignedAlloc(u8, .@"8", total);
    @memset(buf, 0);

    buf[off_magic0] = magic0;
    buf[off_magic1] = magic1;
    buf[off_version] = version;
    buf[off_kind] = @intFromEnum(kind);
    buf[off_deps_len] = deps_len;
    buf[off_flags] = if (anchor != null) flag_anchor else 0;

    const op_id = op.id();
    writeU16(buf, off_id_replica, op_id.replica);
    writeU32(buf, off_id_seq, op_id.seq);
    writeU32(buf, off_rank, op.rank());
    if (anchor) |a| {
        writeU16(buf, off_anchor_replica, a.replica);
        writeU32(buf, off_anchor_seq, a.seq);
    }

    writeU32(buf, off_deps_rep, @intCast(deps_rep_off));
    writeU32(buf, off_deps_seq, @intCast(deps_seq_off));
    writeU32(buf, off_text, @intCast(text_off));
    writeU32(buf, off_text_len, @intCast(text.len));
    writeU32(buf, off_targets_rep, @intCast(targets_rep_off));
    writeU32(buf, off_targets_seq, @intCast(targets_seq_off));
    writeU32(buf, off_targets_len, @intCast(targets_len_off));
    writeU32(buf, off_targets_count, @intCast(targets.len));
    writeU32(buf, off_total, @intCast(total));

    for (deps, 0..) |dep, i| {
        writeU16(buf, deps_rep_off + i * 2, dep.replica);
        writeU32(buf, deps_seq_off + i * 4, dep.seq);
    }
    for (text, 0..) |c, i| writeU16(buf, text_off + i * 2, c);
    for (targets, 0..) |t, i| {
        writeU16(buf, targets_rep_off + i * 2, t.id.replica);
        writeU32(buf, targets_seq_off + i * 4, t.id.seq);
        writeU32(buf, targets_len_off + i * 4, t.len);
    }

    return buf;
}

/// Decode one op without allocating. The returned `View` borrows `bytes`.
/// The buffer must be **4-byte aligned** and little-endian; the encoder returns
/// an 8-aligned buffer. A network frame should be aligned, or copied once on
/// the host side.
/// Length of the frame at the start of `bytes`. A multi-op payload is a
/// concatenation of frames; this walks it without decoding twice, and the
/// alignment is preserved because every encoded frame is 4-byte sized.
pub fn frameLen(bytes: []const u8) DecodeError!usize {
    if (bytes.len < header_size) return error.Truncated;
    if (bytes[off_magic0] != magic0 or bytes[off_magic1] != magic1) return error.BadMagic;
    if (bytes[off_version] != version) return error.BadVersion;
    const total: usize = @intCast(readU32(bytes, off_total));
    if (total < header_size or total > bytes.len) return error.BadLength;
    return total;
}

pub fn decode(bytes: []const u8) DecodeError!View {
    if (bytes.len < header_size) return error.Truncated;
    if (@intFromPtr(bytes.ptr) % 4 != 0) return error.Unaligned;
    if (bytes[off_magic0] != magic0 or bytes[off_magic1] != magic1) return error.BadMagic;
    if (bytes[off_version] != version) return error.BadVersion;
    const kind = std.meta.intToEnum(Kind, bytes[off_kind]) catch return error.BadKind;

    const deps_len = bytes[off_deps_len];
    const flags = bytes[off_flags];
    if (deps_len > doc_mod.MAX_DEPS) return error.TooManyDeps;
    if ((flags & ~flag_anchor) != 0) return error.BadFlags;

    const total_u32 = readU32(bytes, off_total);
    const total: usize = @intCast(total_u32);
    if (total != bytes.len) return error.BadLength;
    if (total < header_size) return error.Truncated;

    const id = EventId{
        .replica = readU16(bytes, off_id_replica),
        .seq = readU32(bytes, off_id_seq),
    };
    if (id.replica == 0 or id.seq == 0) return error.BadId;
    const rank = readU32(bytes, off_rank);
    if (rank == 0) return error.BadShape;

    const anchor_rep = readU16(bytes, off_anchor_replica);
    const anchor_seq = readU32(bytes, off_anchor_seq);
    const anchor: ?EventId = if ((flags & flag_anchor) != 0)
        .{ .replica = anchor_rep, .seq = anchor_seq }
    else blk: {
        if (anchor_rep != 0 or anchor_seq != 0) return error.BadFlags;
        break :blk null;
    };
    if (anchor) |a| {
        if (a.replica == 0) return error.BadId;
    }

    const deps_rep: usize = @intCast(readU32(bytes, off_deps_rep));
    const deps_seq: usize = @intCast(readU32(bytes, off_deps_seq));
    const text_off: usize = @intCast(readU32(bytes, off_text));
    const text_len: usize = @intCast(readU32(bytes, off_text_len));
    const targets_rep: usize = @intCast(readU32(bytes, off_targets_rep));
    const targets_seq: usize = @intCast(readU32(bytes, off_targets_seq));
    const targets_len: usize = @intCast(readU32(bytes, off_targets_len));
    const targets_count: usize = @intCast(readU32(bytes, off_targets_count));

    if (deps_rep < header_size or deps_rep % 2 != 0) return error.Unaligned;
    if (deps_seq % 4 != 0) return error.Unaligned;
    if (text_off % 2 != 0) return error.Unaligned;
    if (targets_rep % 2 != 0) return error.Unaligned;
    if (targets_seq % 4 != 0) return error.Unaligned;
    if (targets_len % 4 != 0) return error.Unaligned;

    // Compute in u64: on wasm32 `usize` is u32 and these offsets are wire u32,
    // so the additions/multiplications can otherwise overflow.
    const total64: u64 = total;
    const deps_rep_end = @as(u64, deps_rep) + @as(u64, deps_len) * 2;
    const deps_seq_end = @as(u64, deps_seq) + @as(u64, deps_len) * 4;
    const text_end = @as(u64, text_off) + @as(u64, text_len) * 2;
    const targets_rep_end = @as(u64, targets_rep) + @as(u64, targets_count) * 2;
    const targets_seq_end = @as(u64, targets_seq) + @as(u64, targets_count) * 4;
    const targets_len_end = @as(u64, targets_len) + @as(u64, targets_count) * 4;
    if (deps_rep_end > total64 or deps_seq_end > total64 or text_end > total64 or
        targets_rep_end > total64 or targets_seq_end > total64 or targets_len_end > total64)
    {
        return error.OutOfRange;
    }
    if (deps_rep_end > @as(u64, deps_seq) or deps_seq_end > @as(u64, text_off) or
        text_end > @as(u64, targets_rep) or targets_rep_end > @as(u64, targets_seq) or
        targets_seq_end > @as(u64, targets_len))
    {
        return error.OutOfRange;
    }

    switch (kind) {
        .insert => {
            if (text_len == 0 or targets_count != 0) return error.BadShape;
        },
        .hide, .show => {
            if (text_len != 0 or targets_count == 0) return error.BadShape;
            if (anchor != null) return error.BadFlags;
        },
    }

    const view = View{
        .kind = kind,
        .id = id,
        .rank = rank,
        .anchor = anchor,
        .deps_replica = viewU16(bytes, deps_rep, deps_len),
        .deps_seq = viewU32(bytes, deps_seq, deps_len),
        .text = viewU16(bytes, text_off, text_len),
        .targets_replica = viewU16(bytes, targets_rep, targets_count),
        .targets_seq = viewU32(bytes, targets_seq, targets_count),
        .targets_len = viewU32(bytes, targets_len, targets_count),
    };

    var i: usize = 0;
    while (i < view.depsLen()) : (i += 1) {
        const dep = view.depsAt(i);
        if (dep.replica == 0 or dep.seq == 0) return error.BadId;
    }
    i = 0;
    while (i < view.targetsCount()) : (i += 1) {
        const t = view.targetAt(i);
        if (t.id.replica == 0 or t.id.seq == 0 or t.len == 0) return error.BadShape;
    }

    return view;
}

// ── tests ───────────────────────────────────────────────────────────────────

fn expectEqU16(a: []const u16, b: []const u16) !void {
    try std.testing.expectEqualSlices(u16, a, b);
}

test "codec round-trips insert, hide and show, zero-copy" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    const b = doc.idAt(1) orelse return error.NoB;
    var hide_buf: [8]Target = undefined;
    const hide = try doc.localHide(1, 1, &hide_buf);
    const show = try doc.localShow(&[_]Target{.{ .id = b, .len = 1 }});

    const insert_op = try doc.localInsert(0, &[_]u16{ 'x', 'y' });

    const ops = [_]doc_mod.Op{ .{ .insert = insert_op }, .{ .hide = hide }, .{ .show = show } };
    for (ops) |op| {
        const buf = try encode(std.testing.allocator, op);
        defer std.testing.allocator.free(buf);
        const buf2 = try encode(std.testing.allocator, op);
        defer std.testing.allocator.free(buf2);
        try std.testing.expectEqualSlices(u8, buf, buf2); // deterministic

        const view = try decode(buf);
        try std.testing.expect(op.id().eql(view.id));
        try std.testing.expectEqual(op.rank(), view.rank);
        try std.testing.expectEqual(op.deps().len, view.depsLen());

        switch (op) {
            .insert => |o| {
                try std.testing.expectEqual(Kind.insert, view.kind);
                try std.testing.expectEqual(o.anchor == null, view.anchor == null);
                if (o.anchor) |a| try std.testing.expect(a.eql(view.anchor.?));
                try expectEqU16(o.text, view.text);
                // Zero-copy: the text view points into the input buffer.
                const p = @intFromPtr(view.text.ptr);
                try std.testing.expect(p >= @intFromPtr(buf.ptr));
                try std.testing.expect(p + view.text.len * 2 <= @intFromPtr(buf.ptr) + buf.len);
                try std.testing.expect(p % 2 == 0);
            },
            .hide => |o| {
                try std.testing.expectEqual(Kind.hide, view.kind);
                try std.testing.expectEqual(o.targets.len, view.targetsCount());
                for (o.targets, 0..) |t, i| {
                    const got = view.targetAt(i);
                    try std.testing.expect(t.id.eql(got.id));
                    try std.testing.expectEqual(t.len, got.len);
                }
            },
            .show => |o| {
                try std.testing.expectEqual(Kind.show, view.kind);
                try std.testing.expectEqual(o.targets.len, view.targetsCount());
                for (o.targets, 0..) |t, i| {
                    const got = view.targetAt(i);
                    try std.testing.expect(t.id.eql(got.id));
                    try std.testing.expectEqual(t.len, got.len);
                }
            },
        }
    }
}

test "codec rejects malformed bytes" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const ins = try doc.localInsert(0, &[_]u16{'a'});
    const buf = try encode(std.testing.allocator, .{ .insert = ins });
    defer std.testing.allocator.free(buf);

    try std.testing.expectError(error.Truncated, decode(buf[0..10]));
    try std.testing.expectError(error.BadLength, decode(buf[0 .. buf.len - 1]));

    const bad_magic = try std.testing.allocator.dupe(u8, buf);
    defer std.testing.allocator.free(bad_magic);
    bad_magic[0] = 'X';
    try std.testing.expectError(error.BadMagic, decode(bad_magic));

    const bad_kind = try std.testing.allocator.dupe(u8, buf);
    defer std.testing.allocator.free(bad_kind);
    bad_kind[off_kind] = 9;
    try std.testing.expectError(error.BadKind, decode(bad_kind));

    const bad_off = try std.testing.allocator.dupe(u8, buf);
    defer std.testing.allocator.free(bad_off);
    writeU32(bad_off, off_deps_seq, 3);
    try std.testing.expectError(error.Unaligned, decode(bad_off));

    const bad_total = try std.testing.allocator.dupe(u8, buf);
    defer std.testing.allocator.free(bad_total);
    writeU32(bad_total, off_total, @intCast(buf.len + 4));
    try std.testing.expectError(error.BadLength, decode(bad_total));

    const bad_seq = try std.testing.allocator.dupe(u8, buf);
    defer std.testing.allocator.free(bad_seq);
    writeU32(bad_seq, off_id_seq, 0);
    try std.testing.expectError(error.BadId, decode(bad_seq));

    // An anchor on a hide/show is not a valid shape.
    var hdoc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer hdoc.deinit();
    _ = try hdoc.localInsert(0, &[_]u16{'a'});
    var hbuf_targets: [8]Target = undefined;
    const hide = try hdoc.localHide(0, 1, &hbuf_targets);
    const hbuf = try encode(std.testing.allocator, .{ .hide = hide });
    defer std.testing.allocator.free(hbuf);
    const bad_anchor = try std.testing.allocator.dupe(u8, hbuf);
    defer std.testing.allocator.free(bad_anchor);
    bad_anchor[off_flags] |= flag_anchor;
    writeU16(bad_anchor, off_anchor_replica, 1);
    writeU32(bad_anchor, off_anchor_seq, 1);
    try std.testing.expectError(error.BadFlags, decode(bad_anchor));
}

test "codec rejects a misaligned base" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const ins = try doc.localInsert(0, &[_]u16{'a'});
    const buf = try encode(std.testing.allocator, .{ .insert = ins });
    defer std.testing.allocator.free(buf);

    const raw = try std.testing.allocator.alloc(u8, buf.len + 1);
    defer std.testing.allocator.free(raw);
    @memcpy(raw[1..][0..buf.len], buf);
    try std.testing.expect(@intFromPtr(raw.ptr + 1) % 4 != 0);
    try std.testing.expectError(error.Unaligned, decode(raw[1..][0..buf.len]));
}

test "frameLen walks a concatenated payload" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const ins = try doc.localInsert(0, &[_]u16{'a'});
    const buf = [_]u16{'a'};
    _ = buf;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f1 = try encode(a, .{ .insert = ins });
    const f2 = try encode(a, .{ .insert = ins });

    // Concatenate and walk it.
    const joined = try a.alloc(u8, f1.len + f2.len);
    @memcpy(joined[0..f1.len], f1);
    @memcpy(joined[f1.len..], f2);
    try std.testing.expectEqual(f1.len, try frameLen(joined));
    try std.testing.expectEqual(f2.len, try frameLen(joined[f1.len..]));
}
