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
/// a 1-12 char run — appended to the caller's op list and hiding bookkeeping.
/// Shared by both fuzzes so they cannot drift apart in coverage. The insert run
/// is deliberately longer than the hide span: a random interior insert then
/// splits an earlier run across the snapshot's document order (an 8-char run
/// cut in the middle has non-contiguous slots in a restored snapshot), which is
/// what unified unapply has to unwind seq by seq.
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
    const n = 1 + rand.uintLessThan(usize, 12);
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

fn opCompare(a: *const Op, b: *const Op) std.math.Order {
    return ids.compare(a.rank(), a.id().seq, a.id().replica, b.rank(), b.id().seq, b.id().replica);
}

/// The shell's canonical-order driver: apply at the tail; if the core rejects an
/// out-of-order arrival, unwind the applied suffix above the incoming key, apply
/// the incoming op, and replay the suffix in order. Parkable errors return false.
const Driver = struct {
    allocator: std.mem.Allocator,
    applied: std.ArrayListUnmanaged(Op) = .empty,

    fn init(a: std.mem.Allocator) Driver {
        return .{ .allocator = a };
    }
    fn deinit(self: *Driver) void {
        self.applied.deinit(self.allocator);
    }
    fn apply(self: *Driver, doc: *Doc, op: *const Op) !bool {
        const res = doc.apply(MultiOp.one(op)) catch |err| switch (err) {
            error.OutOfOrder => {
                var keep: usize = self.applied.items.len;
                while (keep > 0 and opCompare(&self.applied.items[keep - 1], op) == .gt) keep -= 1;
                const k = self.applied.items.len - keep;
                if (k == 0) return error.UnexpectedOutOfOrder;
                _ = try doc.unapply(@intCast(k));
                const inc = doc.apply(MultiOp.one(op)) catch |e| switch (e) {
                    error.MissingDep, error.MissingAnchor, error.MissingTarget => {
                        for (self.applied.items[keep..]) |*old| _ = try doc.apply(MultiOp.one(old));
                        return false;
                    },
                    else => return e,
                };
                if (inc == 0) {
                    for (self.applied.items[keep..]) |*old| _ = try doc.apply(MultiOp.one(old));
                    return true;
                }
                for (self.applied.items[keep..]) |*old| _ = try doc.apply(MultiOp.one(old));
                try self.applied.insert(self.allocator, keep, op.*);
                return true;
            },
            error.MissingDep, error.MissingAnchor, error.MissingTarget => return false,
            else => return err,
        };
        if (res > 0) try self.applied.append(self.allocator, op.*);
        return true;
    }
};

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
    try std.testing.expectEqualSlices(u32, a.hist_off, b.hist_off);
    try std.testing.expectEqualSlices(u16, a.hist_replica, b.hist_replica);
    try std.testing.expectEqualSlices(u32, a.hist_seq, b.hist_seq);
    try std.testing.expectEqualSlices(u32, a.hist_rank, b.hist_rank);
    try std.testing.expectEqualSlices(u8, a.hist_vis, b.hist_vis);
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
    var drivers: [n_replicas]Driver = undefined;
    for (&docs, &drivers, 0..) |*d, *dr, i| {
        d.* = try Doc.init(std.testing.allocator, @intCast(i + 1), @intCast(n_steps + 64));
        dr.* = Driver.init(aa);
    }
    defer {
        for (&docs, &drivers) |*d, *dr| {
            d.deinit();
            dr.deinit();
        }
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
        // A local mint applies at the tail (rank = max_rank + 1); track it so
        // the driver can unwind/replay it like any other applied event.
        try drivers[idx].applied.append(aa, local);

        for (0..n_replicas) |target| {
            for (0..n_replicas) |src| {
                if (src == target) continue;
                if (cursors[target][src] >= ops[src].items.len) continue;
                if (rand.float(f32) >= speed[target][src]) continue;
                const op = ops[src].items[cursors[target][src]];
                const ok = drivers[target].apply(&docs[target], &op) catch |err| return err;
                if (!ok) continue;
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
                    const ok = drivers[target].apply(&docs[target], &op) catch |err| return err;
                    if (!ok) break;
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

/// Decode every unit in a payload into owned ops (text is duped too), so a
/// decoded payload can be applied and compared like one produced locally.
fn decodePayloadOwned(aa: std.mem.Allocator, bytes: []const u8) ![]Op {
    var out = std.ArrayListUnmanaged(Op).empty;
    var off: usize = 0;
    while (off < bytes.len) {
        var cur = try codec.Cursor.init(bytes[off..]);
        var i: u32 = 0;
        while (i < cur.header.op_count) : (i += 1) {
            const v = try cur.next();
            if (v.deps.len > doc_mod.MAX_DEPS) return error.TooManyDeps;
            switch (v.kind) {
                .insert => {
                    var op = doc_mod.InsertOp{
                        .id = v.id,
                        .rank = v.rank,
                        .anchor = v.anchor,
                        .text = try aa.dupe(u16, v.text),
                    };
                    for (v.deps, 0..) |d, k| op.deps[k] = d;
                    op.deps_len = @intCast(v.deps.len);
                    try out.append(aa, .{ .insert = op });
                },
                .hide, .show => {
                    const targets = try aa.alloc(Target, @intCast(v.targets_count));
                    for (targets) |*t| t.* = try cur.nextTarget();
                    var op = doc_mod.VisOp{ .id = v.id, .rank = v.rank, .targets = targets };
                    for (v.deps, 0..) |d, k| op.deps[k] = d;
                    op.deps_len = @intCast(v.deps.len);
                    try out.append(aa, if (v.kind == .hide) .{ .hide = op } else .{ .show = op });
                },
            }
        }
        off += try cur.finish();
    }
    return out.toOwnedSlice(aa);
}

/// Every op a replica authors goes through encode -> decode -> apply on a fresh
/// replica. The decoded unit must carry the whole op (id, rank, deps, anchor,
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
        const bytes = try codec.encodeOne(aa, op);
        const ops = try decodePayloadOwned(aa, bytes);
        try std.testing.expectEqual(@as(usize, 1), ops.len);
        _ = try remote.apply(MultiOp.one(&ops[0]));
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

/// A whole batch (one unit: several inserts/hides/shows sharing rank and dense
/// seqs) survives encode -> decode -> apply on a fresh replica.
fn codecUnitFuzz(seed: u64, n_steps: usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var author = try Doc.init(std.testing.allocator, 1, @intCast(n_steps * 4 + 64));
    defer author.deinit();
    var remote = try Doc.init(std.testing.allocator, 9, @intCast(n_steps * 4 + 64));
    defer remote.deinit();

    var hidden = std.ArrayListUnmanaged(EventId).empty;
    defer hidden.deinit(aa);

    // Seed the doc so there is always something to hide/show.
    const seed_op = try author.localInsert(0, &[_]u16{ 's', 'e', 'e', 'd' });
    const seed_bytes = try codec.encodeOne(aa, .{ .insert = seed_op });
    _ = try remote.apply(MultiOp.init(try decodePayloadOwned(aa, seed_bytes)));

    var step: usize = 0;
    while (step < n_steps) : (step += 1) {
        const vis_len = author.visibleLength();
        var batch: Doc.Batch = undefined;
        author.beginBatch(&batch);
        const n_ops = 1 + rand.uintLessThan(usize, 4);
        var made: u32 = 0;
        for (0..n_ops) |_| {
            const choice = rand.uintLessThan(u8, 10);
            if (choice < 6) {
                const n = 1 + rand.uintLessThan(usize, 3);
                // Arena-backed: the batch op borrows this until encodeUnit.
                const text = try aa.alloc(u16, n);
                for (text) |*c| c.* = 'a' + @as(u16, @intCast(rand.uintLessThan(u8, 26)));
                const at = rand.uintLessThan(u32, vis_len + 1);
                _ = author.insert(&batch, at, text) catch continue;
                made += 1;
            } else if (choice < 9 and vis_len > 0) {
                const tbuf = try aa.alloc(Target, 4);
                const max_len = @min(@as(u32, 3), vis_len);
                const len = 1 + rand.uintLessThan(u32, max_len);
                const at = rand.uintLessThan(u32, vis_len - len + 1);
                const hide_op = author.hide(&batch, at, len, tbuf) catch continue;
                for (hide_op.targets) |t| try hidden.append(aa, t.id);
                made += 1;
            } else if (hidden.items.len > 0) {
                const hid = hidden.items[rand.uintLessThan(usize, hidden.items.len)];
                const tbuf = try aa.alloc(Target, 1);
                tbuf[0] = .{ .id = hid, .len = 1 };
                _ = author.show(&batch, tbuf) catch continue;
                made += 1;
            }
        }
        if (made == 0) {
            author.abortBatch(&batch);
            continue;
        }
        const bytes = try codec.encodeUnit(aa, batch.ops());
        const expected_ops = batch.ops().len;
        _ = try author.commitBatch(&batch);
        const ops = try decodePayloadOwned(aa, bytes);
        try std.testing.expectEqual(expected_ops, ops.len);
        _ = try remote.apply(MultiOp.init(ops));
    }

    const a = try author.snapshotAlloc(aa);
    const b = try remote.snapshotAlloc(aa);
    try expectSnapshotsEq(&a, &b);
}

test "codec: multi-op units round-trip and apply (seed sweep)" {
    const full = fullSweep();
    const seeds: u64 = if (full) 60 else 12;
    const steps: usize = if (full) 80 else 25;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        try codecUnitFuzz(seed, steps);
    }
}

// Corrupt a valid unit one byte at a time. The decoder must either reject it or
// return views whose slices stay inside the buffer — a panic, an OOB read or a
// slice past `len` is the failure. This is the hostile-input path the server
// and JS decoder will see.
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
    const bytes = try codec.encodeOne(aa, op);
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

        var cur = codec.Cursor.init(copy) catch continue;
        var sum: u32 = 0;
        var i: u32 = 0;
        var valid = true;
        while (i < cur.header.op_count and valid) : (i += 1) {
            const view = cur.next() catch break;
            for (view.deps) |d| sum +%= d.seq;
            for (view.text) |c| sum +%= c;
            var t: u32 = 0;
            while (t < view.targets_count) : (t += 1) {
                const target = cur.nextTarget() catch {
                    valid = false;
                    break;
                };
                try std.testing.expect(target.len > 0);
                sum +%= target.len;
            }
        }
        std.mem.doNotOptimizeAway(sum);
    }
}

/// Author a random local history, snapshot every step, then restore the final
/// snapshot, load its origin ops from the log, and unwind a random suffix with
/// the unified unapply (crossing the snapshot boundary). The resulting state
/// must equal the snapshot recorded at that step.
fn rewindPrefixFuzz(seed: u64, n_steps: usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var doc = try Doc.init(std.testing.allocator, 1, @intCast(n_steps + 64));
    defer doc.deinit();

    var ops = std.ArrayListUnmanaged(Op).empty;
    var snaps = std.ArrayListUnmanaged(Snapshot).empty;
    var hidden = std.ArrayListUnmanaged(EventId).empty;

    try snaps.append(aa, try doc.snapshotAlloc(aa));
    for (0..n_steps) |_| {
        const op = try randomLocalOp(aa, &doc, &hidden, rand);
        try ops.append(aa, op);
        try snaps.append(aa, try doc.snapshotAlloc(aa));
    }

    const target = rand.uintLessThan(usize, n_steps + 1);
    var restored = try Doc.fromSnapshot(std.testing.allocator, &snaps.items[n_steps], 1);
    defer restored.deinit();
    try restored.loadHistory(ops.items);
    const k: u32 = @intCast(n_steps - target);
    try std.testing.expectEqual(k, try restored.unapply(k));
    try expectTreapConsistent(&restored);
    var derived = try restored.snapshotAlloc(aa);
    defer derived.deinit();
    try expectSnapshotsEq(&snaps.items[target], &derived);

    // Replaying the unwound suffix returns to the recorded final state.
    for (ops.items[target..]) |*op| _ = try restored.apply(MultiOp.one(op));
    var replayed = try restored.snapshotAlloc(aa);
    defer replayed.deinit();
    try expectSnapshotsEq(&snaps.items[n_steps], &replayed);
}

test "unified unapply to a random prefix matches the recorded snapshot" {
    const full = fullSweep();
    const seeds: u64 = if (full) 60 else 15;
    const steps: usize = if (full) 120 else 40;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        try rewindPrefixFuzz(seed, steps);
    }
}

/// Deliver every op through the driver, retrying parked ops until no progress
/// (the shell's drainParked loop). Order is otherwise the caller's.
fn applyAllParking(aa: std.mem.Allocator, driver: *Driver, doc: *Doc, ops: []const Op) !void {
    var pending = std.ArrayListUnmanaged(Op).empty;
    try pending.appendSlice(aa, ops);
    while (pending.items.len > 0) {
        var progress = false;
        var i: usize = 0;
        while (i < pending.items.len) {
            const op = pending.items[i];
            const ok = try driver.apply(doc, &op);
            if (ok) {
                _ = pending.orderedRemove(i);
                progress = true;
            } else {
                i += 1;
            }
        }
        if (!progress) return error.DeliveryStuck;
    }
}

/// Branches built independently from one base; merge all of them into a head
/// replica in scrambled arrival order. Restore the head, load its origin ops
/// from the log, unwind every branch event with the unified unapply back to the
/// base snapshot, then apply a random subset of branches. Must equal the
/// snapshot built by applying only the kept branches.
fn rewindBranchesFuzz(seed: u64) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var base_doc = try Doc.init(std.testing.allocator, 1, 256);
    defer base_doc.deinit();
    var base_hidden = std.ArrayListUnmanaged(EventId).empty;
    const base_text = try aa.dupe(u16, &[_]u16{ 'b', 'a', 's', 'e' });
    const base_op = try base_doc.localInsert(0, base_text);
    var base_snap = try base_doc.snapshotAlloc(aa);

    const n_branch = 4;
    const per_branch = 6;
    var branch_ops: [n_branch]std.ArrayListUnmanaged(Op) = undefined;
    var keep_branch: [n_branch]bool = undefined;
    for (0..n_branch) |b| {
        branch_ops[b] = .empty;
        // A branch starts from the base state, then authors only its own ops.
        var doc = try Doc.fromSnapshot(std.testing.allocator, &base_snap, @intCast(b + 2));
        defer doc.deinit();
        var hidden = std.ArrayListUnmanaged(EventId).empty;
        for (0..per_branch) |_| {
            const op = try randomLocalOp(aa, &doc, &hidden, rand);
            try branch_ops[b].append(aa, op);
        }
        keep_branch[b] = rand.uintLessThan(u8, 2) == 0;
    }

    // Head: all branches, delivered in a scrambled order through the driver.
    var head = try Doc.fromSnapshot(std.testing.allocator, &base_snap, 20);
    defer head.deinit();
    var head_driver = Driver.init(aa);
    defer head_driver.deinit();
    var order = std.ArrayListUnmanaged(usize).empty;
    for (0..n_branch) |b| for (0..per_branch) |i| try order.append(aa, b * per_branch + i);
    rand.shuffle(usize, order.items);
    var scrambled = std.ArrayListUnmanaged(Op).empty;
    for (order.items) |ix| {
        const b = ix / per_branch;
        const i = ix % per_branch;
        try scrambled.append(aa, branch_ops[b].items[i]);
    }
    try applyAllParking(aa, &head_driver, &head, scrambled.items);
    var head_snap = try head.snapshotAlloc(aa);

    // Full op log for the head snapshot: the base event plus every branch op.
    var all_ops = std.ArrayListUnmanaged(Op).empty;
    try all_ops.append(aa, .{ .insert = base_op });
    for (0..n_branch) |b| try all_ops.appendSlice(aa, branch_ops[b].items);

    // Unwind every branch event back to the base snapshot via unified unapply.
    var restored = try Doc.fromSnapshot(std.testing.allocator, &head_snap, 30);
    defer restored.deinit();
    try restored.loadHistory(all_ops.items);
    const total_branch_events: u32 = @intCast(n_branch * per_branch);
    try std.testing.expectEqual(total_branch_events, try restored.unapply(total_branch_events));
    var back_to_base = try restored.snapshotAlloc(aa);
    defer back_to_base.deinit();
    try expectSnapshotsEq(&base_snap, &back_to_base);

    // Rebuild the target from the unwound base with only the kept branches.
    var kept_ops = std.ArrayListUnmanaged(Op).empty;
    for (0..n_branch) |b| {
        if (keep_branch[b]) try kept_ops.appendSlice(aa, branch_ops[b].items);
    }
    var replay_driver = Driver.init(aa);
    defer replay_driver.deinit();
    try applyAllParking(aa, &replay_driver, &restored, kept_ops.items);

    // Target: only the kept branches, applied in canonical order from base.
    var target_doc = try Doc.fromSnapshot(std.testing.allocator, &base_snap, 21);
    defer target_doc.deinit();
    var target_driver = Driver.init(aa);
    defer target_driver.deinit();
    try applyAllParking(aa, &target_driver, &target_doc, kept_ops.items);
    const target_snap = try target_doc.snapshotAlloc(aa);

    var derived = try restored.snapshotAlloc(aa);
    defer derived.deinit();
    try expectSnapshotsEq(&target_snap, &derived);
    _ = &base_hidden;
}

test "unified unapply filters branches by causal membership" {
    const full = fullSweep();
    const seeds: u64 = if (full) 40 else 10;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        try rewindBranchesFuzz(seed);
    }
}

/// Offline replay with preserved ids on a moved head: author commits some ops,
/// creates more offline, a remote replica moves the head, then a sandbox is
/// restored for replay at the confirmed floor + 1 and the offline ops are
/// re-emitted with fresh deps/rank. Applying the emitted ops to a fresh replica
/// from the head snapshot must reproduce the sandbox state.
fn rebaseReplayFuzz(seed: u64) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var author = try Doc.init(std.testing.allocator, 1, 256);
    defer author.deinit();
    var hidden_author = std.ArrayListUnmanaged(EventId).empty;

    const committed_steps = 1 + rand.uintLessThan(usize, 5);
    const offline_steps = 1 + rand.uintLessThan(usize, 8);

    for (0..committed_steps) |_| _ = try randomLocalOp(aa, &author, &hidden_author, rand);
    const committed = try author.snapshotAlloc(aa);
    const replay_floor_next = author.next_seq;

    // Offline work is a mix of single-op units and multi-op batches (one shared
    // rank); both must replay with preserved ids and unit grouping.
    var offline_units = std.ArrayListUnmanaged([]const Op).empty;
    for (0..offline_steps) |_| {
        if (rand.uintLessThan(u8, 2) == 0) {
            const unit = randomUnit(aa, &author, &hidden_author, rand) catch |err| switch (err) {
                error.EmptyUnit => continue,
                else => return err,
            };
            try offline_units.append(aa, unit.ops);
        } else {
            const op = try randomLocalOp(aa, &author, &hidden_author, rand);
            const one = try aa.alloc(Op, 1);
            one[0] = op;
            try offline_units.append(aa, one);
        }
    }

    // Remote replica advances the head from the committed snapshot.
    var head = try Doc.fromSnapshot(std.testing.allocator, &committed, 2);
    defer head.deinit();
    var hidden_remote = std.ArrayListUnmanaged(EventId).empty;
    const remote_steps = rand.uintLessThan(usize, 6);
    for (0..remote_steps) |_| _ = try randomLocalOp(aa, &head, &hidden_remote, rand);
    const head_snap = try head.snapshotAlloc(aa);

    var sandbox = try Doc.fromSnapshotForReplay(std.testing.allocator, &head_snap, 1, replay_floor_next);
    defer sandbox.deinit();
    var remote_view = try Doc.fromSnapshot(std.testing.allocator, &head_snap, 3);
    defer remote_view.deinit();
    for (offline_units.items) |old_ops| {
        const new_ops = try sandbox.replayUnitPreservingIds(aa, old_ops);
        try std.testing.expectEqual(old_ops.len, new_ops.len);
        try std.testing.expectEqual(new_ops[0].rank(), new_ops[new_ops.len - 1].rank());
        for (new_ops, old_ops) |new_op, old_op| {
            try std.testing.expect(new_op.id().eql(old_op.id()));
        }
        try std.testing.expectEqual(@as(u32, @intCast(new_ops.len)), try remote_view.apply(MultiOp.init(new_ops)));
    }

    const a = try sandbox.snapshotAlloc(aa);
    const b = try remote_view.snapshotAlloc(aa);
    try expectSnapshotsEq(&a, &b);
}

test "rebase replay preserves ids on a moved head" {
    const full = fullSweep();
    const seeds: u64 = if (full) 40 else 10;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        try rebaseReplayFuzz(seed);
    }
}

// ── multi-op unit ordering fuzz ────────────────────────────────────────────

const Unit = struct { ops: []const Op, events: u32 };

fn unitCompare(a: Unit, b: Unit) std.math.Order {
    return opCompare(&a.ops[0], &b.ops[0]);
}

/// Driver for atomic multi-op units: units are ordered by their first event
/// key (the shell's payload gid; all ops in a unit share one rank and seq-ordered
/// keys form a contiguous block). A lower-key unit unwinds whole higher-key
/// units, then replays them.
const UnitDriver = struct {
    allocator: std.mem.Allocator,
    applied: std.ArrayListUnmanaged(Unit) = .empty,

    fn init(a: std.mem.Allocator) UnitDriver {
        return .{ .allocator = a };
    }
    fn deinit(self: *UnitDriver) void {
        self.applied.deinit(self.allocator);
    }
    fn apply(self: *UnitDriver, doc: *Doc, unit: Unit) !bool {
        const res = doc.apply(MultiOp.init(unit.ops)) catch |err| switch (err) {
            error.OutOfOrder => {
                var keep: usize = self.applied.items.len;
                while (keep > 0 and unitCompare(self.applied.items[keep - 1], unit) == .gt) keep -= 1;
                const k = self.applied.items.len - keep;
                if (k == 0) return error.UnexpectedOutOfOrder;
                var events: u32 = 0;
                for (self.applied.items[keep..]) |old| events += old.events;
                _ = try doc.unapply(events);
                const inc = doc.apply(MultiOp.init(unit.ops)) catch |e| switch (e) {
                    error.MissingDep, error.MissingAnchor, error.MissingTarget => {
                        for (self.applied.items[keep..]) |old| _ = try doc.apply(MultiOp.init(old.ops));
                        return false;
                    },
                    else => return e,
                };
                if (inc == 0) {
                    for (self.applied.items[keep..]) |old| _ = try doc.apply(MultiOp.init(old.ops));
                    return true;
                }
                for (self.applied.items[keep..]) |old| _ = try doc.apply(MultiOp.init(old.ops));
                try self.applied.insert(self.allocator, keep, unit);
                return true;
            },
            error.MissingDep, error.MissingAnchor, error.MissingTarget => return false,
            else => return err,
        };
        if (res > 0) try self.applied.append(self.allocator, unit);
        return true;
    }
};

/// Mint 1-2 ops into one batch as a single atomic unit (pre-edit positions).
fn randomUnit(aa: std.mem.Allocator, doc: *Doc, hidden: *std.ArrayListUnmanaged(EventId), rand: std.Random) !Unit {
    const len = doc.visibleLength();
    var batch: Doc.Batch = undefined;
    doc.beginBatch(&batch);
    errdefer doc.abortBatch(&batch);

    var ops_buf: [2]Op = undefined;
    var count: usize = 0;
    const nops = 1 + rand.uintLessThan(usize, 2);
    var attempts: usize = 0;
    while (count < nops and attempts < 8) : (attempts += 1) {
        const choice = rand.uintLessThan(u8, 10);
        if (choice < 5 or len == 0) {
            const n = 1 + rand.uintLessThan(usize, 3);
            const text = try aa.alloc(u16, n);
            for (text) |*c| c.* = 'a' + @as(u16, @intCast(rand.uintLessThan(u8, 26)));
            const pos = rand.uintLessThan(u32, len + 1);
            const op = doc.insert(&batch, pos, text) catch continue;
            ops_buf[count] = .{ .insert = op };
            count += 1;
        } else if (choice < 8) {
            const max_len = @min(@as(u32, 2), len);
            const n = 1 + rand.uintLessThan(u32, max_len);
            const pos = rand.uintLessThan(u32, len - n + 1);
            const targets = try aa.alloc(Target, 4);
            const op = doc.hide(&batch, pos, n, targets) catch continue;
            for (op.targets) |t| {
                var i: u32 = 0;
                while (i < t.len) : (i += 1) try hidden.append(aa, .{ .replica = t.id.replica, .seq = t.id.seq + i });
            }
            ops_buf[count] = .{ .hide = op };
            count += 1;
        } else if (hidden.items.len > 0) {
            const hid = hidden.items[rand.uintLessThan(usize, hidden.items.len)];
            const targets = try aa.alloc(Target, 1);
            targets[0] = .{ .id = hid, .len = 1 };
            const op = doc.show(&batch, targets) catch continue;
            ops_buf[count] = .{ .show = op };
            count += 1;
        }
    }
    if (count == 0) {
        doc.abortBatch(&batch);
        return error.EmptyUnit;
    }
    const ops = try aa.dupe(Op, ops_buf[0..count]);
    const events = try doc.commitBatch(&batch);
    return .{ .ops = ops, .events = events };
}

fn unitNetwork(seed: u64, n_steps: usize) !void {
    const n_replicas = 3;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var docs: [n_replicas]Doc = undefined;
    var drivers: [n_replicas]UnitDriver = undefined;
    for (&docs, &drivers, 0..) |*d, *dr, i| {
        d.* = try Doc.init(std.testing.allocator, @intCast(i + 1), @intCast(n_steps * 4 + 64));
        dr.* = UnitDriver.init(aa);
    }
    defer {
        for (&docs, &drivers) |*d, *dr| {
            d.deinit();
            dr.deinit();
        }
    }

    var units: [n_replicas]std.ArrayListUnmanaged(Unit) = undefined;
    for (&units) |*u| u.* = .empty;
    var hidden: [n_replicas]std.ArrayListUnmanaged(EventId) = undefined;
    for (&hidden) |*h| h.* = .empty;
    var cursors: [n_replicas][n_replicas]usize = undefined;
    for (&cursors) |*row| for (row) |*c| {
        c.* = 0;
    };
    var speed: [n_replicas][n_replicas]f32 = undefined;
    for (&speed) |*row| for (row) |*s| {
        s.* = 0.05 + 0.9 * rand.float(f32);
    };

    for (0..n_steps) |_| {
        const idx = rand.uintLessThan(usize, n_replicas);
        const unit = randomUnit(aa, &docs[idx], &hidden[idx], rand) catch |err| switch (err) {
            error.EmptyUnit => continue,
            else => return err,
        };
        try units[idx].append(aa, unit);
        try drivers[idx].applied.append(aa, unit);

        for (0..n_replicas) |target| {
            for (0..n_replicas) |src| {
                if (src == target) continue;
                if (cursors[target][src] >= units[src].items.len) continue;
                if (rand.float(f32) >= speed[target][src]) continue;
                const u = units[src].items[cursors[target][src]];
                if (!try drivers[target].apply(&docs[target], u)) continue;
                cursors[target][src] += 1;
            }
        }
    }

    while (true) {
        var progress = false;
        for (0..n_replicas) |target| {
            var order: [n_replicas]usize = undefined;
            for (&order, 0..) |*o, i| o.* = i;
            rand.shuffle(usize, &order);
            for (order) |src| {
                if (src == target) continue;
                while (cursors[target][src] < units[src].items.len) {
                    const u = units[src].items[cursors[target][src]];
                    if (!try drivers[target].apply(&docs[target], u)) break;
                    cursors[target][src] += 1;
                    progress = true;
                }
            }
        }
        if (progress) continue;
        var stuck = false;
        for (0..n_replicas) |target| for (0..n_replicas) |src| {
            if (src != target and cursors[target][src] < units[src].items.len) stuck = true;
        };
        if (stuck) return error.DeliveryStuck;
        break;
    }

    const base = try docs[0].snapshotAlloc(aa);
    for (docs[1..]) |*d| {
        const got = try d.snapshotAlloc(aa);
        try expectSnapshotsEq(&base, &got);
        try expectTreapConsistent(d);
    }
    for (&docs) |*d| try expectTreapConsistent(d);
    try std.testing.expectEqual(docs[0].visibleLength(), docs[1].visibleLength());
}

test "convergence: multi-op units share one rank (seed sweep)" {
    const full = fullSweep();
    const seeds: u64 = if (full) 30 else 12;
    const steps: usize = if (full) 1000 else 220;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        try unitNetwork(seed, steps);
    }
}

/// Record an address and the rendered text after every random local edit,
/// then verify at the end that `renderAt` reproduces each historical text
/// without mutating the document.
fn renderAtHistoryFuzz(seed: u64, n_steps: usize) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var doc = try Doc.init(std.testing.allocator, 1, @intCast(n_steps + 64));
    defer doc.deinit();
    var hidden = std.ArrayListUnmanaged(EventId).empty;

    var addrs = std.ArrayListUnmanaged(doc_mod.Address).empty;
    defer for (addrs.items) |*a| a.deinit();
    var texts = std.ArrayListUnmanaged([]const u16).empty;

    try addrs.append(aa, try doc.addrOf(null, null));
    try texts.append(aa, try doc.renderAlloc(aa));
    for (0..n_steps) |_| {
        _ = try randomLocalOp(aa, &doc, &hidden, rand);
        try addrs.append(aa, try doc.addrOf(null, null));
        try texts.append(aa, try doc.renderAlloc(aa));
    }

    for (addrs.items, texts.items) |*addr, text| {
        const got = try doc.renderAtAlloc(std.testing.allocator, addr, null, null);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualSlices(u16, text, got);
    }

    // The current address matches the current text and the visible count.
    var current = try doc.addrOf(null, null);
    defer current.deinit();
    const cur_text = try doc.renderAtAlloc(std.testing.allocator, &current, null, null);
    defer std.testing.allocator.free(cur_text);
    try std.testing.expectEqualSlices(u16, texts.items[texts.items.len - 1], cur_text);
    try std.testing.expectEqual(doc.visibleLength(), @as(u32, @intCast(cur_text.len)));
}

test "renderAt reproduces every historical address (seed sweep)" {
    const full = fullSweep();
    const seeds: u64 = if (full) 40 else 12;
    const steps: usize = if (full) 120 else 40;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        try renderAtHistoryFuzz(seed, steps);
    }
}

/// Concurrent branches each record historical addresses; after merging every
/// branch into one head (scrambled arrival), `renderAt` at each branch address
/// must reproduce that branch's text. Addresses are causal views, not a key
/// prefix, and branches from distinct replicas never include each other's ops.
fn renderAtBranchesFuzz(seed: u64) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var base_doc = try Doc.init(std.testing.allocator, 1, 128);
    defer base_doc.deinit();
    const base_text = [_]u16{ 'b', 'a', 's', 'e' };
    _ = try base_doc.localInsert(0, &base_text);
    const base_snap = try base_doc.snapshotAlloc(aa);

    const n_branch = 4;
    const per_branch = 5;
    var branch_ops: [n_branch]std.ArrayListUnmanaged(Op) = undefined;
    var branch_addrs: [n_branch]std.ArrayListUnmanaged(doc_mod.Address) = undefined;
    var branch_texts: [n_branch]std.ArrayListUnmanaged([]const u16) = undefined;
    defer for (0..n_branch) |b| {
        for (branch_addrs[b].items) |*a| a.deinit();
        branch_ops[b].deinit(aa);
        branch_addrs[b].deinit(aa);
        branch_texts[b].deinit(aa);
    };
    for (0..n_branch) |b| {
        branch_ops[b] = .empty;
        branch_addrs[b] = .empty;
        branch_texts[b] = .empty;
        var d = try Doc.fromSnapshot(std.testing.allocator, &base_snap, @intCast(b + 2));
        defer d.deinit();
        var hidden = std.ArrayListUnmanaged(EventId).empty;
        // The base state itself is a valid historical view.
        try branch_addrs[b].append(aa, try d.addrOf(null, null));
        try branch_texts[b].append(aa, try d.renderAlloc(aa));
        for (0..per_branch) |_| {
            const op = try randomLocalOp(aa, &d, &hidden, rand);
            try branch_ops[b].append(aa, op);
            try branch_addrs[b].append(aa, try d.addrOf(null, null));
            try branch_texts[b].append(aa, try d.renderAlloc(aa));
        }
    }

    // Merge every branch op into one head in scrambled arrival order.
    var head = try Doc.fromSnapshot(std.testing.allocator, &base_snap, 20);
    defer head.deinit();
    var driver = Driver.init(aa);
    defer driver.deinit();
    var scrambled = std.ArrayListUnmanaged(Op).empty;
    for (0..n_branch) |b| for (branch_ops[b].items) |op| try scrambled.append(aa, op);
    rand.shuffle(Op, scrambled.items);
    try applyAllParking(aa, &driver, &head, scrambled.items);

    for (0..n_branch) |b| {
        for (branch_addrs[b].items, branch_texts[b].items) |*addr, text| {
            const got = try head.renderAtAlloc(std.testing.allocator, addr, null, null);
            defer std.testing.allocator.free(got);
            try std.testing.expectEqualSlices(u16, text, got);
        }
    }
}

test "renderAt reproduces branch views on a merged head (seed sweep)" {
    const full = fullSweep();
    const seeds: u64 = if (full) 30 else 8;
    var seed: u64 = 1;
    while (seed <= seeds) : (seed += 1) {
        try renderAtBranchesFuzz(seed);
    }
}
