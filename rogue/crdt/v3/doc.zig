const std = @import("std");
const ids = @import("ids.zig");
const Treap = @import("treap.zig").Treap;

pub const EventId = ids.EventId;

/// One payload: the ops of a single user action, applied and rolled back
/// together. This is a *type*, not a slice, so a bare `[]const Op` cannot be
/// passed by mistake — one payload is one unit, the way a v2 multi-op was one
/// group. The unit is one event-graph node: all ops share one replica and one
/// rank, with dense seqs ordering the ops inside it. The unit's identity is its
/// first op (lowest seq).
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

/// One applied visibility event for a slot, newest first through `prev`
/// (1-based index into `Doc.hist_entries`; 0 = none). This is the per-char
/// history that lets a snapshot be wound back to an earlier version without
/// replaying the whole document, and lets visibility-at-address queries stay
/// independent of the current visible bit.
pub const HistEntry = struct {
    id: EventId,
    rank: u32,
    visible: u8,
    prev: u32,
};

pub const VisUndo = struct {
    slot: u32,
    vis: u8,
    prev_head: u32,
    appended: bool,
};

/// One snapshot-origin event loaded on demand (from the server/op log) so a
/// unified `unapply` can cross the snapshot boundary. We store only what
/// unapplying the event needs; the op payload itself stays in the log.
pub const HistoryKind = enum(u8) { insert = 0, hide = 1, show = 2, skip = 3 };

pub const BaseEvent = struct {
    id: EventId,
    rank: u32,
    kind: HistoryKind,
    visible: u8 = 0,
    // insert: text run length in seqs; vis: indices into base_targets.
    text_len: u32 = 0,
    target_start: u32 = 0,
    target_count: u32 = 0,
    // Frontier heads this event displaced, indices into base_removed.
    removed_start: u32 = 0,
    removed_len: u8 = 0,
};

/// Small sorted frontier used while reconstructing base event history from
/// loaded ops (same key order as Doc.frontier).
const FrontierSim = struct {
    items: [MAX_DEPS]Frontier = undefined,
    len: u8 = 0,

    fn find(self: *const FrontierSim, key: u64) ?usize {
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            if (eventKey(self.items[i].replica, self.items[i].seq) == key) return i;
        }
        return null;
    }
    fn contains(self: *const FrontierSim, key: u64) bool {
        return self.find(key) != null;
    }
    fn remove(self: *FrontierSim, key: u64) bool {
        const i = self.find(key) orelse return false;
        var j = i;
        while (j + 1 < self.len) : (j += 1) self.items[j] = self.items[j + 1];
        self.len -= 1;
        return true;
    }
    fn put(self: *FrontierSim, f: Frontier) !void {
        const key = eventKey(f.replica, f.seq);
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            const k = eventKey(self.items[i].replica, self.items[i].seq);
            if (k == key) {
                self.items[i] = f;
                return;
            }
            if (k > key) break;
        }
        if (self.len >= MAX_DEPS) return error.TooManyDeps;
        var j: usize = self.len;
        while (j > i) : (j -= 1) self.items[j] = self.items[j - 1];
        self.items[i] = f;
        self.len += 1;
    }
};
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
/// A rejected unit folded as a bookkeeping-only ghost: no content, but its
/// event id/rank stay in the fold (deps and the canonical order still see it).
pub const SkipRec = struct {
    id: EventId,
    rank: u32,
    /// Number of removed frontier heads at the tail of `Doc.removed_pool`.
    removed_len: u8 = 0,
};
pub const Applied = union(enum) { insert: InsertRec, vis: VisRec, skip: SkipRec };

/// One skipped (rejected) event the fold has seen: its identity, rank and the
/// deps it displaced (indices into `Doc.skip_deps`). Kept in application order
/// and carried by snapshots so a restored fold still answers dep/order checks
/// for the skipped events and can replay them into a history simulation.
pub const SkipEv = struct {
    id: EventId,
    rank: u32,
    deps_start: u32 = 0,
    deps_len: u8 = 0,
    /// Char count for a skipped insert run (0 for hide/show). Ops anchored to
    /// or targeting these chars are rejected transitively.
    text_len: u32 = 0,
};

fn nextPow2(n: u32) u32 {
    var p: u32 = 16;
    while (p < n) p *= 2;
    return p;
}

fn eventKey(rep: u16, seq: u32) u64 {
    return (@as(u64, rep) << 32) | @as(u64, seq);
}

pub const Frontier = struct { replica: u16, seq: u32, rank: u32 };

/// Canonical key comparison: rank, then replica, then seq.
fn keyCompare(ra: u32, rep_a: u16, sa: u32, rb: u32, rep_b: u16, sb: u32) std.math.Order {
    return ids.compare(ra, sa, rep_a, rb, sb, rep_b);
}

/// A unit is one event-graph node: all its ops come from one replica, share one
/// rank, and consume dense contiguous seqs — an insert run takes
/// `seq..seq+len-1`, a hide/show takes one seq, and the next op starts exactly
/// at the previous consumed end. Duplicate frames inside a unit are malformed;
/// at-least-once redelivery is handled at the payload/prefix level by skipping
/// already-applied ops.
fn validateUnitShape(ops: []const Op) !void {
    if (ops.len <= 1) return;
    const first = ops[0];
    const rank = first.rank();
    const rep = first.id().replica;
    var prev_end: u64 = @as(u64, first.id().seq) + switch (first) {
        .insert => |o| @as(u64, o.text.len),
        .hide, .show => 1,
    };
    var i: usize = 1;
    while (i < ops.len) : (i += 1) {
        const op = &ops[i];
        if (op.rank() != rank or op.id().replica != rep) return error.InvalidOp;
        if (@as(u64, op.id().seq) != prev_end) return error.InvalidOp;
        prev_end = @as(u64, op.id().seq) + switch (op.*) {
            .insert => |o| @as(u64, o.text.len),
            .hide, .show => 1,
        };
    }
}

/// One entry of a historical content address: a per-replica dense seq floor.
/// An event `(replica, seq)` is included at the address when
/// `seq <= max_seq(replica)`.
pub const AddressEntry = struct { replica: u16, seq: u32 };

/// A causal version vector used for read-only historical views (`addrOf` /
/// `renderAt`). It is not a restore token: it only answers "which events were
/// known when this address was taken", and the engine never applies old ops
/// through it. Entries stay sorted by replica for deterministic output.
pub const Address = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(AddressEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator) Address {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Address) void {
        self.entries.deinit(self.allocator);
        self.entries = .empty;
    }

    pub fn maxSeq(self: *const Address, replica: u16) u32 {
        for (self.entries.items) |e| {
            if (e.replica == replica) return e.seq;
        }
        return 0;
    }

    pub fn includes(self: *const Address, replica: u16, seq: u32) bool {
        return seq <= self.maxSeq(replica);
    }

    pub fn includesId(self: *const Address, id: EventId) bool {
        return self.includes(id.replica, id.seq);
    }

    pub fn advance(self: *Address, replica: u16, seq: u32) !void {
        var i: usize = 0;
        while (i < self.entries.items.len) : (i += 1) {
            const e = &self.entries.items[i];
            if (e.replica == replica) {
                if (seq > e.seq) e.seq = seq;
                return;
            }
            if (e.replica > replica) break;
        }
        try self.entries.insert(self.allocator, i, .{ .replica = replica, .seq = seq });
    }

    pub fn eql(a: *const Address, b: *const Address) bool {
        if (a.entries.items.len != b.entries.items.len) return false;
        for (a.entries.items, b.entries.items) |ea, eb| {
            if (ea.replica != eb.replica or ea.seq != eb.seq) return false;
        }
        return true;
    }
};

/// A materialized fold at a version: the ordered `(id, char, rank, vis)` nodes
/// plus the frontier and the compacted per-slot visibility history.
/// `next_seq` belongs to the authoring replica only.
///
/// History is CSR: for node `i` the entries live in
/// `hist_off[i] .. hist_off[i+1]`, oldest to newest. Each entry is a visibility
/// event (hide/show) that targeted the slot, with its `(rank, replica, seq)`
/// key. Entries are kept in application order (canonical order makes keys
/// strictly increase), so the last entry for a slot is its visible winner.
/// `hist_off.len == 0` means "no history captured" (hand-built snapshots):
/// restore then starts every slot with no history and trusts `vis[]` as the
/// baseline.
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
    hist_off: []u32 = &.{},
    hist_replica: []u16 = &.{},
    hist_seq: []u32 = &.{},
    hist_rank: []u32 = &.{},
    hist_vis: []u8 = &.{},
    // Rejected units folded as ghosts: their ids/ranks and the deps each
    // displaced (`skip_off` is a CSR into the deps arrays). They carry no
    // content; a restored fold needs them for dep/ordering checks and history.
    skip_replica: []u16 = &.{},
    skip_seq: []u32 = &.{},
    skip_rank: []u32 = &.{},
    skip_len: []u32 = &.{},
    skip_off: []u32 = &.{},
    skip_deps_replica: []u16 = &.{},
    skip_deps_seq: []u32 = &.{},

    pub fn deinit(self: *Snapshot) void {
        const a = self.allocator;
        a.free(self.version);
        a.free(self.replica);
        a.free(self.seq);
        a.free(self.ch);
        a.free(self.rank);
        a.free(self.vis);
        if (self.hist_off.len > 0) a.free(self.hist_off);
        if (self.hist_replica.len > 0) a.free(self.hist_replica);
        if (self.hist_seq.len > 0) a.free(self.hist_seq);
        if (self.hist_rank.len > 0) a.free(self.hist_rank);
        if (self.hist_vis.len > 0) a.free(self.hist_vis);
        if (self.skip_replica.len > 0) {
            a.free(self.skip_replica);
            a.free(self.skip_seq);
            a.free(self.skip_rank);
            a.free(self.skip_len);
        }
        if (self.skip_off.len > 0) a.free(self.skip_off);
        if (self.skip_deps_replica.len > 0) {
            a.free(self.skip_deps_replica);
            a.free(self.skip_deps_seq);
        }
    }

    fn skipShapeOk(self: *const Snapshot) bool {
        if (self.skip_off.len == 0) {
            // Hand-built snapshots omit the section entirely.
            return self.skip_replica.len == 0 and self.skip_seq.len == 0 and
                self.skip_rank.len == 0 and self.skip_len.len == 0 and
                self.skip_deps_replica.len == 0 and self.skip_deps_seq.len == 0;
        }
        const n = self.skip_replica.len;
        if (self.skip_seq.len != n or self.skip_rank.len != n or self.skip_len.len != n) return false;
        if (self.skip_off.len != n + 1) return false;
        if (self.skip_deps_replica.len != self.skip_deps_seq.len) return false;
        const deps = self.skip_deps_replica.len;
        if (self.skip_off[0] != 0) return false;
        var i: usize = 0;
        while (i <= n) : (i += 1) {
            if (self.skip_off[i] > deps) return false;
            if (i > 0 and self.skip_off[i] < self.skip_off[i - 1]) return false;
        }
        return self.skip_off[n] == deps;
    }

    fn historyShapeOk(self: *const Snapshot) bool {
        if (self.hist_off.len == 0) {
            return self.hist_replica.len == 0 and self.hist_seq.len == 0 and
                self.hist_rank.len == 0 and self.hist_vis.len == 0;
        }
        if (self.hist_off.len != self.rank.len + 1) return false;
        if (self.hist_off[0] != 0) return false;
        const n = self.hist_replica.len;
        if (self.hist_seq.len != n or self.hist_rank.len != n or self.hist_vis.len != n) return false;
        var i: usize = 0;
        while (i <= self.rank.len) : (i += 1) {
            if (self.hist_off[i] > n) return false;
            if (i > 0 and self.hist_off[i] < self.hist_off[i - 1]) return false;
        }
        return self.hist_off[self.rank.len] == n;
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
    /// 1 while a slot is live in the treap, 0 for a hole left by an unapply
    /// that could not move the allocation watermark back. Snapshots walk the
    /// treap and therefore drop holes.
    slot_live: []u8,
    /// Per-slot head of the visibility history chain (1-based into
    /// `hist_entries`; 0 = no visibility event has targeted the slot, so it is
    /// in its born-visible state). The slot's visible bit stays in `vis`,
    /// shared with the treap.
    hist_head: []u32,
    /// Append-only log of applied visibility events per target slot. Unapply
    /// pops the tail entries it created; snapshots compact the reachable chains.
    /// Canonical ordering makes applied keys strictly increase, so the newest
    /// (head) entry is always the current LWW winner.
    hist_entries: std.ArrayListUnmanaged(HistEntry) = .empty,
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
    /// Canonical-order guard: key (rank, replica, seq) of the last applied
    /// event. `apply` requires every new event to be strictly after it. A
    /// restored snapshot seeds this from the maximum provenance key in its
    /// fold (for a multi-char insert run that is the run's last consumed seq),
    /// while unapply restores an event's start id seq; the distinction is
    /// harmless because seq only breaks ties at equal rank and replica, where a
    /// valid boundary always advances rank. When the applied log empties,
    /// unapply falls back to `base_key_*`.
    last_key_rank: u32 = 0,
    last_key_replica: u16 = 0,
    last_key_seq: u32 = 0,
    base_key_rank: u32 = 0,
    base_key_replica: u16 = 0,
    base_key_seq: u32 = 0,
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
    /// Skipped (rejected) events in application order, with their displaced
    /// deps in `skip_deps`. Popped in reverse by `unapplySkip`; serialized in
    /// snapshots so a restored fold knows every ghost event.
    skips: std.ArrayListUnmanaged(SkipEv) = .empty,
    skip_deps: std.ArrayListUnmanaged(EventId) = .empty,
    /// Snapshot-origin events loaded on demand for cross-snapshot `unapply`.
    /// `history_loaded` starts true for a fresh/empty doc; a restored non-empty
    /// snapshot starts false and needs `loadHistory(ops)` (fetched from the
    /// server/op log) before `unapply` may cross the snapshot boundary.
    history_loaded: bool = true,
    base_events: std.ArrayListUnmanaged(BaseEvent) = .empty,
    base_targets: std.ArrayListUnmanaged(Target) = .empty,
    base_removed: std.ArrayListUnmanaged(EventId) = .empty,
    base_frontier: [MAX_DEPS]Frontier = undefined,
    base_frontier_len: u8 = 0,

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
        const slot_live = try allocator.alloc(u8, c);
        errdefer allocator.free(slot_live);
        const hist_head = try allocator.alloc(u32, c);
        errdefer allocator.free(hist_head);
        @memset(replica_of, 0);
        @memset(seq_of, 0);
        @memset(rank_of, 0);
        @memset(ch, 0);
        @memset(vis, 0);
        @memset(slot_live, 0);
        @memset(hist_head, 0);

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
            .slot_live = slot_live,
            .hist_head = hist_head,
            .treap = treap,
            .applied_log = .empty,
            .removed_pool = .empty,
            .skips = .empty,
            .skip_deps = .empty,
        };
    }

    pub fn deinit(self: *Doc) void {
        const a = self.allocator;
        a.free(self.replica_of);
        a.free(self.seq_of);
        a.free(self.rank_of);
        a.free(self.ch);
        a.free(self.vis);
        a.free(self.slot_live);
        a.free(self.hist_head);
        self.hist_entries.deinit(a);
        self.base_events.deinit(a);
        self.base_targets.deinit(a);
        self.base_removed.deinit(a);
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
                .skip => {},
            }
        }
        self.applied_log.deinit(a);
        self.unit_ends.deinit(a);
        self.removed_pool.deinit(a);
        self.skips.deinit(a);
        self.skip_deps.deinit(a);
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
        const slot_live = try growSlab(u8, a, self.slot_live, n);
        errdefer a.free(slot_live);
        const hist_head = try growSlab(u32, a, self.hist_head, n);
        errdefer a.free(hist_head);
        try self.treap.grow(new_cap);

        a.free(self.replica_of);
        a.free(self.seq_of);
        a.free(self.rank_of);
        a.free(self.ch);
        a.free(self.vis);
        a.free(self.slot_live);
        a.free(self.hist_head);
        self.replica_of = replica_of;
        self.seq_of = seq_of;
        self.rank_of = rank_of;
        self.ch = ch;
        self.vis = vis;
        self.slot_live = slot_live;
        self.hist_head = hist_head;
        self.treap.setVis(self.vis);
        self.cap = new_cap;
    }

    /// Number of applied events currently known (post-restore log + loaded
    /// snapshot history). A restored non-empty snapshot has unknown snapshot
    /// events until `loadHistory` is called.
    pub fn appliedCount(self: *const Doc) u32 {
        return @intCast(self.applied_log.items.len + self.base_events.items.len);
    }

    /// True while a restored non-empty snapshot still needs its origin ops
    /// loaded before `unapply` can cross the snapshot boundary.
    pub fn historyPending(self: *const Doc) bool {
        return !self.history_loaded;
    }

    fn detachSlot(self: *Doc, slot: u32) !void {
        if (slot == 0 or slot >= self.cap or self.slot_live[slot] == 0) return error.InvalidUnapply;
        const idx = self.treap.indexOf(slot);
        self.treap.removeRange(idx, 1);
        self.slot_live[slot] = 0;
        self.hist_head[slot] = 0;
    }

    fn trimDeadTail(self: *Doc) void {
        while (self.len > 0 and self.slot_live[self.len] == 0) self.len -= 1;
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
        self.slot_live[slot] = 1;
        self.hist_head[slot] = 0;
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
        /// Rank of this unit (one event-graph node): every op minted in the
        /// batch shares it; ordering inside the unit is by dense seq. A next
        /// local unit gets `self.max_rank + 1`.
        rank: u32,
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
        batch.rank = self.max_rank + 1;
        batch.base_next_seq = self.next_seq;
        batch.base_max_rank = self.max_rank;
        for (self.frontier[0..self.frontier_len], 0..) |f, i| {
            batch.frontier[i] = .{ .replica = f.replica, .seq = f.seq };
        }
        batch.frontier_len = self.frontier_len;
        batch.extra = .empty;
        batch.count = 0;
    }

    /// All ops in a batch share one rank (one event-graph node); the dense seq
    /// and internal dep chain keep them ordered and collapse the frontier to one
    /// head rather than k concurrent siblings.
    fn batchAdvance(batch: *Batch, id: EventId, seq_add: u32) void {
        batch.next_seq += seq_add;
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
            .rank = batch.rank,
            .anchor = if (anchor_slot != 0) self.idOf(anchor_slot) else null,
            .text = text,
        };
        @memcpy(op.deps[0..batch.frontier_len], batch.frontier[0..batch.frontier_len]);
        op.deps_len = batch.frontier_len;
        try self.batchAdd(batch, .{ .insert = op });
        batchAdvance(batch, op.id, @intCast(text.len));
        return op;
    }

    fn pushVis(self: *Doc, batch: *Batch, kind: enum { hide, show }, targets: []const Target) !VisOp {
        try self.batchEnsureFresh(batch);
        var op = VisOp{
            .id = .{ .replica = self.replica, .seq = batch.next_seq },
            .rank = batch.rank,
            .targets = targets,
        };
        @memcpy(op.deps[0..batch.frontier_len], batch.frontier[0..batch.frontier_len]);
        op.deps_len = batch.frontier_len;
        const tagged: Op = switch (kind) {
            .hide => .{ .hide = op },
            .show => .{ .show = op },
        };
        try self.batchAdd(batch, tagged);
        batchAdvance(batch, op.id, 1);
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

    fn pushInsertLike(self: *Doc, batch: *Batch, old: InsertOp) !InsertOp {
        try self.batchEnsureFresh(batch);
        if (old.text.len == 0) return error.EmptyInsert;
        var op = InsertOp{
            .id = .{ .replica = self.replica, .seq = batch.next_seq },
            .rank = batch.rank,
            .anchor = old.anchor,
            .text = old.text,
        };
        @memcpy(op.deps[0..batch.frontier_len], batch.frontier[0..batch.frontier_len]);
        op.deps_len = batch.frontier_len;
        try self.batchAdd(batch, .{ .insert = op });
        batchAdvance(batch, op.id, @intCast(old.text.len));
        return op;
    }

    fn pushVisLike(self: *Doc, batch: *Batch, kind: enum { hide, show }, old: VisOp) !VisOp {
        try self.batchEnsureFresh(batch);
        if (old.targets.len == 0) return error.InvalidOp;
        for (old.targets) |t| if (t.len == 0) return error.InvalidOp;
        var op = VisOp{
            .id = .{ .replica = self.replica, .seq = batch.next_seq },
            .rank = batch.rank,
            .targets = old.targets,
        };
        @memcpy(op.deps[0..batch.frontier_len], batch.frontier[0..batch.frontier_len]);
        op.deps_len = batch.frontier_len;
        const tagged: Op = switch (kind) {
            .hide => .{ .hide = op },
            .show => .{ .show = op },
        };
        try self.batchAdd(batch, tagged);
        batchAdvance(batch, op.id, 1);
        return op;
    }

    /// Re-emit `old` on this document with the same event id and content but
    /// fresh deps/rank from the current frontier, then apply it as one unit.
    /// This is the rebase-replay primitive: restore a head snapshot for the
    /// old author replica (`fromSnapshotForReplay` with the confirmed floor),
    /// then replay the unacked ops in their original order. Requires the id's
    /// replica to be this doc's replica and seq to equal `next_seq`, so ids stay
    /// dense. `MissingAnchor`/`MissingTarget` come back to the preview layer;
    /// nothing is applied on error so a conflicted preview never half-applies.
    /// The returned op borrows `old`'s text/targets slices; keep `old` alive
    /// while the returned op is used.
    pub fn replayPreservingId(self: *Doc, old: *const Op) !Op {
        const old_id = old.id();
        if (old_id.replica != self.replica) return error.WrongReplica;
        if (old_id.seq != self.next_seq) return error.InvalidReplayId;
        var batch: Batch = undefined;
        self.beginBatch(&batch);
        defer self.abortBatch(&batch);
        const new_op: Op = switch (old.*) {
            .insert => |o| .{ .insert = try self.pushInsertLike(&batch, o) },
            .hide => |o| .{ .hide = try self.pushVisLike(&batch, .hide, o) },
            .show => |o| .{ .show = try self.pushVisLike(&batch, .show, o) },
        };
        _ = try self.applyUnit(&new_op);
        self.next_seq = batch.next_seq;
        return new_op;
    }

    /// Re-emit a whole original unit with the same ids/content, fresh deps and
    /// one shared fresh rank, then apply it as one unit. This is the rebase
    /// path for multi-op payloads: ids stay dense from the confirmed floor and
    /// the unit keeps its grouping/rank sharing. Returns an owned op slice
    /// (caller frees with `allocator.free`); the ops borrow the text/target
    /// slices from `old_ops`, so keep `old_ops` alive while they are used;
    /// errors leave the doc and next_seq untouched.
    pub fn replayUnitPreservingIds(
        self: *Doc,
        allocator: std.mem.Allocator,
        old_ops: []const Op,
    ) ![]Op {
        if (old_ops.len == 0) return error.InvalidOp;
        const old_rank = old_ops[0].rank();
        for (old_ops) |*old| {
            if (old.id().replica != self.replica) return error.WrongReplica;
            if (old.rank() != old_rank) return error.InvalidOp;
        }
        var batch: Batch = undefined;
        self.beginBatch(&batch);
        defer self.abortBatch(&batch);
        const out = try allocator.alloc(Op, old_ops.len);
        errdefer allocator.free(out);
        for (old_ops, 0..) |*old, i| {
            if (old.id().seq != batch.next_seq) return error.InvalidReplayId;
            out[i] = switch (old.*) {
                .insert => |o| .{ .insert = try self.pushInsertLike(&batch, o) },
                .hide => |o| .{ .hide = try self.pushVisLike(&batch, .hide, o) },
                .show => |o| .{ .show = try self.pushVisLike(&batch, .show, o) },
            };
        }
        try validateUnitShape(out);
        const applied = try self.apply(MultiOp.init(out));
        std.debug.assert(applied == out.len);
        self.next_seq = batch.next_seq;
        return out;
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

    /// Apply a batch of ops in canonical `(rank, replica, seq)` order. The core
    /// never sorts: a new event whose key is not strictly after the last applied
    /// event returns `error.OutOfOrder`; the driver unwinds the suffix with
    /// `unapply` and replays in order (validating in between). Returns how many
    /// events the batch applied — at-least-once delivery means an already-applied
    /// op in the batch is skipped, not counted — and on any error the document is
    /// restored exactly, so a payload is all-or-nothing.
    pub fn apply(self: *Doc, multi: MultiOp) !u32 {
        try validateUnitShape(multi.ops);
        try self.unit_ends.ensureUnusedCapacity(self.allocator, 1);
        // A payload lands atomically, so both ends applied means the whole unit
        // did. The tail check is required, not paranoid: `unapply(n)` is
        // event-granular, so a caller can leave a payload half-applied, and
        // redelivery passes the whole MultiOp again (its applied prefix is
        // skipped, only the missing suffix re-applied).
        if (self.isApplied(multi.id()) and self.isApplied(multi.ops[multi.ops.len - 1].id())) return 0;
        var applied: u32 = 0;
        var next_seq = self.next_seq;
        for (multi.ops) |*op| {
            const did = self.applyOne(op) catch |err| blk: {
                if (err == error.SkippedDependency) {
                    // This op anchors to or targets content a rejected unit
                    // would have added: fold it as a ghost too, so the
                    // rejection is closed under dependency and the fold stays
                    // in canonical order.
                    break :blk self.skipOne(op) catch |skip_err| {
                        const rolled = self.unapply(applied) catch 0;
                        std.debug.assert(rolled == applied);
                        return skip_err;
                    };
                }
                const rolled = self.unapply(applied) catch 0;
                std.debug.assert(rolled == applied);
                return err;
            };
            if (!did) continue;
            applied += 1;
            // Replaying our own replica's prior ops (reload, cache, another
            // tab) must advance the authoring clock past them. Otherwise the
            // next local edit reuses an applied (replica, seq) and is silently
            // dropped as redelivery.
            if (op.id().replica == self.replica) {
                const last: u64 = switch (op.*) {
                    .insert => |o| @as(u64, op.id().seq) + o.text.len - 1,
                    else => op.id().seq,
                };
                next_seq = @max(next_seq, @as(u32, @intCast(last + 1)));
            }
        }
        self.next_seq = next_seq;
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
        const op_id = op.id();
        const op_rank = op.rank();
        if (self.last_key_rank != 0) {
            const ord = keyCompare(
                op_rank,
                op_id.replica,
                op_id.seq,
                self.last_key_rank,
                self.last_key_replica,
                self.last_key_seq,
            );
            if (ord != .gt) return error.OutOfOrder;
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
        const op_last_seq: u64 = switch (op.*) {
            .insert => |o| @as(u64, op_id.seq) + o.text.len - 1,
            .hide, .show => op_id.seq,
        };
        if (op_last_seq > std.math.maxInt(u32)) return error.OutOfRange;
        // Our own authoring clock must stay representable as the seq *after*
        // the op, since apply() advances next_seq past replayed own events.
        if (op_id.replica == self.replica and op_last_seq >= std.math.maxInt(u32)) return error.OutOfRange;
        const op_slab = try self.ensureSeq(op_id.replica, @intCast(op_last_seq));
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
            .rank = op_rank,
        });
        self.last_key_rank = op_rank;
        self.last_key_replica = op_id.replica;
        self.last_key_seq = op_id.seq;
        return true;
    }

    /// Fold a unit the validator rejected as a bookkeeping-only ghost: every
    /// op is recorded as applied (its event id/rank enter the dense index and
    /// the event graph) but no text, visibility or history is written, so the
    /// document value is unchanged. The unit's deps must already be applied and
    /// the unit must be in canonical order, exactly as `apply` requires: later
    /// events may depend on a skipped one, and a later event from the same
    /// replica must still see it as the previous seq.
    ///
    /// At-least-once delivery: a unit whose ops are already applied (or already
    /// skipped) is a no-op returning 0. On any error nothing is skipped.
    pub fn skipUnit(self: *Doc, multi: MultiOp) !u32 {
        try validateUnitShape(multi.ops);
        try self.unit_ends.ensureUnusedCapacity(self.allocator, 1);
        if (self.isApplied(multi.id()) and self.isApplied(multi.ops[multi.ops.len - 1].id())) return 0;
        var skipped: u32 = 0;
        var next_seq = self.next_seq;
        for (multi.ops) |*op| {
            const did = self.skipOne(op) catch |err| {
                const rolled = self.unapply(skipped) catch 0;
                std.debug.assert(rolled == skipped);
                return err;
            };
            if (!did) continue;
            skipped += 1;
            if (op.id().replica == self.replica) {
                const last: u64 = switch (op.*) {
                    .insert => |o| @as(u64, op.id().seq) + o.text.len - 1,
                    else => op.id().seq,
                };
                next_seq = @max(next_seq, @as(u32, @intCast(last + 1)));
            }
        }
        self.next_seq = next_seq;
        if (skipped > 0) self.unit_ends.appendAssumeCapacity(@intCast(self.applied_log.items.len));
        return skipped;
    }

    /// Is (replica, seq) a character of a skipped insert run? Ops anchored to
    /// or targeting such a char are rejected transitively: the content they
    /// reference does not exist in this fold.
    fn isSkippedChar(self: *Doc, replica: u16, seq: u32) bool {
        // Fast path through the dense per-replica seq index ("the set"): a
        // skipped insert run marks its rank at every char seq and has no text
        // slot, so an ordinary missing anchor (never applied) is O(1) out.
        if (self.appliedRank(.{ .replica = replica, .seq = seq }) == null) return false;
        if (self.slotOf(replica, seq) != 0) return false;
        // Confirm it is inside a skipped insert run (a ghost hide/show also has
        // a rank but no slots, and is not a character). Reached only when a
        // reference is missing, so the scan is off the hot path.
        var i: usize = self.skips.items.len;
        while (i > 0) {
            i -= 1;
            const ev = self.skips.items[i];
            if (ev.text_len == 0 or ev.id.replica != replica) continue;
            if (seq >= ev.id.seq and @as(u64, seq) < @as(u64, ev.id.seq) + ev.text_len) return true;
        }
        return false;
    }

    fn skipOne(self: *Doc, op: *const Op) !bool {
        if (self.isApplied(op.id())) return false;
        for (op.deps()) |dep| {
            if (!self.isApplied(dep)) return error.MissingDep;
        }
        const op_id = op.id();
        const op_rank = op.rank();
        if (self.last_key_rank != 0) {
            const ord = keyCompare(
                op_rank,
                op_id.replica,
                op_id.seq,
                self.last_key_rank,
                self.last_key_replica,
                self.last_key_seq,
            );
            if (ord != .gt) return error.OutOfOrder;
        }
        const deps = op.deps();
        var removed_buf: [MAX_DEPS]EventId = undefined;
        var removed_len: u8 = 0;
        for (deps) |dep| {
            if (!self.frontierContains(dep.key())) continue;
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
        if (@as(usize, self.frontier_len) - removed_len + 1 > MAX_DEPS) return error.TooManyDeps;
        const op_last_seq: u64 = switch (op.*) {
            .insert => |o| @as(u64, op_id.seq) + o.text.len - 1,
            .hide, .show => op_id.seq,
        };
        if (op_last_seq > std.math.maxInt(u32)) return error.OutOfRange;
        if (op_id.replica == self.replica and op_last_seq >= std.math.maxInt(u32)) return error.OutOfRange;
        // Reserve everything before mutating: an allocation failure must not
        // leave a half-skipped event.
        try self.removed_pool.ensureUnusedCapacity(self.allocator, removed_len);
        try self.applied_log.ensureUnusedCapacity(self.allocator, 1);
        try self.skips.ensureUnusedCapacity(self.allocator, 1);
        try self.skip_deps.ensureUnusedCapacity(self.allocator, deps.len);
        const op_slab = try self.ensureSeq(op_id.replica, @intCast(op_last_seq));
        self.skip_deps.appendSliceAssumeCapacity(deps);
        self.skips.appendAssumeCapacity(.{
            .id = op_id,
            .rank = op_rank,
            .deps_start = @intCast(self.skip_deps.items.len - deps.len),
            .deps_len = @intCast(deps.len),
            .text_len = switch (op.*) {
                .insert => |o| @intCast(o.text.len),
                .hide, .show => 0,
            },
        });
        self.removed_pool.appendSliceAssumeCapacity(removed_buf[0..removed_len]);
        self.applied_log.appendAssumeCapacity(.{ .skip = .{
            .id = op_id,
            .rank = op_rank,
            .removed_len = removed_len,
        } });
        // Mark every consumed seq of an insert run as applied (a normal apply
        // records the head; the whole run is marked here so the dense index
        // answers isSkippedChar for any anchor inside the run in O(1)).
        switch (op.*) {
            .insert => |o| {
                var ci: u32 = 0;
                while (ci < o.text.len) : (ci += 1) {
                    self.recordRank(op_slab, op_id.seq + ci, op_rank);
                }
            },
            .hide, .show => self.recordRank(op_slab, op_id.seq, op_rank),
        }
        self.max_rank = @max(self.max_rank, op_rank);
        for (removed_buf[0..removed_len]) |dep| _ = self.frontierRemove(dep.key());
        try self.frontierPut(.{
            .replica = op_id.replica,
            .seq = op_id.seq,
            .rank = op_rank,
        });
        self.last_key_rank = op_rank;
        self.last_key_replica = op_id.replica;
        self.last_key_seq = op_id.seq;
        return true;
    }

    fn findSkip(self: *const Doc, id: EventId) ?SkipEv {
        var i: usize = self.skips.items.len;
        while (i > 0) {
            i -= 1;
            if (self.skips.items[i].id.eql(id)) return self.skips.items[i];
        }
        return null;
    }

    fn isSkippedEvent(self: *const Doc, id: EventId) bool {
        return self.findSkip(id) != null;
    }

    /// Undo one skipped event: forget its dense rank entry and restore the
    /// frontier heads it displaced. Its skip record is the newest on the stack
    /// (skips pop in reverse application order).
    fn unapplySkip(self: *Doc, rec: SkipRec) !void {
        if (rec.removed_len > self.removed_pool.items.len) return error.InvalidUnapply;
        if (self.frontier_len == 0) return error.InvalidUnapply;
        if (@as(usize, self.frontier_len) - 1 + rec.removed_len > MAX_DEPS) return error.InvalidUnapply;
        if (self.skips.items.len == 0) return error.InvalidUnapply;
        const top = self.skips.items[self.skips.items.len - 1];
        if (!top.id.eql(rec.id)) return error.InvalidUnapply;
        _ = self.skips.pop();
        self.skip_deps.items.len = top.deps_start;
        const run: u32 = if (top.text_len == 0) 1 else top.text_len;
        var fi: u32 = 0;
        while (fi < run) : (fi += 1) {
            self.forget(.{ .replica = rec.id.replica, .seq = rec.id.seq + fi });
        }
        const start = self.removed_pool.items.len - rec.removed_len;
        try self.restoreFrontier(self.removed_pool.items[start..], rec.id);
        self.removed_pool.items.len = start;
        self.max_rank = self.frontierRank() - 1;
    }

    /// The slot this insert will follow. Pure — no mutation — so a caller can
    /// predict the landing spot before applying (the JS layer's op bounds).
    fn insertPred(self: *Doc, op: InsertOp) !u32 {
        const anchor_slot = if (op.anchor) |a| self.slotOf(a.replica, a.seq) else 0;
        if (op.anchor) |a| {
            if (anchor_slot == 0) {
                if (self.isSkippedChar(a.replica, a.seq)) return error.SkippedDependency;
                return error.MissingAnchor;
            }
        }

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

    fn applyVisRecorded(self: *Doc, op: VisOp, visible: u8, removed: []const EventId) !void {
        var total: usize = 0;
        for (op.targets) |t| total += t.len;
        const undo = try self.allocator.alloc(VisUndo, total);
        errdefer self.allocator.free(undo);
        // Resolve every target slot before mutating (all-or-nothing).
        var u: usize = 0;
        for (op.targets) |t| {
            var i: u32 = 0;
            while (i < t.len) : (i += 1) {
                const slot = self.slotOf(t.id.replica, t.id.seq + i);
                if (slot == 0) {
                    if (self.isSkippedChar(t.id.replica, t.id.seq + i)) return error.SkippedDependency;
                    return error.MissingTarget;
                }
                undo[u] = .{ .slot = slot, .vis = 0, .prev_head = 0, .appended = false };
                u += 1;
            }
        }
        // Reserve history entries before any mutation: an OOM on a later target
        // must not leave an earlier target visible/history mutated.
        try self.hist_entries.ensureUnusedCapacity(self.allocator, total);
        // Canonical ordering makes every applied event key strictly after the
        // previous one, so this visibility event always wins LWW for its targets;
        // the newest history entry (head) is the winner.
        for (undo) |*item| {
            const slot = item.slot;
            const old_head = self.hist_head[slot];
            item.vis = self.vis[slot];
            item.prev_head = old_head;
            // A duplicate target occurrence of the same event on one slot is one
            // history entry, not two.
            if (old_head != 0 and self.hist_entries.items[old_head - 1].id.eql(op.id)) {
                item.appended = false;
                continue;
            }
            const handle: u32 = @intCast(self.hist_entries.items.len + 1);
            self.hist_entries.appendAssumeCapacity(.{
                .id = op.id,
                .rank = op.rank,
                .visible = visible,
                .prev = old_head,
            });
            self.hist_head[slot] = handle;
            item.appended = true;
            if (self.vis[slot] != visible) {
                self.vis[slot] = visible;
                self.treap.updateVis(slot);
            }
        }
        self.removed_pool.appendSliceAssumeCapacity(removed);
        self.applied_log.appendAssumeCapacity(.{ .vis = .{
            .id = op.id,
            .undo = undo,
            .visible = visible,
            .removed_len = @intCast(removed.len),
        } });
    }

    fn restoreLastKey(self: *Doc) void {
        if (self.applied_log.items.len > 0) {
            const rec = self.applied_log.items[self.applied_log.items.len - 1];
            const id = recordId(rec);
            self.last_key_rank = self.appliedRank(id) orelse 0;
            self.last_key_replica = id.replica;
            self.last_key_seq = id.seq;
            return;
        }
        if (self.history_loaded) {
            if (self.base_events.items.len > 0) {
                const ev = self.base_events.items[self.base_events.items.len - 1];
                self.last_key_rank = ev.rank;
                self.last_key_replica = ev.id.replica;
                self.last_key_seq = ev.id.seq;
            } else {
                self.last_key_rank = 0;
                self.last_key_replica = 0;
                self.last_key_seq = 0;
            }
            return;
        }
        self.last_key_rank = self.base_key_rank;
        self.last_key_replica = self.base_key_replica;
        self.last_key_seq = self.base_key_seq;
    }

    /// Load the snapshot's origin events from the op log so `unapply` can cross
    /// the snapshot boundary. `ops` may include events the snapshot omitted
    /// (concurrent ops the driver had not applied); membership is decided by
    /// the snapshot's own provenance (`isApplied`). The events that do belong
    /// are validated against the snapshot and sorted into canonical application
    /// order. Call right after restore, before applying new ops.
    pub fn loadHistory(self: *Doc, ops: []const Op) !void {
        if (self.history_loaded) return error.HistoryAlreadyLoaded;
        if (self.applied_log.items.len != 0) return error.InvalidHistory;
        const aa = self.allocator;

        const Member = struct {
            id: EventId,
            rank: u32,
            /// null = a skipped (rejected) event: it has no content to unapply,
            /// only its event-graph effect.
            op: ?*const Op,
            deps: []const EventId,
        };
        var members = std.ArrayListUnmanaged(Member).empty;
        defer members.deinit(aa);
        for (ops) |*op| {
            // A skipped event's history entry is the skip record, never the op
            // payload (whose content was rejected).
            if (self.isSkippedEvent(op.id())) continue;
            if (self.isApplied(op.id())) try members.append(aa, .{
                .id = op.id(),
                .rank = op.rank(),
                .op = op,
                .deps = op.deps(),
            });
        }
        for (self.skips.items) |ev| {
            try members.append(aa, .{
                .id = ev.id,
                .rank = ev.rank,
                .op = null,
                .deps = self.skip_deps.items[ev.deps_start..][0..ev.deps_len],
            });
        }
        std.sort.pdq(Member, members.items, {}, struct {
            fn lt(_: void, a: Member, b: Member) bool {
                return keyCompare(
                    a.rank,
                    a.id.replica,
                    a.id.seq,
                    b.rank,
                    b.id.replica,
                    b.id.seq,
                ) == .lt;
            }
        }.lt);

        self.base_events.clearRetainingCapacity();
        self.base_targets.clearRetainingCapacity();
        self.base_removed.clearRetainingCapacity();
        errdefer {
            self.base_events.clearRetainingCapacity();
            self.base_targets.clearRetainingCapacity();
            self.base_removed.clearRetainingCapacity();
            self.history_loaded = false;
        }

        const claimed = try aa.alloc(u8, self.cap);
        defer aa.free(claimed);
        @memset(claimed, 0);

        var seen = std.AutoHashMapUnmanaged(u64, void).empty;
        defer seen.deinit(aa);
        try seen.ensureTotalCapacity(aa, @intCast(members.items.len));

        var sim = FrontierSim{};
        for (members.items) |m| {
            const id = m.id;
            const rank = m.rank;
            const key = id.key();
            if (seen.contains(key)) return error.InvalidHistory;
            for (m.deps) |dep| {
                if (!seen.contains(dep.key())) return error.InvalidHistory;
            }
            const removed_start = self.base_removed.items.len;
            for (m.deps) |dep| {
                if (sim.remove(dep.key())) try self.base_removed.append(aa, dep);
            }
            const removed_len: u8 = @intCast(self.base_removed.items.len - removed_start);
            if (self.appliedRank(id) != rank) return error.InvalidHistory;
            const op = m.op orelse {
                // Skipped event: no content, but it was part of the fold's
                // event graph and frontier, so record its transition.
                try self.base_events.append(aa, .{
                    .id = id,
                    .rank = rank,
                    .kind = .skip,
                    .target_start = @intCast(self.base_targets.items.len),
                    .removed_start = @intCast(removed_start),
                    .removed_len = removed_len,
                });
                try sim.put(.{ .replica = id.replica, .seq = id.seq, .rank = rank });
                seen.putAssumeCapacity(key, {});
                continue;
            };
            switch (op.*) {
                .insert => |o| {
                    if (o.text.len == 0) return error.InvalidHistory;
                    if (@as(u64, id.seq) + o.text.len - 1 > std.math.maxInt(u32)) {
                        return error.InvalidHistory;
                    }
                    for (o.text, 0..) |c, i| {
                        const seq = id.seq + @as(u32, @intCast(i));
                        const slot = self.slotOf(id.replica, seq);
                        if (slot == 0 or slot >= self.cap or self.slot_live[slot] == 0) {
                            return error.InvalidHistory;
                        }
                        if (self.replica_of[slot] != id.replica or self.seq_of[slot] != seq) {
                            return error.InvalidHistory;
                        }
                        if (self.rank_of[slot] != rank or self.ch[slot] != c) {
                            return error.InvalidHistory;
                        }
                        if (claimed[slot] != 0) return error.InvalidHistory;
                        claimed[slot] = 1;
                    }
                    try self.base_events.append(aa, .{
                        .id = id,
                        .rank = rank,
                        .kind = .insert,
                        .text_len = @intCast(o.text.len),
                        .target_start = @intCast(self.base_targets.items.len),
                        .removed_start = @intCast(removed_start),
                        .removed_len = removed_len,
                    });
                },
                .hide, .show => |o| {
                    const visible: u8 = if (op.* == .show) 1 else 0;
                    if (o.targets.len == 0) return error.InvalidHistory;
                    const target_start = self.base_targets.items.len;
                    for (o.targets) |t| {
                        if (t.len == 0) return error.InvalidHistory;
                        const end_seq = @as(u64, t.id.seq) + t.len - 1;
                        if (end_seq > std.math.maxInt(u32)) return error.InvalidHistory;
                        var i: u32 = 0;
                        while (i < t.len) : (i += 1) {
                            const slot = self.slotOf(t.id.replica, t.id.seq + i);
                            if (slot == 0 or slot >= self.cap or self.slot_live[slot] == 0) {
                                return error.InvalidHistory;
                            }
                            var found = false;
                            var h = self.hist_head[slot];
                            while (h != 0) {
                                const e = self.hist_entries.items[h - 1];
                                if (e.id.eql(id)) {
                                    found = true;
                                    break;
                                }
                                h = e.prev;
                            }
                            if (!found) return error.InvalidHistory;
                        }
                        try self.base_targets.append(aa, t);
                    }
                    const target_count: u32 = @intCast(self.base_targets.items.len - target_start);
                    try self.base_events.append(aa, .{
                        .id = id,
                        .rank = rank,
                        .kind = if (visible == 0) .hide else .show,
                        .visible = visible,
                        .target_start = @intCast(target_start),
                        .target_count = target_count,
                        .removed_start = @intCast(removed_start),
                        .removed_len = removed_len,
                    });
                },
            }
            try sim.put(.{ .replica = id.replica, .seq = id.seq, .rank = rank });
            seen.putAssumeCapacity(key, {});
        }

        // Every live snapshot node must be claimed by exactly one insert event.
        var s = self.treap.first();
        while (s != 0) : (s = self.treap.next(s)) {
            if (s >= self.cap or claimed[s] == 0) return error.InvalidHistory;
        }
        // Every history entry and frontier head must belong to a loaded event.
        for (self.hist_entries.items) |e| {
            if (!seen.contains(e.id.key())) return error.InvalidHistory;
        }
        for (self.base_frontier[0..self.base_frontier_len]) |f| {
            if (!seen.contains(eventKey(f.replica, f.seq))) return error.InvalidHistory;
        }
        // The simulated frontier must equal the snapshot version exactly.
        if (sim.len != self.base_frontier_len) return error.InvalidHistory;
        for (sim.items[0..sim.len], self.base_frontier[0..self.base_frontier_len]) |a, b| {
            if (a.replica != b.replica or a.seq != b.seq or a.rank != b.rank) {
                return error.InvalidHistory;
            }
        }
        if (self.base_events.items.len > 0) {
            const last = self.base_events.items[self.base_events.items.len - 1];
            // Snapshot provenance records every consumed seq of an insert run,
            // so compare the run's last seq against the provenance max; the
            // event's canonical key is its start seq.
            const last_seq = last.id.seq + (if (last.kind == .insert) last.text_len - 1 else 0);
            if (last.rank != self.base_key_rank or last.id.replica != self.base_key_replica or last_seq != self.base_key_seq) {
                return error.InvalidHistory;
            }
        }
        self.history_loaded = true;
    }

    /// Un-apply the last `n` applied events in exact global application order.
    /// Events in the post-restore applied log unwind through their undo records;
    /// crossing into the restored snapshot requires its origin ops to have been
    /// loaded with `loadHistory`. Slots/history entries that cannot be peeled
    /// off the allocation tail become unreachable holes and are compacted away
    /// by the next snapshot.
    pub fn unapply(self: *Doc, n: u32) !u32 {
        const log_len = self.applied_log.items.len;
        if (n > log_len and !self.history_loaded) return error.NeedHistory;
        const known: u32 = @intCast(log_len + self.base_events.items.len);
        var remaining: u32 = @min(n, known);
        var removed: u32 = 0;
        if (remaining > 0 and log_len > 0) {
            const take: u32 = @min(remaining, @as(u32, @intCast(log_len)));
            var done: u32 = 0;
            while (done < take) : (done += 1) {
                const i = self.applied_log.items.len - 1;
                const rec = self.applied_log.items[i];
                switch (rec) {
                    .insert => |r| try self.unapplyInsert(r),
                    .vis => |r| {
                        try self.unapplyVis(r);
                        self.allocator.free(r.undo);
                    },
                    .skip => |r| try self.unapplySkip(r),
                }
                // Pop only once the fold matches again: a defensive error must
                // not leave the log describing a document it no longer does.
                self.applied_log.items.len = i;
            }
            remaining -= take;
            removed += take;
            while (self.unit_ends.items.len > 0 and
                self.unit_ends.items[self.unit_ends.items.len - 1] > self.applied_log.items.len)
            {
                _ = self.unit_ends.pop();
            }
        }
        if (remaining > 0) {
            const take_base: u32 = @min(remaining, @as(u32, @intCast(self.base_events.items.len)));
            var bdone: u32 = 0;
            while (bdone < take_base) : (bdone += 1) {
                const ev = self.base_events.items[self.base_events.items.len - 1];
                try self.unapplyBaseEvent(ev);
                removed += 1;
            }
        }
        if (removed > 0) self.restoreLastKey();
        return removed;
    }

    fn unapplyBaseEvent(self: *Doc, ev: BaseEvent) !void {
        if (ev.target_start > self.base_targets.items.len) return error.InvalidUnapply;
        if (ev.target_count > self.base_targets.items.len - ev.target_start) return error.InvalidUnapply;
        if (ev.removed_start > self.base_removed.items.len) return error.InvalidUnapply;
        if (ev.removed_len > self.base_removed.items.len - ev.removed_start) return error.InvalidUnapply;
        if (self.frontier_len == 0) return error.InvalidUnapply;
        if (@as(usize, self.frontier_len) - 1 + ev.removed_len > MAX_DEPS) return error.InvalidUnapply;
        switch (ev.kind) {
            .insert => {
                var i: u32 = 0;
                while (i < ev.text_len) : (i += 1) {
                    const seq = ev.id.seq + i;
                    const slot = self.slotOf(ev.id.replica, seq);
                    if (slot == 0 or slot >= self.cap or self.slot_live[slot] == 0 or self.hist_head[slot] != 0) {
                        return error.InvalidUnapply;
                    }
                }
                i = 0;
                while (i < ev.text_len) : (i += 1) {
                    const seq = ev.id.seq + i;
                    const slot = self.slotOf(ev.id.replica, seq);
                    try self.detachSlot(slot);
                    self.forget(.{ .replica = ev.id.replica, .seq = seq });
                }
                self.trimDeadTail();
            },
            .hide, .show => {
                const targets = self.base_targets.items[ev.target_start .. ev.target_start + ev.target_count];
                // Validate every distinct target slot still has this event at
                // its chain head before mutating anything, so a bad history
                // cannot leave the document half-unwound.
                var checked = std.ArrayListUnmanaged(u32).empty;
                defer checked.deinit(self.allocator);
                for (targets) |t| {
                    if (t.len == 0) return error.InvalidUnapply;
                    var i: u32 = 0;
                    while (i < t.len) : (i += 1) {
                        const slot = self.slotOf(t.id.replica, t.id.seq + i);
                        if (slot == 0) return error.InvalidUnapply;
                        var dup = false;
                        for (checked.items) |seen_slot| {
                            if (seen_slot == slot) {
                                dup = true;
                                break;
                            }
                        }
                        if (dup) continue;
                        const head = self.hist_head[slot];
                        if (head == 0 or !self.hist_entries.items[head - 1].id.eql(ev.id)) {
                            return error.InvalidUnapply;
                        }
                        try checked.append(self.allocator, slot);
                    }
                }
                for (checked.items) |slot| {
                    const e = self.hist_entries.items[self.hist_head[slot] - 1];
                    self.hist_head[slot] = e.prev;
                    const new_vis: u8 = if (e.prev != 0) self.hist_entries.items[e.prev - 1].visible else 1;
                    if (self.vis[slot] != new_vis) {
                        self.vis[slot] = new_vis;
                        self.treap.updateVis(slot);
                    }
                }
                self.forget(ev.id);
            },
            .skip => self.forget(ev.id),
        }
        const removed_slice = self.base_removed.items[ev.removed_start .. ev.removed_start + ev.removed_len];
        try self.restoreFrontier(removed_slice, ev.id);
        self.max_rank = self.frontierRank() - 1;
        self.base_targets.items.len = ev.target_start;
        self.base_removed.items.len = ev.removed_start;
        _ = self.base_events.pop();
    }

    fn unapplyInsert(self: *Doc, rec: InsertRec) !void {
        const n = rec.text_len;
        const first = rec.first_slot;
        if (n == 0) return error.InvalidUnapply;
        if (rec.removed_len > self.removed_pool.items.len) return error.InvalidUnapply;
        if (@as(usize, self.frontier_len) - 1 + rec.removed_len > MAX_DEPS) return error.InvalidUnapply;
        // Preflight: every slot of the run must still be live, or a partial
        // detach on a corrupt record would lose half an op.
        var j: u32 = 0;
        while (j < n) : (j += 1) {
            const slot = self.slotOf(rec.id.replica, rec.id.seq + j);
            if (slot == 0 or slot >= self.cap or self.slot_live[slot] == 0) {
                return error.InvalidUnapply;
            }
        }
        // Fast path: the whole run is the live allocation tail, so detach it
        // contiguously and slide the watermark back.
        if (first != 0 and first + n - 1 == self.len and first + n - 1 < self.cap and self.slot_live[first + n - 1] == 1) {
            const idx = self.treap.indexOf(first);
            self.treap.removeRange(idx, n);
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                self.slot_live[first + k] = 0;
                self.hist_head[first + k] = 0;
            }
            self.len = first - 1;
            self.trimDeadTail();
        } else {
            try self.detachRun(rec, n);
        }
        // Clear the dense entries for every char seq in the run.
        var i: u32 = 0;
        while (i < n) : (i += 1) self.forget(.{ .replica = rec.id.replica, .seq = rec.id.seq + i });
        const start = self.removed_pool.items.len - rec.removed_len;
        try self.restoreFrontier(self.removed_pool.items[start..], rec.id);
        self.removed_pool.items.len = start;
        self.max_rank = self.frontierRank() - 1;
    }

    fn detachRun(self: *Doc, rec: InsertRec, n: u32) !void {
        var j: u32 = 0;
        while (j < n) : (j += 1) {
            const slot = self.slotOf(rec.id.replica, rec.id.seq + j);
            if (slot == 0 or self.slot_live[slot] == 0) return error.InvalidUnapply;
            try self.detachSlot(slot);
        }
        self.trimDeadTail();
    }

    fn unapplyVis(self: *Doc, rec: VisRec) !void {
        // Undo in reverse target order: entries were appended in occurrence
        // order, so the last item's entry is at the tail of `hist_entries`.
        var ui = rec.undo.len;
        while (ui > 0) {
            ui -= 1;
            const u = rec.undo[ui];
            if (u.appended) {
                if (self.hist_entries.items.len == 0) return error.InvalidUnapply;
                const e = self.hist_entries.pop().?;
                if (!e.id.eql(rec.id)) return error.InvalidUnapply;
            }
            self.vis[u.slot] = u.vis;
            self.hist_head[u.slot] = u.prev_head;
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
            .skip => |r| r.id,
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
        // Cursors name real ops, never ghosts: undo/redo walk straight past a
        // rejected unit (selection skips them too).
        var best: ?EventId = null;
        for (self.applied_log.items[start..end]) |r| {
            switch (r) {
                .skip => continue,
                else => {},
            }
            const id = recordId(r);
            if (best == null or self.orderAfter(best.?, id)) best = id;
        }
        return best orelse recordId(self.applied_log.items[start]);
    }

    /// Build the compensating ops for the applied range [start, end): undo
    /// inverts each op (insert -> hide, hide -> show, show -> hide); redo
    /// re-applies it forward (insert -> show, hide -> hide, show -> show).
    /// Minted in one Batch without applying; the id/rank clock is reserved.
    fn mintStep(self: *Doc, start: usize, end: usize, comptime redo: bool) !?Step {
        // Skipped (rejected) events have no content to invert: they contribute
        // no compensating op, and a unit that is entirely skipped has nothing
        // to undo/redo at all.
        var emittable: usize = 0;
        var total_targets: usize = 0;
        for (self.applied_log.items[start..end]) |rec| {
            switch (rec) {
                .insert => {
                    total_targets += 1;
                    emittable += 1;
                },
                .vis => |r| {
                    total_targets += r.undo.len;
                    emittable += 1;
                },
                .skip => {},
            }
        }
        if (emittable == 0) return null;
        const ops = try self.allocator.alloc(Op, emittable);
        errdefer self.allocator.free(ops);
        const targets_buf = try self.allocator.alloc(Target, total_targets);
        errdefer self.allocator.free(targets_buf);

        var batch: Batch = undefined;
        self.beginBatch(&batch);
        defer self.abortBatch(&batch);
        var ti: usize = 0;
        var k: usize = 0;
        for (self.applied_log.items[start..end]) |rec| {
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
                .skip => continue,
            }
            const vis = try self.pushVis(&batch, if (visible == 0) .hide else .show, tslice);
            ops[k] = if (visible == 0) .{ .hide = vis } else .{ .show = vis };
            k += 1;
        }
        self.next_seq = batch.next_seq;
        self.max_rank = @max(self.max_rank, batch.rank);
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
            switch (rec) {
                .skip => continue, // nothing to undo
                else => {},
            }
            const id = recordId(rec);
            if (id.replica != self.replica) continue;
            if (cursor) |c| {
                if (!self.orderAfter(c, id)) continue; // must be strictly below
            }
            if (best == null or self.orderAfter(id, recordId(self.applied_log.items[best.?]))) best = i;
        }
        const idx = best orelse return null;
        const range = self.unitRange(idx);
        var step = (try self.mintStep(range.start, range.end, false)) orelse return null;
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
        var step = (try self.mintStep(range.start, range.end, true)) orelse return null;

        // Next *unit*: the least self-op strictly after `c` that is not part of
        // the unit just redone (its other ops are also > c; taking one of them
        // would resolve back to the same unit and the cursor would never move).
        var next_op: ?EventId = null;
        for (self.applied_log.items, 0..) |r2, i| {
            if (i >= range.start and i < range.end) continue;
            switch (r2) {
                .skip => continue,
                else => {},
            }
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

    /// Was `slot` visible at historical address `addr`? Walks the slot's
    /// per-char history newest -> oldest; the newest entry covered by `addr`
    /// is the winner, and no covered entry means born-visible. Read-only: this
    /// never changes `vis` or applies anything.
    fn slotVisibleAt(self: *const Doc, slot: u32, addr: *const Address) bool {
        var h = self.hist_head[slot];
        while (h != 0) {
            const e = self.hist_entries.items[h - 1];
            if (addr.includesId(e.id)) return e.visible != 0;
            h = e.prev;
        }
        return true;
    }

    /// Read-only visibility of `id` at a historical address. Null means the id
    /// is not part of the current retained document.
    pub fn visibleAt(self: *Doc, id: EventId, addr: *const Address) ?bool {
        const slot = self.slotOf(id.replica, id.seq);
        if (slot == 0 or slot >= self.cap or self.slot_live[slot] == 0) return null;
        return self.slotVisibleAt(slot, addr);
    }

    fn rangeSlots(self: *Doc, start: ?EventId, end: ?EventId) !struct { first: u32, last: ?u32 } {
        if (start) |sid| {
            const slot = self.slotOf(sid.replica, sid.seq);
            if (slot == 0 or self.slot_live[slot] == 0) return error.UnknownId;
        }
        if (end) |eid| {
            const slot = self.slotOf(eid.replica, eid.seq);
            if (slot == 0 or self.slot_live[slot] == 0) return error.UnknownId;
        }
        const first: u32 = if (start) |sid|
            self.slotOf(sid.replica, sid.seq)
        else
            self.treap.first();
        if (first == 0) {
            // Empty document: only an unbounded whole-doc range is valid.
            if (start != null or end != null) return error.UnknownId;
            return .{ .first = 0, .last = null };
        }
        const last: ?u32 = if (end) |eid| self.slotOf(eid.replica, eid.seq) else null;
        if (start != null and end != null) {
            if (self.treap.indexOf(first) > self.treap.indexOf(last.?)) return error.InvalidRange;
        }
        return .{ .first = first, .last = last };
    }

    /// Content address (causal version vector) of the inclusive span
    /// `[start, end]`, or the whole document when both are null. Aggregates the
    /// max seq per replica over every char id and visibility-history event in
    /// the span. Read-only. A stored address is a historical view pointer, not
    /// a restore token: the engine never applies old ops to satisfy it.
    pub fn addrOf(self: *Doc, start: ?EventId, end: ?EventId) !Address {
        var addr = Address.init(self.allocator);
        errdefer addr.deinit();
        const bounds = try self.rangeSlots(start, end);
        if (bounds.first == 0) return addr;
        var slot = bounds.first;
        while (true) {
            try addr.advance(self.replica_of[slot], self.seq_of[slot]);
            var h = self.hist_head[slot];
            while (h != 0) {
                const e = self.hist_entries.items[h - 1];
                try addr.advance(e.id.replica, e.id.seq);
                h = e.prev;
            }
            if (bounds.last) |es| {
                if (slot == es) break;
            }
            slot = self.treap.next(slot);
            if (slot == 0) {
                if (bounds.last != null) return error.InvalidRange;
                break;
            }
        }
        return addr;
    }

    /// Read-only historical render: the inclusive span `[start, end]` (or the
    /// whole document when both null) as it existed at `addr`. Nodes inserted
    /// after the address are omitted and each node's visibility is resolved
    /// from its per-char history at `addr`. This never mutates the document or
    /// restores old ops; content restoration is a separate in-order undo/edit
    /// decision.
    pub fn renderAtAlloc(
        self: *Doc,
        allocator: std.mem.Allocator,
        addr: *const Address,
        start: ?EventId,
        end: ?EventId,
    ) ![]u16 {
        const bounds = try self.rangeSlots(start, end);
        if (bounds.first == 0) return allocator.alloc(u16, 0);
        var out = std.ArrayListUnmanaged(u16).empty;
        errdefer out.deinit(allocator);
        var slot = bounds.first;
        while (true) {
            if (addr.includes(self.replica_of[slot], self.seq_of[slot]) and
                self.slotVisibleAt(slot, addr))
            {
                try out.append(allocator, self.ch[slot]);
            }
            if (bounds.last) |es| {
                if (slot == es) break;
            }
            slot = self.treap.next(slot);
            if (slot == 0) {
                if (bounds.last != null) return error.InvalidRange;
                break;
            }
        }
        return out.toOwnedSlice(allocator);
    }

    // ── snapshot ───────────────────────────────────────────────────────────

    pub fn snapshotAlloc(self: *Doc, allocator: std.mem.Allocator) !Snapshot {
        const n: usize = @intCast(self.treap.totalLength());
        const replica = try allocator.alloc(u16, n);
        errdefer allocator.free(replica);
        const seq = try allocator.alloc(u32, n);
        errdefer allocator.free(seq);
        const ch = try allocator.alloc(u16, n);
        errdefer allocator.free(ch);
        const rank = try allocator.alloc(u32, n);
        errdefer allocator.free(rank);
        const vis = try allocator.alloc(u8, n);
        errdefer allocator.free(vis);
        const hist_off = try allocator.alloc(u32, n + 1);
        errdefer allocator.free(hist_off);

        // Pass 1: count reachable history entries per node and build CSR offsets.
        var total_hist: usize = 0;
        var s = self.treap.first();
        var i: usize = 0;
        while (s != 0) : (i += 1) {
            hist_off[i] = @intCast(total_hist);
            var h = self.hist_head[s];
            while (h != 0) {
                total_hist += 1;
                h = self.hist_entries.items[h - 1].prev;
            }
            s = self.treap.next(s);
        }
        hist_off[n] = @intCast(total_hist);

        var hist_replica: []u16 = &.{};
        var hist_seq: []u32 = &.{};
        var hist_rank: []u32 = &.{};
        var hist_vis: []u8 = &.{};
        if (total_hist > 0) {
            hist_replica = try allocator.alloc(u16, total_hist);
            errdefer allocator.free(hist_replica);
            hist_seq = try allocator.alloc(u32, total_hist);
            errdefer allocator.free(hist_seq);
            hist_rank = try allocator.alloc(u32, total_hist);
            errdefer allocator.free(hist_rank);
            hist_vis = try allocator.alloc(u8, total_hist);
            errdefer allocator.free(hist_vis);
        }

        // Pass 2: fill nodes and compact each slot's chain oldest -> newest.
        s = self.treap.first();
        i = 0;
        while (s != 0) : (i += 1) {
            replica[i] = self.replica_of[s];
            seq[i] = self.seq_of[s];
            ch[i] = self.ch[s];
            rank[i] = self.rank_of[s];
            vis[i] = self.vis[s];
            var w: usize = hist_off[i + 1];
            var h = self.hist_head[s];
            while (h != 0) {
                const e = self.hist_entries.items[h - 1];
                w -= 1;
                hist_replica[w] = e.id.replica;
                hist_seq[w] = e.id.seq;
                hist_rank[w] = e.rank;
                hist_vis[w] = e.visible;
                h = e.prev;
            }
            s = self.treap.next(s);
        }

        const version = try allocator.alloc(Frontier, self.frontier_len);
        errdefer allocator.free(version);
        @memcpy(version, self.frontier[0..self.frontier_len]);

        const nsk: usize = self.skips.items.len;
        const ndeps: usize = self.skip_deps.items.len;
        const skip_replica = try allocator.alloc(u16, nsk);
        errdefer allocator.free(skip_replica);
        const skip_seq = try allocator.alloc(u32, nsk);
        errdefer allocator.free(skip_seq);
        const skip_rank = try allocator.alloc(u32, nsk);
        errdefer allocator.free(skip_rank);
        const skip_len = try allocator.alloc(u32, nsk);
        errdefer allocator.free(skip_len);
        const skip_off = try allocator.alloc(u32, nsk + 1);
        errdefer allocator.free(skip_off);
        const skip_deps_replica = try allocator.alloc(u16, ndeps);
        errdefer allocator.free(skip_deps_replica);
        const skip_deps_seq = try allocator.alloc(u32, ndeps);
        errdefer allocator.free(skip_deps_seq);
        var off_i: usize = 0;
        for (self.skips.items, 0..) |ev, si| {
            skip_replica[si] = ev.id.replica;
            skip_seq[si] = ev.id.seq;
            skip_rank[si] = ev.rank;
            skip_len[si] = ev.text_len;
            skip_off[si] = @intCast(off_i);
            // Copy by pool position so a gap-free snapshot survives any future
            // pool reuse; deps_start is dense today, but derive from the
            // running copy to stay exact.
            var di: usize = 0;
            while (di < ev.deps_len) : (di += 1) {
                const dep = self.skip_deps.items[ev.deps_start + di];
                skip_deps_replica[off_i] = dep.replica;
                skip_deps_seq[off_i] = dep.seq;
                off_i += 1;
            }
        }
        skip_off[nsk] = @intCast(ndeps);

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
            .hist_off = hist_off,
            .hist_replica = hist_replica,
            .hist_seq = hist_seq,
            .hist_rank = hist_rank,
            .hist_vis = hist_vis,
            .skip_replica = skip_replica,
            .skip_seq = skip_seq,
            .skip_rank = skip_rank,
            .skip_len = skip_len,
            .skip_off = skip_off,
            .skip_deps_replica = skip_deps_replica,
            .skip_deps_seq = skip_deps_seq,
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
            // A dominated visibility event is retained in history even when it
            // is neither a node nor a frontier head; its replica still appears
            // in the snapshot, so restoring as the same author must be refused.
            for (snap.hist_replica) |r| {
                if (r == replica) return error.ReplicaAlreadyUsed;
            }
            // A rejected (ghost) event also occupies its replica's seq space.
            for (snap.skip_replica) |r| {
                if (r == replica) return error.ReplicaAlreadyUsed;
            }
        }
        const ns = if (snap.author == replica) snap.next_seq else 1;
        return restoreSnapshot(allocator, snap, replica, ns);
    }

    /// Restore a snapshot for a client that may already appear in the fold
    /// (snapshot bootstrap after a reload, or any other participant restoring a
    /// snapshot it authored events in). Unlike `fromSnapshot`, a used replica
    /// id is allowed; its next seq continues past the highest seq of that
    /// replica represented anywhere in the snapshot (nodes, frontier or
    /// visibility history). `fromSnapshotForReplay` remains the strict rebase
    /// path with a caller-supplied confirmed floor.
    pub fn fromSnapshotResuming(allocator: std.mem.Allocator, snap: *const Snapshot, replica: u16) !Doc {
        if (replica == 0) return error.InvalidReplica;
        const ns: u32 = if (snap.author == replica) snap.next_seq else blk: {
            const used = maxSeqForReplica(snap, replica);
            if (used == 0) break :blk 1;
            if (used == std.math.maxInt(u32)) return error.OutOfRange;
            break :blk used + 1;
        };
        return restoreSnapshot(allocator, snap, replica, ns);
    }

    /// Highest consumed seq of `replica` represented anywhere in the snapshot:
    /// insert chars, visibility history events, or frontier heads.
    fn maxSeqForReplica(snap: *const Snapshot, replica: u16) u32 {
        var max: u32 = 0;
        for (snap.replica, 0..) |r, i| if (r == replica) {
            max = @max(max, snap.seq[i]);
        };
        for (snap.hist_replica, 0..) |r, i| if (r == replica) {
            max = @max(max, snap.hist_seq[i]);
        };
        for (snap.version) |v| if (v.replica == replica) {
            max = @max(max, v.seq);
        };
        // Skipped (ghost) events occupy the replica's seq space too: an insert
        // run consumes skip_len seqs. Ignoring them would let a resuming
        // replica re-mint a seq the fold already holds as a ghost, and the new
        // op would be silently dropped as redelivery.
        for (snap.skip_replica, 0..) |r, i| if (r == replica) {
            const run: u64 = @as(u64, snap.skip_seq[i]) + @max(snap.skip_len[i], 1) - 1;
            if (run <= std.math.maxInt(u32)) max = @max(max, @as(u32, @intCast(run)));
        };
        return max;
    }

    /// Restore a snapshot for id-preserving rebase replay as an existing
    /// replica. Unlike `fromSnapshot`, the replica may already appear in the
    /// snapshot; `next_seq` is the server-confirmed floor + 1 and must be above
    /// every seq the snapshot already uses for that replica, so replay can
    /// reissue only private (unacked) ids.
    pub fn fromSnapshotForReplay(
        allocator: std.mem.Allocator,
        snap: *const Snapshot,
        replica: u16,
        next_seq: u32,
    ) !Doc {
        if (replica == 0) return error.InvalidReplica;
        const used = maxSeqForReplica(snap, replica);
        if (next_seq == 0 or next_seq <= used) return error.InvalidNextSeq;
        return restoreSnapshot(allocator, snap, replica, next_seq);
    }

    fn restoreSnapshot(
        allocator: std.mem.Allocator,
        snap: *const Snapshot,
        replica: u16,
        next_seq: u32,
    ) !Doc {
        if (!snap.historyShapeOk()) return error.InvalidSnapshot;
        if (!snap.skipShapeOk()) return error.InvalidSnapshot;
        const hist_len: usize = snap.hist_replica.len;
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
        for (snap.hist_seq) |q| max_seq = @max(max_seq, q);
        for (snap.skip_seq, 0..) |q, i| {
            const run: u64 = @as(u64, q) + @max(snap.skip_len[i], 1) - 1;
            max_seq = @max(max_seq, run);
        }
        doc.restored_max_seq = max_seq;

        try doc.reserveSlots(snap.rank.len);
        if (hist_len > 0) try doc.hist_entries.ensureTotalCapacity(allocator, hist_len);
        var i: usize = 0;
        while (i < snap.rank.len) : (i += 1) {
            const ix = try doc.ensureSeq(snap.replica[i], snap.seq[i]);
            const slot = doc.allocSlot(ix, snap.replica[i], snap.seq[i], snap.rank[i], snap.ch[i], snap.vis[i]);
            doc.treap.append(slot);
            doc.recordRank(ix, snap.seq[i], snap.rank[i]);
            if (snap.hist_off.len != 0) {
                var j: usize = snap.hist_off[i];
                while (j < snap.hist_off[i + 1]) : (j += 1) {
                    // A history event is an applied event even when it is not a
                    // frontier head (a dominated vis op): keep its dense-id
                    // entry so deps on it are satisfied after restore.
                    const hix = try doc.ensureSeq(snap.hist_replica[j], snap.hist_seq[j]);
                    doc.recordRank(hix, snap.hist_seq[j], snap.hist_rank[j]);
                    const handle: u32 = @intCast(doc.hist_entries.items.len + 1);
                    doc.hist_entries.appendAssumeCapacity(.{
                        .id = .{ .replica = snap.hist_replica[j], .seq = snap.hist_seq[j] },
                        .rank = snap.hist_rank[j],
                        .visible = snap.hist_vis[j],
                        .prev = doc.hist_head[slot],
                    });
                    doc.hist_head[slot] = handle;
                }
            }
        }
        for (snap.version) |v| {
            try doc.frontierPut(v);
            // A version head is an applied event; keep its rank entry even when
            // the copied slab above did not cover it.
            const ix = try doc.ensureSeq(v.replica, v.seq);
            doc.recordRank(ix, v.seq, v.rank);
        }
        // Skipped (rejected) events: no nodes/history, but their dense rank
        // entries make `isApplied` true so deps on them resolve, and their deps
        // ride along for a later `loadHistory` reconstruction.
        if (snap.skip_replica.len > 0) {
            try doc.skips.ensureTotalCapacity(allocator, snap.skip_replica.len);
            try doc.skip_deps.ensureTotalCapacity(allocator, snap.skip_deps_replica.len);
            var si: usize = 0;
            while (si < snap.skip_replica.len) : (si += 1) {
                const slen = snap.skip_len[si];
                const last_seq = @as(u64, snap.skip_seq[si]) + (if (slen == 0) @as(u64, 0) else @as(u64, slen) - 1);
                if (last_seq > std.math.maxInt(u32)) return error.InvalidSnapshot;
                const ix = try doc.ensureSeq(snap.skip_replica[si], @intCast(last_seq));
                const run: u32 = if (slen == 0) 1 else slen;
                var ci: u32 = 0;
                while (ci < run) : (ci += 1) {
                    doc.recordRank(ix, snap.skip_seq[si] + ci, snap.skip_rank[si]);
                }
                const dstart = snap.skip_off[si];
                const dend = snap.skip_off[si + 1];
                const deps_len = dend - dstart;
                if (deps_len > MAX_DEPS) return error.InvalidSnapshot;
                const pool_start: u32 = @intCast(doc.skip_deps.items.len);
                var di: usize = dstart;
                while (di < dend) : (di += 1) {
                    doc.skip_deps.appendAssumeCapacity(.{
                        .replica = snap.skip_deps_replica[di],
                        .seq = snap.skip_deps_seq[di],
                    });
                }
                doc.skips.appendAssumeCapacity(.{
                    .id = .{ .replica = snap.skip_replica[si], .seq = snap.skip_seq[si] },
                    .rank = snap.skip_rank[si],
                    .deps_start = pool_start,
                    .deps_len = @intCast(deps_len),
                    .text_len = snap.skip_len[si],
                });
            }
        }
        doc.base_frontier_len = doc.frontier_len;
        @memcpy(doc.base_frontier[0..doc.frontier_len], doc.frontier[0..doc.frontier_len]);
        // Include the frontier heads and history entries: a hide/show with the
        // highest rank is not in snap.rank, and a too-low max_rank would seed a
        // later local op with an already-used rank and flip an LWW tie.
        var max_rank: u32 = 0;
        for (snap.rank) |r| max_rank = @max(max_rank, r);
        for (snap.version) |v| max_rank = @max(max_rank, v.rank);
        for (snap.hist_rank) |r| max_rank = @max(max_rank, r);
        for (snap.skip_rank) |r| max_rank = @max(max_rank, r);
        doc.max_rank = max_rank;

        doc.next_seq = next_seq;

        // Seed the canonical-order guard from the last event in the restored
        // fold. A valid snapshot has the maximum-rank event in its frontier, but
        // hand-built snapshot tests may only carry nodes; scan all provenance.
        var key_rank: u32 = 0;
        var key_replica: u16 = 0;
        var key_seq: u32 = 0;
        for (snap.version) |v| {
            if (key_rank == 0 or keyCompare(v.rank, v.replica, v.seq, key_rank, key_replica, key_seq) == .gt) {
                key_rank = v.rank;
                key_replica = v.replica;
                key_seq = v.seq;
            }
        }
        for (snap.rank, 0..) |r, ki| {
            if (key_rank == 0 or keyCompare(r, snap.replica[ki], snap.seq[ki], key_rank, key_replica, key_seq) == .gt) {
                key_rank = r;
                key_replica = snap.replica[ki];
                key_seq = snap.seq[ki];
            }
        }
        for (snap.hist_rank, 0..) |r, hi| {
            if (key_rank == 0 or keyCompare(r, snap.hist_replica[hi], snap.hist_seq[hi], key_rank, key_replica, key_seq) == .gt) {
                key_rank = r;
                key_replica = snap.hist_replica[hi];
                key_seq = snap.hist_seq[hi];
            }
        }
        for (snap.skip_rank, 0..) |r, ki| {
            if (key_rank == 0 or keyCompare(r, snap.skip_replica[ki], snap.skip_seq[ki], key_rank, key_replica, key_seq) == .gt) {
                key_rank = r;
                key_replica = snap.skip_replica[ki];
                key_seq = snap.skip_seq[ki];
            }
        }
        doc.base_key_rank = key_rank;
        doc.base_key_replica = key_replica;
        doc.base_key_seq = key_seq;
        doc.last_key_rank = key_rank;
        doc.last_key_replica = key_replica;
        doc.last_key_seq = key_seq;
        // A non-empty snapshot needs its origin ops loaded before unapply can
        // cross the snapshot boundary; an empty snapshot has nothing to load.
        doc.history_loaded = snap.rank.len == 0 and snap.hist_replica.len == 0 and snap.version.len == 0;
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

fn expectRenderAt(doc: *Doc, addr: *const Address, start: ?EventId, end: ?EventId, expected: []const u8) !void {
    const got = try doc.renderAtAlloc(std.testing.allocator, addr, start, end);
    defer std.testing.allocator.free(got);
    var exp: [512]u16 = undefined;
    for (expected, 0..) |c, i| exp[i] = c;
    try std.testing.expectEqualSlices(u16, exp[0..expected.len], got);
}

fn opCompare(a: *const Op, b: *const Op) std.math.Order {
    return ids.compare(a.rank(), a.id().seq, a.id().replica, b.rank(), b.id().seq, b.id().replica);
}

/// The driving-code shape the core expects: apply in canonical order; on
/// `OutOfOrder`, unwind the applied suffix above the incoming key, apply the
/// incoming op, then replay the unwound suffix in order. This lives with the
/// tests (the core itself never sorts), and makes the reorder path explicit.
const TestDriver = struct {
    allocator: std.mem.Allocator,
    applied: std.ArrayListUnmanaged(Op) = .empty,

    fn init(a: std.mem.Allocator) TestDriver {
        return .{ .allocator = a };
    }

    fn deinit(self: *TestDriver) void {
        self.applied.deinit(self.allocator);
    }

    /// Returns false when the op is parkable (missing dep/anchor/target).
    fn apply(self: *TestDriver, doc: *Doc, op: *const Op) !bool {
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

    // Deliver in both arrival orders through the rewind/replay driver: the
    // canonical order is the same, and a lower-key arrival unwinds the suffix.
    var d1 = TestDriver.init(std.testing.allocator);
    defer d1.deinit();
    var one = try Doc.init(std.testing.allocator, 9, 64);
    defer one.deinit();
    try std.testing.expect(try d1.apply(&one, &.{ .insert = base_op }));
    try std.testing.expect(try d1.apply(&one, &.{ .insert = oa }));
    try std.testing.expect(try d1.apply(&one, &.{ .insert = ob }));

    var d2 = TestDriver.init(std.testing.allocator);
    defer d2.deinit();
    var two = try Doc.init(std.testing.allocator, 10, 64);
    defer two.deinit();
    try std.testing.expect(try d2.apply(&two, &.{ .insert = base_op }));
    try std.testing.expect(try d2.apply(&two, &.{ .insert = ob }));
    try std.testing.expect(try d2.apply(&two, &.{ .insert = oa }));

    try expectRender(&one, "aYX");
    try expectRender(&two, "aYX");
    var s1 = try one.snapshotAlloc(std.testing.allocator);
    defer s1.deinit();
    var s2 = try two.snapshotAlloc(std.testing.allocator);
    defer s2.deinit();
    try expectSnapshotEq(&s1, &s2);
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

    var d = TestDriver.init(std.testing.allocator);
    defer d.deinit();
    var doc = try Doc.init(std.testing.allocator, 11, 64);
    defer doc.deinit();
    try std.testing.expect(try d.apply(&doc, &.{ .insert = ins }));
    try std.testing.expect(try d.apply(&doc, &.{ .hide = hide }));
    try std.testing.expect(try d.apply(&doc, &.{ .show = show }));
    try std.testing.expect(try d.apply(&doc, &.{ .hide = hide2 }));
    try expectRender(&doc, "ac");

    // Reversed arrival: the lower-rank show unwinds the higher-rank hide.
    var d2 = TestDriver.init(std.testing.allocator);
    defer d2.deinit();
    var doc2 = try Doc.init(std.testing.allocator, 12, 64);
    defer doc2.deinit();
    try std.testing.expect(try d2.apply(&doc2, &.{ .insert = ins }));
    try std.testing.expect(try d2.apply(&doc2, &.{ .hide = hide }));
    try std.testing.expect(try d2.apply(&doc2, &.{ .hide = hide2 }));
    try std.testing.expect(try d2.apply(&doc2, &.{ .show = show }));
    try expectRender(&doc2, "ac");
}

fn expectSnapshotStateEq(a: *const Snapshot, b: *const Snapshot) !void {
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

fn expectSnapshotEq(a: *const Snapshot, b: *const Snapshot) !void {
    try expectSnapshotStateEq(a, b);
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
            var drive = TestDriver.init(std.testing.allocator);
            defer drive.deinit();
            _ = try drive.apply(&fresh, &.{ .insert = base_op });

            const ordered = try aa.dupe(Op, ops.items);
            std.sort.pdq(Op, ordered, {}, struct {
                fn lt(_: void, x: Op, y: Op) bool {
                    return opCompare(&x, &y) == .lt;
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
                _ = try drive.apply(&fresh, &op);
                _ = try drive.apply(&fresh, &op); // at-least-once: duplicate is a no-op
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

test "fromSnapshotResuming continues a replica already in the snapshot" {
    // Replica 1 inserts; replica 2 merges and inserts; snapshot from 2 contains
    // both. A resuming restore as replica 1 (a participant, not the author)
    // succeeds and mints seq above its highest represented event.
    var doc1 = try Doc.init(std.testing.allocator, 1, 64);
    defer doc1.deinit();
    const op1 = try doc1.localInsert(0, &[_]u16{'a'});

    var doc2 = try Doc.init(std.testing.allocator, 2, 64);
    defer doc2.deinit();
    _ = try doc2.apply(MultiOp.one(&.{ .insert = op1 }));
    const op2 = try doc2.localInsert(1, &[_]u16{'b'});
    _ = try doc1.apply(MultiOp.one(&.{ .insert = op2 }));

    var snap = try doc2.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();

    // The strict path still refuses; resuming allows it with a safe clock.
    try std.testing.expectError(error.ReplicaAlreadyUsed, Doc.fromSnapshot(std.testing.allocator, &snap, 1));
    var restored = try Doc.fromSnapshotResuming(std.testing.allocator, &snap, 1);
    defer restored.deinit();
    try expectRender(&restored, "ab");
    const next = try restored.localInsert(2, &[_]u16{'!'});
    try std.testing.expectEqual(@as(u16, 1), next.id.replica);
    try std.testing.expect(next.id.seq > op1.id.seq);
    try std.testing.expectEqual(@as(u32, op1.id.seq + 1), next.id.seq);

    // Author restore keeps snap.next_seq; an unused replica starts at 1.
    var as_author = try Doc.fromSnapshotResuming(std.testing.allocator, &snap, 2);
    defer as_author.deinit();
    try std.testing.expectEqual(doc2.next_seq, as_author.next_seq);
    var fresh = try Doc.fromSnapshotResuming(std.testing.allocator, &snap, 9);
    defer fresh.deinit();
    try std.testing.expectEqual(@as(u32, 1), fresh.next_seq);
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
    // Canonical order: x (replica 10) precedes y (replica 20) at rank 2.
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

test "unapply(0) is a no-op and a restored doc needs history to cross the snapshot" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const ins = try doc.localInsert(0, &[_]u16{'a'});
    try std.testing.expectEqual(@as(u32, 0), try doc.unapply(0));
    try expectRender(&doc, "a");

    var snap = try doc.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    var restored = try Doc.fromSnapshot(std.testing.allocator, &snap, 2);
    defer restored.deinit();
    try std.testing.expectEqual(@as(u32, 0), try restored.unapply(0));
    try std.testing.expectError(error.NeedHistory, restored.unapply(1));
    const history = [_]Op{.{ .insert = ins }};
    try restored.loadHistory(&history);
    try std.testing.expectEqual(@as(u32, 1), try restored.unapply(1));
    try expectRender(&restored, "");
    try std.testing.expectEqual(@as(u32, 0), try restored.unapply(1));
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
    // Canonical order: y (replica 2) precedes x (replica 10) at the same rank.
    _ = try hub.apply(MultiOp.init(&.{.{ .insert = y }}));
    _ = try hub.apply(MultiOp.init(&.{.{ .insert = x }}));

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
        .rank = 2,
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

    // At-least-once delivery: re-sending the payload reports zero new events.
    try std.testing.expectEqual(@as(u32, 1), try doc.apply(MultiOp.init(&.{.{ .insert = op }})));
    try std.testing.expectEqual(@as(u32, 0), try doc.apply(MultiOp.init(&.{.{ .insert = op }})));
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

test "addrOf round-trips through renderAt for the whole doc and a range" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const ins = try doc.localInsert(0, &[_]u16{ 'h', 'e', 'l', 'l', 'o', ' ', 'w', 'o', 'r', 'l', 'd' });

    var full = try doc.addrOf(null, null);
    defer full.deinit();
    try expectRenderAt(&doc, &full, null, null, "hello world");

    // Inclusive range "hello": start == 'h', end == 'o'.
    const start = EventId{ .replica = 1, .seq = ins.id.seq };
    const end = EventId{ .replica = 1, .seq = ins.id.seq + 4 };
    var range_addr = try doc.addrOf(start, end);
    defer range_addr.deinit();
    try expectRenderAt(&doc, &range_addr, start, end, "hello");

    // A single-char range is valid in v3 (inclusive endpoints).
    const solo = EventId{ .replica = 1, .seq = ins.id.seq + 1 };
    var solo_addr = try doc.addrOf(solo, solo);
    defer solo_addr.deinit();
    try expectRenderAt(&doc, &solo_addr, solo, solo, "e");

    // One-sided ranges: start..end-of-doc, start-of-doc..end.
    try expectRenderAt(&doc, &full, end, null, "o world");
    try expectRenderAt(&doc, &full, null, start, "h");
}

test "renderAt is a read-only historical view across replicas, hides and inserts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var r1 = try Doc.init(std.testing.allocator, 1, 64);
    defer r1.deinit();
    const ins = try r1.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    const b_id = r1.idAt(1) orelse return error.NoB;
    const c_id = r1.idAt(2) orelse return error.NoC;

    var early = try r1.addrOf(null, null);
    defer early.deinit();
    var early_b = try r1.addrOf(b_id, b_id);
    defer early_b.deinit();

    var r2 = try Doc.init(std.testing.allocator, 2, 64);
    defer r2.deinit();
    _ = try r2.apply(MultiOp.init(&.{.{ .insert = ins }}));
    const hide_op = try r2.localHideTargets(&[_]Target{.{ .id = b_id, .len = 1 }});
    _ = try r1.apply(MultiOp.init(&.{.{ .hide = hide_op }}));
    try expectRender(&r1, "ac");

    var mid = try r1.addrOf(null, null);
    defer mid.deinit();
    const z_text = try aa.dupe(u16, &[_]u16{'Z'});
    const z_op = try r2.localInsert(1, z_text); // after a, before c
    _ = try r1.apply(MultiOp.init(&.{.{ .insert = z_op }}));
    try expectRender(&r1, "aZc");
    var now = try r1.addrOf(null, null);
    defer now.deinit();

    var before = try r1.snapshotAlloc(aa);
    defer before.deinit();

    // At the early address (before r2 existed in the view): original text.
    try expectRenderAt(&r1, &early, null, null, "abc");
    // Early range b..c shows the now-hidden char b as it was then.
    try expectRenderAt(&r1, &early, b_id, c_id, "bc");
    try expectRenderAt(&r1, &early_b, b_id, b_id, "b");
    // At the middle address: hide included, Z not inserted yet.
    try expectRenderAt(&r1, &mid, null, null, "ac");
    // At the current address: the current text.
    try expectRenderAt(&r1, &now, null, null, "aZc");

    // Visible bits are queried historically too, without mutating anything.
    try std.testing.expectEqual(true, r1.visibleAt(b_id, &early).?);
    try std.testing.expectEqual(false, r1.visibleAt(b_id, &mid).?);
    try std.testing.expectEqual(false, r1.visibleAt(b_id, &now).?);

    var after = try r1.snapshotAlloc(aa);
    defer after.deinit();
    try expectSnapshotStateEq(&before, &after);
    try expectRender(&r1, "aZc");
}

test "addrOf is precise and moves on visibility or in-span edits" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c', 'd' });
    const a_id = doc.idAt(0) orelse return error.NoA;
    const b_id = doc.idAt(1) orelse return error.NoB;

    var before = try doc.addrOf(a_id, b_id);
    defer before.deinit();

    // Insert into the "cd" half: the "ab" span's address stays put.
    _ = try doc.localInsert(3, &[_]u16{'X'});
    var after_outside = try doc.addrOf(a_id, b_id);
    defer after_outside.deinit();
    try std.testing.expect(Address.eql(&before, &after_outside));

    // Insert between a and b: the span changed.
    _ = try doc.localInsert(1, &[_]u16{'Y'});
    var after_inside = try doc.addrOf(a_id, b_id);
    defer after_inside.deinit();
    try std.testing.expect(!Address.eql(&before, &after_inside));

    // Hide inside the span advances its address; a hide outside does not.
    const hide = try doc.localHideTargets(&[_]Target{.{ .id = b_id, .len = 1 }});
    var after_hide = try doc.addrOf(a_id, b_id);
    defer after_hide.deinit();
    try std.testing.expect(after_hide.maxSeq(1) >= hide.id.seq);

    const c_id = doc.idAt(3) orelse return error.NoC; // c after Y insert (a Y b c ...)
    _ = try doc.localHideTargets(&[_]Target{.{ .id = c_id, .len = 1 }});
    var after_outside_hide = try doc.addrOf(a_id, b_id);
    defer after_outside_hide.deinit();
    try std.testing.expect(Address.eql(&after_hide, &after_outside_hide));
}

test "addrOf and renderAt reject unknown ids and inverted ranges" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    var empty = try doc.addrOf(null, null);
    defer empty.deinit();
    const empty_out = try doc.renderAtAlloc(std.testing.allocator, &empty, null, null);
    defer std.testing.allocator.free(empty_out);
    try std.testing.expectEqual(@as(usize, 0), empty_out.len);
    const ghost = EventId{ .replica = 99, .seq = 99 };
    try std.testing.expectError(error.UnknownId, doc.addrOf(ghost, null));
    try std.testing.expectError(error.UnknownId, doc.renderAtAlloc(std.testing.allocator, &empty, ghost, null));

    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    const a_id = doc.idAt(0) orelse return error.NoA;
    const c_id = doc.idAt(2) orelse return error.NoC;
    var addr = try doc.addrOf(null, null);
    defer addr.deinit();
    try std.testing.expectError(error.InvalidRange, doc.addrOf(c_id, a_id));
    try std.testing.expectError(error.InvalidRange, doc.renderAtAlloc(std.testing.allocator, &addr, c_id, a_id));
    try std.testing.expectError(error.UnknownId, doc.addrOf(a_id, ghost));
    try std.testing.expectError(error.UnknownId, doc.renderAtAlloc(std.testing.allocator, &addr, a_id, ghost));
}

test "renderAt reads a restored snapshot's retained history without loading ops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    var early = try doc.addrOf(null, null);
    defer early.deinit();
    const b_id = doc.idAt(1) orelse return error.NoB;
    _ = try doc.localHideTargets(&[_]Target{.{ .id = b_id, .len = 1 }});
    var late = try doc.addrOf(null, null);
    defer late.deinit();
    const snap = try doc.snapshotAlloc(aa);

    var restored = try Doc.fromSnapshot(std.testing.allocator, &snap, 2);
    defer restored.deinit();
    try std.testing.expect(restored.historyPending());
    try expectRenderAt(&restored, &early, null, null, "abc");
    try expectRenderAt(&restored, &late, null, null, "ac");
    try std.testing.expectEqual(true, restored.visibleAt(b_id, &early).?);
    try std.testing.expectEqual(false, restored.visibleAt(b_id, &late).?);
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

test "foreign insert whose seq range overflows u32 is refused before indexing" {
    // A crafted foreign insert can carry a seq near maxInt(u32) with a text
    // run that overflows the seq space. The guard must run before @intCast so
    // ReleaseSmall cannot truncate the end seq and index a too-small slab.
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    var text: [32]u16 = undefined;
    for (&text, 0..) |*c, i| c.* = 'a' + @as(u16, @intCast(i));
    const ins = InsertOp{
        .id = .{ .replica = 9, .seq = 0xfffffff0 },
        .rank = 1,
        .anchor = null,
        .text = &text,
    };
    try std.testing.expectError(error.OutOfRange, doc.apply(MultiOp.one(&Op{ .insert = ins })));
    try expectRender(&doc, "");
    try std.testing.expectEqual(@as(u32, 0), doc.appliedCount());
}

test "replaying own-replica ops advances next_seq (reload does not reuse an id)" {
    // A fresh engine restores the persisted replica id and replays the doc's
    // history. Its own past ops are applied as incoming events, so the mint
    // clock must move past them or the next local edit collides with an
    // already-applied id and is dropped as redelivery.
    var fresh = try Doc.init(std.testing.allocator, 1, 64);
    defer fresh.deinit();
    const text = [_]u16{ 'h', 'i' };
    const ins = InsertOp{
        .id = .{ .replica = 1, .seq = 1 },
        .rank = 1,
        .anchor = null,
        .text = &text,
    };
    try std.testing.expectEqual(@as(u32, 1), try fresh.apply(MultiOp.one(&Op{ .insert = ins })));
    try expectRender(&fresh, "hi");
    try std.testing.expectEqual(@as(u32, 3), fresh.next_seq);

    var hide_targets: [1]Target = undefined;
    var hide_batch: Doc.Batch = undefined;
    fresh.beginBatch(&hide_batch);
    const hidden = try fresh.hide(&hide_batch, 1, 1, &hide_targets);
    const hide_payload = [_]Op{.{ .hide = hidden }};
    fresh.abortBatch(&hide_batch);

    // Replaying that own-replica hide into another fresh instance also moves
    // next_seq past the vis op's single seq.
    var replay = try Doc.init(std.testing.allocator, 1, 64);
    defer replay.deinit();
    try std.testing.expectEqual(@as(u32, 1), try replay.apply(MultiOp.one(&Op{ .insert = ins })));
    try std.testing.expectEqual(@as(u32, 1), try replay.apply(MultiOp.init(&hide_payload)));
    try std.testing.expectEqual(@as(u32, 4), replay.next_seq);
    const next = try replay.localInsert(1, &[_]u16{'!'});
    try std.testing.expectEqual(@as(u32, 4), next.id.seq);
    try expectRender(&replay, "h!");
}

test "redelivery after a partial unapply re-applies the missing ops" {
    // `unapply(n)` is event-granular, so a payload can be left half-applied.
    // Build a real multi-op unit (shared rank, dense seqs) at the tail.
    var base = try Doc.init(std.testing.allocator, 1, 64);
    defer base.deinit();
    const anchor = try base.localInsert(0, &[_]u16{'a'});

    var first = InsertOp{
        .id = .{ .replica = 9, .seq = 1 },
        .rank = 2,
        .anchor = anchor.id,
        .text = &[_]u16{'x'},
    };
    first.deps[0] = anchor.id;
    first.deps_len = 1;
    var second = InsertOp{
        .id = .{ .replica = 9, .seq = 2 },
        .rank = 2,
        .anchor = first.id,
        .text = &[_]u16{'y'},
    };
    second.deps[0] = first.id;
    second.deps_len = 1;
    const unit = [_]Op{ .{ .insert = first }, .{ .insert = second } };

    try std.testing.expectEqual(@as(u32, 2), try base.apply(MultiOp.init(&unit)));
    try expectRender(&base, "axy");

    try std.testing.expectEqual(@as(u32, 1), try base.unapply(1));
    try expectRender(&base, "ax");

    // The same payload must put the second op back.
    try std.testing.expectEqual(@as(u32, 1), try base.apply(MultiOp.init(&unit)));
    try expectRender(&base, "axy");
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

    // The batch is one event-graph node: one rank, seq orders its ops, deps
    // chain internally so the unit ends with one frontier head.
    try std.testing.expectEqual(@as(u8, 1), ins.deps_len);
    try std.testing.expectEqual(ins.id, hide.deps[0]);
    try std.testing.expectEqual(@as(u32, 2), ins.rank);
    try std.testing.expectEqual(ins.rank, hide.rank);
    try std.testing.expect(ins.id.seq < hide.id.seq);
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

test "apply enforces canonical order and rolls back an out-of-order batch" {
    var d = try Doc.init(std.testing.allocator, 1, 64);
    defer d.deinit();
    const base = try d.localInsert(0, &[_]u16{'a'});

    var b = try Doc.init(std.testing.allocator, 2, 64);
    defer b.deinit();
    _ = try b.apply(MultiOp.init(&.{.{ .insert = base }}));
    const bx = try b.localInsert(1, &[_]u16{'x'}); // rank 2, replica 2

    var c = try Doc.init(std.testing.allocator, 3, 64);
    defer c.deinit();
    _ = try c.apply(MultiOp.init(&.{.{ .insert = base }}));
    const cy = try c.localInsert(1, &[_]u16{'y'}); // rank 2, replica 3

    // Apply the higher-replica concurrent op first: canonical order is bx < cy.
    _ = try d.apply(MultiOp.init(&.{.{ .insert = cy }}));
    var before = try d.snapshotAlloc(std.testing.allocator);
    defer before.deinit();
    const applied_before = d.appliedCount();

    try std.testing.expectError(error.OutOfOrder, d.apply(MultiOp.init(&.{.{ .insert = bx }})));
    var after = try d.snapshotAlloc(std.testing.allocator);
    defer after.deinit();
    try expectSnapshotEq(&before, &after);
    try std.testing.expectEqual(applied_before, d.appliedCount());
    try expectRender(&d, "ay");

    // A unit is one node: mixed-rank / mixed-replica batches are malformed.
    var d2 = try Doc.init(std.testing.allocator, 1, 64);
    defer d2.deinit();
    _ = try d2.apply(MultiOp.init(&.{.{ .insert = base }}));
    var before2 = try d2.snapshotAlloc(std.testing.allocator);
    defer before2.deinit();
    try std.testing.expectError(
        error.InvalidOp,
        d2.apply(MultiOp.init(&.{ .{ .insert = cy }, .{ .insert = bx } })),
    );
    var after2 = try d2.snapshotAlloc(std.testing.allocator);
    defer after2.deinit();
    try expectSnapshotEq(&before2, &after2);
    try std.testing.expectEqual(@as(u32, 1), d2.appliedCount());
    try expectRender(&d2, "a");

    // Missing deps are reported before ordering (so the driver parks, not
    // unwinds, an op whose prerequisites have not arrived).
    var missing_dep = InsertOp{
        .id = .{ .replica = 2, .seq = 9 },
        .rank = 1,
        .anchor = null,
        .text = &[_]u16{'q'},
    };
    missing_dep.deps[0] = .{ .replica = 99, .seq = 1 };
    missing_dep.deps_len = 1;
    try std.testing.expectError(error.MissingDep, d.apply(MultiOp.init(&.{.{ .insert = missing_dep }})));

    // Redelivery of an already-applied earlier event is skipped, not rejected.
    try std.testing.expectEqual(@as(u32, 0), try d.apply(MultiOp.init(&.{.{ .insert = base }})));
}

test "snapshot boundary rejects events before its last applied key" {
    var a = try Doc.init(std.testing.allocator, 1, 64);
    defer a.deinit();
    const ins = try a.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    var tbuf: [4]Target = undefined;
    const hide = try a.localHide(1, 1, &tbuf); // rank 2

    var snap = try a.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();

    // A fresh replica can resume and mint a higher-rank local op.
    var restored = try Doc.fromSnapshot(std.testing.allocator, &snap, 2);
    defer restored.deinit();
    const next = try restored.localInsert(1, &[_]u16{'!'});
    try std.testing.expect(next.rank > hide.rank);
    try expectRender(&restored, "a!c");

    // A concurrent event from another replica with a lower key (rank 1) is
    // behind the snapshot boundary: the log for it is gone, so refuse.
    var other = try Doc.init(std.testing.allocator, 5, 64);
    defer other.deinit();
    _ = try other.apply(MultiOp.init(&.{.{ .insert = ins }}));
    const old = try other.localInsert(1, &[_]u16{'x'});
    // Force the test op back to rank 1 (a concurrent sibling of the base): it
    // is causally valid (depends on nothing) but sorts before the snapshot's
    // last key.
    const stale = InsertOp{
        .id = old.id,
        .rank = 1,
        .anchor = null,
        .text = &[_]u16{'x'},
    };
    try std.testing.expectError(
        error.OutOfOrder,
        restored.apply(MultiOp.init(&.{.{ .insert = stale }})),
    );
}

test "per-slot visibility history is recorded oldest-to-newest and restored" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c', 'd' });
    const b = doc.idAt(1) orelse return error.NoB;
    const c = doc.idAt(2) orelse return error.NoC;

    const hide_b = try doc.localHideTargets(&[_]Target{.{ .id = b, .len = 1 }}); // rank 2
    const show_b = try doc.localShow(&[_]Target{.{ .id = b, .len = 1 }}); // rank 3
    const hide_c = try doc.localHideTargets(&[_]Target{.{ .id = c, .len = 1 }}); // rank 4
    try expectRender(&doc, "abd");

    var snap = try doc.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    try std.testing.expectEqual(@as(usize, 5), snap.hist_off.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 1, 0, 1 }, snap.vis);

    // Slot 1 is 'b': hide_b then show_b, oldest first.
    const b_lo = snap.hist_off[1];
    const b_hi = snap.hist_off[2];
    try std.testing.expectEqual(@as(usize, 2), b_hi - b_lo);
    try std.testing.expectEqual(hide_b.id.seq, snap.hist_seq[b_lo]);
    try std.testing.expectEqual(hide_b.rank, snap.hist_rank[b_lo]);
    try std.testing.expectEqual(@as(u8, 0), snap.hist_vis[b_lo]);
    try std.testing.expectEqual(show_b.id.seq, snap.hist_seq[b_lo + 1]);
    try std.testing.expectEqual(show_b.rank, snap.hist_rank[b_lo + 1]);
    try std.testing.expectEqual(@as(u8, 1), snap.hist_vis[b_lo + 1]);

    // Slot 2 is 'c': one hide.
    try std.testing.expectEqual(@as(usize, 1), snap.hist_off[3] - snap.hist_off[2]);
    try std.testing.expectEqual(hide_c.id.seq, snap.hist_seq[snap.hist_off[2]]);
    // Slots 0 and 3 have no history.
    try std.testing.expectEqual(@as(usize, 0), snap.hist_off[1] - snap.hist_off[0]);
    try std.testing.expectEqual(@as(usize, 0), snap.hist_off[4] - snap.hist_off[3]);

    var restored = try Doc.fromSnapshot(std.testing.allocator, &snap, 9);
    defer restored.deinit();
    try expectRender(&restored, "abd");
    var restored_snap = try restored.snapshotAlloc(std.testing.allocator);
    defer restored_snap.deinit();
    try expectSnapshotStateEq(&snap, &restored_snap);
}

test "unified unapply crosses the snapshot boundary to every recorded prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();

    var ops = std.ArrayListUnmanaged(Op).empty;
    var snaps = std.ArrayListUnmanaged(Snapshot).empty;
    try snaps.append(aa, try doc.snapshotAlloc(aa));

    const T = struct {
        fn record(a: std.mem.Allocator, d: *Doc, o: *std.ArrayListUnmanaged(Op), op: Op, s: *std.ArrayListUnmanaged(Snapshot)) !void {
            try o.append(a, op);
            try s.append(a, try d.snapshotAlloc(a));
        }
    };

    const ins = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    try T.record(aa, &doc, &ops, .{ .insert = ins }, &snaps);
    const b = doc.idAt(1) orelse return error.NoB;
    const c = doc.idAt(2) orelse return error.NoC;

    const hide_b = try doc.localHideTargets(&[_]Target{.{ .id = b, .len = 1 }});
    try T.record(aa, &doc, &ops, .{ .hide = hide_b }, &snaps);

    const show_b = try doc.localShow(&[_]Target{.{ .id = b, .len = 1 }});
    try T.record(aa, &doc, &ops, .{ .show = show_b }, &snaps);

    const hide_c = try doc.localHideTargets(&[_]Target{.{ .id = c, .len = 1 }});
    try T.record(aa, &doc, &ops, .{ .hide = hide_c }, &snaps);

    const text = try aa.dupe(u16, &[_]u16{'Z'});
    const ins_z = try doc.localInsert(1, text);
    try T.record(aa, &doc, &ops, .{ .insert = ins_z }, &snaps);
    try expectRender(&doc, "aZb");

    const final_snap = snaps.items[snaps.items.len - 1];
    var target: usize = 0;
    while (target < snaps.items.len) : (target += 1) {
        var restored = try Doc.fromSnapshot(std.testing.allocator, &final_snap, 1);
        defer restored.deinit();
        try std.testing.expect(restored.historyPending());
        const diff: u32 = @intCast(ops.items.len - target);
        if (diff > 0) try std.testing.expectError(error.NeedHistory, restored.unapply(diff));
        try restored.loadHistory(ops.items);
        try std.testing.expect(!restored.historyPending());
        try std.testing.expectError(error.HistoryAlreadyLoaded, restored.loadHistory(ops.items));
        try std.testing.expectEqual(diff, try restored.unapply(diff));
        var derived = try restored.snapshotAlloc(aa);
        defer derived.deinit();
        try expectSnapshotStateEq(&snaps.items[target], &derived);
        try std.testing.expectEqual(@as(u32, @intCast(target)), restored.appliedCount());
    }

    // Leave only the first insert, then replay the suffix in order: the doc
    // must return state-for-state to the final snapshot.
    var replayed = try Doc.fromSnapshot(std.testing.allocator, &final_snap, 1);
    defer replayed.deinit();
    try replayed.loadHistory(ops.items);
    try std.testing.expectEqual(@as(u32, 4), try replayed.unapply(4));
    for (ops.items[1..]) |*op| _ = try replayed.apply(MultiOp.one(op));
    var replayed_snap = try replayed.snapshotAlloc(aa);
    defer replayed_snap.deinit();
    try expectSnapshotStateEq(&final_snap, &replayed_snap);

    // The post-unapply prefix target: born-visible slots, empty history.
    var d1 = try Doc.fromSnapshot(std.testing.allocator, &final_snap, 1);
    defer d1.deinit();
    try d1.loadHistory(ops.items);
    _ = try d1.unapply(4);
    var d1_snap = try d1.snapshotAlloc(aa);
    defer d1_snap.deinit();
    try expectSnapshotStateEq(&snaps.items[1], &d1_snap);
    try std.testing.expectEqual(@as(usize, 0), d1_snap.hist_seq.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 1, 1 }, d1_snap.vis);
    try expectRender(&d1, "abc");
}

test "unified unapply filters non-member ops and integrates a late concurrent op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var base_doc = try Doc.init(std.testing.allocator, 1, 64);
    defer base_doc.deinit();
    const base = try base_doc.localInsert(0, &[_]u16{'a'});

    // Three concurrent branches at the same rank: A (rep 2), B (rep 3, the
    // late op), C (rep 4). Canonical order is A, B, C.
    var a_doc = try Doc.init(std.testing.allocator, 2, 64);
    defer a_doc.deinit();
    _ = try a_doc.apply(MultiOp.init(&.{.{ .insert = base }}));
    const a = try a_doc.localInsert(1, &[_]u16{'A'});

    var b_doc = try Doc.init(std.testing.allocator, 3, 64);
    defer b_doc.deinit();
    _ = try b_doc.apply(MultiOp.init(&.{.{ .insert = base }}));
    const b = try b_doc.localInsert(1, &[_]u16{'B'});

    var c_doc = try Doc.init(std.testing.allocator, 4, 64);
    defer c_doc.deinit();
    _ = try c_doc.apply(MultiOp.init(&.{.{ .insert = base }}));
    const c = try c_doc.localInsert(1, &[_]u16{'C'});

    const all_ops = [_]Op{ .{ .insert = base }, .{ .insert = a }, .{ .insert = b }, .{ .insert = c } };

    // Snapshot S omitted B (not yet delivered): base, A, C.
    var s_doc = try Doc.init(std.testing.allocator, 5, 64);
    defer s_doc.deinit();
    _ = try s_doc.apply(MultiOp.init(&.{.{ .insert = base }}));
    _ = try s_doc.apply(MultiOp.init(&.{.{ .insert = a }}));
    _ = try s_doc.apply(MultiOp.init(&.{.{ .insert = c }}));
    const s_snap = try s_doc.snapshotAlloc(aa);

    // Full head applied A, B, C in canonical order.
    var full = try Doc.init(std.testing.allocator, 6, 64);
    defer full.deinit();
    for (&all_ops) |*op| _ = try full.apply(MultiOp.one(op));
    const full_snap = try full.snapshotAlloc(aa);

    var ba_doc = try Doc.init(std.testing.allocator, 7, 64);
    defer ba_doc.deinit();
    _ = try ba_doc.apply(MultiOp.init(&.{.{ .insert = base }}));
    _ = try ba_doc.apply(MultiOp.init(&.{.{ .insert = a }}));
    const ba_snap = try ba_doc.snapshotAlloc(aa);

    // loadHistory ignores the non-member B; membership comes from provenance.
    var restored = try Doc.fromSnapshot(std.testing.allocator, &s_snap, 9);
    defer restored.deinit();
    try restored.loadHistory(&all_ops);
    try std.testing.expectEqual(@as(u32, 3), restored.appliedCount());
    try std.testing.expectEqual(@as(u32, 1), try restored.unapply(1)); // C
    var without_c = try restored.snapshotAlloc(aa);
    defer without_c.deinit();
    try expectSnapshotStateEq(&ba_snap, &without_c);

    // Late B has a key inside S's range: unwind the suffix above B, apply B,
    // replay the suffix in global order. Result equals the full head.
    var late = try Doc.fromSnapshot(std.testing.allocator, &s_snap, 10);
    defer late.deinit();
    try late.loadHistory(&all_ops);
    try std.testing.expectError(error.OutOfOrder, late.apply(MultiOp.one(&all_ops[2])));
    try std.testing.expectEqual(@as(u32, 1), try late.unapply(1)); // C
    try std.testing.expectEqual(@as(u32, 1), try late.apply(MultiOp.one(&all_ops[2]))); // B
    try std.testing.expectEqual(@as(u32, 1), try late.apply(MultiOp.one(&all_ops[3]))); // C
    var late_snap = try late.snapshotAlloc(aa);
    defer late_snap.deinit();
    try expectSnapshotStateEq(&full_snap, &late_snap);

    // A log missing a snapshot event or repeating one is rejected.
    const dup_ops = [_]Op{ .{ .insert = base }, .{ .insert = a }, .{ .insert = c }, .{ .insert = base } };
    var broken = try Doc.fromSnapshot(std.testing.allocator, &s_snap, 11);
    defer broken.deinit();
    try std.testing.expectError(error.InvalidHistory, broken.loadHistory(all_ops[0..2]));
    try std.testing.expectError(error.InvalidHistory, broken.loadHistory(&dup_ops));
}

test "unapply leaves holes; the next snapshot compacts them away" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const ins = try doc.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    const b = doc.idAt(1) orelse return error.NoB;
    const hide = try doc.localHideTargets(&[_]Target{.{ .id = b, .len = 1 }});
    const z_text = try aa.dupe(u16, &[_]u16{'Z'});
    const ins_z = try doc.localInsert(1, z_text);
    try expectRender(&doc, "aZc");
    const final_snap = try doc.snapshotAlloc(aa);
    const ops = [_]Op{ .{ .insert = ins }, .{ .hide = hide }, .{ .insert = ins_z } };

    var restored = try Doc.fromSnapshot(std.testing.allocator, &final_snap, 1);
    defer restored.deinit();
    try restored.loadHistory(&ops);
    // The saved snapshot lists nodes in document order (a, Z, b, c), so the
    // last canonical event's slot is in the middle: detaching it leaves a hole.
    try std.testing.expectEqual(@as(u32, 1), try restored.unapply(1));
    try expectRender(&restored, "ac");
    try std.testing.expectEqual(@as(u32, 3), restored.totalLength());

    // A new edit allocates above the hole; the doc still reports live counts.
    const q_text = try aa.dupe(u16, &[_]u16{'Q'});
    _ = try restored.localInsert(0, q_text);
    try expectRender(&restored, "Qac");
    try std.testing.expectEqual(@as(u32, 4), restored.totalLength());

    // Snapshot walks the treap and drops the hole, so it is compact and
    // round-trips to the same state.
    var compact = try restored.snapshotAlloc(aa);
    defer compact.deinit();
    try std.testing.expectEqual(@as(usize, 4), compact.rank.len);
    var back = try Doc.fromSnapshot(std.testing.allocator, &compact, 2);
    defer back.deinit();
    try expectRender(&back, "Qac");
    var back_snap = try restored.snapshotAlloc(aa);
    defer back_snap.deinit();
    try expectSnapshotStateEq(&compact, &back_snap);
}

test "fromSnapshotForReplay and replayPreservingId rebase offline ops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    // Author replica 1 commits an insert, then (offline) creates more ops with
    // ids above the confirmed floor.
    var author = try Doc.init(std.testing.allocator, 1, 64);
    defer author.deinit();
    const ins = try author.localInsert(0, &[_]u16{ 'a', 'b', 'c' });
    const floor: u32 = author.next_seq - 1; // 3: insert run consumed seqs 1..3
    try std.testing.expectEqual(@as(u32, 3), floor);

    const committed = try author.snapshotAlloc(aa);

    const xt = try aa.dupe(u16, &[_]u16{'X'});
    const offline_ins = try author.localInsert(1, xt); // id (1,4), old rank 2
    const offline_hide = try author.localHideTargets(&[_]Target{.{ .id = offline_ins.id, .len = 1 }}); // id (1,5), old rank 3
    try expectRender(&author, "abc");

    // Head snapshot: committed state + a remote edit from replica 2 on top.
    var head = try Doc.fromSnapshot(std.testing.allocator, &committed, 2);
    defer head.deinit();
    const rt = try aa.dupe(u16, &[_]u16{'R'});
    _ = try head.localInsert(head.visibleLength(), rt); // id (2,1), rank 2
    const head_snap = try head.snapshotAlloc(aa);

    // Normal restore still refuses reusing replica 1 (it appears in the snapshot).
    try std.testing.expectError(error.ReplicaAlreadyUsed, Doc.fromSnapshot(std.testing.allocator, &head_snap, 1));
    // Replay seeding is strict: next_seq must be above every seq already used.
    try std.testing.expectError(error.InvalidNextSeq, Doc.fromSnapshotForReplay(std.testing.allocator, &head_snap, 1, floor));
    try std.testing.expectError(error.InvalidNextSeq, Doc.fromSnapshotForReplay(std.testing.allocator, &head_snap, 1, 0));

    var sandbox = try Doc.fromSnapshotForReplay(std.testing.allocator, &head_snap, 1, floor + 1);
    defer sandbox.deinit();
    try std.testing.expectEqual(floor + 1, sandbox.next_seq);

    const r1 = try sandbox.replayPreservingId(&.{ .insert = offline_ins });
    try std.testing.expect(r1.id().eql(offline_ins.id)); // id preserved
    try std.testing.expect(r1.insert.rank > offline_ins.rank); // clock recomputed
    try std.testing.expect(r1.insert.deps_len > 0);
    try std.testing.expectEqual(@as(u32, floor + 1), r1.insert.id.seq);

    const r2 = try sandbox.replayPreservingId(&.{ .hide = offline_hide });
    try std.testing.expect(r2.id().eql(offline_hide.id));
    try std.testing.expect(r2.hide.rank > r1.insert.rank);
    try std.testing.expectEqual(@as(u32, floor + 2), r2.hide.id.seq);
    try expectRender(&sandbox, "abcR");

    // Applying the emitted ops to a fresh replica from the same head must
    // reproduce the sandbox's state (same ids, ranks, history, frontier).
    var remote = try Doc.fromSnapshot(std.testing.allocator, &head_snap, 9);
    defer remote.deinit();
    _ = try remote.apply(MultiOp.one(&r1));
    _ = try remote.apply(MultiOp.one(&r2));
    const sand_snap = try sandbox.snapshotAlloc(aa);
    const remote_snap = try remote.snapshotAlloc(aa);
    try expectSnapshotStateEq(&sand_snap, &remote_snap);

    // Replay errors are atomic and leave next_seq untouched.
    var bad_anchor = InsertOp{
        .id = .{ .replica = 1, .seq = floor + 3 },
        .rank = 1,
        .anchor = .{ .replica = 9, .seq = 9 },
        .text = &[_]u16{'q'},
    };
    bad_anchor.deps_len = 0;
    var before = try sandbox.snapshotAlloc(aa);
    try std.testing.expectError(error.MissingAnchor, sandbox.replayPreservingId(&.{ .insert = bad_anchor }));
    var after = try sandbox.snapshotAlloc(aa);
    try expectSnapshotStateEq(&before, &after);
    try std.testing.expectEqual(@as(u32, floor + 3), sandbox.next_seq);

    var bad_target = VisOp{
        .id = .{ .replica = 1, .seq = floor + 3 },
        .rank = 1,
        .targets = &[_]Target{.{ .id = .{ .replica = 9, .seq = 9 }, .len = 1 }},
    };
    bad_target.deps_len = 0;
    try std.testing.expectError(error.MissingTarget, sandbox.replayPreservingId(&.{ .hide = bad_target }));

    var wrong_replica = InsertOp{
        .id = .{ .replica = 2, .seq = 9 },
        .rank = 1,
        .anchor = null,
        .text = &[_]u16{'q'},
    };
    wrong_replica.deps_len = 0;
    try std.testing.expectError(error.WrongReplica, sandbox.replayPreservingId(&.{ .insert = wrong_replica }));

    var wrong_seq = InsertOp{
        .id = .{ .replica = 1, .seq = floor + 9 },
        .rank = 1,
        .anchor = null,
        .text = &[_]u16{'q'},
    };
    wrong_seq.deps_len = 0;
    try std.testing.expectError(error.InvalidReplayId, sandbox.replayPreservingId(&.{ .insert = wrong_seq }));

    // Ensure `committed`/internal history data stays valid through arena teardown.
    var restored_author = try Doc.fromSnapshot(std.testing.allocator, &committed, 1);
    defer restored_author.deinit();
    try expectRender(&restored_author, "abc");
    _ = ins;
}

test "multi-op batches share one rank; canonical order is strict per-event key" {
    // A local multi-op batch is one event-graph node: every op shares its rank,
    // seq orders the ops inside it, and a concurrent multi-op unit sits as a
    // contiguous block of keys (same rank, replica tie-break, then seq).
    var base_doc = try Doc.init(std.testing.allocator, 1, 64);
    defer base_doc.deinit();
    _ = try base_doc.localInsert(0, &[_]u16{ 'a', 'b' });
    var base_snap = try base_doc.snapshotAlloc(std.testing.allocator);
    defer base_snap.deinit();

    var rep2 = try Doc.fromSnapshot(std.testing.allocator, &base_snap, 2);
    defer rep2.deinit();
    // Replica 2: insert X at start + hide original 'b'.
    var batch2: Doc.Batch = undefined;
    rep2.beginBatch(&batch2);
    defer rep2.abortBatch(&batch2);
    const ins2 = try rep2.insert(&batch2, 0, &[_]u16{'X'});
    var t2: [4]Target = undefined;
    const hide2 = try rep2.hide(&batch2, 1, 1, &t2);
    try std.testing.expectEqual(@as(u32, 2), ins2.rank);
    try std.testing.expectEqual(ins2.rank, hide2.rank);
    const unit2 = [2]Op{ .{ .insert = ins2 }, .{ .hide = hide2 } };
    try std.testing.expectEqual(@as(u32, 2), try rep2.commitBatch(&batch2));

    var rep3 = try Doc.fromSnapshot(std.testing.allocator, &base_snap, 3);
    defer rep3.deinit();
    // Replica 3: insert Y at start + hide original 'a'.
    var batch3: Doc.Batch = undefined;
    rep3.beginBatch(&batch3);
    defer rep3.abortBatch(&batch3);
    const ins3 = try rep3.insert(&batch3, 0, &[_]u16{'Y'});
    var t3: [4]Target = undefined;
    const hide3 = try rep3.hide(&batch3, 0, 1, &t3);
    const unit3 = [2]Op{ .{ .insert = ins3 }, .{ .hide = hide3 } };
    try std.testing.expectEqual(@as(u32, 2), try rep3.commitBatch(&batch3));

    // Unit blocks: every key in u2 (rank 2, replica 2) precedes every key in u3
    // (rank 2, replica 3), so unit order and strict op-key order agree.
    const k2_last = hide2.id;
    const k3_first = ins3.id;
    try std.testing.expectEqual(std.math.Order.lt, ids.compare(ins2.rank, ins2.id.seq, ins2.id.replica, ins3.rank, ins3.id.seq, ins3.id.replica));
    try std.testing.expectEqual(std.math.Order.lt, ids.compare(hide2.rank, k2_last.seq, k2_last.replica, ins3.rank, k3_first.seq, k3_first.replica));

    var ok = try Doc.fromSnapshot(std.testing.allocator, &base_snap, 9);
    defer ok.deinit();
    _ = try ok.apply(MultiOp.init(&unit2));
    _ = try ok.apply(MultiOp.init(&unit3));
    try std.testing.expectEqual(@as(u32, 2), ok.max_rank);

    // Reversed unit arrival is out of order (strict per-op ordering): the first
    // u2 op is behind u3's last key.
    var bad = try Doc.fromSnapshot(std.testing.allocator, &base_snap, 10);
    defer bad.deinit();
    _ = try bad.apply(MultiOp.init(&unit3));
    var before = try bad.snapshotAlloc(std.testing.allocator);
    defer before.deinit();
    try std.testing.expectError(error.OutOfOrder, bad.apply(MultiOp.init(&unit2)));
    var after = try bad.snapshotAlloc(std.testing.allocator);
    defer after.deinit();
    try expectSnapshotEq(&before, &after);
}

test "OOM while recording visibility history leaves the document unchanged" {
    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const a = fa.allocator();
        var doc = Doc.init(a, 1, 64) catch continue;
        defer doc.deinit();

        _ = doc.localInsert(0, &[_]u16{ 'a', 'b', 'c', 'd' }) catch continue;
        const before_vis = doc.visibleLength();
        const before_applied = doc.appliedCount();
        const before_hist = doc.hist_entries.items.len;

        const targets = [_]Target{.{ .id = .{ .replica = 1, .seq = 1 }, .len = 2 }};
        var hide = VisOp{
            .id = .{ .replica = 2, .seq = 1 },
            .rank = 2,
            .targets = &targets,
        };
        hide.deps[0] = .{ .replica = 1, .seq = 1 };
        hide.deps_len = 1;
        var hide_op: Op = .{ .hide = hide };

        if (doc.apply(MultiOp.one(&hide_op))) |n| {
            try std.testing.expectEqual(@as(u32, 1), n);
            try std.testing.expectEqual(@as(u32, 2), doc.visibleLength());
            try std.testing.expectEqual(@as(usize, 2), doc.hist_entries.items.len);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before_vis, doc.visibleLength());
            try std.testing.expectEqual(before_applied, doc.appliedCount());
            try std.testing.expectEqual(before_hist, doc.hist_entries.items.len);
            try std.testing.expectEqual(@as(u32, 1), doc.max_rank);
        }
    }
}

test "snapshot restore keeps dominated history events as applied for deps" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    _ = try doc.localInsert(0, &[_]u16{ 'a', 'b' });
    const b = doc.idAt(1) orelse return error.NoB;
    const hide_b = try doc.localHideTargets(&[_]Target{.{ .id = b, .len = 1 }}); // rank 2, id (1,3)
    _ = try doc.localInsert(doc.visibleLength(), &[_]u16{'c'}); // rank 3, depends on hide_b; hide_b is no longer frontier

    var snap = try doc.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    try std.testing.expectEqual(@as(u8, 0), snap.vis[2]); // doc order a, c, b; b hidden

    var restored = try Doc.fromSnapshot(std.testing.allocator, &snap, 9);
    defer restored.deinit();
    // A concurrent op depending on the dominated hide event must see it as
    // applied after restore (it is part of the snapshot's accepted fold).
    var dep_op = InsertOp{
        .id = .{ .replica = 9, .seq = 1 },
        .rank = 4,
        .anchor = .{ .replica = 1, .seq = 1 },
        .text = &[_]u16{'z'},
    };
    dep_op.deps[0] = hide_b.id;
    dep_op.deps_len = 1;
    _ = try restored.apply(MultiOp.init(&.{.{ .insert = dep_op }}));
    try std.testing.expect(restored.isApplied(hide_b.id));
    try expectRender(&restored, "azc");
}

test "fromSnapshot refuses a replica that appears only in dominated history" {
    var base_doc = try Doc.init(std.testing.allocator, 1, 64);
    defer base_doc.deinit();
    const base = try base_doc.localInsert(0, &[_]u16{ 'a', 'b' });
    const b_id = EventId{ .replica = 1, .seq = 2 };

    // Replica 2 hides b (rank 2), then replica 3 shows b (rank 3, depends on the
    // hide): hide_b is dominated — in replica 2's history but neither a node nor
    // a frontier head.
    var r2 = try Doc.init(std.testing.allocator, 2, 64);
    defer r2.deinit();
    _ = try r2.apply(MultiOp.init(&.{.{ .insert = base }}));
    const hide = try r2.localHideTargets(&[_]Target{.{ .id = b_id, .len = 1 }});

    var r3 = try Doc.init(std.testing.allocator, 3, 64);
    defer r3.deinit();
    _ = try r3.apply(MultiOp.init(&.{.{ .insert = base }}));
    _ = try r3.apply(MultiOp.init(&.{.{ .hide = hide }}));
    _ = try r3.localShow(&[_]Target{.{ .id = b_id, .len = 1 }});

    var snap = try r3.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    try std.testing.expectEqual(@as(u8, 1), snap.vis[1]); // show wins
    try std.testing.expectEqual(@as(usize, 2), snap.hist_replica.len);
    // The losing replica id exists only in history, not in nodes or version.
    for (snap.version) |v| try std.testing.expect(v.replica != 2);
    for (snap.replica) |r| try std.testing.expect(r != 2);

    try std.testing.expectError(error.ReplicaAlreadyUsed, Doc.fromSnapshot(std.testing.allocator, &snap, 2));
    // A fresh replica is still fine.
    var fresh = try Doc.fromSnapshot(std.testing.allocator, &snap, 9);
    defer fresh.deinit();
    try expectRender(&fresh, "ab");
}

test "a unit rejects mixed ranks, replicas or decreasing seq" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const base = try doc.localInsert(0, &[_]u16{'a'});
    var before = try doc.snapshotAlloc(std.testing.allocator);
    defer before.deinit();

    var a = InsertOp{ .id = .{ .replica = 2, .seq = 1 }, .rank = 2, .anchor = base.id, .text = &[_]u16{'x'} };
    a.deps[0] = base.id;
    a.deps_len = 1;
    var b = InsertOp{ .id = .{ .replica = 2, .seq = 2 }, .rank = 3, .anchor = a.id, .text = &[_]u16{'y'} };
    b.deps[0] = a.id;
    b.deps_len = 1;
    // Mixed rank.
    try std.testing.expectError(error.InvalidOp, doc.apply(MultiOp.init(&.{ .{ .insert = a }, .{ .insert = b } })));

    // Mixed replica (same rank).
    b.rank = 2;
    b.id.replica = 3;
    try std.testing.expectError(error.InvalidOp, doc.apply(MultiOp.init(&.{ .{ .insert = a }, .{ .insert = b } })));

    // Same replica/rank but decreasing seq.
    b.id.replica = 2;
    b.id.seq = 0;
    b.deps_len = 0;
    try std.testing.expectError(error.InvalidOp, doc.apply(MultiOp.init(&.{ .{ .insert = a }, .{ .insert = b } })));

    var after = try doc.snapshotAlloc(std.testing.allocator);
    defer after.deinit();
    try expectSnapshotEq(&before, &after);
}

test "replayUnitPreservingIds rebases a multi-op unit with one shared rank" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var author = try Doc.init(std.testing.allocator, 1, 64);
    defer author.deinit();
    _ = try author.localInsert(0, &[_]u16{ 'a', 'b' });
    const floor_next = author.next_seq; // 3: committed insert consumed seqs 1..2
    const committed = try author.snapshotAlloc(aa);

    // Offline multi-op unit: insert X after a + hide original b.
    var batch: Doc.Batch = undefined;
    author.beginBatch(&batch);
    defer author.abortBatch(&batch);
    const ins_x = try author.insert(&batch, 1, &[_]u16{'X'});
    var tbuf: [4]Target = undefined;
    const hide_b = try author.hide(&batch, 1, 1, &tbuf);
    try std.testing.expectEqual(@as(u32, 2), ins_x.rank);
    try std.testing.expectEqual(ins_x.rank, hide_b.rank);
    const old_unit = [_]Op{ .{ .insert = ins_x }, .{ .hide = hide_b } };
    try std.testing.expectEqual(@as(u32, 2), try author.commitBatch(&batch));

    // Head snapshot: committed state plus a remote edit from replica 2.
    var head = try Doc.fromSnapshot(std.testing.allocator, &committed, 2);
    defer head.deinit();
    const rt = try aa.dupe(u16, &[_]u16{'R'});
    _ = try head.localInsert(head.visibleLength(), rt);
    const head_snap = try head.snapshotAlloc(aa);

    var sandbox = try Doc.fromSnapshotForReplay(std.testing.allocator, &head_snap, 1, floor_next);
    defer sandbox.deinit();

    // Whole-unit replay: ids preserved, one shared fresh rank, fresh deps.
    const replayed = try sandbox.replayUnitPreservingIds(aa, &old_unit);
    try std.testing.expectEqual(@as(usize, 2), replayed.len);
    try std.testing.expect(replayed[0].id().eql(ins_x.id));
    try std.testing.expect(replayed[1].id().eql(hide_b.id));
    try std.testing.expectEqual(replayed[0].rank(), replayed[1].rank());
    try std.testing.expect(replayed[0].rank() > ins_x.rank);
    try std.testing.expect(replayed[0].insert.deps_len > 0);
    try std.testing.expectEqual(@as(u32, floor_next + 2), sandbox.next_seq);

    // Applying the replayed unit as one MultiOp to a fresh replica from the head
    // reproduces the sandbox state.
    var remote = try Doc.fromSnapshot(std.testing.allocator, &head_snap, 9);
    defer remote.deinit();
    try std.testing.expectEqual(@as(u32, 2), try remote.apply(MultiOp.init(replayed)));
    const sand_snap = try sandbox.snapshotAlloc(aa);
    const rem_snap = try remote.snapshotAlloc(aa);
    try expectSnapshotStateEq(&sand_snap, &rem_snap);

    // Atomic unit errors leave next_seq and state untouched.
    const before_sandbox = try sandbox.snapshotAlloc(aa);
    const short = [_]Op{.{ .insert = ins_x }};
    _ = try std.testing.expectError(error.InvalidReplayId, sandbox.replayUnitPreservingIds(aa, &short));
    var bad_rank = [_]Op{ old_unit[0], old_unit[1] };
    bad_rank[1].hide.rank += 1;
    try std.testing.expectError(error.InvalidOp, sandbox.replayUnitPreservingIds(aa, &bad_rank));
    try std.testing.expectEqual(@as(u32, floor_next + 2), sandbox.next_seq);

    var wrong_replica = old_unit;
    wrong_replica[0].insert.id.replica = 2;
    wrong_replica[1].hide.id.replica = 2;
    try std.testing.expectError(error.WrongReplica, sandbox.replayUnitPreservingIds(aa, &wrong_replica));

    // Mid-unit failure (second op's target missing) rolls back the first op and
    // leaves next_seq untouched.
    var bad_anchor = InsertOp{
        .id = .{ .replica = 1, .seq = sandbox.next_seq },
        .rank = 3,
        .anchor = .{ .replica = 9, .seq = 9 },
        .text = &[_]u16{'q'},
    };
    bad_anchor.deps_len = 0;
    try std.testing.expectError(
        error.MissingAnchor,
        sandbox.replayUnitPreservingIds(aa, &[_]Op{.{ .insert = bad_anchor }}),
    );
    var mid_fail_ins = InsertOp{
        .id = .{ .replica = 1, .seq = sandbox.next_seq },
        .rank = 3,
        .anchor = null,
        .text = &[_]u16{'q'},
    };
    mid_fail_ins.deps_len = 0;
    const missing_target = [_]Target{.{ .id = .{ .replica = 9, .seq = 9 }, .len = 1 }};
    var mid_fail_hide = VisOp{
        .id = .{ .replica = 1, .seq = sandbox.next_seq + 1 },
        .rank = 3,
        .targets = &missing_target,
    };
    mid_fail_hide.deps[0] = mid_fail_ins.id;
    mid_fail_hide.deps_len = 1;
    try std.testing.expectError(
        error.MissingTarget,
        sandbox.replayUnitPreservingIds(aa, &[_]Op{ .{ .insert = mid_fail_ins }, .{ .hide = mid_fail_hide } }),
    );
    try std.testing.expectEqual(@as(u32, floor_next + 2), sandbox.next_seq);

    const after_sandbox = try sandbox.snapshotAlloc(aa);
    try expectSnapshotStateEq(&before_sandbox, &after_sandbox);
}

test "unit shape rejects seqs inside an insert run or leaving holes" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const base = try doc.localInsert(0, &[_]u16{'a'});
    var before = try doc.snapshotAlloc(std.testing.allocator);
    defer before.deinit();

    // Insert occupies seqs 1..3 (len 3); a second op at event seq 2 lands
    // inside that span and would corrupt the dense id index.
    var ins = InsertOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 2,
        .anchor = base.id,
        .text = &[_]u16{ 'x', 'y', 'z' },
    };
    ins.deps[0] = base.id;
    ins.deps_len = 1;
    const bad_targets = [_]Target{.{ .id = base.id, .len = 1 }};
    var hide = VisOp{
        .id = .{ .replica = 2, .seq = 2 },
        .rank = 2,
        .targets = &bad_targets,
    };
    hide.deps[0] = ins.id;
    hide.deps_len = 1;
    try std.testing.expectError(error.InvalidOp, doc.apply(MultiOp.init(&.{ .{ .insert = ins }, .{ .hide = hide } })));
    // A duplicate frame inside one unit is malformed too (redelivery is the
    // whole payload / an applied prefix, not repeated frames).
    try std.testing.expectError(error.InvalidOp, doc.apply(MultiOp.init(&.{ .{ .insert = ins }, .{ .insert = ins } })));

    // A hole in the unit's seqs (1, then 3 leaving 2 unused) is also invalid:
    // the space is dense per replica and the hole would be unfillable.
    var second = InsertOp{
        .id = .{ .replica = 2, .seq = 3 },
        .rank = 2,
        .anchor = base.id,
        .text = &[_]u16{'z'},
    };
    second.deps[0] = ins.id;
    second.deps_len = 1;
    try std.testing.expectError(error.InvalidOp, doc.apply(MultiOp.init(&.{ .{ .insert = ins }, .{ .insert = second } })));

    var after = try doc.snapshotAlloc(std.testing.allocator);
    defer after.deinit();
    try expectSnapshotEq(&before, &after);
    try std.testing.expectEqual(@as(u32, 0), doc.slotOf(2, 1));
    try std.testing.expectEqual(@as(u32, 0), doc.slotOf(2, 2));
}

test "skipUnit folds a rejected unit as a contentless ghost" {
    var writer = try Doc.init(std.testing.allocator, 1, 64);
    defer writer.deinit();
    const op_a = try writer.localInsert(0, &[_]u16{'a'});
    const op_b = try writer.localInsert(1, &[_]u16{'b'});

    var peer = try Doc.init(std.testing.allocator, 3, 64);
    defer peer.deinit();
    _ = try peer.apply(MultiOp.init(&.{.{ .insert = op_a }}));
    _ = try peer.apply(MultiOp.init(&.{.{ .insert = op_b }}));
    const op_c = try peer.localInsert(0, &[_]u16{'c'});
    try std.testing.expect(op_c.deps_len == 1);
    try std.testing.expect(op_c.deps[0].eql(op_b.id));

    var doc = try Doc.init(std.testing.allocator, 9, 64);
    defer doc.deinit();
    _ = try doc.apply(MultiOp.init(&.{.{ .insert = op_a }}));
    try std.testing.expectEqual(@as(u32, 1), try doc.skipUnit(MultiOp.init(&.{.{ .insert = op_b }})));
    try expectRender(&doc, "a");
    try std.testing.expect(doc.isApplied(op_b.id));
    // Redelivery of a skipped unit is a no-op.
    try std.testing.expectEqual(@as(u32, 0), try doc.skipUnit(MultiOp.init(&.{.{ .insert = op_b }})));
    // A unit whose dep is the skipped event still applies.
    try std.testing.expectEqual(@as(u32, 1), try doc.apply(MultiOp.init(&.{.{ .insert = op_c }})));
    try expectRender(&doc, "ca");

    // A rejected unit still has to be in canonical order and have its deps.
    const stale = InsertOp{
        .id = .{ .replica = 1, .seq = 99 },
        .rank = 1,
        .anchor = null,
        .text = &[_]u16{'z'},
    };
    try std.testing.expectError(error.OutOfOrder, doc.skipUnit(MultiOp.init(&.{.{ .insert = stale }})));
    var orphan = InsertOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 99,
        .anchor = null,
        .text = &[_]u16{'z'},
    };
    orphan.deps[0] = .{ .replica = 77, .seq = 1 };
    orphan.deps_len = 1;
    try std.testing.expectError(error.MissingDep, doc.skipUnit(MultiOp.init(&.{.{ .insert = orphan }})));
}

test "an op anchored to rejected content is folded as a ghost too" {
    var writer = try Doc.init(std.testing.allocator, 1, 64);
    defer writer.deinit();
    const op_a = try writer.localInsert(0, &[_]u16{'a'});
    const op_b = try writer.localInsert(1, &[_]u16{'b'});

    var child_writer = try Doc.init(std.testing.allocator, 2, 64);
    defer child_writer.deinit();
    _ = try child_writer.apply(MultiOp.init(&.{.{ .insert = op_a }}));
    _ = try child_writer.apply(MultiOp.init(&.{.{ .insert = op_b }}));
    const op_child = try child_writer.localInsert(2, &[_]u16{'x'}); // anchored to 'b'

    var doc = try Doc.init(std.testing.allocator, 9, 64);
    defer doc.deinit();
    _ = try doc.apply(MultiOp.init(&.{.{ .insert = op_a }}));
    _ = try doc.skipUnit(MultiOp.init(&.{.{ .insert = op_b }}));
    try expectRender(&doc, "a");
    // Its anchor is a rejected char: the child folds as a ghost, not an error.
    try std.testing.expectEqual(@as(u32, 1), try doc.apply(MultiOp.init(&.{.{ .insert = op_child }})));
    try expectRender(&doc, "a");
    try std.testing.expect(doc.isApplied(op_child.id));
}

test "unapply unwinds a skipped event and restores the frontier" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const a = try doc.localInsert(0, &[_]u16{'a'});
    var op = InsertOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 2,
        .anchor = null,
        .text = &[_]u16{'z'},
    };
    op.deps[0] = a.id;
    op.deps_len = 1;
    try std.testing.expectEqual(@as(u32, 1), try doc.skipUnit(MultiOp.init(&.{.{ .insert = op }})));
    try expectRender(&doc, "a"); // the ghost adds no content

    try std.testing.expectEqual(@as(u32, 1), try doc.unapply(1));
    try expectRender(&doc, "a");
    try std.testing.expect(!doc.isApplied(op.id));
    try std.testing.expect(doc.frontierContains(a.id.key()));

    // Re-skipping after the unwind works, and unwinding past it unwinds the
    // insert it displaced too.
    try std.testing.expectEqual(@as(u32, 1), try doc.skipUnit(MultiOp.init(&.{.{ .insert = op }})));
    try expectRender(&doc, "a");
    try std.testing.expectEqual(@as(u32, 2), try doc.unapply(2));
    try expectRender(&doc, "");
}

test "a snapshot carries skipped events so deps and ordering survive a restore" {
    var writer = try Doc.init(std.testing.allocator, 1, 64);
    defer writer.deinit();
    const op_a = try writer.localInsert(0, &[_]u16{'a'});
    const op_b = try writer.localInsert(1, &[_]u16{'b'});

    var peer = try Doc.init(std.testing.allocator, 3, 64);
    defer peer.deinit();
    _ = try peer.apply(MultiOp.init(&.{.{ .insert = op_a }}));
    _ = try peer.apply(MultiOp.init(&.{.{ .insert = op_b }}));
    const op_c = try peer.localInsert(0, &[_]u16{'c'});

    var doc = try Doc.init(std.testing.allocator, 9, 64);
    defer doc.deinit();
    _ = try doc.apply(MultiOp.init(&.{.{ .insert = op_a }}));
    _ = try doc.skipUnit(MultiOp.init(&.{.{ .insert = op_b }}));

    var snap = try doc.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap.skip_replica.len);
    try std.testing.expectEqual(@as(u32, 1), snap.skip_len[0]);

    var restored = try Doc.fromSnapshot(std.testing.allocator, &snap, 4);
    defer restored.deinit();
    try expectRender(&restored, "a");
    try std.testing.expect(restored.isApplied(op_b.id));
    try std.testing.expectEqual(@as(u32, 1), try restored.apply(MultiOp.init(&.{.{ .insert = op_c }})));
    try expectRender(&restored, "ca");

    // A fresh snapshot of the restored fold still carries the skip.
    var snap2 = try restored.snapshotAlloc(std.testing.allocator);
    defer snap2.deinit();
    try std.testing.expectEqual(@as(usize, 1), snap2.skip_replica.len);
}

test "loadHistory accepts a snapshot with a skipped event and unwinds it" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const op_a = try doc.localInsert(0, &[_]u16{'a'});
    var op_b = InsertOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 2,
        .anchor = null,
        .text = &[_]u16{'b'},
    };
    op_b.deps[0] = op_a.id;
    op_b.deps_len = 1;
    try std.testing.expectEqual(@as(u32, 1), try doc.skipUnit(MultiOp.init(&.{.{ .insert = op_b }})));
    try expectRender(&doc, "a");

    var snap = try doc.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();
    var restored = try Doc.fromSnapshot(std.testing.allocator, &snap, 5);
    defer restored.deinit();
    try expectRender(&restored, "a");
    // The origin payloads: only 'a' has content; the skip is synthesized from
    // the snapshot's skip records.
    try restored.loadHistory(&[_]Op{.{ .insert = op_a }});
    try std.testing.expectEqual(@as(u32, 1), try restored.unapply(1)); // the skip
    try expectRender(&restored, "a");
    try std.testing.expectEqual(@as(u32, 1), try restored.unapply(1)); // the insert
    try expectRender(&restored, "");
}

test "resuming restore as a replica whose only event is a skipped insert run resumes past its seqs" {
    var writer = try Doc.init(std.testing.allocator, 1, 64);
    defer writer.deinit();
    const op_a = try writer.localInsert(0, &[_]u16{'a'});
    var writer2 = try Doc.init(std.testing.allocator, 2, 64);
    defer writer2.deinit();
    const op_b = try writer2.localInsert(0, &[_]u16{ 'x', 'y', 'z' }); // seq 1, len 3
    try std.testing.expectEqual(@as(u32, 1), op_b.id.seq);
    try std.testing.expectEqual(@as(usize, 3), op_b.text.len);

    var doc = try Doc.init(std.testing.allocator, 9, 64);
    defer doc.deinit();
    _ = try doc.apply(MultiOp.init(&.{.{ .insert = op_a }}));
    try std.testing.expectEqual(@as(u32, 1), try doc.skipUnit(MultiOp.init(&.{.{ .insert = op_b }})));

    var snap = try doc.snapshotAlloc(std.testing.allocator);
    defer snap.deinit();

    // Strict restore still refuses a replica that only appears as a ghost.
    try std.testing.expectError(error.ReplicaAlreadyUsed, Doc.fromSnapshot(std.testing.allocator, &snap, 2));

    // ... including when a later event from another replica supersedes the
    // ghost, so replica 2 is no longer a frontier head and appears in no node,
    // history or version entry — only in the skip records.
    var writer3 = try Doc.init(std.testing.allocator, 3, 64);
    defer writer3.deinit();
    _ = try writer3.apply(MultiOp.init(&.{.{ .insert = op_a }}));
    _ = try writer3.apply(MultiOp.init(&.{.{ .insert = op_b }}));
    const op_c = try writer3.localInsert(0, &[_]u16{'c'});
    try std.testing.expectEqual(@as(u32, 1), try doc.apply(MultiOp.init(&.{.{ .insert = op_c }})));
    var snap2 = try doc.snapshotAlloc(std.testing.allocator);
    defer snap2.deinit();
    var ghost_only = false;
    for (snap2.skip_replica) |r| {
        if (r == 2) ghost_only = true;
    }
    try std.testing.expect(ghost_only);
    var in_version = false;
    for (snap2.version) |v| {
        if (v.replica == 2) in_version = true;
    }
    try std.testing.expect(!in_version);
    try std.testing.expectError(error.ReplicaAlreadyUsed, Doc.fromSnapshot(std.testing.allocator, &snap2, 2));

    // Resuming restore as replica 2 must resume past the whole skipped run
    // (seqs 1..3), or the next local op would collide with the ghost and be
    // dropped as redelivery.
    var restored = try Doc.fromSnapshotResuming(std.testing.allocator, &snap, 2);
    defer restored.deinit();
    try std.testing.expectEqual(@as(u32, 4), restored.next_seq);
    const next = try restored.localInsert(1, &[_]u16{'q'});
    try std.testing.expectEqual(@as(u16, 2), next.id.replica);
    try std.testing.expectEqual(@as(u32, 4), next.id.seq);
    try std.testing.expectEqual(@as(u32, 2), restored.visibleLength());
}

test "an op anchored inside a skipped insert run folds as a ghost" {
    var writer = try Doc.init(std.testing.allocator, 1, 64);
    defer writer.deinit();
    const op_a = try writer.localInsert(0, &[_]u16{'a'});
    const run = try writer.localInsert(1, &[_]u16{ 'x', 'y', 'z' });
    try std.testing.expectEqual(@as(usize, 3), run.text.len);

    var child_writer = try Doc.init(std.testing.allocator, 2, 64);
    defer child_writer.deinit();
    _ = try child_writer.apply(MultiOp.init(&.{.{ .insert = op_a }}));
    _ = try child_writer.apply(MultiOp.init(&.{.{ .insert = run }}));
    // In "axyz", inserting at 3 anchors to 'y' — the middle char of the run.
    const child = try child_writer.localInsert(3, &[_]u16{'Q'});
    try std.testing.expect(child.anchor != null);
    try std.testing.expectEqual(run.id.seq + 1, child.anchor.?.seq);

    var doc = try Doc.init(std.testing.allocator, 9, 64);
    defer doc.deinit();
    _ = try doc.apply(MultiOp.init(&.{.{ .insert = op_a }}));
    _ = try doc.skipUnit(MultiOp.init(&.{.{ .insert = run }}));
    try expectRender(&doc, "a");
    // Anchored into the skipped run: folds as a ghost via the dense index
    // check, not a MissingAnchor error.
    try std.testing.expectEqual(@as(u32, 1), try doc.apply(MultiOp.init(&.{.{ .insert = child }})));
    try expectRender(&doc, "a");
}

test "undo and redo skip past a rejected unit" {
    var doc = try Doc.init(std.testing.allocator, 1, 64);
    defer doc.deinit();
    const own_a = try doc.localInsert(0, &[_]u16{'a'});
    var ghost = InsertOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 2,
        .anchor = null,
        .text = &[_]u16{'z'},
    };
    ghost.deps[0] = own_a.id;
    ghost.deps_len = 1;
    try std.testing.expectEqual(@as(u32, 1), try doc.skipUnit(MultiOp.init(&.{.{ .insert = ghost }})));
    const own_b = try doc.localInsert(1, &[_]u16{'b'});

    // The newest own unit is 'b'; the rejected unit is walked past, never undone.
    var step1 = (try doc.undoOp(null)) orelse return error.NoUndo;
    defer doc.freeStep(&step1);
    try std.testing.expect(step1.cursor != null);
    try std.testing.expect(step1.cursor.?.eql(own_b.id));

    // Undoing below that cursor skips the rejected unit and lands on 'a'.
    var step2 = (try doc.undoOp(step1.cursor)) orelse return error.NoUndo2;
    defer doc.freeStep(&step2);
    try std.testing.expect(step2.cursor.?.eql(own_a.id));
    const hidden = switch (step2.ops[0]) {
        .hide => |h| h.targets[0].id,
        else => return error.NotHide,
    };
    try std.testing.expect(hidden.eql(own_a.id));

    // Redo from 'a' walks forward to 'b' across the rejected unit too.
    var redone = (try doc.redoOp(step2.cursor)) orelse return error.NoRedo;
    defer doc.freeStep(&redone);
    try std.testing.expect(redone.cursor != null);
    try std.testing.expect(redone.cursor.?.eql(own_b.id));
}
