const std = @import("std");
const ids = @import("ids.zig");
const doc_mod = @import("doc.zig");

pub const Doc = doc_mod.Doc;
pub const EventId = ids.EventId;
pub const Op = doc_mod.Op;
pub const Snapshot = doc_mod.Snapshot;

/// Host-supplied HTML validity check. The engine owns the ordered fold; the
/// host owns what "valid" means (the real one is the HTML validator in the
/// browser/serde layer).
pub const Validator = struct {
    context: ?*anyopaque = null,
    validate: *const fn (?*anyopaque, html: []const u16) bool,
};

pub const FoldResult = struct {
    allocator: std.mem.Allocator,
    doc: Doc,
    /// Accepted ops in serialized order. They borrow the caller's op slices.
    accepted: []Op,
    /// Rejected event ids (the op that corrupted the render, and any op whose
    /// dependency was rejected/missing).
    rejected: []EventId,

    pub fn deinit(self: *FoldResult) void {
        self.doc.deinit();
        self.allocator.free(self.accepted);
        self.allocator.free(self.rejected);
    }
};

fn opLess(_: void, a: Op, b: Op) bool {
    return ids.compare(
        a.rank(),
        a.id().seq,
        a.id().replica,
        b.rank(),
        b.id().seq,
        b.id().replica,
    ) == .lt;
}

fn rebuild(
    allocator: std.mem.Allocator,
    snap: *const Snapshot,
    replica: u16,
    accepted: []const Op,
) !Doc {
    var doc = try Doc.fromSnapshot(allocator, snap, replica);
    errdefer doc.deinit();
    for (accepted) |op| try doc.apply(op);
    return doc;
}

/// Apply `ops` above `snap` in `(rank, replica, seq)` order, validating the
/// rendered HTML after each op. The first op that makes the render invalid is
/// rejected (and the fold is rebuilt without it); ops whose deps were rejected
/// or are missing are rejected too. Deterministic for a given op set + validator.
pub fn fold(
    allocator: std.mem.Allocator,
    snap: *const Snapshot,
    ops: []const Op,
    validator: Validator,
) !FoldResult {
    const ordered = try allocator.dupe(Op, ops);
    defer allocator.free(ordered);
    std.sort.pdq(Op, ordered, {}, opLess);

    var doc = try Doc.fromSnapshot(allocator, snap, snap.author);
    var doc_owned = true;
    errdefer if (doc_owned) doc.deinit();

    var accepted = std.ArrayListUnmanaged(Op).empty;
    errdefer accepted.deinit(allocator);
    var rejected = std.ArrayListUnmanaged(EventId).empty;
    errdefer rejected.deinit(allocator);
    var handled = std.AutoHashMapUnmanaged(u64, void).empty;
    defer handled.deinit(allocator);

    for (ordered) |op| {
        const key = op.id().key();
        // At-least-once delivery: a duplicate event is a no-op. A same-id /
        // different-bytes fork is the sync layer's byte-compare job.
        if (handled.contains(key)) continue;
        try handled.put(allocator, key, {});

        var deps_ok = true;
        for (op.deps()) |dep| {
            if (!doc.applied_rank.contains(dep.key())) {
                deps_ok = false;
                break;
            }
        }
        if (!deps_ok) {
            try rejected.append(allocator, op.id());
            continue;
        }

        doc.apply(op) catch {
            // Partial application is possible on a missing target/OOM; rebuild
            // from the accepted prefix so the rejection cannot leave state.
            doc.deinit();
            doc_owned = false;
            doc = try rebuild(allocator, snap, snap.author, accepted.items);
            doc_owned = true;
            try rejected.append(allocator, op.id());
            continue;
        };

        const html = try doc.renderAlloc(allocator);
        defer allocator.free(html);
        if (validator.validate(validator.context, html)) {
            try accepted.append(allocator, op);
        } else {
            doc.deinit();
            doc_owned = false;
            doc = try rebuild(allocator, snap, snap.author, accepted.items);
            doc_owned = true;
            try rejected.append(allocator, op.id());
        }
    }

    return .{
        .allocator = allocator,
        .doc = doc,
        .accepted = try accepted.toOwnedSlice(allocator),
        .rejected = try rejected.toOwnedSlice(allocator),
    };
}

// ── tests ───────────────────────────────────────────────────────────────────

fn noDoubleX(_: ?*anyopaque, html: []const u16) bool {
    var i: usize = 0;
    while (i + 1 < html.len) : (i += 1) {
        if (html[i] == 'X' and html[i + 1] == 'X') return false;
    }
    return true;
}

fn containsId(list: []const EventId, id: EventId) bool {
    for (list) |x| if (x.eql(id)) return true;
    return false;
}

test "fold accepts one of two concurrent XX inserts and rejects the other" {
    // Base: "<b></b>". A and B concurrently insert "X" at the same position;
    // each alone is valid, together they make "XX" which the validator rejects.
    var base = try Doc.init(std.testing.allocator, 1, 64);
    defer base.deinit();
    _ = try base.localInsert(0, &[_]u16{ '<', 'b', '>', '<', '/', 'b', '>' });
    var snap = try base.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();

    var a_doc = try Doc.fromSnapshot(std.testing.allocator, &snap, 2);
    defer a_doc.deinit();
    const a_op = try a_doc.localInsert(3, &[_]u16{'X'});

    var b_doc = try Doc.fromSnapshot(std.testing.allocator, &snap, 3);
    defer b_doc.deinit();
    const b_op = try b_doc.localInsert(3, &[_]u16{'X'});

    const ops = [_]Op{ .{ .insert = b_op }, .{ .insert = a_op } };
    var result = try fold(std.testing.allocator, &snap, &ops, .{ .validate = noDoubleX });
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.accepted.len);
    try std.testing.expectEqual(@as(usize, 1), result.rejected.len);
    // Replica 2 wins the tiebreak, so its op is accepted.
    try std.testing.expect(result.accepted[0].id().eql(a_op.id));
    try std.testing.expect(result.rejected[0].eql(b_op.id));

    const html = try result.doc.renderAlloc(std.testing.allocator);
    defer std.testing.allocator.free(html);
    const expected = [_]u16{ '<', 'b', '>', 'X', '<', '/', 'b', '>' };
    try std.testing.expectEqualSlices(u16, &expected, html);
}

test "fold rejects an op whose dependency was rejected" {
    var base = try Doc.init(std.testing.allocator, 1, 64);
    defer base.deinit();
    _ = try base.localInsert(0, &[_]u16{ '<', 'b', '>', '<', '/', 'b', '>' });
    var snap = try base.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();

    var a_doc = try Doc.fromSnapshot(std.testing.allocator, &snap, 2);
    defer a_doc.deinit();
    const a_op = try a_doc.localInsert(3, &[_]u16{'X'});

    var b_doc = try Doc.fromSnapshot(std.testing.allocator, &snap, 3);
    defer b_doc.deinit();
    const b_op = try b_doc.localInsert(3, &[_]u16{'X'});

    // C is causally after B, so rejecting B must reject C too.
    const c_op = try b_doc.localInsert(4, &[_]u16{'Y'});

    const ops = [_]Op{ .{ .insert = b_op }, .{ .insert = c_op }, .{ .insert = a_op } };
    var result = try fold(std.testing.allocator, &snap, &ops, .{ .validate = noDoubleX });
    defer result.deinit();

    try std.testing.expectEqual(@as(usize, 1), result.accepted.len);
    try std.testing.expect(result.accepted[0].id().eql(a_op.id));
    try std.testing.expect(containsId(result.rejected, b_op.id));
    try std.testing.expect(containsId(result.rejected, c_op.id));
}

test "fold is deterministic across input order and handles duplicates" {
    var base = try Doc.init(std.testing.allocator, 1, 64);
    defer base.deinit();
    _ = try base.localInsert(0, &[_]u16{ '<', 'b', '>', '<', '/', 'b', '>' });
    var snap = try base.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();

    var a_doc = try Doc.fromSnapshot(std.testing.allocator, &snap, 2);
    defer a_doc.deinit();
    const a_op = try a_doc.localInsert(3, &[_]u16{'X'});
    var b_doc = try Doc.fromSnapshot(std.testing.allocator, &snap, 3);
    defer b_doc.deinit();
    const b_op = try b_doc.localInsert(3, &[_]u16{'X'});

    var first = try fold(
        std.testing.allocator,
        &snap,
        &[_]Op{ .{ .insert = a_op }, .{ .insert = b_op }, .{ .insert = a_op } },
        .{ .validate = noDoubleX },
    );
    defer first.deinit();
    var second = try fold(
        std.testing.allocator,
        &snap,
        &[_]Op{ .{ .insert = b_op }, .{ .insert = a_op } },
        .{ .validate = noDoubleX },
    );
    defer second.deinit();

    try std.testing.expectEqual(@as(usize, 1), first.accepted.len);
    try std.testing.expectEqual(@as(usize, 1), second.accepted.len);
    try std.testing.expect(first.accepted[0].id().eql(second.accepted[0].id()));
    try std.testing.expectEqualSlices(EventId, first.rejected, second.rejected);
}
