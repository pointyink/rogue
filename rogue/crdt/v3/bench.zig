const std = @import("std");
const doc_mod = @import("doc.zig");
const MultiOp = doc_mod.MultiOp;
const codec = @import("codec.zig");

/// Same shapes as the v2 benchmarks (`crdt/rogue.zig`: 1M sequential inserts,
/// 1M random inserts, render 1M chars) plus the paths v2 does not have:
/// multi-replica apply (the server/merge path), mixed editing, snapshot load,
/// bulk undo.
const n: u32 = 1_000_000;

fn ms(ns: u64) u64 {
    return ns / std.time.ns_per_ms;
}

fn benchInserts(comptime random: bool, count: u32) !void {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, count + 64);
    defer doc.deinit();
    var prng = std.Random.DefaultPrng.init(42);
    const rand = prng.random();

    var timer = try std.time.Timer.start();
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const at = if (random) rand.uintLessThan(u32, doc.visibleLength() + 1) else doc.visibleLength();
        _ = try doc.localInsert(at, &[_]u16{'a'});
    }
    const ns = timer.read();
    std.debug.print("v3 {d} {s} inserts: {d}ms ({d} ns/op)\n", .{
        count,
        if (random) "random" else "sequential",
        ms(ns),
        ns / count,
    });
}

fn renderAll(doc: *doc_mod.Doc) !void {
    var out = std.ArrayListUnmanaged(u16).empty;
    defer out.deinit(std.testing.allocator);
    try out.ensureTotalCapacity(std.testing.allocator, doc.totalLength());
    var timer = try std.time.Timer.start();
    for (0..10) |_| {
        out.clearRetainingCapacity();
        var s = doc.treap.first();
        while (s != 0) : (s = doc.treap.next(s)) {
            if (doc.vis[s] != 0) out.appendAssumeCapacity(doc.ch[s]);
        }
    }
    const ns = timer.read() / 10;
    std.debug.print("v3 render {d} chars: {d}ms ({d} ns/char)\n", .{
        out.items.len,
        ms(ns),
        ns / @as(u64, @intCast(out.items.len)),
    });
}

test "bench: v3 sizes and bytes per char" {
    const data: u64 = @sizeOf(u16) + @sizeOf(u32) + @sizeOf(u32) + @sizeOf(u16) +
        @sizeOf(u8) + @sizeOf(u32) + @sizeOf(u32) + @sizeOf(u16);
    const treap: u64 = 6 * @sizeOf(u32);
    std.debug.print("v3 record bytes/char: data={d} treap={d} applied_log={d} id_index=8\n", .{
        data, treap, @sizeOf(doc_mod.Applied),
    });
    std.debug.print("v3 sizes: EventId={d} InsertRec={d} VisRec={d} Applied={d}\n", .{
        @sizeOf(doc_mod.EventId),
        @sizeOf(doc_mod.InsertRec),
        @sizeOf(doc_mod.VisRec),
        @sizeOf(doc_mod.Applied),
    });
}

test "bench: v3 sequential scaling" {
    try benchInserts(false, 100_000);
    try benchInserts(false, n);
    try benchInserts(false, 4 * n);
}

test "bench: v3 1M sequential inserts + render" {
    try benchInserts(false, n);

    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, n + 64);
    defer doc.deinit();
    var i: u32 = 0;
    while (i < n) : (i += 1) _ = try doc.localInsert(doc.visibleLength(), &[_]u16{'a'});
    try renderAll(&doc);
}

test "bench: v3 1M random inserts" {
    try benchInserts(true, n);
}

test "bench: v3 1M mixed edits (insert/hide/show)" {
    // A vis op allocates its undo record, so this uses a workload allocator
    // rather than the testing one (which captures a stack trace per allocation).
    const a = std.heap.smp_allocator;
    var doc = try doc_mod.Doc.init(a, 1, n + 64);
    defer doc.deinit();
    var prng = std.Random.DefaultPrng.init(7);
    const rand = prng.random();
    var targets: [16]doc_mod.Target = undefined;
    var hidden: std.ArrayListUnmanaged(doc_mod.EventId) = .empty;
    defer hidden.deinit(a);

    var timer = try std.time.Timer.start();
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const vis_len = doc.visibleLength();
        // Roughly a typing session: mostly inserts, a few small deletes (and
        // the occasional show), so the document keeps growing.
        const roll = rand.uintLessThan(u8, 100);
        if (roll < 8 and vis_len > 0) {
            const len = 1 + rand.uintLessThan(u32, @min(@as(u32, 2), vis_len));
            const at = rand.uintLessThan(u32, vis_len - len + 1);
            const op = try doc.localHide(at, len, &targets);
            for (op.targets) |t| try hidden.append(a, t.id);
        } else if (roll < 10 and hidden.items.len > 0) {
            const pick = hidden.items[rand.uintLessThan(usize, hidden.items.len)];
            _ = try doc.localShow(&[_]doc_mod.Target{.{ .id = pick, .len = 1 }});
        } else {
            const at = rand.uintLessThan(u32, vis_len + 1);
            _ = try doc.localInsert(at, &[_]u16{'a'});
        }
    }
    const ns = timer.read();
    std.debug.print("v3 1M mixed edits: {d}ms ({d} ns/op), {d} chars, {d} visible\n", .{
        ms(ns), ns / n, doc.totalLength(), doc.visibleLength(),
    });
}

test "bench: v3 apply 1M from 8 replicas (merge path)" {
    const replicas = 8;
    const per = n / replicas;
    const a = std.testing.allocator;

    var roots: [replicas]doc_mod.Doc = undefined;
    var root_ops: [replicas]std.ArrayListUnmanaged(doc_mod.Op) = undefined;
    defer for (&root_ops) |*ops| ops.deinit(a);
    defer for (&roots) |*d| d.deinit();

    for (&roots, 0..) |*d, i| {
        d.* = try doc_mod.Doc.init(a, @intCast(i + 1), per + 64);
        root_ops[i] = .empty;
    }

    // Each replica appends after its own previous char, so the hub ends up with
    // an 8-head frontier and 8 deps on every op it applies.
    var deps_per_op: u8 = 0;
    var i: u32 = 0;
    while (i < per) : (i += 1) {
        for (&roots, 0..) |*d, r| {
            const op = try d.localInsert(d.visibleLength(), &[_]u16{'a'});
            if (i > 0) deps_per_op = op.deps_len;
            try root_ops[r].append(a, .{ .insert = op });
        }
    }

    var hub = try doc_mod.Doc.init(a, 99, n + 64);
    defer hub.deinit();
    var timer = try std.time.Timer.start();
    i = 0;
    while (i < per) : (i += 1) {
        // A slice of already-decoded ops is how the wire path calls apply; a
        // one-element literal would copy the 568-byte Op per iteration.
        for (&root_ops) |*ops| _ = try hub.apply(MultiOp.init(ops.items[i .. i + 1]));
    }
    const ns = timer.read();
    std.debug.print("v3 apply 8x{d} from 8 replicas: {d}ms ({d} ns/op), frontier={d}, deps/op={d}\n", .{
        per, ms(ns), ns / n, hub.frontier_len, deps_per_op,
    });
    try std.testing.expectEqual(@as(u32, n), hub.totalLength());
}

test "bench: v3 codec encode + decode (1M ops)" {
    var doc = try doc_mod.Doc.init(std.heap.smp_allocator, 1, n + 64);
    defer doc.deinit();
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var total_bytes: u64 = 0;
    var timer = try std.time.Timer.start();
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const op = try doc.localInsert(doc.visibleLength(), &[_]u16{'a'});
        const bytes = try codec.encodeOne(a, .{ .insert = op });
        var cur = try codec.Cursor.init(bytes);
        const view = try cur.next();
        _ = try cur.finish();
        std.mem.doNotOptimizeAway(view.id.seq);
        total_bytes += bytes.len;
        _ = arena.reset(.retain_capacity);
    }
    const ns = timer.read();
    std.debug.print("v3 localInsert + encode + decode: {d}ms ({d} ns/op, {d} B/op)\n", .{
        ms(ns), ns / n, total_bytes / n,
    });
}

test "bench: v3 snapshot + restore (1M) + bulk undo" {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, n + 64);
    defer doc.deinit();
    var i: u32 = 0;
    while (i < n) : (i += 1) _ = try doc.localInsert(doc.visibleLength(), &[_]u16{'a'});

    var timer = try std.time.Timer.start();
    var snap = try doc.snapshotAlloc(std.testing.allocator);
    const snap_ns = timer.read();
    defer snap.deinit();

    timer.reset();
    var restored = try doc_mod.Doc.fromSnapshot(std.testing.allocator, &snap, 2);
    const restore_ns = timer.read();
    defer restored.deinit();
    try std.testing.expectEqual(@as(u32, n), restored.visibleLength());

    // Undo 100k one-char inserts. This used to rebuild the whole id table per
    // undone op; with the dense index it is a couple of stores per char.
    const k = 100_000;
    timer.reset();
    _ = try doc.unapply(k);
    const undo_ns = timer.read();

    std.debug.print("v3 snapshot {d}: {d}ms; restore: {d}ms ({d} ns/char); unapply {d}: {d} ns/op\n", .{
        n,
        ms(snap_ns),
        ms(restore_ns),
        restore_ns / n,
        k,
        undo_ns / k,
    });
}
