const std = @import("std");
const ids = @import("ids.zig");
const Treap = @import("treap.zig").Treap;

pub const EventId = ids.EventId;

/// One payload: the ops of a single user action, applied and rolled back
/// together. This is a *type*, not a slice, so a bare `[]const Op` cannot be
/// passed by mistake — one payload is one unit, the way a v2 multi-op was one
/// group. The unit's identity is its first op: a local action mints consecutive
/// seqs under one replica, so the lowest seq names the action (v2's group id).
pub const MultiOp = struct {
    ops: []const Op,

    pub fn init(ops: []const Op) MultiOp {
        std.debug.assert(ops.len > 0);
        return .{ .ops = ops };
    }

    /// Wrap one op without allocating. The op must outlive the call.
    pub fn one(op: *const Op) MultiOp {
        return .{ .ops = @as([*]const Op, @ptrCast(op))[0..1] };
    }

    pub fn id(self: MultiOp) EventId {
        return self.ops[0].id();
    }
};

/// Prototype ceiling on the causal frontier. The plan expects 1-2; raise or make
/// dynamic before exposing a doc to >64 concurrent unmerged heads.
pub const MAX_DEPS = 64;

/// Fresh slab, copy old contents, zero the tail. The caller frees the old slab
/// only once every new slab exists.
fn growSlab(comptime T: type, a: std.mem.Allocator, old: []T, n: usize) ![]T {
    const new = try a.alloc(T, n);
    @memcpy(new[0..old.len], old);
    @memset(new[old.len..], std.mem.zeroes(T));
    return new;
}

pub const Target = struct { id: EventId, len: u32 };

/// One replica's dense seq-indexed slabs. `rank[seq]` is the applied rank
/// (0 = not applied); `slot[seq]` is the text slot (0 = no text, e.g. a
/// hide/show). Replica seqs are dense from 1, which is what makes the flat id
/// index possible.
const RepSlab = struct {
    rank: std.ArrayListUnmanaged(u32) = .empty,
    slot: std.ArrayListUnmanaged(u32) = .empty,
};

/// A replica's seq may not run further ahead of the applied event count than
/// this. Delivery is per-channel and in order, so the gap is the in-flight
/// backlog; the guard keeps a hostile far-ahead seq from sizing a dense array
/// to gigabytes. 64k slots is 512 KB in the worst case.
const SEQ_WINDOW = 1 << 16;

pub const InsertOp = struct {
    id: EventId,
    deps: [MAX_DEPS]EventId = undefined,
    deps_len: u8 = 0,
    rank: u32,
    anchor: ?EventId,
    text: []const u16,

    pub fn depsSlice(self: *const InsertOp) []const EventId {
        return self.deps[0..self.deps_len];
    }
};

pub const VisOp = struct {
    id: EventId,
    deps: [MAX_DEPS]EventId = undefined,
    deps_len: u8 = 0,
    rank: u32,
    targets: []const Target,

    pub fn depsSlice(self: *const VisOp) []const EventId {
        return self.deps[0..self.deps_len];
    }
};

pub const Op = union(enum) {
    insert: InsertOp,
    hide: VisOp,
    show: VisOp,

    pub fn id(self: *const Op) EventId {
        // Field access, not a `|o|` capture: the payload is a 568-byte struct
        // and a capture copies it.
        return switch (self.*) {
            .insert => self.insert.id,
            .hide => self.hide.id,
            .show => self.show.id,
        };
    }

    pub fn rank(self: *const Op) u32 {
        return switch (self.*) {
            .insert => self.insert.rank,
            .hide => self.hide.rank,
            .show => self.show.rank,
        };
    }

    pub fn deps(self: *const Op) []const EventId {
        return switch (self.*) {
            .insert => |*o| o.depsSlice(),
            .hide => |*o| o.depsSlice(),
            .show => |*o| o.depsSlice(),
        };
    }
};

pub const VisUndo = struct { slot: u32, vis: u8, rank: u32, seq: u32, rep: u16 };
pub const InsertRec = struct {
    id: EventId,
    text_len: u32,
    first_slot: u32,
    /// Number of removed frontier heads at the tail of `Doc.removed_pool`.
    removed_len: u8 = 0,
};
pub const VisRec = struct {
    id: EventId,
    undo: []VisUndo,
    /// The visibility this op set: 0 = hide, 1 = show. Needed to invert it.
    visible: u8 = 0,
    /// Number of removed frontier heads at the tail of `Doc.removed_pool`.
    removed_len: u8 = 0,
};
pub const Applied = union(enum) { insert: InsertRec, vis: VisRec };

fn nextPow2(n: u32) u32 {
    var p: u32 = 16;
    while (p < n) p *= 2;
    return p;
}

fn eventKey(rep: u16, seq: u32) u64 {
    return (@as(u64, rep) << 32) | @as(u64, seq);
}

pub const Frontier = struct { replica: u16, seq: u32, rank: u32 };

/// A materialized fold at a version: the ordered `(id, char, rank, vis)` nodes
/// plus the frontier. `next_seq` belongs to the authoring replica only.
pub const Snapshot = struct {
    allocator: std.mem.Allocator,
    author: u16,
    next_seq: u32,
    version: []Frontier,
    replica: []u16,
    seq: []u32,
    ch: []u16,
    rank: []u32,
    vis: []u8,

    pub fn deinit(self: *Snapshot) void {
        const a = self.allocator;
        a.free(self.version);
        a.free(self.replica);
        a.free(self.seq);
        a.free(self.ch);
        a.free(self.rank);
        a.free(self.vis);
    }
};

/// v3 document: a flat sequence of (id, char, rank, vis) nodes in parallel
/// arrays, plus the event graph's frontier. The treap owns order/size/visible
/// counts; this struct owns the data. Separate from the v2 `crdt/` modules.
pub const Doc = struct {
    allocator: std.mem.Allocator,
    replica: u16,
    next_seq: u32 = 1,
    cap: u32,
    len: u32 = 0,
    replica_of: []u16,
    seq_of: []u32,
    rank_of: []u32,
    ch: []u16,
    vis: []u8,
    vis_rank: []u32,
    vis_seq: []u32,
    vis_rep: []u16,
    treap: Treap,
    /// Dense id index: replica -> (rank[seq], slot[seq]). O(1) reads, no
    /// hashing, 8 bytes per applied event, and removing an event is two stores
    /// instead of rebuilding a table.
    slabs: std.ArrayListUnmanaged(RepSlab) = .empty,
    slab_ix: std.AutoHashMapUnmanaged(u16, u32) = .empty,
    /// Last replica looked up, so a run of ops from one author skips the map.
    hot_replica: u16 = 0,
    hot_slab: u32 = 0, // 1-based; 0 = cold
    /// Causal frontier: applied events nothing applied depends on, sorted by
    /// key. MAX_DEPS bounds it and real frontiers are 1-3 entries, so a linear
    /// scan beats a hash map; the sort is what keeps local deps deterministic.
    frontier: [MAX_DEPS]Frontier = undefined,
    frontier_len: u8 = 0,
    /// Highest applied rank. A rank above it means the placement scan breaks at
    /// the first node, so an op can be placed after its anchor with no scan —
    /// which is every locally minted op.
    max_rank: u32 = 0,
    /// Highest seq in a restored snapshot. `seqBound` uses `len + applied_log`
    /// for a live doc, but a restored one has an empty log and can legitimately
    /// hold vis events far past its char count.
    restored_max_seq: u64 = 0,
    /// Applied events in application order, with the undo data `unapply`
    /// needs. The clock is deliberately not rewound.
    applied_log: std.ArrayListUnmanaged(Applied),
    /// End index in `applied_log` of each applied unit (one `apply(MultiOp)`
    /// call = one unit, i.e. one wire payload / one user edit). Undo reverts a
    /// whole unit, like a v2 group.
    unit_ends: std.ArrayListUnmanaged(u32) = .empty,
    /// Stack of frontier heads removed by the applied ops, in application order.
    /// Each applied record names a suffix of this (`removed_len`).
    removed_pool: std.ArrayListUnmanaged(EventId),

    pub fn init(allocator: std.mem.Allocator, replica: u16, cap: u32) !Doc {
        const c = nextPow2(@max(cap, 64));
        // errdefer per slab: a failure on slab four must not leak slabs one
        // through three, and must not free slabs that were never allocated.
        const replica_of = try allocator.alloc(u16, c);
        errdefer allocator.free(replica_of);
        const seq_of = try allocator.alloc(u32, c);
        errdefer allocator.free(seq_of);
        const rank_of = try allocator.alloc(u32, c);
        errdefer allocator.free(rank_of);
        const ch = try allocator.alloc(u16, c);
        errdefer allocator.free(ch);
        const vis = try allocator.alloc(u8, c);
        errdefer allocator.free(vis);
        const vis_rank = try allocator.alloc(u32, c);
        errdefer allocator.free(vis_rank);
        const vis_seq = try allocator.alloc(u32, c);
        errdefer allocator.free(vis_seq);
        const vis_rep = try allocator.alloc(u16, c);
        errdefer allocator.free(vis_rep);
        @memset(replica_of, 0);
        @memset(seq_of, 0);
        @memset(rank_of, 0);
        @memset(ch, 0);
        @memset(vis, 0);
        @memset(vis_rank, 0);
        @memset(vis_seq, 0);
        @memset(vis_rep, 0);

        var treap = try Treap.init(allocator, c, vis);
        errdefer treap.deinit();

        return .{
            .allocator = allocator,
            .replica = replica,
            .cap = c,
            .replica_of = replica_of,
            .seq_of = seq_of,
            .rank_of = rank_of,
            .ch = ch,
            .vis = vis,
            .vis_rank = vis_rank,
            .vis_seq = vis_seq,
            .vis_rep = vis_rep,
            .treap = treap,
            .applied_log = .empty,
            .removed_pool = .empty,
        };
    }

    pub fn deinit(self: *Doc) void {
        const a = self.allocator;
        a.free(self.replica_of);
        a.free(self.seq_of);
        a.free(self.rank_of);
        a.free(self.ch);
        a.free(self.vis);
        a.free(self.vis_rank);
        a.free(self.vis_seq);
        a.free(self.vis_rep);
        self.treap.deinit();
        for (self.slabs.items) |*slab| {
            slab.rank.deinit(a);
            slab.slot.deinit(a);
        }
        self.slabs.deinit(a);
        self.slab_ix.deinit(a);
        for (self.applied_log.items) |rec| {
            switch (rec) {
                .insert => {},
                .vis => |v| a.free(v.undo),
            }
        }
        self.applied_log.deinit(a);
        self.unit_ends.deinit(a);
        self.removed_pool.deinit(a);
    }

    // ── dense id index ─────────────────────────────────────────────────────

    fn slabHot(self: *Doc, replica: u16) ?u32 {
        if (self.hot_slab != 0 and self.hot_replica == replica) return self.hot_slab - 1;
        const ix = self.slab_ix.get(replica) orelse return null;
        self.hot_replica = replica;
        self.hot_slab = ix + 1;
        return ix;
    }

    fn slabFor(self: *Doc, replica: u16) !u32 {
        if (self.hot_slab != 0 and self.hot_replica == replica) return self.hot_slab - 1;
        // Reserve both containers *before* either is mutated. `getOrPut` inserts
        // the key with an undefined value, so a failure between it and the append
        // used to leave a garbage slab index behind: the retry would see the key
        // as found and index `slabs.items[garbage]`.
        try self.slab_ix.ensureUnusedCapacity(self.allocator, 1);
        try self.slabs.ensureUnusedCapacity(self.allocator, 1);
        const gop = self.slab_ix.getOrPutAssumeCapacity(replica);
        if (!gop.found_existing) {
            self.slabs.appendAssumeCapacity(.{});
            gop.value_ptr.* = @intCast(self.slabs.items.len - 1);
        }
        const ix = gop.value_ptr.*;
        self.hot_replica = replica;
        self.hot_slab = ix + 1;
        return ix;
    }

    /// Make seq `seq` addressable for `replica`, zero-filled, and return the
    /// replica's slab index. Grows geometrically so appends do not resize per
    /// op. The index is threaded through apply on purpose: looking it up again
    /// after a vis op would find the *target's* slab, not the author's.
    fn seqBound(self: *const Doc) u64 {
        return @max(@as(u64, self.len) + self.applied_log.items.len, self.restored_max_seq) + 1;
    }

    fn ensureSeq(self: *Doc, replica: u16, seq: u32) !u32 {
        if (@as(u64, seq) > self.seqBound() + SEQ_WINDOW) return error.SeqOutOfRange;

        const ix = try self.slabFor(replica);
        const slab = &self.slabs.items[ix];
        const need: usize = @as(usize, seq) + 1;
        if (need > slab.rank.items.len) {
            const want = @max(need, @as(usize, slab.rank.items.len) * 2);
            const old = slab.rank.items.len;
            try slab.rank.resize(self.allocator, want);
            @memset(slab.rank.items[old..], 0);
        }
        if (need > slab.slot.items.len) {
            const want = @max(need, @as(usize, slab.slot.items.len) * 2);
            const old = slab.slot.items.len;
            try slab.slot.resize(self.allocator, want);
            @memset(slab.slot.items[old..], 0);
        }
        return ix;
    }

    fn appliedRank(self: *Doc, id: EventId) ?u32 {
        const ix = self.slabHot(id.replica) orelse return null;
        const rank = self.slabs.items[ix].rank.items;
        if (id.seq >= rank.len) return null;
        const r = rank[id.seq];
        return if (r == 0) null else r;
    }

    fn isApplied(self: *Doc, id: EventId) bool {
        return self.appliedRank(id) != null;
    }

    /// Record an applied op. The id's seq slot carries the rank, which is what
    /// idempotency, dep checks and frontier ranks read.
    fn recordRank(self: *Doc, ix: u32, seq: u32, rank: u32) void {
        self.slabs.items[ix].rank.items[seq] = rank;
    }

    fn recordSlot(self: *Doc, ix: u32, seq: u32, slot: u32) void {
        self.slabs.items[ix].slot.items[seq] = slot;
    }

    /// Forget an unapplied event: both the rank and the slot go back to zero so
    /// a replay starts clean.
    fn forget(self: *Doc, id: EventId) void {
        const ix = self.slabHot(id.replica) orelse return;
        const slab = &self.slabs.items[ix];
        if (id.seq >= slab.rank.items.len) return;
        slab.rank.items[id.seq] = 0;
        slab.slot.items[id.seq] = 0;
    }

    pub fn slotOf(self: *Doc, rep: u16, seq: u32) u32 {
        const ix = self.slabHot(rep) orelse return 0;
        const slots = self.slabs.items[ix].slot.items;
        if (seq >= slots.len) return 0;
        return slots[seq];
    }

    pub fn idOf(self: *Doc, slot: u32) EventId {
        return .{ .replica = self.replica_of[slot], .seq = self.seq_of[slot] };
    }

    /// Resize every slab. All new slabs are allocated and copied before any old
    /// one is freed, so a failed grow leaves the document exactly as it was —
    /// a half-resized slab set would use the wrong capacity and corrupt reads.
    fn grow(self: *Doc, new_cap: u32) !void {
        const a = self.allocator;
        const n: usize = new_cap;

        const replica_of = try growSlab(u16, a, self.replica_of, n);
        errdefer a.free(replica_of);
        const seq_of = try growSlab(u32, a, self.seq_of, n);
        errdefer a.free(seq_of);
        const rank_of = try growSlab(u32, a, self.rank_of, n);
        errdefer a.free(rank_of);
        const ch = try growSlab(u16, a, self.ch, n);
        errdefer a.free(ch);
        const vis = try growSlab(u8, a, self.vis, n);
        errdefer a.free(vis);
        const vis_rank = try growSlab(u32, a, self.vis_rank, n);
        errdefer a.free(vis_rank);
        const vis_seq = try growSlab(u32, a, self.vis_seq, n);
        errdefer a.free(vis_seq);
        const vis_rep = try growSlab(u16, a, self.vis_rep, n);
        errdefer a.free(vis_rep);
        try self.treap.grow(new_cap);

        a.free(self.replica_of);
        a.free(self.seq_of);
        a.free(self.rank_of);
        a.free(self.ch);
        a.free(self.vis);
        a.free(self.vis_rank);
        a.free(self.vis_seq);
        a.free(self.vis_rep);
        self.replica_of = replica_of;
        self.seq_of = seq_of;
        self.rank_of = rank_of;
        self.ch = ch;
        self.vis = vis;
        self.vis_rank = vis_rank;
        self.vis_seq = vis_seq;
        self.vis_rep = vis_rep;
        self.treap.setVis(self.vis);
        self.cap = new_cap;
    }

    /// Number of applied events (the unit `unapply` counts).
    pub fn appliedCount(self: *const Doc) u32 {
        return @intCast(self.applied_log.items.len);
    }

    /// Reserve slab space for `n` slots. `applyInsert` calls this once per run
    /// so appending the run cannot fail midway; without it an OOM on the third
    /// char would leave a partial insert that a retry duplicates.
    pub fn reserveSlots(self: *Doc, n: usize) !void {
        const want: u64 = @as(u64, self.len) + n + 1;
        while (want > self.cap) {
            const next = std.math.mul(u32, self.cap, 2) catch return error.OutOfMemory;
            try self.grow(next);
        }
    }

    /// Append one slot. Capacity is already reserved (`reserveSlots`) and the
    /// id index already sized (`ensureSeq`), so this cannot fail and a whole op
    /// applies or none of it does.
    fn allocSlot(self: *Doc, slab_ix: u32, rep: u16, seq: u32, rank: u32, c: u16, visible: u8) u32 {
        std.debug.assert(self.len + 1 < self.cap);
        const slot = self.len + 1;
        self.len = slot;
        self.replica_of[slot] = rep;
        self.seq_of[slot] = seq;
        self.rank_of[slot] = rank;
        self.ch[slot] = c;
        self.vis[slot] = visible;
        self.vis_rank[slot] = 0;
        self.vis_seq[slot] = 0;
        self.vis_rep[slot] = 0;
        self.treap.attach(slot);
        self.recordSlot(slab_ix, seq, slot);
        return slot;
    }

    // ── local edits ─────────────────────────────────────────────────────────

    fn frontierFind(self: *const Doc, key: u64) ?usize {
        for (self.frontier[0..self.frontier_len], 0..) |f, i| {
            if (eventKey(f.replica, f.seq) == key) return i;
        }
        return null;
    }

    fn frontierContains(self: *const Doc, key: u64) bool {
        return self.frontierFind(key) != null;
    }

    /// Insert keeping the array sorted by key, so deps are already in the
    /// serialized order when an op is minted. Duplicate keys replace.
    fn frontierPut(self: *Doc, f: Frontier) !void {
        const key = eventKey(f.replica, f.seq);
        var i: usize = 0;
        while (i < self.frontier_len) : (i += 1) {
            const k = eventKey(self.frontier[i].replica, self.frontier[i].seq);
            if (k == key) {
                self.frontier[i] = f;
                return;
            }
            if (k > key) break;
        }
        if (self.frontier_len >= MAX_DEPS) return error.TooManyDeps;
        var j: usize = self.frontier_len;
        while (j > i) : (j -= 1) self.frontier[j] = self.frontier[j - 1];
        self.frontier[i] = f;
        self.frontier_len += 1;
    }

    fn frontierRemove(self: *Doc, key: u64) bool {
        const i = self.frontierFind(key) orelse return false;
        var j = i;
        while (j + 1 < self.frontier_len) : (j += 1) self.frontier[j] = self.frontier[j + 1];
        self.frontier_len -= 1;
        return true;
    }

    fn frontierDeps(self: *Doc, out: *[MAX_DEPS]EventId) ![]const EventId {
        for (self.frontier[0..self.frontier_len], 0..) |f, i| {
            out[i] = .{ .replica = f.replica, .seq = f.seq };
        }
        return out[0..self.frontier_len];
    }

    fn frontierRank(self: *Doc) u32 {
        var max: u32 = 0;
        for (self.frontier[0..self.frontier_len]) |f| max = @max(max, f.rank);
        return max + 1;
    }

    /// A local-edit batch: `insert`/`hide`/`show` add ops to it without
    /// touching the document, then `commitBatch` applies them together as one
    /// MultiOp — the same `apply` a remote payload uses. Indices passed while
    /// filling a batch are in **pre-edit** coordinates, which is what a DMP
    /// diff emits (it does not advance its cursor over inserts). Abandoning a
    /// batch changes nothing: nothing was applied, so there is nothing to
    /// unwind.
    pub const Batch = struct {
        next_seq: u32,
        max_rank: u32,
        frontier: [MAX_DEPS]EventId = undefined,
        frontier_len: u8 = 0,
        /// The doc's clock when the batch opened. A batch is a snapshot of it,
        /// so anything applied while the batch is open would collide with the
        /// minted ids; `batchEnsureFresh` refuses that instead of letting
        /// `apply` mistake the collision for redelivery and drop the edit.
        base_next_seq: u32,
        base_max_rank: u32,
        /// First op lives inline: the common one-op edit allocates nothing.
        first: Op = undefined,
        extra: std.ArrayListUnmanaged(Op) = .empty,
        count: u32 = 0,

        /// The batch's ops in order.
        pub fn ops(self: *const Batch) []const Op {
            if (self.count == 0) return &.{};
            if (self.count == 1) {
                const p: [*]const Op = @ptrCast(&self.first);
                return p[0..1];
            }
            return self.extra.items;
        }
    };

    fn batchAdd(self: *Doc, batch: *Batch, op: Op) !void {
        if (batch.count == 0) {
            batch.first = op;
            batch.count = 1;
            return;
        }
        if (batch.count == 1) try batch.extra.append(self.allocator, batch.first);
        try batch.extra.append(self.allocator, op);
        batch.count += 1;
    }

    fn batchEnsureFresh(self: *const Doc, batch: *const Batch) !void {
        if (batch.base_next_seq != self.next_seq or batch.base_max_rank != self.max_rank) {
            return error.StaleBatch;
        }
    }

    /// Fill `batch` in place (it is a ~1 KB struct; returning it by value copied
    /// that on every keystroke).
    pub fn beginBatch(self: *const Doc, batch: *Batch) void {
        batch.* = undefined;
        batch.next_seq = self.next_seq;
        batch.max_rank = self.max_rank;
        batch.base_next_seq = self.next_seq;
        batch.base_max_rank = self.max_rank;
        for (self.frontier[0..self.frontier_len], 0..) |f, i| {
            batch.frontier[i] = .{ .replica = f.replica, .seq = f.seq };
        }
        batch.frontier_len = self.frontier_len;
        batch.extra = .empty;
        batch.count = 0;
    }

    /// Each op in a batch chains on the previous one, so a batch is one causal
    /// chain with one frontier head rather than k concurrent siblings (which
    /// would push the next edit into the MAX_DEPS ceiling past 64 regions).
    fn batchAdvance(batch: *Batch, id: EventId, rank: u32, seq_add: u32) void {
        batch.next_seq += seq_add;
        batch.max_rank = rank;
        batch.frontier[0] = id;
        batch.frontier_len = 1;
    }

    /// Add an insert to the batch without applying it. `vis_index` is a
    /// pre-edit index.
    pub fn insert(self: *Doc, batch: *Batch, vis_index: u32, text: []const u16) !InsertOp {
        try self.batchEnsureFresh(batch);
        if (text.len == 0) return error.EmptyInsert;
        if (vis_index > self.treap.visibleLength()) return error.OutOfBounds;
        const anchor_slot = if (vis_index > 0) self.treap.visAt(vis_index - 1) else 0;
        var op = InsertOp{
            .id = .{ .replica = self.replica, .seq = batch.next_seq },
            .rank = batch.max_rank + 1,
            .anchor = if (anchor_slot != 0) self.idOf(anchor_slot) else null,
            .text = text,
        };
        @memcpy(op.deps[0..batch.frontier_len], batch.frontier[0..batch.frontier_len]);
        op.deps_len = batch.frontier_len;
        try self.batchAdd(batch, .{ .insert = op });
        batchAdvance(batch, op.id, op.rank, @intCast(text.len));
        return op;
    }

    fn pushVis(self: *Doc, batch: *Batch, kind: enum { hide, show }, targets: []const Target) !VisOp {
        try self.batchEnsureFresh(batch);
        var op = VisOp{
            .id = .{ .replica = self.replica, .seq = batch.next_seq },
            .rank = batch.max_rank + 1,
            .targets = targets,
        };
        @memcpy(op.deps[0..batch.frontier_len], batch.frontier[0..batch.frontier_len]);
        op.deps_len = batch.frontier_len;
        const tagged: Op = switch (kind) {
            .hide => .{ .hide = op },
            .show => .{ .show = op },
        };
        try self.batchAdd(batch, tagged);
        batchAdvance(batch, op.id, op.rank, 1);
        return op;
    }

    /// Add a hide to the batch, coalescing consecutive same-replica runs into
    /// targets. Does not advance on an out-of-bounds range or a short buffer.
    pub fn hide(self: *Doc, batch: *Batch, vis_index: u32, len: u32, targets_out: []Target) !VisOp {
        try self.batchEnsureFresh(batch);
        if (len == 0) return error.EmptyHide;
        var n: usize = 0;
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            const slot = self.treap.visAt(vis_index + i);
            if (slot == 0) return error.OutOfBounds;
            const id = self.idOf(slot);
            if (n > 0 and targets_out[n - 1].id.replica == id.replica and
                targets_out[n - 1].id.seq + targets_out[n - 1].len == id.seq)
            {
                targets_out[n - 1].len += 1;
            } else {
                if (n >= targets_out.len) return error.TooManyTargets;
                targets_out[n] = .{ .id = id, .len = 1 };
                n += 1;
            }
        }
        return self.pushVis(batch, .hide, targets_out[0..n]);
    }

    pub fn show(self: *Doc, batch: *Batch, targets: []const Target) !VisOp {
        return self.pushVis(batch, .show, targets);
    }

    /// Apply the batch as one unit and commit its clock. On failure `apply`
    /// rolls the batch back and the clock is untouched. The batch is consumed
    /// either way.
    pub fn commitBatch(self: *Doc, batch: *Batch) !u32 {
        defer self.abortBatch(batch);
        try self.batchEnsureFresh(batch);
        if (batch.count == 0) return 0;
        const n = try self.apply(MultiOp.init(batch.ops()));
        self.next_seq = batch.next_seq;
        return n;
    }

    /// Discard a batch. Idempotent: a committed or empty batch is a no-op.
    pub fn abortBatch(self: *Doc, batch: *Batch) void {
        batch.extra.deinit(self.allocator);
        batch.extra = .empty;
        batch.count = 0;
    }

    /// Apply one op as its own unit (the local-edit fast path): reserves the
    /// unit boundary before mutating, records it only if the op applied.
    fn applyUnit(self: *Doc, op: *const Op) !bool {
        try self.unit_ends.ensureUnusedCapacity(self.allocator, 1);
        const did = try self.applyOne(op);
        if (did) self.unit_ends.appendAssumeCapacity(@intCast(self.applied_log.items.len));
        return did;
    }

    pub fn localInsert(self: *Doc, vis_index: u32, text: []const u16) !InsertOp {
        // One-op fast path: inline Batch slot, one applyOne, no MultiOp wrapper.
        var batch: Batch = undefined;
        self.beginBatch(&batch);
        defer self.abortBatch(&batch);
        const op = try self.insert(&batch, vis_index, text);
        _ = try self.applyUnit(&batch.first);
        self.next_seq = batch.next_seq;
        return op;
    }

    pub fn localHide(self: *Doc, vis_index: u32, len: u32, targets_out: []Target) !VisOp {
        var batch: Batch = undefined;
        self.beginBatch(&batch);
        defer self.abortBatch(&batch);
        const op = try self.hide(&batch, vis_index, len, targets_out);
        _ = try self.applyUnit(&batch.first);
        self.next_seq = batch.next_seq;
        return op;
    }

    pub fn localHideTargets(self: *Doc, targets: []const Target) !VisOp {
        var batch: Batch = undefined;
        self.beginBatch(&batch);
        defer self.abortBatch(&batch);
        const op = try self.pushVis(&batch, .hide, targets);
        _ = try self.applyUnit(&batch.first);
        self.next_seq = batch.next_seq;
        return op;
    }

    pub fn localShow(self: *Doc, targets: []const Target) !VisOp {
        var batch: Batch = undefined;
        self.beginBatch(&batch);
        defer self.abortBatch(&batch);
        const op = try self.pushVis(&batch, .show, targets);
        _ = try self.applyUnit(&batch.first);
        self.next_seq = batch.next_seq;
        return op;
    }

    // ── apply ──────────────────────────────────────────────────────────────

    /// Apply a batch of ops in the given order. The caller owns ordering (the
    /// serialized `(rank, replica, seq)` order); this core never sorts. Returns
    /// how many events the batch applied — at-least-once delivery means an
    /// already-applied op in the batch is skipped, not counted — and on any
    /// error the document is restored exactly, so a payload is all-or-nothing.
    pub fn apply(self: *Doc, multi: MultiOp) !u32 {
        try self.unit_ends.ensureUnusedCapacity(self.allocator, 1);
        // A payload lands atomically, so both ends applied means the whole unit
        // did. The tail check is required, not paranoid: `unapply(n)` is
        // event-granular, so a caller can leave a payload half-applied, and then
        // only the missing suffix may be re-applied.
        if (self.isApplied(multi.id()) and self.isApplied(multi.ops[multi.ops.len - 1].id())) return 0;
        var applied: u32 = 0;
        for (multi.ops, 0..) |_, i| {
            const did = self.applyOne(&multi.ops[i]) catch |err| {
                const rolled = self.unapply(applied) catch 0;
                std.debug.assert(rolled == applied);
                return err;
            };
            if (did) applied += 1;
        }
        if (applied > 0) self.unit_ends.appendAssumeCapacity(@intCast(self.applied_log.items.len));
        return applied;
    }

    fn applyOne(self: *Doc, op: *const Op) !bool {
        // At-least-once delivery: a re-delivered event is a no-op. A same-id op
        // with different bytes is a fork, detected by the sync layer's byte compare.
        if (self.isApplied(op.id())) return false;
        for (op.deps()) |dep| {
            if (!self.isApplied(dep)) return error.MissingDep;
        }
        const deps = op.deps();
        var removed_buf: [MAX_DEPS]EventId = undefined;
        var removed_len: u8 = 0;
        for (deps) |dep| {
            if (!self.frontierContains(dep.key())) continue;
            // Malformed input can repeat a dep. Counting it twice would make
            // `removed_len` overstate the shrink, the capacity check below would
            // pass, and `frontierPut` would then fail *after* the doc mutated.
            var dup = false;
            for (removed_buf[0..removed_len]) |seen| {
                if (seen.key() == dep.key()) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            removed_buf[removed_len] = dep;
            removed_len += 1;
        }
        // Exact capacity check before mutating: the op replaces the heads it
        // depends on and adds itself, so nothing can fail halfway.
        if (@as(usize, self.frontier_len) - removed_len + 1 > MAX_DEPS) return error.TooManyDeps;
        // Reserve everything the op needs before touching the document, so an
        // allocation failure cannot leave an applied-but-unrecorded op (which a
        // retry would apply a second time).
        try self.removed_pool.ensureUnusedCapacity(self.allocator, removed_len);
        try self.applied_log.ensureUnusedCapacity(self.allocator, 1);
        // Size the dense index for the whole op (a run occupies one seq per
        // char) before mutating, so recording cannot fail midway.
        const op_id = op.id();
        const op_slab = switch (op.*) {
            .insert => |o| blk: {
                const last = @as(u64, op_id.seq) + o.text.len - 1;
                if (last > std.math.maxInt(u32)) return error.OutOfRange;
                break :blk try self.ensureSeq(op_id.replica, @intCast(last));
            },
            .hide, .show => try self.ensureSeq(op_id.replica, op_id.seq),
        };
        switch (op.*) {
            .insert => |o| {
                const first_slot = self.len + 1;
                try self.applyInsert(o, op_slab);
                self.removed_pool.appendSliceAssumeCapacity(removed_buf[0..removed_len]);
                self.applied_log.appendAssumeCapacity(.{ .insert = .{
                    .id = o.id,
                    .text_len = @intCast(o.text.len),
                    .first_slot = first_slot,
                    .removed_len = removed_len,
                } });
            },
            .hide => |o| try self.applyVisRecorded(o, 0, removed_buf[0..removed_len]),
            .show => |o| try self.applyVisRecorded(o, 1, removed_buf[0..removed_len]),
        }
        self.recordRank(op_slab, op_id.seq, op.rank());
        self.max_rank = @max(self.max_rank, op.rank());
        for (removed_buf[0..removed_len]) |dep| _ = self.frontierRemove(dep.key());
        try self.frontierPut(.{
            .replica = op_id.replica,
            .seq = op_id.seq,
            .rank = op.rank(),
        });
        return true;
    }

    /// The slot this insert will follow. Pure — no mutation — so a caller can
    /// predict the landing spot before applying (the JS layer's op bounds).
    fn insertPred(self: *Doc, op: InsertOp) !u32 {
        const anchor_slot = if (op.anchor) |a| self.slotOf(a.replica, a.seq) else 0;
        if (op.anchor != null and anchor_slot == 0) return error.MissingAnchor;

        // Two cheap exits before any scan: an op that outranks everything is
        // placed right after its anchor (this is every locally minted op), and
        // an anchor at the tail has nothing after it.
        if (op.rank > self.max_rank or (anchor_slot != 0 and anchor_slot == self.treap.lastSlot())) {
            return anchor_slot;
        }
        var cur = if (anchor_slot != 0) self.treap.next(anchor_slot) else self.treap.first();
        while (cur != 0) {
            const ord = ids.compare(
                self.rank_of[cur],
                self.seq_of[cur],
                self.replica_of[cur],
                op.rank,
                op.id.seq,
                op.id.replica,
            );
            if (ord != .gt) break;
            cur = self.treap.next(cur);
        }
        return if (cur != 0) self.treap.prev(cur) else self.treap.lastSlot();
    }

    fn applyInsert(self: *Doc, op: InsertOp, slab_ix: u32) !void {
        var pred = try self.insertPred(op);
        try self.reserveSlots(op.text.len);
        for (op.text, 0..) |c, i| {
            const slot = self.allocSlot(
                slab_ix,
                op.id.replica,
                op.id.seq + @as(u32, @intCast(i)),
                op.rank,
                c,
                1,
            );
            self.treap.insertAfter(pred, slot);
            pred = slot;
        }
    }

    fn applyVis(self: *Doc, op: VisOp, visible: u8) !void {
        for (op.targets) |target| {
            var i: u32 = 0;
            while (i < target.len) : (i += 1) {
                const slot = self.slotOf(target.id.replica, target.id.seq + i);
                if (slot == 0) return error.MissingTarget;
                const ord = ids.compare(
                    op.rank,
                    op.id.seq,
                    op.id.replica,
                    self.vis_rank[slot],
                    self.vis_seq[slot],
                    self.vis_rep[slot],
                );
                if (ord == .gt) {
                    self.vis[slot] = visible;
                    self.vis_rank[slot] = op.rank;
                    self.vis_seq[slot] = op.id.seq;
                    self.vis_rep[slot] = op.id.replica;
                    self.treap.updateVis(slot);
                }
            }
        }
    }

    fn applyVisRecorded(self: *Doc, op: VisOp, visible: u8, removed: []const EventId) !void {
        var total: usize = 0;
        for (op.targets) |t| total += t.len;
        const undo = try self.allocator.alloc(VisUndo, total);
        errdefer self.allocator.free(undo);
        var u: usize = 0;
        for (op.targets) |t| {
            var i: u32 = 0;
            while (i < t.len) : (i += 1) {
                const slot = self.slotOf(t.id.replica, t.id.seq + i);
                if (slot == 0) return error.MissingTarget;
                undo[u] = .{
                    .slot = slot,
                    .vis = self.vis[slot],
                    .rank = self.vis_rank[slot],
                    .seq = self.vis_seq[slot],
                    .rep = self.vis_rep[slot],
                };
                u += 1;
            }
        }
        try self.applyVis(op, visible);
        self.removed_pool.appendSliceAssumeCapacity(removed);
        self.applied_log.appendAssumeCapacity(.{ .vis = .{
            .id = op.id,
            .undo = undo,
            .visible = visible,
            .removed_len = @intCast(removed.len),
        } });
    }

    /// Un-apply the last `n` applied events. This is the v2 `revertTail` shape:
    /// the caller drives the ordered replay; this only moves state.
    pub fn unapply(self: *Doc, n: u32) !u32 {
        const k: usize = @min(@as(usize, n), self.applied_log.items.len);
        var removed: u32 = 0;
        while (removed < k) : (removed += 1) {
            const i = self.applied_log.items.len - 1;
            const rec = self.applied_log.items[i];
            switch (rec) {
                .insert => |r| try self.unapplyInsert(r),
                .vis => |r| {
                    try self.unapplyVis(r);
                    self.allocator.free(r.undo);
                },
            }
            // Pop only once the fold matches again: a defensive error must not
            // leave the log describing a document it no longer describes.
            self.applied_log.items.len = i;
        }
        while (self.unit_ends.items.len > 0 and
            self.unit_ends.items[self.unit_ends.items.len - 1] > self.applied_log.items.len)
        {
            _ = self.unit_ends.pop();
        }
        return removed;
    }

    fn unapplyInsert(self: *Doc, rec: InsertRec) !void {
        const n = rec.text_len;
        const first = rec.first_slot;
        // Any later op has already been reverted, so this run is the last slots.
        if (n == 0 or first + n - 1 != self.len) return error.InvalidUnapply;
        if (rec.removed_len > self.removed_pool.items.len) return error.InvalidUnapply;
        if (@as(usize, self.frontier_len) - 1 + rec.removed_len > MAX_DEPS) return error.InvalidUnapply;
        const idx = self.treap.indexOf(first);
        self.treap.removeRange(idx, n);
        self.len = first - 1;
        // Clear the dense entries for the run. This used to rebuild the whole
        // id table, which made undoing one character O(document).
        var i: u32 = 0;
        while (i < n) : (i += 1) self.forget(.{ .replica = rec.id.replica, .seq = rec.id.seq + i });
        if (rec.removed_len > self.removed_pool.items.len) return error.InvalidUnapply;
        const start = self.removed_pool.items.len - rec.removed_len;
        try self.restoreFrontier(self.removed_pool.items[start..], rec.id);
        self.removed_pool.items.len = start;
        self.max_rank = self.frontierRank() - 1;
    }

    fn unapplyVis(self: *Doc, rec: VisRec) !void {
        for (rec.undo) |u| {
            self.vis[u.slot] = u.vis;
            self.vis_rank[u.slot] = u.rank;
            self.vis_seq[u.slot] = u.seq;
            self.vis_rep[u.slot] = u.rep;
            self.treap.updateVis(u.slot);
        }
        self.forget(rec.id);
        if (rec.removed_len > self.removed_pool.items.len) return error.InvalidUnapply;
        const start = self.removed_pool.items.len - rec.removed_len;
        try self.restoreFrontier(self.removed_pool.items[start..], rec.id);
        self.removed_pool.items.len = start;
        self.max_rank = self.frontierRank() - 1;
    }

    /// Restore exactly the frontier heads the op displaced. Re-adding every
    /// dep can leave an ancestor in the frontier, which is not the minimal head
    /// set of the surviving prefix.
    fn restoreFrontier(self: *Doc, removed: []const EventId, removed_id: EventId) !void {
        _ = self.frontierRemove(removed_id.key());
        for (removed) |dep| {
            const rank = self.appliedRank(dep) orelse continue;
            try self.frontierPut(.{ .replica = dep.replica, .seq = dep.seq, .rank = rank });
        }
    }

    // ── undo / redo cursor ───────────────────────────────────────────────────

    pub const Step = struct {
        /// Compensating ops (one per op of the undone/redone unit), in order,
        /// minted with fresh ids/ranks but NOT applied — the shell merges the
        /// emitted payload through its normal apply path.
        ops: []Op,
        /// Owned target buffer backing the vis ops' `targets` slices.
        targets: []Target,
        /// Next cursor: undo = the lowest-order op of the undone unit; redo =
        /// the lowest-order op of the next unit after the redone one.
        cursor: ?EventId = null,
    };

    pub fn freeStep(self: *Doc, step: *Step) void {
        if (step.ops.len > 0) self.allocator.free(step.ops);
        if (step.targets.len > 0) self.allocator.free(step.targets);
        step.ops = &.{};
        step.targets = &.{};
    }

    fn recordId(rec: Applied) EventId {
        return switch (rec) {
            .insert => |r| r.id,
            .vis => |r| r.id,
        };
    }

    /// Is `a` strictly after `b` in `(rank, replica, seq)` order?
    fn orderAfter(self: *Doc, a: EventId, b: EventId) bool {
        const ra = self.appliedRank(a) orelse 0;
        const rb = self.appliedRank(b) orelse 0;
        return ids.compare(ra, a.seq, a.replica, rb, b.seq, b.replica) == .gt;
    }

    /// Recover an op's target runs from its undo slots (slot order is not
    /// target order, so sort by (replica, seq) and coalesce).
    fn targetsFromSlots(self: *Doc, undo: []const VisUndo, buf: []Target) []Target {
        var n: usize = 0;
        for (undo) |u| {
            buf[n] = .{ .id = self.idOf(u.slot), .len = 1 };
            n += 1;
        }
        std.sort.pdq(Target, buf[0..n], {}, struct {
            fn lt(_: void, a: Target, b: Target) bool {
                if (a.id.replica != b.id.replica) return a.id.replica < b.id.replica;
                return a.id.seq < b.id.seq;
            }
        }.lt);
        var m: usize = 0;
        for (buf[0..n]) |t| {
            if (m > 0 and buf[m - 1].id.replica == t.id.replica and
                buf[m - 1].id.seq + buf[m - 1].len == t.id.seq)
            {
                buf[m - 1].len += 1;
            } else {
                buf[m] = t;
                m += 1;
            }
        }
        return buf[0..m];
    }

    /// Index range [start, end) of the applied unit containing record `idx`.
    fn unitRange(self: *const Doc, idx: usize) struct { start: usize, end: usize } {
        var end: usize = self.applied_log.items.len;
        for (self.unit_ends.items) |e| {
            if (e > idx) {
                end = e;
                break;
            }
        }
        var start: usize = 0;
        for (self.unit_ends.items) |e| {
            if (e <= idx) start = e else break;
        }
        return .{ .start = start, .end = end };
    }

    fn lowestInRange(self: *Doc, start: usize, end: usize) EventId {
        var best = recordId(self.applied_log.items[start]);
        for (self.applied_log.items[start + 1 .. end]) |r| {
            const id = recordId(r);
            if (self.orderAfter(best, id)) best = id;
        }
        return best;
    }

    /// Build the compensating ops for the applied range [start, end): undo
    /// inverts each op (insert -> hide, hide -> show, show -> hide); redo
    /// re-applies it forward (insert -> show, hide -> hide, show -> show).
    /// Minted in one Batch without applying; the id/rank clock is reserved.
    fn mintStep(self: *Doc, start: usize, end: usize, comptime redo: bool) !Step {
        const count = end - start;
        var total_targets: usize = 0;
        for (self.applied_log.items[start..end]) |rec| {
            total_targets += switch (rec) {
                .insert => 1,
                .vis => |r| r.undo.len,
            };
        }
        const ops = try self.allocator.alloc(Op, count);
        errdefer self.allocator.free(ops);
        const targets_buf = try self.allocator.alloc(Target, total_targets);
        errdefer self.allocator.free(targets_buf);

        var batch: Batch = undefined;
        self.beginBatch(&batch);
        defer self.abortBatch(&batch);
        var ti: usize = 0;
        for (self.applied_log.items[start..end], 0..) |rec, k| {
            var visible: u8 = 0;
            var tslice: []const Target = undefined;
            switch (rec) {
                .insert => |r| {
                    targets_buf[ti] = .{ .id = r.id, .len = r.text_len };
                    tslice = targets_buf[ti .. ti + 1];
                    ti += 1;
                    visible = if (redo) 1 else 0;
                },
                .vis => |r| {
                    if (r.undo.len == 0) return error.InvalidOp;
                    const raw = targets_buf[ti .. ti + r.undo.len];
                    tslice = self.targetsFromSlots(r.undo, raw);
                    ti += r.undo.len;
                    visible = if (redo) r.visible else (if (r.visible == 0) @as(u8, 1) else 0);
                },
            }
            const vis = try self.pushVis(&batch, if (visible == 0) .hide else .show, tslice);
            ops[k] = if (visible == 0) .{ .hide = vis } else .{ .show = vis };
        }
        self.next_seq = batch.next_seq;
        self.max_rank = @max(self.max_rank, batch.max_rank);
        return .{ .ops = ops, .targets = targets_buf, .cursor = null };
    }

    fn findRecordIndex(self: *const Doc, id: EventId) ?usize {
        for (self.applied_log.items, 0..) |rec, i| {
            if (recordId(rec).eql(id)) return i;
        }
        return null;
    }

    /// Undo the newest unit authored by this replica below `cursor` (top when
    /// null): the whole payload's ops are inverted into one compensating
    /// batch, emitted but not applied. null when there is nothing below;
    /// an unknown cursor errors — same rule as redo.
    pub fn undoOp(self: *Doc, cursor: ?EventId) !?Step {
        if (cursor) |c| {
            if (self.appliedRank(c) == null or self.findRecordIndex(c) == null) return error.UnknownId;
        }
        var best: ?usize = null;
        for (self.applied_log.items, 0..) |rec, i| {
            const id = recordId(rec);
            if (id.replica != self.replica) continue;
            if (cursor) |c| {
                if (!self.orderAfter(c, id)) continue; // must be strictly below
            }
            if (best == null or self.orderAfter(id, recordId(self.applied_log.items[best.?]))) best = i;
        }
        const idx = best orelse return null;
        const range = self.unitRange(idx);
        var step = try self.mintStep(range.start, range.end, false);
        step.cursor = self.lowestInRange(range.start, range.end);
        return step;
    }

    /// Redo the unit containing `cursor` (re-applied forward as fresh ops).
    /// null when cursor is null; an unknown cursor errors. Next cursor is the
    /// lowest-order op of the next unit after this one.
    pub fn redoOp(self: *Doc, cursor: ?EventId) !?Step {
        const c = cursor orelse return null;
        const idx = self.findRecordIndex(c) orelse return error.UnknownId;
        const range = self.unitRange(idx);
        var step = try self.mintStep(range.start, range.end, true);

        // Next *unit*: the least self-op strictly after `c` that is not part of
        // the unit just redone (its other ops are also > c; taking one of them
        // would resolve back to the same unit and the cursor would never move).
        var next_op: ?EventId = null;
        for (self.applied_log.items, 0..) |r2, i| {
            if (i >= range.start and i < range.end) continue;
            const id = recordId(r2);
            if (id.replica != self.replica) continue;
            if (!self.orderAfter(id, c)) continue;
            if (next_op == null or self.orderAfter(next_op.?, id)) next_op = id;
        }
        if (next_op) |no| {
            const nr = self.unitRange(self.findRecordIndex(no).?);
            step.cursor = self.lowestInRange(nr.start, nr.end);
        } else {
            step.cursor = null;
        }
        return step;
    }

    // ── reads ──────────────────────────────────────────────────────────────

    pub fn visibleLength(self: *Doc) u32 {
        return self.treap.visibleLength();
    }

    pub fn totalLength(self: *Doc) u32 {
        return self.treap.totalLength();
    }

    /// Visible index of an id, or null when it is hidden or unknown.
    pub fn visIndexOf(self: *Doc, id: EventId) ?u32 {
        const slot = self.slotOf(id.replica, id.seq);
        if (slot == 0) return null;
        return self.treap.visIndexOf(slot);
    }

    /// Nearest visible slot strictly before `slot`, or 0.
    fn prevVisibleSlot(self: *Doc, slot: u32) u32 {
        var x = self.treap.prev(slot);
        while (x != 0 and self.vis[x] == 0) x = self.treap.prev(x);
        return x;
    }

    /// Nearest visible slot strictly after `slot`, or 0.
    fn nextVisibleSlot(self: *Doc, slot: u32) u32 {
        var x = self.treap.next(slot);
        while (x != 0 and self.vis[x] == 0) x = self.treap.next(x);
        return x;
    }

    /// Nearest visible slot at or before `slot`, or 0.
    fn floorVisibleSlot(self: *Doc, slot: u32) u32 {
        var x = slot;
        while (x != 0 and self.vis[x] == 0) x = self.treap.prev(x);
        return x;
    }

    pub fn prevVisibleId(self: *Doc, id: EventId) ?EventId {
        const slot = self.slotOf(id.replica, id.seq);
        if (slot == 0) return null;
        const p = self.prevVisibleSlot(slot);
        return if (p == 0) null else self.idOf(p);
    }

    pub fn nextVisibleId(self: *Doc, id: EventId) ?EventId {
        const slot = self.slotOf(id.replica, id.seq);
        if (slot == 0) return null;
        const n = self.nextVisibleSlot(slot);
        return if (n == 0) null else self.idOf(n);
    }

    pub fn idAt(self: *Doc, vis_index: u32) ?EventId {
        const slot = self.treap.visAt(vis_index);
        return if (slot == 0) null else self.idOf(slot);
    }

    pub const VisBounds = struct { min: u32, max: u32 };

    /// Slot span of a vis op's targets. Every target's `len` comes off the wire
    /// and is only checked for `!= 0`, so it must be validated against the run
    /// before it becomes a slot index.
    fn visTargetSpan(self: *Doc, vis: VisOp) !struct { first: u32, last: u32 } {
        if (vis.targets.len == 0) return error.InvalidOp;
        var first: u32 = 0;
        var last: u32 = 0;
        for (vis.targets) |t| {
            if (t.len == 0) return error.InvalidOp;
            const end_seq = @as(u64, t.id.seq) + t.len - 1;
            if (end_seq > std.math.maxInt(u32)) return error.InvalidOp;
            const s0 = self.slotOf(t.id.replica, t.id.seq);
            const s1 = self.slotOf(t.id.replica, @intCast(end_seq));
            if (s0 == 0 or s1 == 0) return error.MissingTarget;
            if (first == 0) first = s0;
            last = s1;
        }
        return .{ .first = first, .last = last };
    }

    /// The visible index range an op can change, valid before *and* after it
    /// applies (v2's `visIxBounds`): the op's own slots when they are visible,
    /// otherwise the visible neighbours bracketing them. The JS layer turns this
    /// into a DOM region to re-render, so the bound is deliberately a superset.
    pub fn opVisBounds(self: *Doc, op: *const Op) !VisBounds {
        const vis_len = self.visibleLength();
        if (vis_len == 0) return .{ .min = 0, .max = 0 };

        switch (op.*) {
            .insert => |ins| {
                var first: u32 = 0;
                var last: u32 = 0;
                var applied = true;
                applied = self.isApplied(ins.id);
                if (applied) {
                    first = self.slotOf(ins.id.replica, ins.id.seq);
                    last = first + @as(u32, @intCast(ins.text.len)) - 1;
                } else {
                    first = try self.insertPred(ins);
                    last = first;
                }
                if (first == 0) return .{ .min = 0, .max = vis_len - 1 };
                const floor = self.floorVisibleSlot(first);
                const min: u32 = if (floor == 0) 0 else (self.treap.visIndexOf(floor) orelse 0);
                if (!applied) {
                    const next = self.nextVisibleSlot(last);
                    const max: u32 = if (next == 0) vis_len - 1 else (self.treap.visIndexOf(next) orelse vis_len - 1);
                    return .{ .min = min, .max = max };
                }
                if (self.treap.visIndexOf(last)) |ix| return .{ .min = min, .max = ix };
                const next = self.nextVisibleSlot(last);
                const max: u32 = if (next == 0) vis_len - 1 else (self.treap.visIndexOf(next) orelse vis_len - 1);
                return .{ .min = min, .max = max };
            },
            .hide, .show => {
                // Every target counts, in any order: targets from a replayed op
                // are sorted by (replica, seq), which is not document order.
                const vis = if (op.* == .hide) op.hide else op.show;
                if (vis.targets.len == 0) return error.InvalidOp;
                var mn: u32 = std.math.maxInt(u32);
                var mx: u32 = 0;
                for (vis.targets) |t| {
                    if (t.len == 0) return error.InvalidOp;
                    const end_seq = @as(u64, t.id.seq) + t.len - 1;
                    if (end_seq > std.math.maxInt(u32)) return error.InvalidOp;
                    const s0 = self.slotOf(t.id.replica, t.id.seq);
                    const s1 = self.slotOf(t.id.replica, @intCast(end_seq));
                    if (s0 == 0 or s1 == 0) return error.MissingTarget;
                    // Bracket the run with its visible neighbours (v2's
                    // hideIndex/showIndex): the region the DOM re-render swaps is
                    // never emptied by the hide, which keeps the DOM rope from
                    // splitting on an empty region.
                    const lo = self.prevVisibleSlot(self.floorVisibleSlot(s0));
                    const m0: u32 = if (lo == 0) 0 else (self.treap.visIndexOf(lo) orelse 0);
                    const nxt = self.nextVisibleSlot(s1);
                    var m1: u32 = vis_len - 1;
                    if (nxt != 0) {
                        if (self.treap.visIndexOf(nxt)) |ix| m1 = ix;
                    }
                    if (m0 < mn) mn = m0;
                    if (m1 > mx) mx = m1;
                }
                return .{ .min = mn, .max = mx };
            },
        }
    }

    /// Render the inclusive range between two ids. Unknown ids and inverted
    /// ranges are errors, never a silently empty string.
    pub fn renderRangeAlloc(self: *Doc, allocator: std.mem.Allocator, start: EventId, end: EventId) ![]u16 {
        const start_slot = self.slotOf(start.replica, start.seq);
        const end_slot = self.slotOf(end.replica, end.seq);
        if (start_slot == 0 or end_slot == 0) return error.UnknownId;

        var out = std.ArrayListUnmanaged(u16).empty;
        errdefer out.deinit(allocator);
        var s = start_slot;
        while (true) {
            if (self.vis[s] != 0) try out.append(allocator, self.ch[s]);
            if (s == end_slot) return out.toOwnedSlice(allocator);
            s = self.treap.next(s);
            if (s == 0) return error.InvalidRange; // end sorts before start
        }
    }

    pub fn renderAlloc(self: *Doc, allocator: std.mem.Allocator) ![]u16 {
        var out = std.ArrayListUnmanaged(u16).empty;
        errdefer out.deinit(allocator);
        var s = self.treap.first();
        while (s != 0) {
            if (self.vis[s] != 0) try out.append(allocator, self.ch[s]);
            s = self.treap.next(s);
        }
        return out.toOwnedSlice(allocator);
    }

    // ── snapshot ───────────────────────────────────────────────────────────

    pub fn snapshotAlloc(self: *Doc, allocator: std.mem.Allocator) !Snapshot {
        const n: usize = @intCast(self.treap.totalLength());
        const replica = try allocator.alloc(u16, n);
        const seq = try allocator.alloc(u32, n);
        const ch = try allocator.alloc(u16, n);
        const rank = try allocator.alloc(u32, n);
        const vis = try allocator.alloc(u8, n);
        errdefer {
            allocator.free(replica);
            allocator.free(seq);
            allocator.free(ch);
            allocator.free(rank);
            allocator.free(vis);
        }
        var s = self.treap.first();
        var i: usize = 0;
        while (s != 0) : (i += 1) {
            replica[i] = self.replica_of[s];
            seq[i] = self.seq_of[s];
            ch[i] = self.ch[s];
            rank[i] = self.rank_of[s];
            vis[i] = self.vis[s];
            s = self.treap.next(s);
        }

        const version = try allocator.alloc(Frontier, self.frontier_len);
        errdefer allocator.free(version);
        @memcpy(version, self.frontier[0..self.frontier_len]);

        return .{
            .allocator = allocator,
            .author = self.replica,
            .next_seq = self.next_seq,
            .version = version,
            .replica = replica,
            .seq = seq,
            .ch = ch,
            .rank = rank,
            .vis = vis,
        };
    }

    /// Restore a snapshot. The same authoring replica resumes its `next_seq`;
    /// any other replica must not already appear in the snapshot (mint a fresh
    /// id instead), so a restore can never re-issue an existing (replica, seq).
    pub fn fromSnapshot(allocator: std.mem.Allocator, snap: *const Snapshot, replica: u16) !Doc {
        if (snap.author != replica) {
            for (snap.replica) |r| {
                if (r == replica) return error.ReplicaAlreadyUsed;
            }
            for (snap.version) |v| {
                if (v.replica == replica) return error.ReplicaAlreadyUsed;
            }
        }
        const cap: u32 = @intCast(@max(snap.rank.len + 8, 64));
        var doc = try Doc.init(allocator, replica, cap);
        errdefer doc.deinit();

        // A restored doc has an empty applied log, so `len + log.len` would
        // reject legitimate vis events that ran far past the char count. The
        // snapshot's own highest seq is the floor any later op must exceed, and
        // it has to be in place before the first `ensureSeq`.
        var max_seq: u64 = 0;
        for (snap.seq) |q| max_seq = @max(max_seq, q);
        for (snap.version) |v| max_seq = @max(max_seq, v.seq);
        doc.restored_max_seq = max_seq;

        try doc.reserveSlots(snap.rank.len);
        var i: usize = 0;
        while (i < snap.rank.len) : (i += 1) {
            const ix = try doc.ensureSeq(snap.replica[i], snap.seq[i]);
            const slot = doc.allocSlot(ix, snap.replica[i], snap.seq[i], snap.rank[i], snap.ch[i], snap.vis[i]);
            doc.treap.append(slot);
            doc.recordRank(ix, snap.seq[i], snap.rank[i]);
        }
        for (snap.version) |v| {
            try doc.frontierPut(v);
            // A version head is an applied event; keep its rank entry even when
            // the copied slab above did not cover it.
            const ix = try doc.ensureSeq(v.replica, v.seq);
            doc.recordRank(ix, v.seq, v.rank);
        }
        // Include the frontier heads: a hide/show with the highest rank is not
        // in snap.rank, and a too-low max_rank would seed a later local op with
        // an already-used rank and flip an LWW tie.
        var max_rank: u32 = 0;
        for (snap.rank) |r| max_rank = @max(max_rank, r);
        for (snap.version) |v| max_rank = @max(max_rank, v.rank);
        doc.max_rank = max_rank;

        doc.next_seq = if (snap.author == replica) snap.next_seq else 1;
        return doc;
    }
};

// ── tests ───────────────────────────────────────────────────────────────────

fn expectRender(doc: *Doc, expected: []const u8) !void {
    const got = try doc.renderAlloc(std.testing.allocator);
    defer std.testing.allocator.free(got);
    var exp: [256]u16 = undefined;
    for (expected, 0..) |c, i| exp[i] = c;
    try std.testing.expectEqualSlices(u16, exp[0..expected.len], got);
}

test "inserts and renders at the right positions" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();

    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b' });
    try expectRender(&doc, "ab");
    _ = try doc.localInsert(1, &[_]u16{'x'});
    try expectRender(&doc, "axb");
    _ = try doc.localInsert(0, &[_]u16{'z'});
    try expectRender(&doc, "zaxb");

    const at0 = doc.idAt(0) orelse return error.NoId;
    try std.testing.expectEqual(@as(u32, 4), at0.seq);
    try std.testing.expectEqual(@as(u32, 4), doc.visibleLength());
}

test "hide and show are LWW and reversible" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    const b = doc.idAt(1) orelse return error.NoB;

    var hide_buf: [8]Target = undefined;
    _ = try doc.localHide(1, 1, &hide_buf);
    try expectRender(&doc, "ac");

    _ = try doc.localShow(&[_]Target{.{ .id = b, .len = 1 }});
    try expectRender(&doc, "abc");
}

test "concurrent inserts at the same anchor converge" {
    var base = try Doc.init(std.testing.allocator, 1, 64);
    defer base.deinit();
    const base_op = try base.localInsert(0, &[_]u16{'a'});

    var a = try Doc.init(std.testing.allocator, 2, 64);
    defer a.deinit();
    var b = try Doc.init(std.testing.allocator, 3, 64);
    defer b.deinit();
    _ = try a.apply(MultiOp.init(&.{.{ .insert = base_op }}));
    _ = try b.apply(MultiOp.init(&.{.{ .insert = base_op }}));

    const oa = try a.localInsert(1, &[_]u16{'X'});
    const ob = try b.localInsert(1, &[_]u16{'Y'});
    _ = try a.apply(MultiOp.init(&.{.{ .insert = ob }}));
    _ = try b.apply(MultiOp.init(&.{.{ .insert = oa }}));

    try expectRender(&a, "aYX");
    try expectRender(&b, "aYX");
}

test "concurrent show/hide converge by key" {
    var base = try Doc.init(std.testing.allocator, 1, 64);
    defer base.deinit();
    const ins = try base.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    const b = base.idAt(1) orelse return error.NoB;
    var hide_buf: [8]Target = undefined;
    const hide = try base.localHide(1, 1, &hide_buf);

    var a = try Doc.init(std.testing.allocator, 2, 64);
    defer a.deinit();
    var bb = try Doc.init(std.testing.allocator, 3, 64);
    defer bb.deinit();
    _ = try a.apply(MultiOp.init(&.{.{ .insert = ins }}));
    _ = try a.apply(MultiOp.init(&.{.{ .hide = hide }}));
    _ = try bb.apply(MultiOp.init(&.{.{ .insert = ins }}));
    _ = try bb.apply(MultiOp.init(&.{.{ .hide = hide }}));

    const show = try a.localShow(&[_]Target{.{ .id = b, .len = 1 }});
    const hide2 = try bb.localHideTargets(&[_]Target{.{ .id = b, .len = 1 }});
    _ = try a.apply(MultiOp.init(&.{.{ .hide = hide2 }}));
    _ = try bb.apply(MultiOp.init(&.{.{ .show = show }}));

    try expectRender(&a, "ac");
    try expectRender(&bb, "ac");
}

fn expectSnapshotEq(a: *const Snapshot, b: *const Snapshot) !void {
    try std.testing.expectEqualSlices(u16, a.replica, b.replica);
    try std.testing.expectEqualSlices(u32, a.seq, b.seq);
    try std.testing.expectEqualSlices(u16, a.ch, b.ch);
    try std.testing.expectEqualSlices(u32, a.rank, b.rank);
    try std.testing.expectEqualSlices(u8, a.vis, b.vis);
    try std.testing.expectEqualSlices(Frontier, a.version, b.version);
}

test "random concurrent histories converge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var seed: u64 = 1;
    while (seed <= 20) : (seed += 1) {
        var prng = std.Random.DefaultPrng.init(seed);
        const rnd = prng.random();

        var base_doc = try Doc.init(std.testing.allocator, 1, 64);
        const base_text = [_]u16{ 'b', 'a', 's', 'e' };
        const base_op = try base_doc.localInsert(0, &base_text);
        base_doc.deinit();

        var ops = std.ArrayListUnmanaged(Op).empty;
        defer ops.deinit(aa);

        var r: u16 = 0;
        while (r < 4) : (r += 1) {
            var doc = try Doc.init(std.testing.allocator, 10 + r, 64);
            defer doc.deinit();
            _ = try doc.apply(MultiOp.init(&.{.{ .insert = base_op }}));

            var m: u32 = 0;
            while (m < 6) : (m += 1) {
                const vis_len = doc.visibleLength();
                if (vis_len == 0 or (rnd.uintLessThan(u32, 100) < 70)) {
                    const n: usize = 1 + rnd.uintLessThan(usize, 2);
                    const text = try aa.alloc(u16, n);
                    for (text) |*c| c.* = 'a' + @as(u16, @intCast(rnd.uintLessThan(u8, 26)));
                    const idx = rnd.uintLessThan(u32, vis_len + 1);
                    const op = try doc.localInsert(idx, text);
                    try ops.append(aa, .{ .insert = op });
                } else {
                    const targets = try aa.alloc(Target, 16);
                    const idx = rnd.uintLessThan(u32, vis_len);
                    const max_len = @min(@as(u32, 3), vis_len - idx);
                    const len = 1 + rnd.uintLessThan(u32, max_len);
                    const op = try doc.localHide(idx, len, targets);
                    try ops.append(aa, .{ .hide = op });
                }
            }
        }

        var first_snap: ?Snapshot = null;

        var pass: u32 = 0;
        while (pass < 4) : (pass += 1) {
            var fresh = try Doc.init(std.testing.allocator, 99, 64);
            defer fresh.deinit();
            _ = try fresh.apply(MultiOp.init(&.{.{ .insert = base_op }}));

            const ordered = try aa.dupe(Op, ops.items);
            std.sort.pdq(Op, ordered, {}, struct {
                fn lt(_: void, x: Op, y: Op) bool {
                    return x.rank() < y.rank();
                }
            }.lt);

            var start: usize = 0;
            while (start < ordered.len) {
                var end = start + 1;
                while (end < ordered.len and ordered[end].rank() == ordered[start].rank()) end += 1;
                var i = end;
                while (i > start + 1) {
                    i -= 1;
                    const j = start + rnd.uintLessThan(usize, i - start + 1);
                    std.mem.swap(Op, &ordered[i], &ordered[j]);
                }
                start = end;
            }

            for (ordered) |op| {
                _ = try fresh.apply(MultiOp.one(&op));
                _ = try fresh.apply(MultiOp.one(&op)); // at-least-once: duplicate is a no-op
            }
            const snap = try fresh.snapshotAlloc(aa);
            if (first_snap) |*first| {
                try expectSnapshotEq(first, &snap);
            } else {
                first_snap = snap;
            }
        }
    }
}

test "apply is idempotent" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const ins = try doc.localInsert(0, &[_]u16{ 'a', 'b' });
    _ = try doc.apply(MultiOp.init(&.{.{ .insert = ins }}));
    _ = try doc.apply(MultiOp.init(&.{.{ .insert = ins }}));
    try std.testing.expectEqual(@as(u32, 2), doc.totalLength());
    try expectRender(&doc, "ab");
}

test "snapshot round trip preserves state and next seq" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'h', 'i' });

    var snap = try doc.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    var restored = try Doc.fromSnapshot(std.testing.allocator, &snap, 1);
    defer restored.deinit();

    try expectRender(&restored, "hi");
    try std.testing.expectEqual(doc.next_seq, restored.next_seq);

    const a = try doc.localInsert(2, &[_]u16{'!'});
    const b = try restored.localInsert(2, &[_]u16{'!'});
    try std.testing.expectEqual(a.id.seq, b.id.seq);
    try expectRender(&doc, "hi!");
    try expectRender(&restored, "hi!");
}

test "snapshot restore with a fresh replica starts at seq 1" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'h', 'i' });

    var snap = try doc.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    var restored = try Doc.fromSnapshot(std.testing.allocator, &snap, 2);
    defer restored.deinit();

    const ins = try restored.localInsert(0, &[_]u16{'!'});
    try std.testing.expectEqual(@as(u16, 2), ins.id.replica);
    try std.testing.expectEqual(@as(u32, 1), ins.id.seq);
    try expectRender(&restored, "!hi");
}

test "snapshot restore rejects reusing a replica id in the snapshot" {
    var doc1 = try Doc.init(std.testing.allocator, 1, 64);
    defer doc1.deinit();
    const base = try doc1.localInsert(0, &[_]u16{'a'});

    var doc2 = try Doc.init(std.testing.allocator, 2, 64);
    defer doc2.deinit();
    _ = try doc2.apply(MultiOp.init(&.{.{ .insert = base }}));
    const op2 = try doc2.localInsert(1, &[_]u16{'b'});
    _ = try doc1.apply(MultiOp.init(&.{.{ .insert = op2 }}));

    var snap = try doc1.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    try std.testing.expectError(
        error.ReplicaAlreadyUsed,
        Doc.fromSnapshot(std.testing.allocator, &snap, 2),
    );
}

test "serialized tiebreak is (rank, replica, seq)" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const ins = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    const b = doc.idAt(1) orelse return error.NoB;

    // R2 hides b with seq 3; R3 shows it with seq 2; both rank 2.
    // Replica-first order makes the show (rep 3) win, so b stays visible.
    var hide_op = VisOp{
        .id = .{ .replica = 2, .seq = 3 },
        .rank = 2,
        .targets = &[_]Target{.{ .id = b, .len = 1 }},
    };
    hide_op.deps[0] = ins.id;
    hide_op.deps_len = 1;
    var show_op = VisOp{
        .id = .{ .replica = 3, .seq = 2 },
        .rank = 2,
        .targets = &[_]Target{.{ .id = b, .len = 1 }},
    };
    show_op.deps[0] = ins.id;
    show_op.deps_len = 1;

    _ = try doc.apply(MultiOp.init(&.{.{ .hide = hide_op }}));
    _ = try doc.apply(MultiOp.init(&.{.{ .show = show_op }}));
    try expectRender(&doc, "abc");
}

test "unapply undoes inserts, hides and shows" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    const b = doc.idAt(1) orelse return error.NoB;
    var hide_buf: [8]Target = undefined;
    _ = try doc.localHide(1, 1, &hide_buf);
    try expectRender(&doc, "ac");
    _ = try doc.localShow(&[_]Target{.{ .id = b, .len = 1 }});
    try expectRender(&doc, "abc");

    try std.testing.expectEqual(@as(u32, 1), try doc.unapply(1)); // show
    try expectRender(&doc, "ac");
    try std.testing.expectEqual(@as(u32, 1), try doc.unapply(1)); // hide
    try expectRender(&doc, "abc");
    try std.testing.expectEqual(@as(u32, 1), try doc.unapply(1)); // insert
    try expectRender(&doc, "");
    try std.testing.expectEqual(@as(u32, 0), doc.totalLength());
    try std.testing.expectEqual(@as(u32, 0), try doc.unapply(5));
}

test "unapply restores the frontier and allows re-apply" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const a = try doc.localInsert(0, &[_]u16{'a'});
    try std.testing.expectEqual(@as(u32, 1), try doc.unapply(1));
    try std.testing.expectEqual(@as(u32, 0), doc.visibleLength());
    _ = try doc.apply(MultiOp.init(&.{.{ .insert = a }}));
    try expectRender(&doc, "a");
}

test "unapply restores deps for the next local op" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const a = try doc.localInsert(0, &[_]u16{'a'});
    _ = try doc.localInsert(1, &[_]u16{'b'});
    try std.testing.expectEqual(@as(u32, 1), try doc.unapply(1));

    const c = try doc.localInsert(1, &[_]u16{'c'});
    try std.testing.expectEqual(@as(u16, 1), c.id.replica);
    try std.testing.expectEqual(@as(u32, 3), c.id.seq); // the clock is not rewound
    try std.testing.expectEqual(@as(u32, 2), c.rank);
    try std.testing.expectEqual(@as(u8, 1), c.deps_len);
    try std.testing.expect(c.deps[0].eql(a.id));
    try expectRender(&doc, "ac");
}

fn expectFrontier(doc: *Doc, expected: []const EventId) !void {
    try std.testing.expectEqual(@as(u8, @intCast(expected.len)), doc.frontier_len);
    for (expected) |id| try std.testing.expect(doc.frontierContains(id.key()));
}

test "unapply keeps the frontier minimal across concurrent heads" {
    var base_doc = try Doc.init(std.testing.allocator, 1, 64);
    defer base_doc.deinit();
    const base = try base_doc.localInsert(0, &[_]u16{'a'});

    var x_doc = try Doc.init(std.testing.allocator, 10, 64);
    defer x_doc.deinit();
    _ = try x_doc.apply(MultiOp.init(&.{.{ .insert = base }}));
    const x = try x_doc.localInsert(1, &[_]u16{'x'});

    var y_doc = try Doc.init(std.testing.allocator, 20, 64);
    defer y_doc.deinit();
    _ = try y_doc.apply(MultiOp.init(&.{.{ .insert = base }}));
    const y = try y_doc.localInsert(1, &[_]u16{'y'});
    const y2 = try y_doc.localInsert(2, &[_]u16{'z'});

    var hub = try Doc.init(std.testing.allocator, 99, 64);
    defer hub.deinit();
    _ = try hub.apply(MultiOp.init(&.{.{ .insert = base }}));
    _ = try hub.apply(MultiOp.init(&.{.{ .insert = x }}));
    _ = try hub.apply(MultiOp.init(&.{.{ .insert = y }}));
    _ = try hub.apply(MultiOp.init(&.{.{ .insert = y2 }}));

    try expectFrontier(&hub, &[_]EventId{ x.id, y2.id });
    try std.testing.expectEqual(@as(u32, 1), try hub.unapply(1));
    try expectFrontier(&hub, &[_]EventId{ x.id, y.id });
    try std.testing.expectEqual(@as(u32, 1), try hub.unapply(1));
    try expectFrontier(&hub, &[_]EventId{x.id});
}

test "grows past the initial capacity" {
    var doc = try Doc.init(std.testing.allocator, 1, 16);
    defer doc.deinit();
    var i: u32 = 0;
    while (i < 100) : (i += 1) _ = try doc.localInsert(doc.visibleLength(), &[_]u16{'a'});
    try std.testing.expectEqual(@as(u32, 100), doc.visibleLength());
    try std.testing.expectEqual(@as(u32, 100), doc.totalLength());

    const last = doc.idAt(99) orelse return error.NoId;
    try std.testing.expectEqual(@as(u32, 100), last.seq);
    var targets: [8]Target = undefined;
    _ = try doc.localHide(50, 1, &targets);
    try std.testing.expectEqual(@as(u32, 99), doc.visibleLength());
    const last_after = doc.idAt(98) orelse return error.NoId;
    try std.testing.expect(last_after.seq != 0);
}

test "apply failures do not mutate the document" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const base = try doc.localInsert(0, &[_]u16{'a'});
    const before = doc.totalLength();

    var missing_dep = InsertOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 2,
        .anchor = null,
        .text = &[_]u16{'x'},
    };
    missing_dep.deps[0] = .{ .replica = 99, .seq = 1 };
    missing_dep.deps_len = 1;
    try std.testing.expectError(error.MissingDep, doc.apply(MultiOp.init(&.{.{ .insert = missing_dep }})));
    try std.testing.expectEqual(before, doc.totalLength());

    var missing_anchor = InsertOp{
        .id = .{ .replica = 2, .seq = 2 },
        .rank = 2,
        .anchor = .{ .replica = 99, .seq = 1 },
        .text = &[_]u16{'y'},
    };
    missing_anchor.deps[0] = base.id;
    missing_anchor.deps_len = 1;
    try std.testing.expectError(error.MissingAnchor, doc.apply(MultiOp.init(&.{.{ .insert = missing_anchor }})));
    try std.testing.expectEqual(before, doc.totalLength());

    var missing_target = VisOp{
        .id = .{ .replica = 2, .seq = 3 },
        .rank = 2,
        .targets = &[_]Target{.{ .id = .{ .replica = 99, .seq = 1 }, .len = 1 }},
    };
    missing_target.deps[0] = base.id;
    missing_target.deps_len = 1;
    try std.testing.expectError(error.MissingTarget, doc.apply(MultiOp.init(&.{.{ .hide = missing_target }})));
    try std.testing.expectEqual(before, doc.totalLength());

    try std.testing.expectError(error.EmptyInsert, doc.localInsert(0, &[_]u16{}));
    try std.testing.expectError(error.OutOfBounds, doc.localInsert(99, &[_]u16{'z'}));
    var hbuf: [4]Target = undefined;
    try std.testing.expectError(error.EmptyHide, doc.localHide(0, 0, &hbuf));
}

test "unapply(0) is a no-op and a restored doc has nothing to unapply" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{'a'});
    try std.testing.expectEqual(@as(u32, 0), try doc.unapply(0));
    try expectRender(&doc, "a");

    var snap = try doc.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    var restored = try Doc.fromSnapshot(std.testing.allocator, &snap, 2);
    defer restored.deinit();
    try std.testing.expectEqual(@as(u32, 0), try restored.unapply(1));
    try expectRender(&restored, "a");
}

test "frontier deps are emitted in key order" {
    var base_doc = try Doc.init(std.testing.allocator, 1, 64);
    defer base_doc.deinit();
    const base = try base_doc.localInsert(0, &[_]u16{'a'});

    var x_doc = try Doc.init(std.testing.allocator, 10, 64);
    defer x_doc.deinit();
    _ = try x_doc.apply(MultiOp.init(&.{.{ .insert = base }}));
    const x = try x_doc.localInsert(1, &[_]u16{'x'});

    var y_doc = try Doc.init(std.testing.allocator, 2, 64);
    defer y_doc.deinit();
    _ = try y_doc.apply(MultiOp.init(&.{.{ .insert = base }}));
    const y = try y_doc.localInsert(1, &[_]u16{'y'});

    var hub = try Doc.init(std.testing.allocator, 99, 64);
    defer hub.deinit();
    _ = try hub.apply(MultiOp.init(&.{.{ .insert = base }}));
    _ = try hub.apply(MultiOp.init(&.{.{ .insert = x }}));
    _ = try hub.apply(MultiOp.init(&.{.{ .insert = y }}));

    const op = try hub.localInsert(0, &[_]u16{'z'});
    try std.testing.expectEqual(@as(u8, 2), op.deps_len);
    try std.testing.expectEqual(@as(u16, 2), op.deps[0].replica);
    try std.testing.expectEqual(@as(u16, 10), op.deps[1].replica);
}

test "a partially missing hide does not make half its targets invisible" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c', 'd' });

    const targets = [_]Target{
        .{ .id = .{ .replica = 1, .seq = 1 }, .len = 2 },
        .{ .id = .{ .replica = 1, .seq = 99 }, .len = 1 },
    };
    var op = VisOp{ .id = .{ .replica = 2, .seq = 1 }, .rank = 2, .targets = &targets };
    op.deps[0] = .{ .replica = 1, .seq = 1 };
    op.deps_len = 1;

    try std.testing.expectError(error.MissingTarget, doc.apply(MultiOp.init(&.{.{ .hide = op }})));
    // The first target exists and was already validated, but nothing may flip.
    try expectRender(&doc, "abcd");
    try std.testing.expectEqual(@as(u32, 4), doc.visibleLength());
    // The op was not recorded, so a corrected retry still applies.
    var fixed = VisOp{ .id = op.id, .rank = op.rank, .targets = &[_]Target{
        .{ .id = .{ .replica = 1, .seq = 1 }, .len = 2 },
    } };
    fixed.deps_len = 0;
    _ = try doc.apply(MultiOp.init(&.{.{ .hide = fixed }}));
    try expectRender(&doc, "cd");
}

test "OOM while applying a run leaves the document unchanged" {
    // Sweep which allocation fails: the slab grow, the id-index grow, or the
    // frontier map. Before the run was reserved up front, a failure between two
    // chars of one insert left the earlier chars visible while the op was never
    // recorded, so the retry duplicated them.
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const a = fa.allocator();
        var doc = Doc.init(a, 1, 8) catch continue;
        defer doc.deinit();

        // Larger than the 64-slot minimum, so the run needs two grows.
        const text = [_]u16{'a'} ** 200;
        if (doc.localInsert(0, &text)) |_| {
            try std.testing.expectEqual(@as(u32, 200), doc.totalLength());
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(u32, 0), doc.totalLength());
            // The clock must not move either: the next op reuses the id.
            var snap = try doc.snapshotAlloc(std.testing.allocator);
            defer snap.deinit();
            try std.testing.expectEqual(@as(u32, 1), snap.next_seq);
        }
    }
}

test "insert positions index the visible text, not the slab" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c', 'd' });

    var buf: [8]Target = undefined;
    _ = try doc.localHide(1, 2, &buf); // b, c hidden
    try expectRender(&doc, "ad");

    _ = try doc.localInsert(1, &[_]u16{'X'});
    try expectRender(&doc, "aXd");
    _ = try doc.localInsert(2, &[_]u16{'Y'});
    try expectRender(&doc, "aXYd");
    _ = try doc.localInsert(0, &[_]u16{'Z'});
    try expectRender(&doc, "ZaXYd");
    _ = try doc.localInsert(5, &[_]u16{'!'});
    try expectRender(&doc, "ZaXYd!");
}

test "a local op after a merge outranks everything it saw" {
    var a = try Doc.init(std.testing.allocator, 1, 64);
    defer a.deinit();
    const first = try a.localInsert(0, &[_]u16{'a'});
    try std.testing.expectEqual(@as(u32, 1), first.rank);

    var b = try Doc.init(std.testing.allocator, 2, 64);
    defer b.deinit();
    _ = try b.apply(MultiOp.init(&.{.{ .insert = first }}));
    const second = try b.localInsert(1, &[_]u16{'b'});
    // b saw rank 1, so its own op is rank 2, not rank 1 with a tiebreak.
    try std.testing.expectEqual(@as(u32, 2), second.rank);

    _ = try a.apply(MultiOp.init(&.{.{ .insert = second }}));
    const third = try a.localInsert(0, &[_]u16{'c'});
    try std.testing.expectEqual(@as(u32, 3), third.rank);
}

test "more than MAX_DEPS concurrent heads fails loudly" {
    // The prototype ceiling is 64. Exceeding it must be an error, never a
    // silently truncated dep list (which would drop causality).
    var base = try Doc.init(std.testing.allocator, 1, 64);
    defer base.deinit();
    const root = try base.localInsert(0, &[_]u16{'r'});

    var hub = try Doc.init(std.testing.allocator, 2, 256);
    defer hub.deinit();
    _ = try hub.apply(MultiOp.init(&.{.{ .insert = root }}));

    var r: u16 = 10;
    while (r < 10 + MAX_DEPS + 1) : (r += 1) {
        var branch = try Doc.init(std.testing.allocator, r, 64);
        defer branch.deinit();
        _ = try branch.apply(MultiOp.init(&.{.{ .insert = root }}));
        const op = try branch.localInsert(1, &[_]u16{'x'});
        if (r == 10 + MAX_DEPS) {
            // The frontier is full: the 65th head cannot be recorded, so the op
            // is refused outright rather than applied with truncated causality.
            try std.testing.expectError(error.TooManyDeps, hub.apply(MultiOp.init(&.{.{ .insert = op }})));
            try std.testing.expectEqual(@as(usize, MAX_DEPS), hub.totalLength() - 1);
        } else {
            _ = try hub.apply(MultiOp.init(&.{.{ .insert = op }}));
        }
    }
    // Minting from a full frontier is fine: the op depends on all 64 heads and
    // replaces them, so the new frontier is just itself.
    const last = try hub.localInsert(hub.visibleLength(), &[_]u16{'z'});
    try std.testing.expectEqual(@as(u8, MAX_DEPS), last.deps_len);
}

test "a seq far ahead of the applied events is rejected, not allocated" {
    // The dense id index is sized by seq. Delivery is ordered per channel, so a
    // gap this large is hostile (or hopelessly stale) and must not size an
    // array of gigabytes. The document must also be untouched.
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{'a'});

    var op = InsertOp{
        .id = .{ .replica = 9, .seq = 1 << 24 },
        .rank = 2,
        .anchor = null,
        .text = &[_]u16{'x'},
    };
    op.deps[0] = .{ .replica = 1, .seq = 1 };
    op.deps_len = 1;
    try std.testing.expectError(error.SeqOutOfRange, doc.apply(MultiOp.init(&.{.{ .insert = op }})));
    try expectRender(&doc, "a");
    try std.testing.expectEqual(@as(u32, 0), doc.slotOf(9, 1 << 24));
}

test "a failed apply leaves no garbage in the dense index" {
    // `slabFor` used to `getOrPut` (which inserts the key with an undefined
    // value) and then `slabs.append`. If the append failed, the index kept a
    // garbage slab index; the retry treated it as found and indexed
    // `slabs.items[garbage]`. The slab list is filled to capacity first so the
    // new replica actually has to grow it.
    var fail_index: usize = 0;
    while (fail_index < 48) : (fail_index += 1) {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
        const a = fa.allocator();
        var doc = try Doc.init(a, 1, 64);
        defer doc.deinit();

        const base = try doc.localInsert(0, &[_]u16{'a'});
        var r: u16 = 20;
        while (r < 28) : (r += 1) {
            var op = InsertOp{
                .id = .{ .replica = r, .seq = 1 },
                .rank = 2,
                .anchor = base.id,
                .text = &[_]u16{'q'},
            };
            op.deps[0] = base.id;
            op.deps_len = 1;
            _ = try doc.apply(MultiOp.init(&.{.{ .insert = op }}));
        }
        const filled = doc.totalLength();

        fa.fail_index = fail_index;
        var op = InsertOp{
            .id = .{ .replica = 99, .seq = 1 },
            .rank = 2,
            .anchor = base.id,
            .text = &[_]u16{'x'},
        };
        op.deps[0] = base.id;
        op.deps_len = 1;

        _ = doc.apply(MultiOp.init(&.{.{ .insert = op }})) catch {
            // Retry with allocations working again: it must apply exactly once.
            fa.fail_index = std.math.maxInt(usize);
            _ = try doc.apply(MultiOp.init(&.{.{ .insert = op }}));
            try std.testing.expectEqual(filled + 1, doc.totalLength());
            try std.testing.expectEqual(filled + 1, doc.slotOf(99, 1));
            try std.testing.expect(doc.isApplied(op.id));

            var op2 = InsertOp{
                .id = .{ .replica = 99, .seq = 2 },
                .rank = 3,
                .anchor = op.id,
                .text = &[_]u16{'y'},
            };
            op2.deps[0] = op.id;
            op2.deps_len = 1;
            _ = try doc.apply(MultiOp.init(&.{.{ .insert = op2 }}));
            try std.testing.expectEqual(filled + 2, doc.totalLength());
            try std.testing.expectEqual(filled + 2, doc.slotOf(99, 2));
        };
    }
}

test "duplicate deps apply once and leave one frontier head" {
    // Malformed input can repeat a dep. Counting it twice would overstate the
    // frontier shrink; the op must still apply exactly once and leave a clean
    // frontier that the next local op depends on.
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const base = try doc.localInsert(0, &[_]u16{'a'});

    var op = InsertOp{
        .id = .{ .replica = 9, .seq = 1 },
        .rank = 2,
        .anchor = base.id,
        .text = &[_]u16{'x'},
    };
    op.deps[0] = base.id;
    op.deps[1] = base.id;
    op.deps[2] = base.id;
    op.deps_len = 3;
    _ = try doc.apply(MultiOp.init(&.{.{ .insert = op }}));

    try std.testing.expectEqual(@as(u8, 1), doc.frontier_len);
    try expectRender(&doc, "ax");
    const next = try doc.localInsert(2, &[_]u16{'y'});
    try std.testing.expectEqual(@as(u8, 1), next.deps_len);
    try std.testing.expectEqual(@as(u16, 9), next.deps[0].replica);
    try expectRender(&doc, "axy");
}

test "a snapshot whose version carries a far-ahead vis seq restores" {
    // A restored doc has an empty applied log. Sizing the seq bound from
    // `len + applied_log.len` therefore rejected legitimate visibility events
    // that ran far past the char count, even though the same stream applies live.
    // The snapshot's own highest seq is the floor any later op must exceed.
    const a = std.testing.allocator;
    var snap = Snapshot{
        .allocator = a,
        .author = 1,
        .next_seq = 4,
        .version = try a.dupe(Frontier, &[_]Frontier{.{ .replica = 9, .seq = 200_000, .rank = 50 }}),
        .replica = try a.dupe(u16, &[_]u16{ 1, 1, 1 }),
        .seq = try a.dupe(u32, &[_]u32{ 1, 2, 3 }),
        .ch = try a.dupe(u16, &[_]u16{ 'a', 'b', 'c' }),
        .rank = try a.dupe(u32, &[_]u32{ 1, 1, 1 }),
        .vis = try a.dupe(u8, &[_]u8{ 1, 1, 1 }),
    };
    defer snap.deinit();

    var restored = try Doc.fromSnapshot(a, &snap, 2);
    defer restored.deinit();
    try expectRender(&restored, "abc");
    try std.testing.expect(restored.frontierContains((EventId{ .replica = 9, .seq = 200_000 }).key()));
}

test "a batch applies all-or-nothing" {
    // One wire payload is one unit: if its third op is missing a dep, the first
    // two must not stay applied — a half-applied structural edit is the invalid
    // HTML case, since the DOM is rendered from the fold.
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const base = try doc.localInsert(0, &[_]u16{'a'});

    var first = InsertOp{
        .id = .{ .replica = 9, .seq = 1 },
        .rank = 2,
        .anchor = base.id,
        .text = &[_]u16{'x'},
    };
    first.deps[0] = base.id;
    first.deps_len = 1;

    var orphan = InsertOp{
        .id = .{ .replica = 9, .seq = 2 },
        .rank = 3,
        .anchor = first.id,
        .text = &[_]u16{'y'},
    };
    orphan.deps[0] = .{ .replica = 7, .seq = 99 };
    orphan.deps_len = 1;

    const before = doc.totalLength();
    try std.testing.expectError(error.MissingDep, doc.apply(MultiOp.init(&.{
        .{ .insert = first },
        .{ .insert = orphan },
    })));
    try std.testing.expectEqual(before, doc.totalLength());
    try std.testing.expect(!doc.isApplied(first.id));
    try expectRender(&doc, "a");

    // The same batch applies once the dep exists, and reports one event.
    try std.testing.expectEqual(@as(u32, 1), try doc.apply(MultiOp.init(&.{.{ .insert = first }})));
    try expectRender(&doc, "ax");
}

test "a batch counts only the events it applied" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const base = try doc.localInsert(0, &[_]u16{'a'});

    var op = InsertOp{
        .id = .{ .replica = 9, .seq = 1 },
        .rank = 2,
        .anchor = base.id,
        .text = &[_]u16{'x'},
    };
    op.deps[0] = base.id;
    op.deps_len = 1;

    // At-least-once delivery: the duplicate in the same batch is skipped.
    try std.testing.expectEqual(@as(u32, 1), try doc.apply(MultiOp.init(&.{
        .{ .insert = op },
        .{ .insert = op },
    })));
    try expectRender(&doc, "ax");
}

test "visible index, neighbours and ranged render" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c', 'd' });
    const a = EventId{ .replica = 1, .seq = 1 };
    const b = EventId{ .replica = 1, .seq = 2 };
    const c = EventId{ .replica = 1, .seq = 3 };
    const d = EventId{ .replica = 1, .seq = 4 };

    try std.testing.expectEqual(@as(?u32, 0), doc.visIndexOf(a));
    try std.testing.expectEqual(@as(?u32, 3), doc.visIndexOf(d));

    var buf: [4]Target = undefined;
    _ = try doc.localHide(1, 2, &buf); // b, c hidden
    try std.testing.expectEqual(@as(?u32, null), doc.visIndexOf(b));
    try std.testing.expectEqual(@as(?u32, 1), doc.visIndexOf(d));

    // Neighbours skip hidden runs.
    const next_of_a = doc.nextVisibleId(a) orelse return error.NoNext;
    try std.testing.expectEqual(d.seq, next_of_a.seq);
    const prev_of_d = doc.prevVisibleId(d) orelse return error.NoPrev;
    try std.testing.expectEqual(a.seq, prev_of_d.seq);
    try std.testing.expectEqual(@as(?EventId, null), doc.prevVisibleId(a));
    try std.testing.expectEqual(@as(?EventId, null), doc.nextVisibleId(d));

    // Ranged render is inclusive and skips hidden chars inside the range.
    const full = try doc.renderRangeAlloc(std.testing.allocator, a, d);
    defer std.testing.allocator.free(full);
    try std.testing.expectEqualSlices(u16, &[_]u16{ 'a', 'd' }, full);

    const middle = try doc.renderRangeAlloc(std.testing.allocator, b, c);
    defer std.testing.allocator.free(middle);
    try std.testing.expectEqual(@as(usize, 0), middle.len);

    // Unknown id / inverted range are errors, not empty strings.
    try std.testing.expectError(error.UnknownId, doc.renderRangeAlloc(std.testing.allocator, a, .{ .replica = 9, .seq = 1 }));
    try std.testing.expectError(error.InvalidRange, doc.renderRangeAlloc(std.testing.allocator, d, a));
}

test "op bounds name the region a payload changes" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    const a = EventId{ .replica = 1, .seq = 1 };
    const c = EventId{ .replica = 1, .seq = 3 };

    // An insert that has not landed yet, outranking everything: it lands right
    // after its anchor, so the region is the anchor and the next visible char.
    var ins = InsertOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 99,
        .anchor = a,
        .text = &[_]u16{'X'},
    };
    ins.deps[0] = a;
    ins.deps_len = 1;
    const ib = try doc.opVisBounds(&Op{ .insert = ins });
    try std.testing.expectEqual(@as(u32, 0), ib.min);
    try std.testing.expectEqual(@as(u32, 1), ib.max);

    // At the end of the document the region is the tail char.
    ins.anchor = c;
    const ib_end = try doc.opVisBounds(&Op{ .insert = ins });
    try std.testing.expectEqual(@as(u32, 2), ib_end.min);
    try std.testing.expectEqual(@as(u32, 2), ib_end.max);

    // Before applying, a hide names the char it hides; after applying, the
    // neighbours bracketing the gap (the JS re-renders that block).
    const b = EventId{ .replica = 1, .seq = 2 };
    var hide = VisOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 99,
        .targets = &[_]Target{.{ .id = b, .len = 1 }},
    };
    hide.deps[0] = a; // the insert op that created the run, not its last char
    hide.deps_len = 1;

    const before = try doc.opVisBounds(&Op{ .hide = hide });
    try std.testing.expectEqual(@as(u32, 0), before.min);
    try std.testing.expectEqual(@as(u32, 2), before.max);

    _ = try doc.apply(MultiOp.one(&Op{ .hide = hide }));
    const after = try doc.opVisBounds(&Op{ .hide = hide });
    try std.testing.expectEqual(@as(u32, 0), after.min);
    try std.testing.expectEqual(@as(u32, 1), after.max);
}

test "redelivery after a partial unapply re-applies the missing ops" {
    // `unapply(n)` is event-granular, so a payload can be left half-applied.
    // The redelivery fast path used to assume "first op applied means the unit
    // landed" and silently dropped the tail.
    var author = try Doc.init(std.testing.allocator, 1, 64);
    defer author.deinit();
    const op1 = try author.localInsert(0, &[_]u16{'a'});
    const op2 = try author.localInsert(1, &[_]u16{'x'});
    const batch = [_]Op{ .{ .insert = op1 }, .{ .insert = op2 } };

    var other = try Doc.init(std.testing.allocator, 2, 64);
    defer other.deinit();
    try std.testing.expectEqual(@as(u32, 2), try other.apply(MultiOp.init(&batch)));
    try expectRender(&other, "ax");

    try std.testing.expectEqual(@as(u32, 1), try other.unapply(1));
    try expectRender(&other, "a");

    // The same payload must put op2 back.
    try std.testing.expectEqual(@as(u32, 1), try other.apply(MultiOp.init(&batch)));
    try expectRender(&other, "ax");
}

test "op bounds reject a target length past the run" {
    // `len` is wire input: it is not validated against the run, so a crafted
    // value used to flow straight into a slot index.
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c' });

    const b = EventId{ .replica = 1, .seq = 2 };
    var hide = VisOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 99,
        .targets = &[_]Target{.{ .id = b, .len = 0xffffffff }},
    };
    hide.deps[0] = .{ .replica = 1, .seq = 1 };
    hide.deps_len = 1;
    // seq + len - 1 overflows a u32 slot index.
    try std.testing.expectError(error.InvalidOp, doc.opVisBounds(&Op{ .hide = hide }));

    // In range but past the run: the end slot does not exist.
    hide.targets = &[_]Target{.{ .id = b, .len = 5 }};
    try std.testing.expectError(error.MissingTarget, doc.opVisBounds(&Op{ .hide = hide }));
}

test "a batch leaves the doc untouched; positions stay pre-edit until commit" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c', 'd', 'e', 'f' });
    const applied_before = doc.appliedCount();
    const seq_before = doc.next_seq;

    var batch: Doc.Batch = undefined;
    doc.beginBatch(&batch);
    defer doc.abortBatch(&batch);
    var targets: [4]Target = undefined;
    const ins = try doc.insert(&batch, 1, &[_]u16{ 'X', 'Y' });
    // Old index 2 is 'c' — pre-edit coordinates, so the earlier insert does not
    // shift it the way it would if `ins` had been applied.
    const hide = try doc.hide(&batch, 2, 1, &targets);

    // Nothing has changed yet.
    try expectRender(&doc, "abcdef");
    try std.testing.expectEqual(applied_before, doc.appliedCount());
    try std.testing.expectEqual(seq_before, doc.next_seq);

    // The batch is one causal chain.
    try std.testing.expectEqual(@as(u8, 1), ins.deps_len);
    try std.testing.expectEqual(ins.id, hide.deps[0]);
    try std.testing.expectEqual(ins.rank + 1, hide.rank);
    try std.testing.expectEqual(@as(u32, 3), hide.targets[0].id.seq); // 'c'

    try std.testing.expectEqual(@as(u32, 2), try doc.commitBatch(&batch));
    try expectRender(&doc, "aXYbdef");
    try std.testing.expectEqual(seq_before + 3, doc.next_seq);
}

test "aborting a batch changes nothing; a failed mint does not advance" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b' });

    // Out-of-bounds hide errors and leaves the batch where it was.
    var batch: Doc.Batch = undefined;
    doc.beginBatch(&batch);
    defer doc.abortBatch(&batch);
    var targets: [4]Target = undefined;
    try std.testing.expectError(error.OutOfBounds, doc.hide(&batch, 1, 5, &targets));
    try std.testing.expectEqual(doc.next_seq, batch.next_seq);
    const ins = try doc.insert(&batch, 2, &[_]u16{'c'});
    try std.testing.expectEqual(doc.next_seq, ins.id.seq);

    // Abandon the batch and edit normally: the id is reused, nothing leaked.
    const after = try doc.localInsert(2, &[_]u16{'z'});
    try std.testing.expectEqual(ins.id.seq, after.id.seq);
    try expectRender(&doc, "abz");
}

test "a stale batch is refused instead of silently dropping the edit" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{'a'});

    var batch: Doc.Batch = undefined;
    doc.beginBatch(&batch);
    defer doc.abortBatch(&batch);
    // Something applies while the batch is open.
    _ = try doc.localInsert(1, &[_]u16{'b'});
    // Minting from the stale snapshot would reuse the clock.
    try std.testing.expectError(error.StaleBatch, doc.insert(&batch, 2, &[_]u16{'c'}));
    try std.testing.expectError(error.StaleBatch, doc.commitBatch(&batch));
    try expectRender(&doc, "ab");
}

test "an empty batch commits zero events" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    var batch: Doc.Batch = undefined;
    doc.beginBatch(&batch);
    try std.testing.expectEqual(@as(u32, 0), try doc.commitBatch(&batch));
    try std.testing.expectEqual(@as(u32, 0), doc.appliedCount());
}

test "snapshot restore takes max_rank from frontier heads too" {
    // A hide/show head can outrank every text node; a too-low max_rank would
    // seed the next local op with an already-used rank.
    const a = std.testing.allocator;
    var snap = Snapshot{
        .allocator = a,
        .author = 1,
        .next_seq = 4,
        .version = try a.dupe(Frontier, &[_]Frontier{.{ .replica = 9, .seq = 5, .rank = 50 }}),
        .replica = try a.dupe(u16, &[_]u16{ 1, 1, 1 }),
        .seq = try a.dupe(u32, &[_]u32{ 1, 2, 3 }),
        .ch = try a.dupe(u16, &[_]u16{ 'a', 'b', 'c' }),
        .rank = try a.dupe(u32, &[_]u32{ 1, 1, 1 }),
        .vis = try a.dupe(u8, &[_]u8{ 1, 1, 1 }),
    };
    defer snap.deinit();

    var restored = try Doc.fromSnapshot(a, &snap, 2);
    defer restored.deinit();
    try std.testing.expectEqual(@as(u32, 50), restored.max_rank);
    const next = try restored.localInsert(3, &[_]u16{'d'});
    try std.testing.expectEqual(@as(u32, 51), next.rank);
}

test "undo walks back in rank order as edits; redo re-applies; author filter" {
    var a = try Doc.init(std.testing.allocator, 1, 64);
    defer a.deinit();
    var b = try Doc.init(std.testing.allocator, 2, 64);
    defer b.deinit();

    const o1 = try a.localInsert(0, &[_]u16{ 'o', 'n', 'e' }); // r1 s1 rank1
    _ = try b.apply(MultiOp.init(&.{.{ .insert = o1 }}));
    const o2 = try a.localInsert(3, &[_]u16{ 't', 'w', 'o' }); // r1 s4 rank2
    _ = try b.apply(MultiOp.init(&.{.{ .insert = o2 }}));
    var bt: [4]Target = undefined;
    const bop = try b.localInsert(6, &[_]u16{'!'}); // r2 s1 rank1 (concurrent-ish, after)
    _ = bt[0..0];
    _ = try a.apply(MultiOp.init(&.{.{ .insert = bop }}));
    try expectRender(&a, "onetwo!");

    // Nothing to undo at an empty cursor? Top of log first.
    var s1 = (try a.undoOp(null)) orelse return error.NoUndo;
    defer a.freeStep(&s1);
    // a's own greatest op is o2 (r2's bop is skipped by author filter).
    try std.testing.expectEqual(o2.id, s1.cursor.?);
    _ = try a.apply(MultiOp.one(&s1.ops[0]));
    try expectRender(&a, "one!");
    try std.testing.expectEqual(std.meta.Tag(Op).hide, std.meta.activeTag(s1.ops[0]));

    // Next undo goes to o1.
    var s2 = (try a.undoOp(s1.cursor)) orelse return error.NoUndo2;
    defer a.freeStep(&s2);
    try std.testing.expectEqual(o1.id, s2.cursor.?);
    _ = try a.apply(MultiOp.one(&s2.ops[0]));
    try expectRender(&a, "!");

    // Bottom: nothing left below o1.
    try std.testing.expectEqual(@as(?Doc.Step, null), try a.undoOp(s2.cursor));

    // Redo from o1 re-shows its run; next cursor is the next self-op (o2).
    var r1 = (try a.redoOp(s2.cursor)) orelse return error.NoRedo;
    defer a.freeStep(&r1);
    _ = try a.apply(MultiOp.one(&r1.ops[0]));
    try expectRender(&a, "one!");
    try std.testing.expectEqual(o2.id, r1.cursor.?);

    // Redo from o2 re-shows "two".
    var r2 = (try a.redoOp(r1.cursor)) orelse return error.NoRedo2;
    defer a.freeStep(&r2);
    _ = try a.apply(MultiOp.one(&r2.ops[0]));
    try expectRender(&a, "onetwo!");

    // Unknown cursor is an error.
    try std.testing.expectError(error.UnknownId, a.undoOp(.{ .replica = 9, .seq = 9 }));
    try std.testing.expectError(error.UnknownId, a.redoOp(.{ .replica = 9, .seq = 9 }));
    // Redo with no cursor is nothing to redo.
    try std.testing.expectEqual(@as(?Doc.Step, null), try a.redoOp(null));
}

test "undo/redo of a hide and of a show; interleaved peer rank; restored doc has no undo" {
    var a = try Doc.init(std.testing.allocator, 1, 64);
    defer a.deinit();
    _ = try a.localInsert(0, &[_]u16{ 'a', 'b', 'c', 'd' });
    var buf: [4]Target = undefined;
    const hide = try a.localHide(1, 2, &buf); // hide b,c
    try expectRender(&a, "ad");

    // Undo the hide = show its targets; redo the hide again.
    var u = (try a.undoOp(null)) orelse return error.NoUndo;
    defer a.freeStep(&u);
    try std.testing.expectEqual(hide.id, u.cursor.?);
    try expectRender(&a, "ad"); // emitted, not applied
    _ = try a.applyOne(&u.ops[0]);
    try expectRender(&a, "abcd");
    try std.testing.expectEqual(std.meta.Tag(Op).show, std.meta.activeTag(u.ops[0]));
    var r = (try a.redoOp(u.cursor)) orelse return error.NoRedo;
    defer a.freeStep(&r);
    _ = try a.apply(MultiOp.one(&r.ops[0]));
    try expectRender(&a, "ad");

    // Undo of a show = hide again.
    const show = try a.localShow(&[_]Target{.{ .id = .{ .replica = 1, .seq = 2 }, .len = 2 }});
    try expectRender(&a, "abcd");
    var us = (try a.undoOp(null)) orelse return error.NoUndo2;
    defer a.freeStep(&us);
    try std.testing.expectEqual(show.id, us.cursor.?);
    _ = try a.applyOne(&us.ops[0]);
    try expectRender(&a, "ad");

    // A snapshot-restored doc has no log: undo is null, and both undo and redo
    // reject an id that is not in its log.
    var snap = try a.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    var restored = try Doc.fromSnapshot(std.testing.allocator, &snap, 9);
    defer restored.deinit();
    try std.testing.expectEqual(@as(?Doc.Step, null), try restored.undoOp(null));
    try std.testing.expectError(error.UnknownId, restored.undoOp(hide.id));
    try std.testing.expectError(error.UnknownId, restored.redoOp(hide.id));
}

test "undo skips a peer op whose rank sits between two self-ops" {
    var a = try Doc.init(std.testing.allocator, 1, 64);
    defer a.deinit();
    var b = try Doc.init(std.testing.allocator, 2, 64);
    defer b.deinit();
    const o1 = try a.localInsert(0, &[_]u16{ 'a', 'b' }); // r1 rank1
    _ = try b.apply(MultiOp.one(&Op{ .insert = o1 }));
    const bop = try b.localInsert(2, &[_]u16{'B'}); // r2 rank2
    _ = try a.apply(MultiOp.one(&Op{ .insert = bop }));
    const o2 = try a.localInsert(3, &[_]u16{'Z'}); // r1 rank3
    try expectRender(&a, "abBZ");

    var s1 = (try a.undoOp(null)) orelse return error.NoUndo;
    defer a.freeStep(&s1);
    try std.testing.expectEqual(o2.id, s1.cursor.?);
    _ = try a.apply(MultiOp.one(&s1.ops[0]));
    try expectRender(&a, "abB");
    var s2 = (try a.undoOp(s1.cursor)) orelse return error.NoUndo2;
    defer a.freeStep(&s2);
    try std.testing.expectEqual(o1.id, s2.cursor.?);
    _ = try a.apply(MultiOp.one(&s2.ops[0]));
    try expectRender(&a, "B");
}

test "redo advances past a multi-op unit (replace = hide+insert)" {
    var a = try Doc.init(std.testing.allocator, 1, 64);
    defer a.deinit();
    _ = try a.localInsert(0, &[_]u16{ 'a', 'b', 'c' });

    // A replace: hide 'b' + insert 'X' in one unit.
    var targets: [4]Target = undefined;
    var b2: Doc.Batch = undefined;
    a.beginBatch(&b2);
    const hid = try a.hide(&b2, 1, 1, &targets);
    const ins = try a.insert(&b2, 1, &[_]u16{'X'});
    try std.testing.expectEqual(@as(u32, 2), try a.commitBatch(&b2));
    try expectRender(&a, "aXc");

    // Undo the unit: both ops are compensated in one payload, applied by hand.
    var u = (try a.undoOp(null)) orelse return error.NoUndo;
    defer a.freeStep(&u);
    try std.testing.expectEqual(@as(usize, 2), u.ops.len);
    _ = try a.apply(MultiOp.init(u.ops));
    try expectRender(&a, "abc");

    // Redo the unit: re-applies both ops and advances past it. The next unit is
    // the undo's own compensation (the oscillation sync.js bounds with
    // undoDepth), never the unit just redone.
    var r = (try a.redoOp(u.cursor)) orelse return error.NoRedo;
    defer a.freeStep(&r);
    _ = try a.apply(MultiOp.init(r.ops));
    try expectRender(&a, "aXc");
    try std.testing.expect(r.cursor != null);
    try std.testing.expect(!r.cursor.?.eql(u.cursor.?));

    _ = hid;
    _ = ins;
}

test "two multi-op units undo and redo in order" {
    var a = try Doc.init(std.testing.allocator, 1, 64);
    defer a.deinit();
    _ = try a.localInsert(0, &[_]u16{ 'a', 'b', 'c', 'd' });
    var targets: [4]Target = undefined;

    // Two replaces: 'b' -> 'X', 'd' -> 'Y' (each one 2-op unit).
    var batch1: Doc.Batch = undefined;
    a.beginBatch(&batch1);
    _ = try a.hide(&batch1, 1, 1, &targets);
    _ = try a.insert(&batch1, 1, &[_]u16{'X'});
    _ = try a.commitBatch(&batch1);
    var batch2: Doc.Batch = undefined;
    a.beginBatch(&batch2);
    _ = try a.hide(&batch2, 3, 1, &targets); // 'd' is index 3 in "aXcd"
    _ = try a.insert(&batch2, 3, &[_]u16{'Y'});
    _ = try a.commitBatch(&batch2);
    try expectRender(&a, "aXcY");

    var s1 = (try a.undoOp(null)) orelse return error.NoUndo;
    defer a.freeStep(&s1);
    _ = try a.apply(MultiOp.init(s1.ops));
    try expectRender(&a, "aXcd");
    var s2 = (try a.undoOp(s1.cursor)) orelse return error.NoUndo2;
    defer a.freeStep(&s2);
    _ = try a.apply(MultiOp.init(s2.ops));
    try expectRender(&a, "abcd");

    var r1 = (try a.redoOp(s2.cursor)) orelse return error.NoRedo;
    defer a.freeStep(&r1);
    _ = try a.apply(MultiOp.init(r1.ops));
    try expectRender(&a, "aXcd");
    try std.testing.expect(r1.cursor != null);
    var r2 = (try a.redoOp(r1.cursor)) orelse return error.NoRedo2;
    defer a.freeStep(&r2);
    _ = try a.apply(MultiOp.init(r2.ops));
    try expectRender(&a, "aXcY");
}
