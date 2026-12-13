const std = @import("std");

fn hash32(x: u32) u32 {
    var h: u32 = x ^ 0x9e3779b9;
    h = (h ^ (h >> 16)) *% 0x85ebca6b;
    h = (h ^ (h >> 13)) *% 0xc2b2ae35;
    return h ^ (h >> 16);
}

/// One treap node. The fields are grouped rather than kept in parallel arrays
/// on purpose: every operation here walks a root-to-leaf path, so a node is a
/// random cache access, and six separate slabs meant up to six cache misses per
/// level. Grouping them makes a level one line. The document's own arrays stay
/// SoA because rendering scans them in order.
pub const Node = struct {
    left: u32 = 0,
    right: u32 = 0,
    parent: u32 = 0,
    prio: u32 = 0,
    size: u32 = 0,
    vis_size: u32 = 0,
};

/// Implicit treap over slot indices. Slot 0 is the null sentinel. The treap
/// owns ordering, subtree sizes and visible counts; the document owns
/// id/char/rank in its own parallel arrays. `vis` is shared: the document sets a
/// slot's visibility before `attach`/`updateVis`.
pub const Treap = struct {
    allocator: std.mem.Allocator,
    nodes: []Node,
    vis: []u8,
    root: u32 = 0,
    /// Rightmost slot, or 0 when empty. Lets an append skip a walk down the
    /// right spine; positional inserts keep it current, removals recompute it.
    last_slot: u32 = 0,
    cap: u32,

    pub fn init(allocator: std.mem.Allocator, cap: u32, vis: []u8) !Treap {
        const nodes = try allocator.alloc(Node, cap);
        @memset(nodes, std.mem.zeroes(Node));
        return .{
            .allocator = allocator,
            .nodes = nodes,
            .vis = vis,
            .cap = cap,
        };
    }

    pub fn deinit(self: *Treap) void {
        self.allocator.free(self.nodes);
    }

    /// The document reallocates `vis` when it grows; keep the shared view fresh.
    pub fn setVis(self: *Treap, vis: []u8) void {
        self.vis = vis;
    }

    /// Same all-or-nothing contract as `Doc.grow`: a failed grow leaves the
    /// treap on its old capacity.
    pub fn grow(self: *Treap, new_cap: u32) !void {
        const a = self.allocator;
        const n: usize = new_cap;
        const nodes = try a.alloc(Node, n);
        @memcpy(nodes[0..self.nodes.len], self.nodes);
        @memset(nodes[self.nodes.len..], std.mem.zeroes(Node));
        a.free(self.nodes);
        self.nodes = nodes;
        self.cap = new_cap;
    }

    pub fn attach(self: *Treap, slot: u32) void {
        self.nodes[slot] = .{
            .left = 0,
            .right = 0,
            .parent = 0,
            .prio = hash32(slot),
            .size = 1,
            .vis_size = self.vis[slot],
        };
    }

    fn pull(self: *Treap, x: u32) void {
        const l = self.nodes[x].left;
        const r = self.nodes[x].right;
        self.nodes[x].size = 1 + self.nodes[l].size + self.nodes[r].size;
        self.nodes[x].vis_size = self.nodes[l].vis_size + self.nodes[r].vis_size + self.vis[x];
    }

    /// First `k` nodes on the left, the rest on the right.
    fn split(self: *Treap, x: u32, k: u32) [2]u32 {
        if (x == 0) return .{ 0, 0 };
        const l = self.nodes[x].left;
        if (self.nodes[l].size >= k) {
            const parts = self.split(l, k);
            self.nodes[x].left = parts[1];
            if (parts[1] != 0) self.nodes[parts[1]].parent = x;
            self.pull(x);
            if (parts[0] != 0) self.nodes[parts[0]].parent = 0;
            self.nodes[x].parent = 0;
            return .{ parts[0], x };
        }
        const parts = self.split(self.nodes[x].right, k - self.nodes[l].size - 1);
        self.nodes[x].right = parts[0];
        if (parts[0] != 0) self.nodes[parts[0]].parent = x;
        self.pull(x);
        if (parts[1] != 0) self.nodes[parts[1]].parent = 0;
        self.nodes[x].parent = 0;
        return .{ x, parts[1] };
    }

    fn merge(self: *Treap, a: u32, b: u32) u32 {
        if (a == 0) {
            if (b != 0) self.nodes[b].parent = 0;
            return b;
        }
        if (b == 0) {
            self.nodes[a].parent = 0;
            return a;
        }
        if (self.nodes[a].prio > self.nodes[b].prio) {
            const r = self.merge(self.nodes[a].right, b);
            self.nodes[a].right = r;
            if (r != 0) self.nodes[r].parent = a;
            self.pull(a);
            self.nodes[a].parent = 0;
            return a;
        }
        const l = self.merge(a, self.nodes[b].left);
        self.nodes[b].left = l;
        if (l != 0) self.nodes[l].parent = b;
        self.pull(b);
        self.nodes[b].parent = 0;
        return b;
    }

    pub fn indexOf(self: *Treap, slot: u32) u32 {
        var idx = self.nodes[self.nodes[slot].left].size;
        var x = slot;
        while (self.nodes[x].parent != 0) {
            const p = self.nodes[x].parent;
            if (self.nodes[p].right == x) idx += self.nodes[self.nodes[p].left].size + 1;
            x = p;
        }
        return idx;
    }

    /// Rotate `x` above its parent, preserving in-order sequence. Aggregates
    /// are pulled for the two nodes whose children moved.
    fn rotateUp(self: *Treap, x: u32) void {
        const p = self.nodes[x].parent;
        const g = self.nodes[p].parent;
        if (self.nodes[p].left == x) {
            const b = self.nodes[x].right;
            self.nodes[p].left = b;
            if (b != 0) self.nodes[b].parent = p;
            self.nodes[x].right = p;
        } else {
            const b = self.nodes[x].left;
            self.nodes[p].right = b;
            if (b != 0) self.nodes[b].parent = p;
            self.nodes[x].left = p;
        }
        self.nodes[p].parent = x;
        self.nodes[x].parent = g;
        if (g != 0) {
            if (self.nodes[g].left == p) self.nodes[g].left = x else self.nodes[g].right = x;
        } else {
            self.root = x;
        }
        self.pull(p);
        self.pull(x);
    }

    /// Insert `slot` as a leaf, then rotate it up while it outranks its parent,
    /// then fix the aggregates on the path to the root. `attach` must have run.
    fn bubbleUp(self: *Treap, slot: u32) void {
        while (self.nodes[slot].parent != 0 and
            self.nodes[slot].prio > self.nodes[self.nodes[slot].parent].prio)
        {
            self.rotateUp(slot);
        }
        var x = self.nodes[slot].parent;
        while (x != 0) {
            self.pull(x);
            x = self.nodes[x].parent;
        }
    }

    /// Insert a singleton slot immediately after `pred` (0 = document start).
    /// Positional insert, not a split/merge: one descent into pred's right
    /// subtree's left spine (O(1) for an append) plus a priority bubble.
    pub fn insertAfter(self: *Treap, pred: u32, slot: u32) void {
        if (self.root == 0) {
            self.root = slot;
            self.last_slot = slot;
            return;
        }
        if (pred == self.last_slot) self.last_slot = slot;
        if (pred == 0) {
            var x = self.root;
            while (self.nodes[x].left != 0) x = self.nodes[x].left;
            self.nodes[x].left = slot;
            self.nodes[slot].parent = x;
        } else {
            const r = self.nodes[pred].right;
            if (r == 0) {
                self.nodes[pred].right = slot;
                self.nodes[slot].parent = pred;
            } else {
                var x = r;
                while (self.nodes[x].left != 0) x = self.nodes[x].left;
                self.nodes[x].left = slot;
                self.nodes[slot].parent = x;
            }
        }
        self.bubbleUp(slot);
    }

    /// Append at the end. Same as `insertAfter(last())` without the walk down.
    pub fn append(self: *Treap, slot: u32) void {
        self.last_slot = slot;
        if (self.root == 0) {
            self.root = slot;
            return;
        }
        var x = self.root;
        while (self.nodes[x].right != 0) x = self.nodes[x].right;
        self.nodes[x].right = slot;
        self.nodes[slot].parent = x;
        self.bubbleUp(slot);
    }

    /// Insert at 0-based total index `idx` (idx == length appends).
    pub fn insertAt(self: *Treap, idx: u32, slot: u32) void {
        if (idx == self.nodes[self.root].size) self.last_slot = slot;
        if (self.root == 0) {
            self.root = slot;
            return;
        }
        var x = self.root;
        var k = idx;
        while (true) {
            const l = self.nodes[x].left;
            const ls = self.nodes[l].size;
            if (k <= ls) {
                if (l == 0) {
                    self.nodes[x].left = slot;
                    self.nodes[slot].parent = x;
                    break;
                }
                x = l;
            } else {
                k -= ls + 1;
                if (self.nodes[x].right == 0) {
                    self.nodes[x].right = slot;
                    self.nodes[slot].parent = x;
                    break;
                }
                x = self.nodes[x].right;
            }
        }
        self.bubbleUp(slot);
    }

    pub fn next(self: *Treap, slot: u32) u32 {
        const r = self.nodes[slot].right;
        if (r != 0) {
            var x = r;
            while (self.nodes[x].left != 0) x = self.nodes[x].left;
            return x;
        }
        var x = slot;
        while (self.nodes[x].parent != 0 and self.nodes[self.nodes[x].parent].right == x) {
            x = self.nodes[x].parent;
        }
        return self.nodes[x].parent;
    }

    pub fn prev(self: *Treap, slot: u32) u32 {
        const l = self.nodes[slot].left;
        if (l != 0) {
            var x = l;
            while (self.nodes[x].right != 0) x = self.nodes[x].right;
            return x;
        }
        var x = slot;
        while (self.nodes[x].parent != 0 and self.nodes[self.nodes[x].parent].left == x) {
            x = self.nodes[x].parent;
        }
        return self.nodes[x].parent;
    }

    pub fn first(self: *Treap) u32 {
        var x = self.root;
        if (x == 0) return 0;
        while (self.nodes[x].left != 0) x = self.nodes[x].left;
        return x;
    }

    /// Cached rightmost slot. O(1) where `last()` walks the right spine.
    pub fn lastSlot(self: *Treap) u32 {
        return self.last_slot;
    }

    pub fn last(self: *Treap) u32 {
        var x = self.root;
        if (x == 0) return 0;
        while (self.nodes[x].right != 0) x = self.nodes[x].right;
        return x;
    }

    pub fn at(self: *Treap, k: u32) u32 {
        var x = self.root;
        var idx = k;
        while (x != 0) {
            const l = self.nodes[x].left;
            const ls = self.nodes[l].size;
            if (idx < ls) {
                x = l;
            } else if (idx == ls) {
                return x;
            } else {
                idx -= ls + 1;
                x = self.nodes[x].right;
            }
        }
        return 0;
    }

    /// k-th visible slot. Iterative: this is on the per-keystroke path.
    pub fn visAt(self: *Treap, k: u32) u32 {
        var x = self.root;
        var r = k;
        while (x != 0) {
            const l = self.nodes[x].left;
            const lv = self.nodes[l].vis_size;
            if (r < lv) {
                x = l;
                continue;
            }
            r -= lv;
            if (self.vis[x] != 0) {
                if (r == 0) return x;
                r -= 1;
            }
            x = self.nodes[x].right;
        }
        return 0;
    }

    /// Visible index of `slot`, or null when it is hidden. The mirror of
    /// `indexOf`, counting only visible nodes on the way up.
    pub fn visIndexOf(self: *Treap, slot: u32) ?u32 {
        if (self.vis[slot] == 0) return null;
        var idx = self.nodes[self.nodes[slot].left].vis_size;
        var x = slot;
        while (self.nodes[x].parent != 0) {
            const p = self.nodes[x].parent;
            if (self.nodes[p].right == x) {
                idx += self.nodes[self.nodes[p].left].vis_size + self.vis[p];
            }
            x = p;
        }
        return idx;
    }

    pub fn updateVis(self: *Treap, slot: u32) void {
        var x = slot;
        while (x != 0) {
            self.pull(x);
            x = self.nodes[x].parent;
        }
    }

    /// Remove `count` consecutive nodes starting at total index `start`.
    /// The removed slots are detached; the caller owns their storage.
    pub fn removeRange(self: *Treap, start: u32, count: u32) void {
        if (count == 0) return;
        const parts = self.split(self.root, start);
        const rest = self.split(parts[1], count);
        self.root = self.merge(parts[0], rest[1]);
        self.last_slot = self.last();
    }

    pub fn totalLength(self: *Treap) u32 {
        return self.nodes[self.root].size;
    }

    pub fn visibleLength(self: *Treap) u32 {
        return self.nodes[self.root].vis_size;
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

test "visIndexOf counts only visible nodes before the slot" {
    var vis = [_]u8{0} ** 8;
    var t = try Treap.init(std.testing.allocator, 8, &vis);
    defer t.deinit();

    var slot: u32 = 1;
    while (slot <= 5) : (slot += 1) {
        vis[slot] = 1;
        t.attach(slot);
        t.append(slot);
    }
    try std.testing.expectEqual(@as(?u32, 0), t.visIndexOf(1));
    try std.testing.expectEqual(@as(?u32, 4), t.visIndexOf(5));

    vis[2] = 0;
    t.updateVis(2);
    try std.testing.expectEqual(@as(?u32, null), t.visIndexOf(2));
    try std.testing.expectEqual(@as(?u32, 1), t.visIndexOf(3));
    try std.testing.expectEqual(@as(?u32, 2), t.visIndexOf(4));
}
