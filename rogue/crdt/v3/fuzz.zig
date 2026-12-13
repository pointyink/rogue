const std = @import("std");
const ids = @import("ids.zig");
const doc_mod = @import("doc.zig");

const Doc = doc_mod.Doc;
const EventId = ids.EventId;
const Op = doc_mod.Op;
const Target = doc_mod.Target;
const Frontier = doc_mod.Frontier;
const Snapshot = doc_mod.Snapshot;

fn expectSnapshotsEq(a: *const Snapshot, b: *const Snapshot) !void {
    try std.testing.expectEqualSlices(u16, a.replica, b.replica);
    try std.testing.expectEqualSlices(u32, a.seq, b.seq);
    try std.testing.expectEqualSlices(u16, a.ch, b.ch);
    try std.testing.expectEqualSlices(u32, a.rank, b.rank);
    try std.testing.expectEqualSlices(u8, a.vis, b.vis);
    try std.testing.expectEqualSlices(Frontier, a.version, b.version);
}

/// N replicas interleave local inserts/hides/shows with delivery over the
/// N*(N-1) directed channels, each draining at its own random speed. Channels
/// drift, so a target sees cross-source ops out of order (a hide before its
/// target insert, a child before its parent). `apply` returning a Missing*
/// error just means "wait"; the final drain retries until no progress. Every
/// replica must end with the same full snapshot (ids, chars, ranks, vis,
/// frontier), not just the same rendered text.
fn delayedNetwork(comptime n_replicas: usize, seed: u64, n_steps: usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var docs: [n_replicas]Doc = undefined;
    for (&docs, 0..) |*d, i| {
        d.* = try Doc.init(std.testing.allocator, @intCast(i + 1), @intCast(n_steps + 64));
    }
    defer {
        for (&docs) |*d| d.deinit();
    }

    var ops: [n_replicas]std.ArrayListUnmanaged(Op) = undefined;
    for (&ops) |*o| o.* = .empty;
    defer {
        for (&ops) |*o| o.deinit(aa);
    }

    var hidden: [n_replicas]std.ArrayListUnmanaged(EventId) = undefined;
    for (&hidden) |*h| h.* = .empty;
    defer {
        for (&hidden) |*h| h.deinit(aa);
    }

    var cursors: [n_replicas][n_replicas]usize = undefined;
    for (&cursors) |*row| {
        for (row) |*c| c.* = 0;
    }

    var speed: [n_replicas][n_replicas]f32 = undefined;
    for (&speed) |*row| {
        for (row) |*s| s.* = 0.02 + 0.88 * rand.float(f32);
    }

    for (0..n_steps) |_| {
        const idx = rand.uintLessThan(usize, n_replicas);
        const vis_len = docs[idx].visibleLength();
        const choice = rand.uintLessThan(u8, 10);

        if (choice < 1 and hidden[idx].items.len > 0) {
            // Show one previously hidden char (possibly already shown by a peer).
            const hid = hidden[idx].items[rand.uintLessThan(usize, hidden[idx].items.len)];
            const targets = try aa.alloc(Target, 1);
            targets[0] = .{ .id = hid, .len = 1 };
            const op = try docs[idx].localShow(targets);
            try ops[idx].append(aa, .{ .show = op });
        } else if (choice < 3 and vis_len > 0) {
            const targets = try aa.alloc(Target, 4);
            const max_len = @min(@as(u32, 3), vis_len);
            const len = 1 + rand.uintLessThan(u32, max_len);
            const start = rand.uintLessThan(u32, vis_len - len + 1);
            const op = try docs[idx].localHide(start, len, targets);
            for (op.targets) |t| try hidden[idx].append(aa, t.id);
            try ops[idx].append(aa, .{ .hide = op });
        } else {
            const n = 1 + rand.uintLessThan(usize, 3);
            const text = try aa.alloc(u16, n);
            for (text) |*c| c.* = 'a' + @as(u16, @intCast(rand.uintLessThan(u8, 26)));
            const at = rand.uintLessThan(u32, vis_len + 1);
            const op = try docs[idx].localInsert(at, text);
            try ops[idx].append(aa, .{ .insert = op });
        }

        for (0..n_replicas) |target| {
            for (0..n_replicas) |src| {
                if (src == target) continue;
                if (cursors[target][src] >= ops[src].items.len) continue;
                if (rand.float(f32) >= speed[target][src]) continue;
                const op = ops[src].items[cursors[target][src]];
                docs[target].apply(op) catch |err| switch (err) {
                    error.MissingDep, error.MissingAnchor, error.MissingTarget => continue,
                    else => return err,
                };
                cursors[target][src] += 1;
            }
        }
    }

    // Final drain. Shuffle the source order per target so replicas apply
    // cross-source ops in different relative orders; a fixed order can make
    // every replica take the same (possibly wrong) branch and fake convergence.
    while (true) {
        var progress = false;
        for (0..n_replicas) |target| {
            var order: [n_replicas]usize = undefined;
            for (&order, 0..) |*o, i| o.* = i;
            rand.shuffle(usize, &order);
            for (order) |src| {
                if (src == target) continue;
                while (cursors[target][src] < ops[src].items.len) {
                    const op = ops[src].items[cursors[target][src]];
                    docs[target].apply(op) catch |err| switch (err) {
                        error.MissingDep, error.MissingAnchor, error.MissingTarget => break,
                        else => return err,
                    };
                    cursors[target][src] += 1;
                    progress = true;
                }
            }
        }
        if (progress) continue;

        var stuck = false;
        for (0..n_replicas) |target| {
            for (0..n_replicas) |src| {
                if (src != target and cursors[target][src] < ops[src].items.len) stuck = true;
            }
        }
        if (stuck) return error.DeliveryStuck;
        break;
    }

    const base = try docs[0].snapshotAlloc(aa);
    for (docs[1..]) |*d| {
        const got = try d.snapshotAlloc(aa);
        try expectSnapshotsEq(&base, &got);
    }
}

test "convergence: v3 delayed per-channel network (seed sweep)" {
    // V2's equivalent is 6 replicas x 5000 steps x 40 seeds. Keep the default
    // fast for `zig build test`; `V3_FUZZ_FULL=1` runs the full sweep.
    const full = std.posix.getenv("V3_FUZZ_FULL") != null;
    const seeds: u64 = if (full) 40 else 10;
    const steps: usize = if (full) 5000 else 1000;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        try delayedNetwork(6, seed, steps);
    }
}

/// Author a random local history on one replica, unapply a random suffix, and
/// compare it to a fresh replica that replays the surviving prefix. This is the
/// v2 "text-only fuzz with undo sweep" shape for v3: state, visibility and the
/// frontier must match, not just the rendered text.
fn unapplyPrefix(seed: u64, n_steps: usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var base_doc = try Doc.init(std.testing.allocator, 1, @intCast(n_steps + 64));
    defer base_doc.deinit();
    _ = try base_doc.localInsert(0, &[_]u16{ 'r', 'o', 'o', 't' });
    const base = try base_doc.snapshotAlloc(aa);

    var doc = try Doc.fromSnapshot(std.testing.allocator, &base, 2);
    defer doc.deinit();

    var ops = std.ArrayListUnmanaged(Op).empty;
    defer ops.deinit(aa);
    var hidden = std.ArrayListUnmanaged(EventId).empty;
    defer hidden.deinit(aa);

    for (0..n_steps) |_| {
        const vis_len = doc.visibleLength();
        const choice = rand.uintLessThan(u8, 10);
        if (choice < 1 and hidden.items.len > 0) {
            const targets = try aa.alloc(Target, 1);
            targets[0] = .{ .id = hidden.items[rand.uintLessThan(usize, hidden.items.len)], .len = 1 };
            const op = try doc.localShow(targets);
            try ops.append(aa, .{ .show = op });
        } else if (choice < 3 and vis_len > 0) {
            const targets = try aa.alloc(Target, 4);
            const max_len = @min(@as(u32, 3), vis_len);
            const len = 1 + rand.uintLessThan(u32, max_len);
            const start = rand.uintLessThan(u32, vis_len - len + 1);
            const op = try doc.localHide(start, len, targets);
            for (op.targets) |t| try hidden.append(aa, t.id);
            try ops.append(aa, .{ .hide = op });
        } else {
            const n = 1 + rand.uintLessThan(usize, 3);
            const text = try aa.alloc(u16, n);
            for (text) |*c| c.* = 'a' + @as(u16, @intCast(rand.uintLessThan(u8, 26)));
            const at = rand.uintLessThan(u32, vis_len + 1);
            const op = try doc.localInsert(at, text);
            try ops.append(aa, .{ .insert = op });
        }
    }

    const keep = rand.uintLessThan(usize, ops.items.len + 1);
    const k = ops.items.len - keep;
    _ = try doc.unapply(@intCast(k));

    var fresh = try Doc.fromSnapshot(std.testing.allocator, &base, 3);
    defer fresh.deinit();
    for (ops.items[0..keep]) |op| try fresh.apply(op);

    const a = try doc.snapshotAlloc(aa);
    const b = try fresh.snapshotAlloc(aa);
    try expectSnapshotsEq(&a, &b);
}

test "unapply(k) equals a fresh prefix replay (seed sweep)" {
    const full = std.posix.getenv("V3_FUZZ_FULL") != null;
    const seeds: u64 = if (full) 100 else 20;
    const steps: usize = if (full) 200 else 50;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        try unapplyPrefix(seed, steps);
    }
}
