const std = @import("std");
const builtin = @import("builtin");
const ids = @import("ids.zig");
const doc_mod = @import("doc.zig");
const codec = @import("codec.zig");
const treap_mod = @import("treap.zig");

const Doc = doc_mod.Doc;
const EventId = ids.EventId;
const Op = doc_mod.Op;
const MultiOp = doc_mod.MultiOp;
const Target = doc_mod.Target;
const Frontier = doc_mod.Frontier;
const Snapshot = doc_mod.Snapshot;

/// One random local edit — a show, a hide of 1-3 visible chars, or an insert of
/// a 1-3 char run — appended to the caller's op list and hiding bookkeeping.
/// Shared by both fuzzes so they cannot drift apart in coverage.
fn randomLocalOp(
    aa: std.mem.Allocator,
    doc: *Doc,
    hidden: *std.ArrayListUnmanaged(EventId),
    rand: std.Random,
) !Op {
    const vis_len = doc.visibleLength();
    const choice = rand.uintLessThan(u8, 10);

    if (choice < 1 and hidden.items.len > 0) {
        // Show one previously hidden char (possibly already shown by a peer).
        const hid = hidden.items[rand.uintLessThan(usize, hidden.items.len)];
        const targets = try aa.alloc(Target, 1);
        targets[0] = .{ .id = hid, .len = 1 };
        return .{ .show = try doc.localShow(targets) };
    }
    if (choice < 3 and vis_len > 0) {
        const targets = try aa.alloc(Target, 4);
        const max_len = @min(@as(u32, 3), vis_len);
        const len = 1 + rand.uintLessThan(u32, max_len);
        const start = rand.uintLessThan(u32, vis_len - len + 1);
        const op = try doc.localHide(start, len, targets);
        for (op.targets) |t| try hidden.append(aa, t.id);
        return .{ .hide = op };
    }
    const n = 1 + rand.uintLessThan(usize, 3);
    const text = try aa.alloc(u16, n);
    for (text) |*c| c.* = 'a' + @as(u16, @intCast(rand.uintLessThan(u8, 26)));
    const at = rand.uintLessThan(u32, vis_len + 1);
    return .{ .insert = try doc.localInsert(at, text) };
}

/// `V3_FUZZ_FULL=1` runs the long sweeps. Gated at comptime so the corpus also
/// compiles for wasm, where `std.posix.getenv` does not exist.
fn fullSweep() bool {
    if (builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return false;
    return std.posix.getenv("V3_FUZZ_FULL") != null;
}

const Subtree = struct { size: u32, vis: u32 };

fn checkSubtree(t: *treap_mod.Treap, x: u32, parent: u32) !Subtree {
    if (x == 0) return .{ .size = 0, .vis = 0 };
    try std.testing.expectEqual(parent, t.nodes[x].parent);
    const l = try checkSubtree(t, t.nodes[x].left, x);
    const r = try checkSubtree(t, t.nodes[x].right, x);
    const size = 1 + l.size + r.size;
    const vis = l.vis + r.vis + t.vis[x];
    try std.testing.expectEqual(size, t.nodes[x].size);
    try std.testing.expectEqual(vis, t.nodes[x].vis_size);
    return .{ .size = size, .vis = vis };
}

/// Recompute every treap aggregate and the cached rightmost slot from scratch.
/// The snapshot comparison cannot see a wrong `vis_size`: per-node `vis` and
/// document order stay correct, and placement is id-based, so a visible-count
/// bug would only surface as a subtle mis-anchor.
fn expectTreapConsistent(doc: *Doc) !void {
    const t = &doc.treap;
    if (t.root == 0) {
        try std.testing.expectEqual(@as(u32, 0), t.lastSlot());
        return;
    }
    const totals = try checkSubtree(t, t.root, 0);
    try std.testing.expectEqual(doc.totalLength(), totals.size);
    try std.testing.expectEqual(doc.visibleLength(), totals.vis);
    var x = t.root;
    while (t.nodes[x].right != 0) x = t.nodes[x].right;
    try std.testing.expectEqual(x, t.lastSlot());
}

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
        const local = try randomLocalOp(aa, &docs[idx], &hidden[idx], rand);
        try ops[idx].append(aa, local);

        for (0..n_replicas) |target| {
            for (0..n_replicas) |src| {
                if (src == target) continue;
                if (cursors[target][src] >= ops[src].items.len) continue;
                if (rand.float(f32) >= speed[target][src]) continue;
                const op = ops[src].items[cursors[target][src]];
                _ = docs[target].apply(MultiOp.one(&op)) catch |err| switch (err) {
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
                    _ = docs[target].apply(MultiOp.one(&op)) catch |err| switch (err) {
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
    for (&docs) |*d| {
        try expectTreapConsistent(d);
        try std.testing.expectEqual(docs[0].visibleLength(), d.visibleLength());
        try std.testing.expectEqual(docs[0].totalLength(), d.totalLength());
    }
}

test "convergence: v3 delayed per-channel network (seed sweep)" {
    // V2's equivalent is 6 replicas x 5000 steps x 40 seeds. Keep the default
    // fast for `zig build test`; `V3_FUZZ_FULL=1` runs the full sweep.
    const full = fullSweep();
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
        const op = try randomLocalOp(aa, &doc, &hidden, rand);
        try ops.append(aa, op);
    }

    const keep = rand.uintLessThan(usize, ops.items.len + 1);
    const k = ops.items.len - keep;
    _ = try doc.unapply(@intCast(k));

    var fresh = try Doc.fromSnapshot(std.testing.allocator, &base, 3);
    defer fresh.deinit();
    for (ops.items[0..keep]) |op| _ = try fresh.apply(MultiOp.one(&op));

    const a = try doc.snapshotAlloc(aa);
    const b = try fresh.snapshotAlloc(aa);
    try expectSnapshotsEq(&a, &b);
    try expectTreapConsistent(&doc);
    try expectTreapConsistent(&fresh);
}

test "unapply(k) equals a fresh prefix replay (seed sweep)" {
    const full = fullSweep();
    const seeds: u64 = if (full) 100 else 20;
    const steps: usize = if (full) 200 else 50;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        try unapplyPrefix(seed, steps);
    }
}

/// Rebuild an owned `Op` from a zero-copy `View`, so a decoded frame can be
/// applied and compared like one produced locally.
fn opFromView(aa: std.mem.Allocator, v: codec.View) !Op {
    var deps: [doc_mod.MAX_DEPS]EventId = undefined;
    const n = v.depsLen();
    if (n > doc_mod.MAX_DEPS) return error.TooManyDeps;
    for (0..n) |i| deps[i] = v.depsAt(i);

    switch (v.kind) {
        .insert => {
            var op = doc_mod.InsertOp{
                .id = v.id,
                .rank = v.rank,
                .anchor = v.anchor,
                .text = try aa.dupe(u16, v.text),
            };
            @memcpy(op.deps[0..n], deps[0..n]);
            op.deps_len = @intCast(n);
            return .{ .insert = op };
        },
        .hide, .show => {
            const targets = try aa.alloc(Target, v.targetsCount());
            for (targets, 0..) |*t, i| t.* = v.targetAt(i);
            var op = doc_mod.VisOp{ .id = v.id, .rank = v.rank, .targets = targets };
            @memcpy(op.deps[0..n], deps[0..n]);
            op.deps_len = @intCast(n);
            return if (v.kind == .hide) .{ .hide = op } else .{ .show = op };
        },
    }
}

/// Every op a replica authors goes through encode -> decode -> apply on a fresh
/// replica. The decoded frame must carry the whole op (id, rank, deps, anchor,
/// text, targets): the end state has to match the author's byte for byte.
fn codecRoundTrip(seed: u64, n_steps: usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var author = try Doc.init(std.testing.allocator, 1, @intCast(n_steps + 64));
    defer author.deinit();
    var remote = try Doc.init(std.testing.allocator, 9, @intCast(n_steps + 64));
    defer remote.deinit();

    var hidden = std.ArrayListUnmanaged(EventId).empty;
    defer hidden.deinit(aa);

    for (0..n_steps) |_| {
        const op = try randomLocalOp(aa, &author, &hidden, rand);
        const bytes = try codec.encode(aa, op);
        const view = try codec.decode(bytes);
        _ = try remote.apply(MultiOp.one(&try opFromView(aa, view)));
    }

    const a = try author.snapshotAlloc(aa);
    const b = try remote.snapshotAlloc(aa);
    try expectSnapshotsEq(&a, &b);
}

test "codec: author/encode/decode/apply equals the author (seed sweep)" {
    const full = fullSweep();
    const seeds: u64 = if (full) 100 else 20;
    const steps: usize = if (full) 200 else 50;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        try codecRoundTrip(seed, steps);
    }
}

// Corrupt a valid frame one byte at a time. `decode` must either reject it or
// return a view whose slices stay inside the buffer — a panic, an OOB read or a
// slice past `len` is the failure. This is the hostile-input path the server and
// JS decoder will see.
test "codec: corrupted frames never read out of bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    var hidden = std.ArrayListUnmanaged(EventId).empty;
    defer hidden.deinit(aa);

    var seed_prng = std.Random.DefaultPrng.init(7);
    const op = try randomLocalOp(aa, &doc, &hidden, seed_prng.random());
    const bytes = try codec.encode(aa, op);
    defer aa.free(bytes);

    var prng = std.Random.DefaultPrng.init(11);
    const rand = prng.random();
    var flips: usize = 0;
    while (flips < 2_000) : (flips += 1) {
        const copy = try aa.dupe(u8, bytes);
        defer aa.free(copy);
        const n_flips = 1 + rand.uintLessThan(usize, 4);
        for (0..n_flips) |_| {
            copy[rand.uintLessThan(usize, copy.len)] = rand.int(u8);
        }

        const view = codec.decode(copy) catch continue;
        // Touch every slice the decoder hands back; bounds bugs show up here.
        var i: usize = 0;
        while (i < view.depsLen()) : (i += 1) _ = view.depsAt(i);
        i = 0;
        while (i < view.targetsCount()) : (i += 1) {
            const t = view.targetAt(i);
            try std.testing.expect(t.len > 0);
        }
        var sum: u32 = 0;
        for (view.text) |c| sum +%= c;
        std.mem.doNotOptimizeAway(sum);
    }
}
