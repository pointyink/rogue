const std = @import("std");
const doc_mod = @import("doc.zig");

fn benchInserts(comptime random: bool, n: u32) !void {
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
    std.debug.print("v3 {s} inserts: {d}ms ({d} ns/op)\n", .{
        if (random) "random" else "sequential",
        ns / 1_000_000,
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

test "bench: v3 sequential inserts" {
    try benchInserts(false, 200_000);
}

test "bench: v3 random inserts" {
    try benchInserts(true, 200_000);
}

test "bench: v3 render + snapshot + restore" {
    const n: u32 = 200_000;
    var doc = try doc_mod.Doc.init(std.testing.allocator, 1, n + 64);
    defer doc.deinit();
    var i: u32 = 0;
    while (i < n) : (i += 1) _ = try doc.localInsert(doc.visibleLength(), &[_]u16{'a'});

    var timer = try std.time.Timer.start();
    const text = try doc.renderAlloc(std.testing.allocator);
    const render_ns = timer.read();
    defer std.testing.allocator.free(text);

    timer.reset();
    var snap = try doc.snapshotAlloc(std.testing.allocator);
    const snap_ns = timer.read();
    defer snap.deinit();

    timer.reset();
    var restored = try doc_mod.Doc.fromSnapshot(std.testing.allocator, &snap, 2);
    const restore_ns = timer.read();
    defer restored.deinit();

    std.debug.print("v3 render {d} chars: {d}ms ({d} ns/char)\n", .{ n, render_ns / 1_000_000, render_ns / n });
    std.debug.print("v3 snapshot {d}: {d}ms; restore: {d}ms\n", .{ n, snap_ns / 1_000_000, restore_ns / 1_000_000 });
}
