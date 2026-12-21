const std = @import("std");
const ids = @import("ids.zig");
const doc_mod = @import("doc.zig");

pub const EventId = ids.EventId;
pub const Op = doc_mod.Op;
pub const Target = doc_mod.Target;

/// Wire kind discriminator. Stable: never renumber.
pub const Kind = enum(u8) { insert = 0, hide = 1, show = 2 };

// A payload body is one or more **units**. A unit is one event-graph node: the
// ops come from one replica, share one rank, and consume dense contiguous seqs
// (an insert run takes `seq..seq+len-1`, a hide/show takes one seq). The unit
// header carries the shared metadata once; each op record carries only what is
// op-specific, and internal deps are derived (op[i].deps = [op[i-1].id]).
//
// Layout, little-endian; only the UTF-16 text section is aligned (to 2 bytes)
// so a decoder can hand out a `[]const u16` / `Uint16Array` view with no copy.
// Everything else is packed and read with unaligned-safe loads:
//
//   header (14 bytes + op_count varint):
//     0   1  magic       0x52 'R'
//     1   1  version     2
//     2   1  flags       0 (reserved, must be 0)
//     3   1  deps_len    0..MAX_DEPS (first op's external deps)
//     4   2  replica     u16, nonzero; shared by every op
//     6   4  start_seq   u32, nonzero; first op's seq
//    10   4  rank        u32, nonzero; shared by every op
//    14  var op_count    u32, nonzero
//   deps: deps_len × { replica u16, seq u32 }            (packed, 6 B each)
//   ops:  op_count × op:
//     kind_flags u8:
//       bits 0..1 kind: 0 insert, 1 hide, 2 show
//       bits 2..3 insert anchor mode:
//         0 none, 1 explicit (replica+seq follow), 2 first dep, 3 previous op's last id
//       bits 4..7 must be 0
//     insert: [anchor replica u16, seq u32 if explicit], text_len varint,
//             pad to even, text_len × u16
//     hide/show: targets_count varint, targets_count × { replica u16, seq u32, len varint }
//   tail: one zero byte if the unit length is odd (keeps the next unit even).
//
// `op_count` is a varint because a batch may legitimately hold more than 65k
// tiny ops; the rest of the header stays fixed-offset for cheap header reads.
const header_fixed: usize = 14;

const off_magic: usize = 0;
const off_version: usize = 1;
const off_flags: usize = 2;
const off_deps_len: usize = 3;
const off_replica: usize = 4;
const off_start_seq: usize = 6;
const off_rank: usize = 10;
const off_op_count: usize = 14;

const magic: u8 = 0x52; // 'R'
const version: u8 = 2;

const kind_mask: u8 = 0x03;
const anchor_mask: u8 = 0x0c;
const anchor_shift: u3 = 2;
const kind_flags_reserved_mask: u8 = 0xf0;

const anchor_none: u8 = 0;
const anchor_explicit: u8 = 1;
const anchor_first_dep: u8 = 2;
const anchor_prev_end: u8 = 3;

const dep_size: usize = 6;
const target_id_size: usize = 6;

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

fn viewU16(bytes: []const u8, off: usize, n: usize) []const u16 {
    const p: [*]const u16 = @ptrCast(@alignCast(bytes.ptr + off));
    return p[0..n];
}

fn varintLen(v: u32) usize {
    var n: usize = 1;
    var x: u32 = v >> 7;
    while (x != 0) : (x >>= 7) n += 1;
    return n;
}

fn writeVarint(buf: []u8, pos: *usize, value: u32) void {
    var v = value;
    while (v >= 0x80) {
        buf[pos.*] = @as(u8, @intCast(v & 0x7f)) | 0x80;
        pos.* += 1;
        v >>= 7;
    }
    buf[pos.*] = @intCast(v);
    pos.* += 1;
}

fn readVarint(bytes: []const u8, pos: *usize) DecodeError!u32 {
    var result: u64 = 0;
    var shift: u6 = 0;
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        if (pos.* >= bytes.len) return error.Truncated;
        const b = bytes[pos.*];
        pos.* += 1;
        result |= @as(u64, b & 0x7f) << shift;
        if ((b & 0x80) == 0) {
            if (result > std.math.maxInt(u32)) return error.OutOfRange;
            return @intCast(result);
        }
        shift += 7;
    }
    return error.OutOfRange;
}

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

pub const EncodeError = error{
    OutOfMemory,
    BadShape,
    BadId,
    TooManyDeps,
    TooManyOps,
    OutOfRange,
};

pub const Header = struct {
    replica: u16,
    start_seq: u32,
    rank: u32,
    op_count: u32,
    deps_len: u8,
    /// Offset of the packed deps records.
    deps_pos: usize,
    /// Offset of the first op record.
    ops_pos: usize,
};

/// A decoded op. `text` is a zero-copy view into the input buffer; `deps`
/// borrows the cursor's scratch array and is only valid until the next `next()`
/// (copy anything retained). Targets are read with `nextTarget`.
pub const OpView = struct {
    kind: Kind,
    id: EventId,
    rank: u32,
    anchor: ?EventId,
    deps: []const EventId,
    text: []const u16,
    targets_count: u32,
};

pub const Cursor = struct {
    bytes: []const u8,
    header: Header,
    pos: usize,
    op_index: u32,
    /// Next op's start seq (u64: an op may end at maxInt(u32), so the next
    /// logical seq can be maxInt(u32) + 1, which fails cleanly).
    next_seq: u64,
    prev_id: EventId,
    op_deps: [doc_mod.MAX_DEPS]EventId = undefined,
    tgt_scan_pos: usize = 0,
    tgt_scan_i: u32 = 0,
    tgt_count: u32 = 0,

    pub fn init(bytes: []const u8) DecodeError!Cursor {
        // UTF-16 text views are the only typed views; the input base must be
        // 2-byte aligned so an even in-unit offset stays naturally aligned.
        if (@intFromPtr(bytes.ptr) % 2 != 0) return error.Unaligned;
        if (bytes.len < header_fixed) return error.Truncated;
        if (bytes[off_magic] != magic) return error.BadMagic;
        if (bytes[off_version] != version) return error.BadVersion;
        if (bytes[off_flags] != 0) return error.BadFlags;
        const deps_len = bytes[off_deps_len];
        if (deps_len > doc_mod.MAX_DEPS) return error.TooManyDeps;
        const replica = readU16(bytes, off_replica);
        const start_seq = readU32(bytes, off_start_seq);
        const rank = readU32(bytes, off_rank);
        if (replica == 0 or start_seq == 0 or rank == 0) return error.BadShape;
        var pos: usize = off_op_count;
        const op_count = try readVarint(bytes, &pos);
        if (op_count == 0) return error.BadShape;

        const deps_pos = pos;
        const deps_end = @as(u64, deps_pos) + @as(u64, deps_len) * dep_size;
        if (deps_end > bytes.len) return error.Truncated;
        var i: usize = 0;
        while (i < deps_len) : (i += 1) {
            const p = deps_pos + i * dep_size;
            if (readU16(bytes, p) == 0 or readU32(bytes, p + 2) == 0) return error.BadId;
        }
        return .{
            .bytes = bytes,
            .header = .{
                .replica = replica,
                .start_seq = start_seq,
                .rank = rank,
                .op_count = op_count,
                .deps_len = deps_len,
                .deps_pos = deps_pos,
                .ops_pos = @intCast(deps_end),
            },
            .pos = @intCast(deps_end),
            .op_index = 0,
            .next_seq = start_seq,
            .prev_id = .{ .replica = 0, .seq = 0 },
        };
    }

    pub fn depsLen(self: *const Cursor) usize {
        return self.header.deps_len;
    }

    pub fn depsAt(self: *const Cursor, i: usize) EventId {
        std.debug.assert(i < self.header.deps_len);
        const p = self.header.deps_pos + i * dep_size;
        return .{ .replica = readU16(self.bytes, p), .seq = readU32(self.bytes, p + 2) };
    }

    /// Decode the next op. `op_count` calls are expected; `finish` then yields
    /// the unit's byte length. Anchor mode 3 (`anchor_prev_end`) resolves to
    /// the previous op's last consumed id in this unit.
    pub fn next(self: *Cursor) DecodeError!OpView {
        if (self.op_index >= self.header.op_count) return error.BadLength;
        if (self.pos >= self.bytes.len) return error.Truncated;
        const kf = self.bytes[self.pos];
        self.pos += 1;
        if ((kf & kind_flags_reserved_mask) != 0) return error.BadFlags;
        const kind = std.meta.intToEnum(Kind, kf & kind_mask) catch return error.BadKind;
        const anchor_mode = (kf & anchor_mask) >> anchor_shift;

        if (self.next_seq > std.math.maxInt(u32)) return error.OutOfRange;
        const id = EventId{ .replica = self.header.replica, .seq = @intCast(self.next_seq) };

        var deps_len: usize = 0;
        if (self.op_index == 0) {
            deps_len = self.header.deps_len;
            var i: usize = 0;
            while (i < deps_len) : (i += 1) self.op_deps[i] = self.depsAt(i);
        } else {
            self.op_deps[0] = self.prev_id;
            deps_len = 1;
        }

        switch (kind) {
            .insert => {
                const anchor: ?EventId = switch (anchor_mode) {
                    anchor_none => null,
                    anchor_explicit => blk: {
                        if (@as(u64, self.pos) + dep_size > self.bytes.len) return error.Truncated;
                        const rep = readU16(self.bytes, self.pos);
                        const seq = readU32(self.bytes, self.pos + 2);
                        self.pos += dep_size;
                        if (rep == 0 or seq == 0) return error.BadId;
                        break :blk .{ .replica = rep, .seq = seq };
                    },
                    anchor_first_dep => blk: {
                        // The op's own first dep: unit-level deps for op 0,
                        // the previous op's id for later ops in the unit.
                        if (deps_len == 0) return error.BadShape;
                        break :blk self.op_deps[0];
                    },
                    anchor_prev_end => blk: {
                        if (self.op_index == 0) return error.BadShape;
                        break :blk .{ .replica = self.header.replica, .seq = @intCast(self.next_seq - 1) };
                    },
                    else => return error.BadFlags,
                };
                const text_len = try readVarint(self.bytes, &self.pos);
                if (text_len == 0) return error.BadShape;
                if (self.pos % 2 != 0) self.pos += 1; // pad to an even text offset
                if (self.pos > self.bytes.len) return error.Truncated;
                const text_bytes = @as(u64, text_len) * 2;
                const end = @as(u64, self.pos) + text_bytes;
                if (end > self.bytes.len) return error.Truncated;
                const text = viewU16(self.bytes, self.pos, text_len);
                self.pos = @intCast(end);

                const last_seq = @as(u64, id.seq) + text_len - 1;
                if (last_seq > std.math.maxInt(u32)) return error.OutOfRange;
                self.next_seq = last_seq + 1;
                self.tgt_count = 0;
                self.prev_id = id;
                self.op_index += 1;
                return .{
                    .kind = kind,
                    .id = id,
                    .rank = self.header.rank,
                    .anchor = anchor,
                    .deps = self.op_deps[0..deps_len],
                    .text = text,
                    .targets_count = 0,
                };
            },
            .hide, .show => {
                if ((kf & anchor_mask) != 0) return error.BadFlags;
                const count = try readVarint(self.bytes, &self.pos);
                if (count == 0) return error.BadShape;
                const tgt_start = self.pos;
                var i: u32 = 0;
                while (i < count) : (i += 1) {
                    if (@as(u64, self.pos) + target_id_size > self.bytes.len) return error.Truncated;
                    const rep = readU16(self.bytes, self.pos);
                    const seq = readU32(self.bytes, self.pos + 2);
                    self.pos += target_id_size;
                    if (rep == 0 or seq == 0) return error.BadId;
                    const len = try readVarint(self.bytes, &self.pos);
                    if (len == 0) return error.BadShape;
                }
                self.tgt_scan_pos = tgt_start;
                self.tgt_scan_i = 0;
                self.tgt_count = count;
                self.next_seq += 1;
                self.prev_id = id;
                self.op_index += 1;
                return .{
                    .kind = kind,
                    .id = id,
                    .rank = self.header.rank,
                    .anchor = null,
                    .deps = self.op_deps[0..deps_len],
                    .text = &[_]u16{},
                    .targets_count = count,
                };
            },
        }
    }

    /// Read the current hide/show op's next target, in order. Call this
    /// `view.targets_count` times after `next()`, before the next `next()`.
    pub fn nextTarget(self: *Cursor) DecodeError!Target {
        if (self.tgt_scan_i >= self.tgt_count) return error.BadLength;
        if (@as(u64, self.tgt_scan_pos) + target_id_size > self.bytes.len) return error.Truncated;
        const rep = readU16(self.bytes, self.tgt_scan_pos);
        const seq = readU32(self.bytes, self.tgt_scan_pos + 2);
        self.tgt_scan_pos += target_id_size;
        const len = try readVarint(self.bytes, &self.tgt_scan_pos);
        if (rep == 0 or seq == 0 or len == 0) return error.BadShape;
        self.tgt_scan_i += 1;
        return .{ .id = .{ .replica = rep, .seq = seq }, .len = len };
    }

    /// Finish a unit after exactly `op_count` ops. Returns the unit's byte
    /// length including its even-length tail padding; `bytes.len` may be larger
    /// when a payload concatenates several units.
    pub fn finish(self: *Cursor) DecodeError!usize {
        if (self.op_index != self.header.op_count) return error.BadLength;
        var end = self.pos;
        if (end % 2 != 0) end += 1;
        if (end > self.bytes.len) return error.Truncated;
        return end;
    }
};

fn anchorModeFor(anchor: ?EventId, deps: []const EventId, op_index: usize, id_seq: u32, replica: u16) u8 {
    const a = anchor orelse return anchor_none;
    if (deps.len > 0 and a.eql(deps[0])) return anchor_first_dep;
    if (op_index > 0 and a.replica == replica and @as(u64, a.seq) + 1 == id_seq) return anchor_prev_end;
    return anchor_explicit;
}

fn opKind(op: *const Op) Kind {
    return switch (op.*) {
        .insert => .insert,
        .hide => .hide,
        .show => .show,
    };
}

/// Encode one op as a one-op unit. Shorthand for `encodeUnit` used by local
/// edits, tests and benches.
pub fn encodeOne(allocator: std.mem.Allocator, op: Op) EncodeError![]align(8) u8 {
    const one = [_]Op{op};
    return encodeUnit(allocator, &one);
}

/// Encode a unit (one event-graph node) into its wire bytes. The ops must
/// already satisfy the unit invariants: same replica and rank, dense
/// contiguous seqs from the first op's seq, and `op[i].deps == [op[i-1].id]`
/// for i > 0. Layout is deterministic; padding bytes are zero.
pub fn encodeUnit(allocator: std.mem.Allocator, ops: []const Op) EncodeError![]align(8) u8 {
    if (ops.len == 0) return error.BadShape;
    if (ops.len > std.math.maxInt(u32)) return error.TooManyOps;

    const first = &ops[0];
    const replica = first.id().replica;
    const rank = first.rank();
    const start_seq = first.id().seq;
    if (replica == 0 or start_seq == 0 or rank == 0) return error.BadId;
    const unit_deps = first.deps();
    if (unit_deps.len > doc_mod.MAX_DEPS) return error.TooManyDeps;
    for (unit_deps) |d| {
        if (d.replica == 0 or d.seq == 0) return error.BadId;
    }

    // Pass 1: validate the unit shape and compute the exact size.
    var pos: usize = header_fixed + varintLen(@intCast(ops.len)) + unit_deps.len * dep_size;
    if (pos > std.math.maxInt(u32)) return error.OutOfRange;
    var next_seq: u64 = start_seq;
    var prev_id = EventId{ .replica = 0, .seq = 0 };
    for (ops, 0..) |*op, ix| {
        const id = op.id();
        if (id.replica != replica or op.rank() != rank) return error.BadShape;
        if (id.seq == 0 or @as(u64, id.seq) != next_seq) return error.BadShape;
        if (ix > 0) {
            const d = op.deps();
            if (d.len != 1 or !d[0].eql(prev_id)) return error.BadShape;
        }
        pos += 1;
        switch (op.*) {
            .insert => |o| {
                if (o.text.len == 0 or o.text.len > std.math.maxInt(u32)) return error.BadShape;
                if (o.anchor) |a| {
                    if (a.replica == 0 or a.seq == 0) return error.BadId;
                }
                const mode = anchorModeFor(o.anchor, if (ix == 0) unit_deps else op.deps(), ix, id.seq, replica);
                if (mode == anchor_explicit) pos += dep_size;
                pos += varintLen(@intCast(o.text.len));
                if (pos % 2 != 0) pos += 1; // pad to an even text offset
                const text_bytes = @as(u64, o.text.len) * 2;
                const end = @as(u64, pos) + text_bytes;
                if (end > std.math.maxInt(u32)) return error.OutOfRange;
                pos = @intCast(end);
                next_seq = @as(u64, id.seq) + o.text.len;
            },
            .hide, .show => |o| {
                if (o.targets.len == 0 or o.targets.len > std.math.maxInt(u32)) return error.BadShape;
                pos += varintLen(@intCast(o.targets.len));
                for (o.targets) |t| {
                    if (t.id.replica == 0 or t.id.seq == 0 or t.len == 0) return error.BadShape;
                    const add = @as(u64, target_id_size) + varintLen(t.len);
                    const end = @as(u64, pos) + add;
                    if (end > std.math.maxInt(u32)) return error.OutOfRange;
                    pos = @intCast(end);
                }
                next_seq = @as(u64, id.seq) + 1;
            },
        }
        prev_id = id;
    }
    if (pos % 2 != 0) pos += 1;
    const total = pos;
    if (total > std.math.maxInt(u32)) return error.OutOfRange;

    const buf = allocator.alignedAlloc(u8, .@"8", total) catch return error.OutOfMemory;
    @memset(buf, 0);

    buf[off_magic] = magic;
    buf[off_version] = version;
    buf[off_flags] = 0;
    buf[off_deps_len] = @intCast(unit_deps.len);
    writeU16(buf, off_replica, replica);
    writeU32(buf, off_start_seq, start_seq);
    writeU32(buf, off_rank, rank);
    var wpos: usize = off_op_count;
    writeVarint(buf, &wpos, @intCast(ops.len));
    std.debug.assert(wpos == header_fixed + varintLen(@intCast(ops.len)));

    for (unit_deps) |d| {
        writeU16(buf, wpos, d.replica);
        writeU32(buf, wpos + 2, d.seq);
        wpos += dep_size;
    }

    next_seq = start_seq;
    for (ops, 0..) |*op, ix| {
        const id = op.id();
        const tag: u8 = @intFromEnum(opKind(op));
        switch (op.*) {
            .insert => |o| {
                const mode = anchorModeFor(o.anchor, if (ix == 0) unit_deps else op.deps(), ix, id.seq, replica);
                buf[wpos] = tag | (mode << anchor_shift);
                wpos += 1;
                if (mode == anchor_explicit) {
                    writeU16(buf, wpos, o.anchor.?.replica);
                    writeU32(buf, wpos + 2, o.anchor.?.seq);
                    wpos += dep_size;
                }
                writeVarint(buf, &wpos, @intCast(o.text.len));
                if (wpos % 2 != 0) wpos += 1;
                for (o.text, 0..) |c, i| writeU16(buf, wpos + i * 2, c);
                wpos += o.text.len * 2;
                next_seq = @as(u64, id.seq) + o.text.len;
            },
            .hide, .show => |o| {
                buf[wpos] = tag;
                wpos += 1;
                writeVarint(buf, &wpos, @intCast(o.targets.len));
                for (o.targets) |t| {
                    writeU16(buf, wpos, t.id.replica);
                    writeU32(buf, wpos + 2, t.id.seq);
                    wpos += target_id_size;
                    writeVarint(buf, &wpos, t.len);
                }
                next_seq = @as(u64, id.seq) + 1;
            },
        }
    }
    if (wpos % 2 != 0) wpos += 1;
    std.debug.assert(wpos == total);
    std.debug.assert(next_seq > start_seq);
    return buf;
}

/// Length of the unit at the start of `bytes`. Convenience over `Cursor`.
pub fn unitLen(bytes: []const u8) DecodeError!usize {
    var cur = try Cursor.init(bytes);
    var i: u32 = 0;
    while (i < cur.header.op_count) : (i += 1) _ = try cur.next();
    return cur.finish();
}

pub const DecodedUnit = struct {
    replica: u16,
    rank: u32,
    deps: []EventId,
    ops: []const DecodedOp,

    pub const DecodedOp = struct {
        kind: Kind,
        id: EventId,
        anchor: ?EventId,
        deps: []EventId,
        text: []const u16,
        targets: []Target,
    };

    pub fn deinit(self: *DecodedUnit, allocator: std.mem.Allocator) void {
        allocator.free(self.deps);
        for (self.ops) |op| {
            allocator.free(op.deps);
            allocator.free(op.targets);
        }
        allocator.free(self.ops);
        self.* = undefined;
    }
};

fn decodeOpOwned(allocator: std.mem.Allocator, cur: *Cursor) !DecodedUnit.DecodedOp {
    const v = try cur.next();
    const deps = try allocator.dupe(EventId, v.deps);
    errdefer allocator.free(deps);
    const targets = try allocator.alloc(Target, @intCast(v.targets_count));
    errdefer allocator.free(targets);
    var t: usize = 0;
    while (t < targets.len) : (t += 1) targets[t] = try cur.nextTarget();
    return .{
        .kind = v.kind,
        .id = v.id,
        .anchor = v.anchor,
        .deps = deps,
        .text = v.text,
        .targets = targets,
    };
}

/// Decode one unit into owned arrays (text still borrows `bytes`). Used by
/// tests and tools; the wasm path decodes straight into its arena.
pub fn decodeUnit(allocator: std.mem.Allocator, bytes: []const u8) !DecodedUnit {
    var cur = try Cursor.init(bytes);
    const ops = try allocator.alloc(DecodedUnit.DecodedOp, @intCast(cur.header.op_count));
    errdefer allocator.free(ops);
    var made: usize = 0;
    errdefer {
        for (ops[0..made]) |op| {
            allocator.free(op.deps);
            allocator.free(op.targets);
        }
    }
    var i: usize = 0;
    while (i < ops.len) : (i += 1) {
        ops[i] = try decodeOpOwned(allocator, &cur);
        made += 1;
    }
    _ = try cur.finish();
    const unit_deps = try allocator.alloc(EventId, cur.header.deps_len);
    var d: usize = 0;
    while (d < unit_deps.len) : (d += 1) unit_deps[d] = cur.depsAt(d);
    return .{
        .replica = cur.header.replica,
        .rank = cur.header.rank,
        .deps = unit_deps,
        .ops = ops,
    };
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
        const buf = try encodeOne(std.testing.allocator, op);
        defer std.testing.allocator.free(buf);
        const buf2 = try encodeOne(std.testing.allocator, op);
        defer std.testing.allocator.free(buf2);
        try std.testing.expectEqualSlices(u8, buf, buf2); // deterministic
        try std.testing.expectEqual(buf.len, try unitLen(buf));

        var cur = try Cursor.init(buf);
        try std.testing.expectEqual(@as(u32, 1), cur.header.op_count);
        try std.testing.expectEqual(op.id().replica, cur.header.replica);
        try std.testing.expectEqual(op.id().seq, cur.header.start_seq);
        try std.testing.expectEqual(op.rank(), cur.header.rank);

        const view = try cur.next();
        try std.testing.expect(op.id().eql(view.id));
        try std.testing.expectEqual(op.rank(), view.rank);
        try std.testing.expectEqual(op.deps().len, view.deps.len);
        for (op.deps(), view.deps) |want, got| try std.testing.expect(want.eql(got));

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
                try std.testing.expectEqual(o.targets.len, @as(usize, view.targets_count));
                for (o.targets) |t| {
                    const got = try cur.nextTarget();
                    try std.testing.expect(t.id.eql(got.id));
                    try std.testing.expectEqual(t.len, got.len);
                }
            },
            .show => |o| {
                try std.testing.expectEqual(Kind.show, view.kind);
                try std.testing.expectEqual(o.targets.len, @as(usize, view.targets_count));
                for (o.targets) |t| {
                    const got = try cur.nextTarget();
                    try std.testing.expect(t.id.eql(got.id));
                    try std.testing.expectEqual(t.len, got.len);
                }
            },
        }
        try std.testing.expectEqual(buf.len, try cur.finish());
    }
}

test "codec round-trips a multi-op unit with shared metadata" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 3, 64);
    defer doc.deinit();
    const base = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c', 'd' });
    try std.testing.expectEqual(@as(u32, 1), base.id.seq);

    var batch: doc_mod.Doc.Batch = undefined;
    doc.beginBatch(&batch);
    defer doc.abortBatch(&batch);
    const xy = [_]u16{ 'X', 'Y' };
    _ = try doc.insert(&batch, 1, &xy);
    var hide_buf: [8]Target = undefined;
    _ = try doc.hide(&batch, 2, 1, &hide_buf);

    const payload = try encodeUnit(std.testing.allocator, batch.ops());
    defer std.testing.allocator.free(payload);
    var parsed = try decodeUnit(std.testing.allocator, payload);
    defer parsed.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), parsed.ops.len);
    try std.testing.expectEqual(@as(u16, 3), parsed.replica);
    try std.testing.expectEqual(batch.rank, parsed.rank);
    try std.testing.expectEqual(Kind.insert, parsed.ops[0].kind);
    try std.testing.expectEqual(Kind.hide, parsed.ops[1].kind);
    // Dense ids from the header: insert consumes two seqs, hide takes the next.
    try std.testing.expectEqual(@as(u32, 5), parsed.ops[0].id.seq);
    try std.testing.expectEqual(@as(u32, 7), parsed.ops[1].id.seq);
    // The hide's internal dep is the insert op's id, not the unit-level deps.
    try std.testing.expectEqual(@as(usize, 1), parsed.ops[1].deps.len);
    try std.testing.expect(parsed.ops[1].deps[0].eql(parsed.ops[0].id));
    try expectEqU16(&[_]u16{ 'X', 'Y' }, parsed.ops[0].text);
}

test "codec rejects malformed bytes" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const ins = try doc.localInsert(0, &[_]u16{'a'});
    const buf = try encodeOne(std.testing.allocator, .{ .insert = ins });
    defer std.testing.allocator.free(buf);

    try std.testing.expectError(error.Truncated, Cursor.init(buf[0..10]));
    try std.testing.expectError(error.Truncated, unitLen(buf[0 .. buf.len - 1]));

    const bad_magic = try std.testing.allocator.dupe(u8, buf);
    defer std.testing.allocator.free(bad_magic);
    bad_magic[off_magic] = 'X';
    try std.testing.expectError(error.BadMagic, Cursor.init(bad_magic));

    const bad_version = try std.testing.allocator.dupe(u8, buf);
    defer std.testing.allocator.free(bad_version);
    bad_version[off_version] = 1;
    try std.testing.expectError(error.BadVersion, Cursor.init(bad_version));

    const bad_flags = try std.testing.allocator.dupe(u8, buf);
    defer std.testing.allocator.free(bad_flags);
    bad_flags[off_flags] = 1;
    try std.testing.expectError(error.BadFlags, Cursor.init(bad_flags));

    const bad_kind = try std.testing.allocator.dupe(u8, buf);
    defer std.testing.allocator.free(bad_kind);
    bad_kind[try afterDeps(bad_kind)] = 3; // kind 3 is not a valid enum value
    try std.testing.expectError(error.BadKind, unitLen(bad_kind));

    const bad_seq = try std.testing.allocator.dupe(u8, buf);
    defer std.testing.allocator.free(bad_seq);
    writeU32(bad_seq, off_start_seq, 0);
    try std.testing.expectError(error.BadShape, Cursor.init(bad_seq));

    // Extra trailing bytes are not part of the unit; finish stops at the unit.
    const joined = try std.testing.allocator.alloc(u8, buf.len + 2);
    defer std.testing.allocator.free(joined);
    @memcpy(joined[0..buf.len], buf);
    joined[buf.len] = 0;
    joined[buf.len + 1] = 0;
    try std.testing.expectEqual(buf.len, try unitLen(joined));

    // An anchor on a hide/show is not a valid shape.
    var hdoc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer hdoc.deinit();
    _ = try hdoc.localInsert(0, &[_]u16{'a'});
    var hbuf_targets: [8]Target = undefined;
    const hide = try hdoc.localHide(0, 1, &hbuf_targets);
    const hbuf = try encodeOne(std.testing.allocator, .{ .hide = hide });
    defer std.testing.allocator.free(hbuf);
    const bad_anchor = try std.testing.allocator.dupe(u8, hbuf);
    defer std.testing.allocator.free(bad_anchor);
    bad_anchor[try afterDeps(bad_anchor)] |= anchor_first_dep << anchor_shift;
    try std.testing.expectError(error.BadFlags, unitLen(bad_anchor));
}

fn afterDeps(bytes: []const u8) !usize {
    // Header is 14 bytes + op_count varint + deps (bytes[3] × 6).
    var pos: usize = header_fixed;
    _ = try readVarint(bytes, &pos);
    return pos + @as(usize, bytes[off_deps_len]) * dep_size;
}

test "codec rejects a misaligned base and bad unit shapes" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const ins = try doc.localInsert(0, &[_]u16{'a'});
    const buf = try encodeOne(std.testing.allocator, .{ .insert = ins });
    defer std.testing.allocator.free(buf);

    const raw = try std.testing.allocator.alloc(u8, buf.len + 1);
    defer std.testing.allocator.free(raw);
    @memcpy(raw[1..][0..buf.len], buf);
    try std.testing.expect(@intFromPtr(raw.ptr + 1) % 2 != 0);
    try std.testing.expectError(error.Unaligned, Cursor.init(raw[1..][0..buf.len]));

    // Encoding a non-unit (mixed replica, non-dense seq, unchained deps) fails.
    var op2 = doc_mod.InsertOp{
        .id = .{ .replica = 2, .seq = 2 },
        .rank = ins.rank,
        .anchor = null,
        .text = &[_]u16{'b'},
    };
    op2.deps[0] = ins.id;
    op2.deps_len = 1;
    const mixed = [_]doc_mod.Op{ .{ .insert = ins }, .{ .insert = op2 } };
    try std.testing.expectError(error.BadShape, encodeUnit(std.testing.allocator, &mixed));

    var op3 = op2;
    op3.id = .{ .replica = 1, .seq = 5 };
    op3.deps[0] = ins.id;
    const gap = [_]doc_mod.Op{ .{ .insert = ins }, .{ .insert = op3 } };
    try std.testing.expectError(error.BadShape, encodeUnit(std.testing.allocator, &gap));

    var op4 = op2;
    op4.id = .{ .replica = 1, .seq = ins.id.seq + 1 };
    op4.deps_len = 0; // not chained to the previous op
    const unchained = [_]doc_mod.Op{ .{ .insert = ins }, .{ .insert = op4 } };
    try std.testing.expectError(error.BadShape, encodeUnit(std.testing.allocator, &unchained));

    try std.testing.expectError(error.BadShape, encodeUnit(std.testing.allocator, &[_]doc_mod.Op{}));
}

test "codec resolves anchor-first-dep against the op's own deps in a multi-op unit" {
    // Op 0 has an external dep; op 1's first dep is op 0's id, and its anchor
    // is op 0's id too, so it encodes anchor mode 2. Decoding must resolve it
    // to op 0's id, not the unit-level dep.
    const dep = EventId{ .replica = 9, .seq = 4 };
    var op0 = doc_mod.InsertOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 3,
        .anchor = null,
        .text = &[_]u16{'a'},
    };
    op0.deps[0] = dep;
    op0.deps_len = 1;
    var op1 = doc_mod.InsertOp{
        .id = .{ .replica = 2, .seq = 2 },
        .rank = 3,
        .anchor = .{ .replica = 2, .seq = 1 },
        .text = &[_]u16{'b'},
    };
    op1.deps[0] = .{ .replica = 2, .seq = 1 };
    op1.deps_len = 1;
    const ops = [_]doc_mod.Op{ .{ .insert = op0 }, .{ .insert = op1 } };
    const bytes = try encodeUnit(std.testing.allocator, &ops);
    defer std.testing.allocator.free(bytes);

    var cur = try Cursor.init(bytes);
    const v0 = try cur.next();
    try std.testing.expect(v0.anchor == null);
    try std.testing.expectEqual(@as(usize, 1), v0.deps.len);
    try std.testing.expect(dep.eql(v0.deps[0]));
    const v1 = try cur.next();
    try std.testing.expect(v1.anchor != null);
    try std.testing.expect(op1.anchor.?.eql(v1.anchor.?));
    try std.testing.expect(v1.deps[0].eql(op0.id));
    _ = try cur.finish();
}

test "codec resolves anchor-first-dep on op 0 and rejects it without deps" {
    const dep = EventId{ .replica = 9, .seq = 4 };
    var op = doc_mod.InsertOp{
        .id = .{ .replica = 1, .seq = 2 },
        .rank = 1,
        .anchor = dep,
        .text = &[_]u16{'a'},
    };
    op.deps[0] = dep;
    op.deps_len = 1;
    const bytes = try encodeOne(std.testing.allocator, .{ .insert = op });
    defer std.testing.allocator.free(bytes);
    var cur = try Cursor.init(bytes);
    const v = try cur.next();
    try std.testing.expect(v.anchor != null and dep.eql(v.anchor.?));
    _ = try cur.finish();

    // Mode 2 on op 0 with deps_len == 0 is malformed: there is no first dep.
    // The cursor requires an even base, so the stack buffer must be aligned.
    var raw: [20]u8 align(2) = [_]u8{0} ** 20;
    raw[off_magic] = magic;
    raw[off_version] = version;
    raw[off_replica] = 1;
    writeU32(&raw, off_start_seq, 2);
    writeU32(&raw, off_rank, 1);
    raw[off_op_count] = 1;
    raw[off_op_count + 1] = anchor_first_dep << anchor_shift; // insert, mode 2
    raw[off_op_count + 2] = 1; // text_len
    raw[off_op_count + 4] = 'a';
    var bad = try Cursor.init(&raw);
    try std.testing.expectError(error.BadShape, bad.next());
}

test "codec resolves anchor-prev-end in a multi-op unit" {
    // Op 1's anchor is the last id consumed by op 0 (seq 3 for a 2-char run),
    // which is anchor mode 3.
    var op0 = doc_mod.InsertOp{
        .id = .{ .replica = 1, .seq = 2 },
        .rank = 1,
        .anchor = null,
        .text = &[_]u16{ 'x', 'y' },
    };
    op0.deps_len = 0;
    var op1 = doc_mod.InsertOp{
        .id = .{ .replica = 1, .seq = 4 },
        .rank = 1,
        .anchor = .{ .replica = 1, .seq = 3 },
        .text = &[_]u16{'z'},
    };
    op1.deps[0] = op0.id;
    op1.deps_len = 1;
    const ops = [_]doc_mod.Op{ .{ .insert = op0 }, .{ .insert = op1 } };
    const bytes = try encodeUnit(std.testing.allocator, &ops);
    defer std.testing.allocator.free(bytes);

    var cur = try Cursor.init(bytes);
    _ = try cur.next();
    const v1 = try cur.next();
    try std.testing.expect(op1.anchor.?.eql(v1.anchor.?));
    try std.testing.expect(v1.deps[0].eql(op0.id));
    _ = try cur.finish();
}

test "unitLen walks a concatenated payload" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const ins = try doc.localInsert(0, &[_]u16{'a'});

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f1 = try encodeOne(a, .{ .insert = ins });
    const f2 = try encodeOne(a, .{ .insert = ins });

    // Concatenate and walk it. Every unit is even-length so text stays aligned.
    try std.testing.expect(f1.len % 2 == 0);
    const joined = try a.alloc(u8, f1.len + f2.len);
    @memcpy(joined[0..f1.len], f1);
    @memcpy(joined[f1.len..], f2);
    try std.testing.expectEqual(f1.len, try unitLen(joined));
    try std.testing.expectEqual(f2.len, try unitLen(joined[f1.len..]));
}

test "codec one-char typing unit is compact (header + deps + text)" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{'h'});
    // Second keystroke at the end: anchor == first dep, 1-char text.
    const op = try doc.localInsert(1, &[_]u16{'i'});
    const buf = try encodeOne(std.testing.allocator, .{ .insert = op });
    defer std.testing.allocator.free(buf);
    // 14 header + 1 op_count + 6 dep + 1 kind/flags + 1 text_len + 2 text = 25,
    // padded to even = 26.
    try std.testing.expectEqual(@as(usize, 26), buf.len);
}
