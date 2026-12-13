/// Same all-or-nothing contract as `Doc.grow`: a failed grow leaves the
/// treap on its old capacity, never a mix of old and new arrays.
pub fn grow(self: *Treap, new_cap: u32) !void {
    const a = self.allocator;
    const n: usize = new_cap;
    const left = try growSlab(u32, a, self.left, n);
    errdefer a.free(left);
    const right = try growSlab(u32, a, self.right, n);
    errdefer a.free(right);
    const parent = try growSlab(u32, a, self.parent, n);
    errdefer a.free(parent);
    const size = try growSlab(u32, a, self.size, n);
    errdefer a.free(size);
    const vis_size = try growSlab(u32, a, self.vis_size, n);
    errdefer a.free(vis_size);
    const prio = try growSlab(u32, a, self.prio, n);
    errdefer a.free(prio);

    a.free(self.left);
    a.free(self.right);
    a.free(self.parent);
    a.free(self.size);
    a.free(self.vis_size);
    a.free(self.prio);
    self.left = left;
    self.right = right;
    self.parent = parent;
    self.size = size;
    self.vis_size = vis_size;
    self.prio = prio;
    self.cap = new_cap;
}

const std = @import("std");

/// Fresh slab, copy old contents, zero the tail.
fn growSlab(comptime T: type, a: std.mem.Allocator, old: []T, n: usize) ![]T {
    const new = try a.alloc(T, n);
    @memcpy(new[0..old.len], old);
    @memset(new[old.len..], std.mem.zeroes(T));
    return new;
}

fn hash32(x: u32) u32 {
    var h: u32 = x ^ 0x9e3779b9;
    h = (h ^ (h >> 16)) *% 0x85ebca6b;
    h = (h ^ (h >> 13)) *% 0xc2b2ae35;
    return h ^ (h >> 16);
}

/// Implicit treap over slot indices, stored as parallel arrays. Slot 0 is the
/// null sentinel. The treap owns ordering, subtree sizes and visible counts;
/// the document owns id/char/rank/vis in its own parallel arrays. `vis` is
/// shared: the document sets a slot's visibility before `attach`/`updateVis`.
pub const Treap = struct {
    allocator: std.mem.Allocator,
    left: []u32,
    right: []u32,
    parent: []u32,
    size: []u32,
    vis_size: []u32,
    prio: []u32,
    vis: []u8,
    root: u32 = 0,
    cap: u32,

    pub fn init(allocator: std.mem.Allocator, cap: u32, vis: []u8) !Treap {
        // errdefer per slab: a failure on slab four must not leak slabs one
        // through three.
        const left = try allocator.alloc(u32, cap);
        errdefer allocator.free(left);
        const right = try allocator.alloc(u32, cap);
        errdefer allocator.free(right);
        const parent = try allocator.alloc(u32, cap);
        errdefer allocator.free(parent);
        const size = try allocator.alloc(u32, cap);
        errdefer allocator.free(size);
        const vis_size = try allocator.alloc(u32, cap);
        errdefer allocator.free(vis_size);
        const prio = try allocator.alloc(u32, cap);
        errdefer allocator.free(prio);
        @memset(left, 0);
        @memset(right, 0);
        @memset(parent, 0);
        @memset(size, 0);
        @memset(vis_size, 0);
        @memset(prio, 0);
        return .{
            .allocator = allocator,
            .left = left,
            .right = right,
            .parent = parent,
            .size = size,
            .vis_size = vis_size,
            .prio = prio,
            .vis = vis,
            .cap = cap,
        };
    }

    pub fn deinit(self: *Treap) void {
        const a = self.allocator;
        a.free(self.left);
        a.free(self.right);
        a.free(self.parent);
        a.free(self.size);
        a.free(self.vis_size);
        a.free(self.prio);
    }

    /// The document reallocates `vis` when it grows; keep the shared view fresh.
    pub fn setVis(self: *Treap, vis: []u8) void {
        self.vis = vis;
    }

    pub fn grow(self: *Treap, new_cap: u32) !void {
        const a = self.allocator;
        self.left = try a.realloc(self.left, new_cap);
        self.right = try a.realloc(self.right, new_cap);
        self.parent = try a.realloc(self.parent, new_cap);
        self.size = try a.realloc(self.size, new_cap);
        self.vis_size = try a.realloc(self.vis_size, new_cap);
        self.prio = try a.realloc(self.prio, new_cap);
        const old_cap: usize = @intCast(self.cap);
        @memset(self.left[old_cap..], 0);
        @memset(self.right[old_cap..], 0);
        @memset(self.parent[old_cap..], 0);
        @memset(self.size[old_cap..], 0);
        @memset(self.vis_size[old_cap..], 0);
        @memset(self.prio[old_cap..], 0);
        self.cap = new_cap;
    }

    pub fn attach(self: *Treap, slot: u32) void {
        self.left[slot] = 0;
        self.right[slot] = 0;
        self.parent[slot] = 0;
        self.size[slot] = 1;
        self.vis_size[slot] = self.vis[slot];
        self.prio[slot] = hash32(slot);
    }

    fn pull(self: *Treap, x: u32) void {
        const l = self.left[x];
        const r = self.right[x];
        self.size[x] = 1 + self.size[l] + self.size[r];
        self.vis_size[x] = self.vis_size[l] + self.vis_size[r] + self.vis[x];
    }

    /// First `k` nodes on the left, the rest on the right.
    fn split(self: *Treap, x: u32, k: u32) [2]u32 {
        if (x == 0) return .{ 0, 0 };
        const l = self.left[x];
        if (self.size[l] >= k) {
            const parts = self.split(l, k);
            self.left[x] = parts[1];
            if (parts[1] != 0) self.parent[parts[1]] = x;
            self.pull(x);
            if (parts[0] != 0) self.parent[parts[0]] = 0;
            self.parent[x] = 0;
            return .{ parts[0], x };
        }
        const parts = self.split(self.right[x], k - self.size[l] - 1);
        self.right[x] = parts[0];
        if (parts[0] != 0) self.parent[parts[0]] = x;
        self.pull(x);
        if (parts[1] != 0) self.parent[parts[1]] = 0;
        self.parent[x] = 0;
        return .{ x, parts[1] };
    }

    fn merge(self: *Treap, a: u32, b: u32) u32 {
        if (a == 0) {
            if (b != 0) self.parent[b] = 0;
            return b;
        }
        if (b == 0) {
            self.parent[a] = 0;
            return a;
        }
        if (self.prio[a] > self.prio[b]) {
            const r = self.merge(self.right[a], b);
            self.right[a] = r;
            if (r != 0) self.parent[r] = a;
            self.pull(a);
            self.parent[a] = 0;
            return a;
        }
        const l = self.merge(a, self.left[b]);
        self.left[b] = l;
        if (l != 0) self.parent[l] = b;
        self.pull(b);
        self.parent[b] = 0;
        return b;
    }

    pub fn indexOf(self: *Treap, slot: u32) u32 {
        var idx = self.size[self.left[slot]];
        var x = slot;
        while (self.parent[x] != 0) {
            const p = self.parent[x];
            if (self.right[p] == x) idx += self.size[self.left[p]] + 1;
            x = p;
        }
        return idx;
    }

    /// Insert a singleton slot immediately after `pred` (0 = document start).
    pub fn insertAfter(self: *Treap, pred: u32, slot: u32) void {
        const idx: u32 = if (pred == 0) 0 else self.indexOf(pred) + 1;
        const parts = self.split(self.root, idx);
        self.root = self.merge(self.merge(parts[0], slot), parts[1]);
    }

    pub fn next(self: *Treap, slot: u32) u32 {
        const r = self.right[slot];
        if (r != 0) {
            var x = r;
            while (self.left[x] != 0) x = self.left[x];
            return x;
        }
        var x = slot;
        while (self.parent[x] != 0 and self.right[self.parent[x]] == x) {
            x = self.parent[x];
        }
        return self.parent[x];
    }

    pub fn prev(self: *Treap, slot: u32) u32 {
        const l = self.left[slot];
        if (l != 0) {
            var x = l;
            while (self.right[x] != 0) x = self.right[x];
            return x;
        }
        var x = slot;
        while (self.parent[x] != 0 and self.left[self.parent[x]] == x) {
            x = self.parent[x];
        }
        return self.parent[x];
    }

    pub fn first(self: *Treap) u32 {
        var x = self.root;
        if (x == 0) return 0;
        while (self.left[x] != 0) x = self.left[x];
        return x;
    }

    pub fn last(self: *Treap) u32 {
        var x = self.root;
        if (x == 0) return 0;
        while (self.right[x] != 0) x = self.right[x];
        return x;
    }

    pub fn at(self: *Treap, k: u32) u32 {
        var x = self.root;
        var idx = k;
        while (x != 0) {
            const l = self.left[x];
            const ls = self.size[l];
            if (idx < ls) {
                x = l;
            } else if (idx == ls) {
                return x;
            } else {
                idx -= ls + 1;
                x = self.right[x];
            }
        }
        return 0;
    }

    fn visAtIn(self: *Treap, x: u32, k: u32) u32 {
        if (x == 0) return 0;
        const l = self.left[x];
        const lv = self.vis_size[l];
        if (k < lv) return self.visAtIn(l, k);
        var r = k - lv;
        if (self.vis[x] != 0) {
            if (r == 0) return x;
            r -= 1;
        }
        return self.visAtIn(self.right[x], r);
    }

    pub fn visAt(self: *Treap, k: u32) u32 {
        return self.visAtIn(self.root, k);
    }

    pub fn updateVis(self: *Treap, slot: u32) void {
        var x = slot;
        while (x != 0) {
            self.pull(x);
            x = self.parent[x];
        }
    }

    /// Remove `count` consecutive nodes starting at total index `start`.
    /// The removed slots are detached; the caller owns their storage.
    pub fn removeRange(self: *Treap, start: u32, count: u32) void {
        if (count == 0) return;
        const parts = self.split(self.root, start);
        const rest = self.split(parts[1], count);
        self.root = self.merge(parts[0], rest[1]);
    }

    pub fn totalLength(self: *Treap) u32 {
        return self.size[self.root];
    }

    pub fn visibleLength(self: *Treap) u32 {
        return self.vis_size[self.root];
    }
};

test "treap orders, indexes and counts visibility" {
    var vis = [_]u8{0} ** 8;
    var t = try Treap.init(std.testing.allocator, 8, &vis);
    defer t.deinit();

    var slot: u32 = 1;
    while (slot <= 5) : (slot += 1) {
        vis[slot] = 1;
        t.attach(slot);
        t.insertAfter(if (slot == 1) 0 else slot - 1, slot);
    }

    try std.testing.expectEqual(@as(u32, 5), t.totalLength());
    try std.testing.expectEqual(@as(u32, 5), t.visibleLength());
    try std.testing.expectEqual(@as(u32, 1), t.at(0));
    try std.testing.expectEqual(@as(u32, 5), t.at(4));
    try std.testing.expectEqual(@as(u32, 3), t.next(2));
    try std.testing.expectEqual(@as(u32, 2), t.prev(3));
    try std.testing.expectEqual(@as(u32, 2), t.indexOf(3));
    try std.testing.expectEqual(@as(u32, 2), t.visAt(1));

    vis[2] = 0;
    t.updateVis(2);
    try std.testing.expectEqual(@as(u32, 4), t.visibleLength());
    try std.testing.expectEqual(@as(u32, 3), t.visAt(1));
    try std.testing.expectEqual(@as(u32, 4), t.visAt(2));
}
