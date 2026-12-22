//! Deterministic binary encoding for a full-document v3 snapshot.
//!
//! This is the ABI/cache body, not a wire op frame: no ops, no deltas. The
//! header is fixed 80 bytes (little-endian, aligned sections, zero padding) and
//! every section offset is derived from the counts, so a snapshot has exactly
//! one encoding for a given fold. Unknown versions are rejected rather than
//! guessed at.

const std = @import("std");
const doc_mod = @import("doc.zig");

pub const Snapshot = doc_mod.Snapshot;
pub const Frontier = doc_mod.Frontier;

const header_size: usize = 112;
const magic = [4]u8{ 'R', '3', 'S', '2' };

const off_author: usize = 4;
const off_flags: usize = 6;
const off_next_seq: usize = 8;
const off_version_len: usize = 12;
const off_node_count: usize = 16;
const off_hist_count: usize = 20;
const off_total: usize = 24;
const off_version_off: usize = 28;
const off_replica_off: usize = 32;
const off_seq_off: usize = 36;
const off_ch_off: usize = 40;
const off_rank_off: usize = 44;
const off_vis_off: usize = 48;
const off_hist_off_off: usize = 52;
const off_hist_rep_off: usize = 56;
const off_hist_seq_off: usize = 60;
const off_hist_rank_off: usize = 64;
const off_hist_vis_off: usize = 68;
const off_skip_count: usize = 72;
const off_skip_deps_count: usize = 76;
const off_skip_rep_off: usize = 80;
const off_skip_seq_off: usize = 84;
const off_skip_rank_off: usize = 88;
const off_skip_off_off: usize = 92;
const off_skip_deps_rep_off: usize = 96;
const off_skip_deps_seq_off: usize = 100;
const off_skip_len_off: usize = 104;

const version_entry_size: usize = 12;

pub const DecodeError = error{
    TooShort,
    BadMagic,
    BadFlags,
    BadShape,
    BadLength,
    OutOfRange,
    BadId,
    DuplicateNode,
    BadHistory,
    OutOfMemory,
};

fn readU16(bytes: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, bytes[off..][0..2], .little);
}
fn readU32(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}
fn writeU16(bytes: []u8, off: usize, v: u16) void {
    std.mem.writeInt(u16, bytes[off..][0..2], v, .little);
}
fn writeU32(bytes: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, bytes[off..][0..4], v, .little);
}

fn align8(n: usize) usize {
    return (n + 7) & ~@as(usize, 7);
}

const Layout = struct {
    version: usize,
    replica: usize,
    seq: usize,
    ch: usize,
    rank: usize,
    vis: usize,
    hist_off: usize,
    hist_rep: usize,
    hist_seq: usize,
    hist_rank: usize,
    hist_vis: usize,
    skip_rep: usize,
    skip_seq: usize,
    skip_rank: usize,
    skip_len: usize,
    skip_off: usize,
    skip_deps_rep: usize,
    skip_deps_seq: usize,
    total: usize,
};

fn layout(version_len: usize, nodes: usize, hist: usize, skips: usize, skip_deps: usize) !Layout {
    var off: usize = header_size;
    const version = off;
    off = std.math.add(usize, off, std.math.mul(usize, version_len, version_entry_size) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const replica = off;
    off = std.math.add(usize, off, std.math.mul(usize, nodes, 2) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const seq = off;
    off = std.math.add(usize, off, std.math.mul(usize, nodes, 4) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const ch = off;
    off = std.math.add(usize, off, std.math.mul(usize, nodes, 2) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const rank = off;
    off = std.math.add(usize, off, std.math.mul(usize, nodes, 4) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const vis = off;
    off = std.math.add(usize, off, nodes) catch return error.OutOfRange;
    off = align8(off);
    const hist_off = off;
    off = std.math.add(usize, off, std.math.mul(usize, nodes + 1, 4) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const hist_rep = off;
    off = std.math.add(usize, off, std.math.mul(usize, hist, 2) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const hist_seq = off;
    off = std.math.add(usize, off, std.math.mul(usize, hist, 4) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const hist_rank = off;
    off = std.math.add(usize, off, std.math.mul(usize, hist, 4) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const hist_vis = off;
    off = std.math.add(usize, off, hist) catch return error.OutOfRange;
    off = align8(off);
    const skip_rep = off;
    off = std.math.add(usize, off, std.math.mul(usize, skips, 2) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const skip_seq = off;
    off = std.math.add(usize, off, std.math.mul(usize, skips, 4) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const skip_rank = off;
    off = std.math.add(usize, off, std.math.mul(usize, skips, 4) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const skip_len = off;
    off = std.math.add(usize, off, std.math.mul(usize, skips, 4) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const skip_off = off;
    off = std.math.add(usize, off, std.math.mul(usize, skips + 1, 4) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const skip_deps_rep = off;
    off = std.math.add(usize, off, std.math.mul(usize, skip_deps, 2) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    const skip_deps_seq = off;
    off = std.math.add(usize, off, std.math.mul(usize, skip_deps, 4) catch return error.OutOfRange) catch return error.OutOfRange;
    off = align8(off);
    if (off > std.math.maxInt(u32)) return error.OutOfRange;
    return .{
        .version = version,
        .replica = replica,
        .seq = seq,
        .ch = ch,
        .rank = rank,
        .vis = vis,
        .hist_off = hist_off,
        .hist_rep = hist_rep,
        .hist_seq = hist_seq,
        .hist_rank = hist_rank,
        .hist_vis = hist_vis,
        .skip_rep = skip_rep,
        .skip_seq = skip_seq,
        .skip_rank = skip_rank,
        .skip_len = skip_len,
        .skip_off = skip_off,
        .skip_deps_rep = skip_deps_rep,
        .skip_deps_seq = skip_deps_seq,
        .total = off,
    };
}

/// Encode `snap` into a deterministic, 8-aligned byte buffer owned by
/// `allocator`.
pub fn encode(allocator: std.mem.Allocator, snap: *const Snapshot) ![]align(8) u8 {
    if (snap.replica.len != snap.seq.len or snap.replica.len != snap.ch.len or
        snap.replica.len != snap.rank.len or snap.replica.len != snap.vis.len)
    {
        return error.BadShape;
    }
    if (snap.hist_off.len != snap.replica.len + 1) return error.BadShape;
    if (snap.hist_replica.len != snap.hist_seq.len or
        snap.hist_replica.len != snap.hist_rank.len or
        snap.hist_replica.len != snap.hist_vis.len)
    {
        return error.BadShape;
    }
    const skips = snap.skip_replica.len;
    if (snap.skip_seq.len != skips or snap.skip_rank.len != skips or snap.skip_len.len != skips) return error.BadShape;
    if (snap.skip_off.len != skips + 1) return error.BadShape;
    if (snap.skip_deps_replica.len != snap.skip_deps_seq.len) return error.BadShape;
    if (snap.skip_off[0] != 0 or snap.skip_off[skips] != snap.skip_deps_replica.len) return error.BadShape;
    var so: usize = 1;
    while (so <= skips) : (so += 1) {
        if (snap.skip_off[so] < snap.skip_off[so - 1]) return error.BadShape;
    }
    const lay = try layout(snap.version.len, snap.replica.len, snap.hist_replica.len, skips, snap.skip_deps_replica.len);
    if (lay.total > std.math.maxInt(u32)) return error.OutOfRange;

    const buf = try allocator.alignedAlloc(u8, .@"8", lay.total);
    errdefer allocator.free(buf);
    @memset(buf, 0);

    @memcpy(buf[0..4], &magic);
    writeU16(buf, off_author, snap.author);
    writeU16(buf, off_flags, 0);
    writeU32(buf, off_next_seq, snap.next_seq);
    writeU32(buf, off_version_len, @intCast(snap.version.len));
    writeU32(buf, off_node_count, @intCast(snap.replica.len));
    writeU32(buf, off_hist_count, @intCast(snap.hist_replica.len));
    writeU32(buf, off_total, @intCast(lay.total));
    writeU32(buf, off_version_off, @intCast(lay.version));
    writeU32(buf, off_replica_off, @intCast(lay.replica));
    writeU32(buf, off_seq_off, @intCast(lay.seq));
    writeU32(buf, off_ch_off, @intCast(lay.ch));
    writeU32(buf, off_rank_off, @intCast(lay.rank));
    writeU32(buf, off_vis_off, @intCast(lay.vis));
    writeU32(buf, off_hist_off_off, @intCast(lay.hist_off));
    writeU32(buf, off_hist_rep_off, @intCast(lay.hist_rep));
    writeU32(buf, off_hist_seq_off, @intCast(lay.hist_seq));
    writeU32(buf, off_hist_rank_off, @intCast(lay.hist_rank));
    writeU32(buf, off_hist_vis_off, @intCast(lay.hist_vis));
    writeU32(buf, off_skip_count, @intCast(skips));
    writeU32(buf, off_skip_deps_count, @intCast(snap.skip_deps_replica.len));
    writeU32(buf, off_skip_rep_off, @intCast(lay.skip_rep));
    writeU32(buf, off_skip_seq_off, @intCast(lay.skip_seq));
    writeU32(buf, off_skip_rank_off, @intCast(lay.skip_rank));
    writeU32(buf, off_skip_len_off, @intCast(lay.skip_len));
    writeU32(buf, off_skip_off_off, @intCast(lay.skip_off));
    writeU32(buf, off_skip_deps_rep_off, @intCast(lay.skip_deps_rep));
    writeU32(buf, off_skip_deps_seq_off, @intCast(lay.skip_deps_seq));

    for (snap.version, 0..) |v, i| {
        const off = lay.version + i * version_entry_size;
        writeU16(buf, off, v.replica);
        writeU32(buf, off + 4, v.seq);
        writeU32(buf, off + 8, v.rank);
    }
    for (snap.replica, 0..) |r, i| writeU16(buf, lay.replica + i * 2, r);
    for (snap.seq, 0..) |q, i| writeU32(buf, lay.seq + i * 4, q);
    for (snap.ch, 0..) |c, i| writeU16(buf, lay.ch + i * 2, c);
    for (snap.rank, 0..) |r, i| writeU32(buf, lay.rank + i * 4, r);
    for (snap.vis, 0..) |v, i| buf[lay.vis + i] = v;
    for (snap.hist_off, 0..) |o, i| writeU32(buf, lay.hist_off + i * 4, o);
    for (snap.hist_replica, 0..) |r, i| writeU16(buf, lay.hist_rep + i * 2, r);
    for (snap.hist_seq, 0..) |q, i| writeU32(buf, lay.hist_seq + i * 4, q);
    for (snap.hist_rank, 0..) |r, i| writeU32(buf, lay.hist_rank + i * 4, r);
    for (snap.hist_vis, 0..) |v, i| buf[lay.hist_vis + i] = v;
    for (snap.skip_replica, 0..) |r, i| writeU16(buf, lay.skip_rep + i * 2, r);
    for (snap.skip_seq, 0..) |q, i| writeU32(buf, lay.skip_seq + i * 4, q);
    for (snap.skip_rank, 0..) |r, i| writeU32(buf, lay.skip_rank + i * 4, r);
    for (snap.skip_len, 0..) |l, i| writeU32(buf, lay.skip_len + i * 4, l);
    for (snap.skip_off, 0..) |o, i| writeU32(buf, lay.skip_off + i * 4, o);
    for (snap.skip_deps_replica, 0..) |r, i| writeU16(buf, lay.skip_deps_rep + i * 2, r);
    for (snap.skip_deps_seq, 0..) |q, i| writeU32(buf, lay.skip_deps_seq + i * 4, q);
    return buf;
}

/// Decode and validate a snapshot. All slices are owned by `allocator`;
/// call `snap.deinit()` (or let the allocator be an arena).
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) DecodeError!Snapshot {
    if (bytes.len < header_size) return error.TooShort;
    if (!std.mem.eql(u8, bytes[0..4], &magic)) return error.BadMagic;
    if (readU16(bytes, off_flags) != 0) return error.BadFlags;

    const total: usize = readU32(bytes, off_total);
    if (total != bytes.len) return error.BadLength;
    const author = readU16(bytes, off_author);
    const next_seq = readU32(bytes, off_next_seq);
    if (author == 0 or next_seq == 0) return error.BadShape;

    const version_len: usize = readU32(bytes, off_version_len);
    const nodes: usize = readU32(bytes, off_node_count);
    const hist: usize = readU32(bytes, off_hist_count);
    const skips: usize = readU32(bytes, off_skip_count);
    const skip_deps: usize = readU32(bytes, off_skip_deps_count);
    // Each node needs at least 13 bytes in the node sections and each history
    // entry 11 bytes; reject counts that cannot fit in the input before any
    // allocation.
    if (nodes > (bytes.len - header_size) / 13 + 1) return error.BadLength;
    if (hist > (bytes.len - header_size) / 11 + 1) return error.BadLength;
    if (version_len > (bytes.len - header_size) / version_entry_size + 1) return error.BadLength;
    if (skips > (bytes.len - header_size) / 14 + 1) return error.BadLength;
    if (skip_deps > (bytes.len - header_size) / 6 + 1) return error.BadLength;

    const lay = layout(version_len, nodes, hist, skips, skip_deps) catch return error.OutOfRange;
    if (lay.total != total) return error.BadLength;
    if (readU32(bytes, off_version_off) != lay.version or
        readU32(bytes, off_replica_off) != lay.replica or
        readU32(bytes, off_seq_off) != lay.seq or
        readU32(bytes, off_ch_off) != lay.ch or
        readU32(bytes, off_rank_off) != lay.rank or
        readU32(bytes, off_vis_off) != lay.vis or
        readU32(bytes, off_hist_off_off) != lay.hist_off or
        readU32(bytes, off_hist_rep_off) != lay.hist_rep or
        readU32(bytes, off_hist_seq_off) != lay.hist_seq or
        readU32(bytes, off_hist_rank_off) != lay.hist_rank or
        readU32(bytes, off_hist_vis_off) != lay.hist_vis or
        readU32(bytes, off_skip_rep_off) != lay.skip_rep or
        readU32(bytes, off_skip_seq_off) != lay.skip_seq or
        readU32(bytes, off_skip_rank_off) != lay.skip_rank or
        readU32(bytes, off_skip_len_off) != lay.skip_len or
        readU32(bytes, off_skip_off_off) != lay.skip_off or
        readU32(bytes, off_skip_deps_rep_off) != lay.skip_deps_rep or
        readU32(bytes, off_skip_deps_seq_off) != lay.skip_deps_seq)
    {
        return error.BadLength;
    }

    const version = try allocator.alloc(Frontier, version_len);
    errdefer allocator.free(version);
    const replica = try allocator.alloc(u16, nodes);
    errdefer allocator.free(replica);
    const seq = try allocator.alloc(u32, nodes);
    errdefer allocator.free(seq);
    const ch = try allocator.alloc(u16, nodes);
    errdefer allocator.free(ch);
    const rank = try allocator.alloc(u32, nodes);
    errdefer allocator.free(rank);
    const vis = try allocator.alloc(u8, nodes);
    errdefer allocator.free(vis);
    const hist_off = try allocator.alloc(u32, nodes + 1);
    errdefer allocator.free(hist_off);
    const hist_replica = try allocator.alloc(u16, hist);
    errdefer allocator.free(hist_replica);
    const hist_seq = try allocator.alloc(u32, hist);
    errdefer allocator.free(hist_seq);
    const hist_rank = try allocator.alloc(u32, hist);
    errdefer allocator.free(hist_rank);
    const hist_vis = try allocator.alloc(u8, hist);
    errdefer allocator.free(hist_vis);
    const skip_replica = try allocator.alloc(u16, skips);
    errdefer allocator.free(skip_replica);
    const skip_seq = try allocator.alloc(u32, skips);
    errdefer allocator.free(skip_seq);
    const skip_rank = try allocator.alloc(u32, skips);
    errdefer allocator.free(skip_rank);
    const skip_len = try allocator.alloc(u32, skips);
    errdefer allocator.free(skip_len);
    const skip_off = try allocator.alloc(u32, skips + 1);
    errdefer allocator.free(skip_off);
    const skip_deps_replica = try allocator.alloc(u16, skip_deps);
    errdefer allocator.free(skip_deps_replica);
    const skip_deps_seq = try allocator.alloc(u32, skip_deps);
    errdefer allocator.free(skip_deps_seq);

    for (version, 0..) |*v, i| {
        const off = lay.version + i * version_entry_size;
        v.* = .{
            .replica = readU16(bytes, off),
            .seq = readU32(bytes, off + 4),
            .rank = readU32(bytes, off + 8),
        };
        if (v.replica == 0 or v.seq == 0 or v.rank == 0) return error.BadId;
    }

    var seen = std.AutoHashMapUnmanaged(u64, void).empty;
    defer seen.deinit(allocator);
    try seen.ensureTotalCapacity(allocator, @intCast(nodes));
    for (0..nodes) |i| {
        replica[i] = readU16(bytes, lay.replica + i * 2);
        seq[i] = readU32(bytes, lay.seq + i * 4);
        ch[i] = readU16(bytes, lay.ch + i * 2);
        rank[i] = readU32(bytes, lay.rank + i * 4);
        vis[i] = bytes[lay.vis + i];
        if (replica[i] == 0 or seq[i] == 0 or rank[i] == 0) return error.BadId;
        if (vis[i] > 1) return error.BadShape;
        const key = (@as(u64, replica[i]) << 32) | seq[i];
        if (seen.contains(key)) return error.DuplicateNode;
        seen.putAssumeCapacity(key, {});
    }

    for (0..nodes + 1) |i| {
        hist_off[i] = readU32(bytes, lay.hist_off + i * 4);
        if (hist_off[i] > hist) return error.BadHistory;
        if (i > 0 and hist_off[i] < hist_off[i - 1]) return error.BadHistory;
    }
    if (hist_off[0] != 0 or hist_off[nodes] != hist) return error.BadHistory;

    for (0..hist) |i| {
        hist_replica[i] = readU16(bytes, lay.hist_rep + i * 2);
        hist_seq[i] = readU32(bytes, lay.hist_seq + i * 4);
        hist_rank[i] = readU32(bytes, lay.hist_rank + i * 4);
        hist_vis[i] = bytes[lay.hist_vis + i];
        if (hist_replica[i] == 0 or hist_seq[i] == 0 or hist_rank[i] == 0) return error.BadId;
        if (hist_vis[i] > 1) return error.BadShape;
    }

    // Skipped-event section: ids/ranks plus a CSR of their displaced deps.
    try seen.ensureUnusedCapacity(allocator, @intCast(skips));
    for (0..skips) |i| {
        skip_replica[i] = readU16(bytes, lay.skip_rep + i * 2);
        skip_seq[i] = readU32(bytes, lay.skip_seq + i * 4);
        skip_rank[i] = readU32(bytes, lay.skip_rank + i * 4);
        skip_len[i] = readU32(bytes, lay.skip_len + i * 4);
        if (skip_replica[i] == 0 or skip_seq[i] == 0 or skip_rank[i] == 0) return error.BadId;
        const key = (@as(u64, skip_replica[i]) << 32) | skip_seq[i];
        if (seen.contains(key)) return error.DuplicateNode;
        seen.putAssumeCapacity(key, {});
    }
    for (0..skips + 1) |i| {
        skip_off[i] = readU32(bytes, lay.skip_off + i * 4);
        if (skip_off[i] > skip_deps) return error.BadShape;
        if (i > 0 and skip_off[i] < skip_off[i - 1]) return error.BadShape;
    }
    if (skip_off[0] != 0 or skip_off[skips] != skip_deps) return error.BadShape;
    for (0..skip_deps) |i| {
        skip_deps_replica[i] = readU16(bytes, lay.skip_deps_rep + i * 2);
        skip_deps_seq[i] = readU32(bytes, lay.skip_deps_seq + i * 4);
        if (skip_deps_replica[i] == 0 or skip_deps_seq[i] == 0) return error.BadId;
    }

    return .{
        .allocator = allocator,
        .author = author,
        .next_seq = next_seq,
        .version = version,
        .replica = replica,
        .seq = seq,
        .ch = ch,
        .rank = rank,
        .vis = vis,
        .hist_off = hist_off,
        .hist_replica = hist_replica,
        .hist_seq = hist_seq,
        .hist_rank = hist_rank,
        .hist_vis = hist_vis,
        .skip_replica = skip_replica,
        .skip_seq = skip_seq,
        .skip_rank = skip_rank,
        .skip_len = skip_len,
        .skip_off = skip_off,
        .skip_deps_replica = skip_deps_replica,
        .skip_deps_seq = skip_deps_seq,
    };
}

// ── tests ───────────────────────────────────────────────────────────────────

fn expectSnapshotsEq(a: *const Snapshot, b: *const Snapshot) !void {
    try std.testing.expectEqual(a.author, b.author);
    try std.testing.expectEqual(a.next_seq, b.next_seq);
    try std.testing.expectEqualSlices(Frontier, a.version, b.version);
    try std.testing.expectEqualSlices(u16, a.replica, b.replica);
    try std.testing.expectEqualSlices(u32, a.seq, b.seq);
    try std.testing.expectEqualSlices(u16, a.ch, b.ch);
    try std.testing.expectEqualSlices(u32, a.rank, b.rank);
    try std.testing.expectEqualSlices(u8, a.vis, b.vis);
    try std.testing.expectEqualSlices(u32, a.hist_off, b.hist_off);
    try std.testing.expectEqualSlices(u16, a.hist_replica, b.hist_replica);
    try std.testing.expectEqualSlices(u32, a.hist_seq, b.hist_seq);
    try std.testing.expectEqualSlices(u32, a.hist_rank, b.hist_rank);
    try std.testing.expectEqualSlices(u8, a.hist_vis, b.hist_vis);
    try std.testing.expectEqualSlices(u16, a.skip_replica, b.skip_replica);
    try std.testing.expectEqualSlices(u32, a.skip_seq, b.skip_seq);
    try std.testing.expectEqualSlices(u32, a.skip_rank, b.skip_rank);
    try std.testing.expectEqualSlices(u32, a.skip_len, b.skip_len);
    try std.testing.expectEqualSlices(u32, a.skip_off, b.skip_off);
    try std.testing.expectEqualSlices(u16, a.skip_deps_replica, b.skip_deps_replica);
    try std.testing.expectEqualSlices(u32, a.skip_deps_seq, b.skip_deps_seq);
}

test "snapshot codec round-trips a rich fold deterministically" {
    var if_alloc = std.testing.allocator;
    var doc = try doc_mod.Doc.init(if_alloc, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    const b = doc.idAt(1) orelse return error.NoB;
    _ = try doc.localHideTargets(&[_]doc_mod.Target{.{ .id = b, .len = 1 }});
    _ = try doc.localShow(&[_]doc_mod.Target{.{ .id = b, .len = 1 }});
    const c = doc.idAt(2) orelse return error.NoC;
    _ = try doc.localHideTargets(&[_]doc_mod.Target{.{ .id = c, .len = 1 }});
    _ = try doc.localInsert(1, &[_]u16{'Z'});

    var snap = try doc.snapshotAlloc(if_alloc);
    defer snap.deinit();
    const bytes = try encode(if_alloc, &snap);
    defer if_alloc.free(bytes);
    const bytes2 = try encode(if_alloc, &snap);
    defer if_alloc.free(bytes2);
    try std.testing.expectEqualSlices(u8, bytes, bytes2);

    var decoded = try decode(if_alloc, bytes);
    defer decoded.deinit();
    try expectSnapshotsEq(&snap, &decoded);

    var restored = try doc_mod.Doc.fromSnapshot(if_alloc, &decoded, 1);
    defer restored.deinit();
    const got = try restored.renderAlloc(if_alloc);
    defer if_alloc.free(got);
    try std.testing.expectEqualSlices(u16, &[_]u16{ 'a', 'Z', 'b' }, got);
    var restored_snap = try restored.snapshotAlloc(if_alloc);
    defer restored_snap.deinit();
    try expectSnapshotsEq(&snap, &restored_snap);
}

test "snapshot codec round-trips an empty snapshot" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    var snap = try doc.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    const bytes = try encode(std.testing.allocator, &snap);
    defer std.testing.allocator.free(bytes);
    var decoded = try decode(std.testing.allocator, bytes);
    defer decoded.deinit();
    try expectSnapshotsEq(&snap, &decoded);
}

test "snapshot codec rejects malformed bodies" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b' });
    var snap = try doc.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    const bytes = try encode(std.testing.allocator, &snap);
    defer std.testing.allocator.free(bytes);

    try std.testing.expectError(error.TooShort, decode(std.testing.allocator, bytes[0..10]));

    const bad = try std.testing.allocator.dupe(u8, bytes);
    defer std.testing.allocator.free(bad);
    bad[0] = 'X';
    try std.testing.expectError(error.BadMagic, decode(std.testing.allocator, bad));

    const bad_len = try std.testing.allocator.dupe(u8, bytes);
    defer std.testing.allocator.free(bad_len);
    bad_len[off_total] ^= 1;
    try std.testing.expectError(error.BadLength, decode(std.testing.allocator, bad_len));

    // Duplicate node id: copy node 0's replica/seq over node 1.
    const dup = try std.testing.allocator.dupe(u8, bytes);
    defer std.testing.allocator.free(dup);
    const lay = try layout(snap.version.len, snap.replica.len, snap.hist_replica.len, snap.skip_replica.len, snap.skip_deps_replica.len);
    @memcpy(dup[lay.replica + 2 .. lay.replica + 4], dup[lay.replica .. lay.replica + 2]);
    @memcpy(dup[lay.seq + 4 .. lay.seq + 8], dup[lay.seq .. lay.seq + 4]);
    try std.testing.expectError(error.DuplicateNode, decode(std.testing.allocator, dup));

    // Zero rank in a node.
    const zero_rank = try std.testing.allocator.dupe(u8, bytes);
    defer std.testing.allocator.free(zero_rank);
    writeU32(zero_rank, lay.rank, 0);
    try std.testing.expectError(error.BadId, decode(std.testing.allocator, zero_rank));
}

test "snapshot codec round-trips skipped events" {
    const if_alloc = std.testing.allocator;
    var doc = try doc_mod.Doc.init(if_alloc, 1, 64);
    defer doc.deinit();
    const a = try doc.localInsert(0, &[_]u16{'a'});
    var skip = doc_mod.InsertOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 2,
        .anchor = null,
        .text = &[_]u16{'z'},
    };
    skip.deps[0] = a.id;
    skip.deps_len = 1;
    try std.testing.expectEqual(@as(u32, 1), try doc.skipUnit(doc_mod.MultiOp.init(&.{.{ .insert = skip }})));

    var snap = try doc.snapshotAlloc(if_alloc);
    defer snap.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap.skip_replica.len);
    const bytes = try encode(if_alloc, &snap);
    defer if_alloc.free(bytes);

    var decoded = try decode(if_alloc, bytes);
    defer decoded.deinit();
    try expectSnapshotsEq(&snap, &decoded);

    var restored = try doc_mod.Doc.fromSnapshot(if_alloc, &decoded, 1);
    defer restored.deinit();
    const got = try restored.renderAlloc(if_alloc);
    defer if_alloc.free(got);
    try std.testing.expectEqualSlices(u16, &[_]u16{'a'}, got);
    var restored_snap = try restored.snapshotAlloc(if_alloc);
    defer restored_snap.deinit();
    try expectSnapshotsEq(&snap, &restored_snap);
}
