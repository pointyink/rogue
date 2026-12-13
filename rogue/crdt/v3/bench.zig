const std = @import("std");
const doc_mod = @import("doc.zig");

/// Same shape as the v2 benchmarks (`crdt/rogue.zig`: 1M sequential inserts,
/// 1M random inserts, render 1M chars) so the two are directly comparable.
const n: u32 = 1_000_000;

fn benchInserts(comptime random: bool) !void {
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, n + 64);
    defer doc.deinit();
    var prng = std.Random.DefaultPrng.init(42);
    const rand = prng.random();

    var timer = try std.time.Timer.start();
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const at = if (random) rand.uintLessThan(u32, doc.visibleLength() + 1) else doc.visibleLength();
        _ = try doc.localInsert(at, &[_]u16{'a'});
    }
    const ns = timer.read();
    std.debug.print("v3 1M {s} inserts: {d}ms ({d} ns/op)\n", .{
        if (random) "random" else "sequential",
        ns / std.time.ns_per_ms,
        ns / n,
    });
}

test "bench: v3 sizes" {
    std.debug.print("v3 sizes: EventId={d} InsertRec={d} VisRec={d} Applied={d}\n", .{
        @sizeOf(doc_mod.EventId),
        @sizeOf(doc_mod.InsertRec),
        @sizeOf(doc_mod.VisRec),
        @sizeOf(doc_mod.Applied),
    });
}

test "bench: v3 1M sequential inserts + render" {
    try benchInserts(false);

    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, n + 64);
    defer doc.deinit();
    var i: u32 = 0;
    while (i < n) : (i += 1) _ = try doc.localInsert(doc.visibleLength(), &[_]u16{'a'});

    var out = std.ArrayListUnmanaged(u16).empty;
    defer out.deinit(std.testing.allocator);
    try out.ensureTotalCapacity(std.testing.allocator, n);

    var timer = try std.time.Timer.start();
    for (0..10) |_| {
        out.clearRetainingCapacity();
        var s = doc.treap.first();
        while (s != 0) : (s = doc.treap.next(s)) {
            if (doc.vis[s] != 0) out.appendAssumeCapacity(doc.ch[s]);
        }
    }
    const ns = timer.read() / 10;
    std.debug.print("v3 render 1M chars: {d}ms ({d} ns/char)\n", .{
        ns / std.time.ns_per_ms,
        ns / n,
    });
    try std.testing.expectEqual(n, @as(u32, @intCast(out.items.len)));
}

test "bench: v3 1M random inserts" {
    try benchInserts(true);
}

test "bench: v3 snapshot + restore + undo" {
    const m: u32 = 200_000;
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, m + 64);
    defer doc.deinit();
    var i: u32 = 0;
    while (i < m) : (i += 1) _ = try doc.localInsert(doc.visibleLength(), &[_]u16{'a'});

    var timer = try std.time.Timer.start();
    var snap = try doc.snapshotAlloc(std.testing.allocator);
    const snap_ns = timer.read();
    defer snap.deinit();

    timer.reset();
    var restored = try doc_mod.Doc.fromSnapshot(std.testing.allocator, &snap, 2);
    const restore_ns = timer.read();
    defer restored.deinit();

    // Undo 10k one-char inserts on a 200k doc. This used to rebuild the whole
    // id table per undone op; with the dense index it is a couple of stores.
    const k = 10_000;
    timer.reset();
    _ = try doc.unapply(k);
    const undo_ns = timer.read();

    std.debug.print("v3 snapshot {d}: {d}ms; restore: {d}ms ({d} ns/char); unapply {d}: {d} ns/op\n", .{
        m,
        snap_ns / std.time.ns_per_ms,
        restore_ns / std.time.ns_per_ms,
        restore_ns / m,
        k,
        undo_ns / k,
    });

    // Undo one 500-char hide: k slots, each pulling its own path to the root,
    // so this is the one undo shape that is k*log n rather than O(log n).
    var targets: [1]doc_mod.Target = undefined;
    _ = try doc.localHide(100_000, 500, &targets);
    timer.reset();
    _ = try doc.unapply(1);
    const hide_ns = timer.read();
    std.debug.print("v3 unapply one 500-char hide: {d} ns ({d} ns/char)\n", .{
        hide_ns, hide_ns / 500,
    });
}
