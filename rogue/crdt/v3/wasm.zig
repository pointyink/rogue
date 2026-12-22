//! The v3 wasm ABI. A separate module and a separate artifact from v2's
//! `crdt/wasm.zig`, so v2's exports, its committed base64 module and its
//! `wasm-check` are untouched.
//!
//! Shape, deliberately the same discipline as v2:
//!   * one static input buffer and one static output buffer, both aligned, so
//!     nothing is allocated across the JS boundary and no pointer into linear
//!     memory is ever handed back;
//!   * JS writes bytes/text into `in_buf` via `v3_in_ptr()` and reads results
//!     from `v3_out_ptr()` immediately, copying anything it keeps (a wasm
//!     `memory.grow` detaches existing views);
//!   * ids cross as packed u64 `(replica << 32) | seq`, 0 = none.
//!
//! `v3_apply` takes a *payload*: units concatenated in serialized order,
//! applied as one MultiOp, all-or-nothing. `v3_insert`/`v3_hide`/`v3_show`
//! add a local op to the open batch (or, outside a batch, apply it immediately
//! and write its encoded unit to `out_buf`).

const std = @import("std");
const builtin = @import("builtin");
const doc_mod = @import("doc.zig");
const codec = @import("codec.zig");
const snapshot_codec = @import("snapshot_codec.zig");

const Doc = doc_mod.Doc;
const MultiOp = doc_mod.MultiOp;
const Op = doc_mod.Op;
const EventId = doc_mod.EventId;
const Target = doc_mod.Target;

/// Status codes. Negative is an error; non-negative is a count or byte length
/// (each export documents which).
pub const E_INVALID: i32 = -1;
pub const E_MISSING_DEP: i32 = -2;
pub const E_MISSING_ANCHOR: i32 = -3;
pub const E_MISSING_TARGET: i32 = -4;
pub const E_OOM: i32 = -5;
pub const E_STATE: i32 = -6;
pub const E_OVERFLOW: i32 = -7;
pub const E_UNKNOWN_ID: i32 = -8;
pub const E_INVALID_RANGE: i32 = -9;
pub const E_TOO_MANY_DEPS: i32 = -10;
pub const E_TOO_MANY_OPS: i32 = -11;
pub const E_SEQ_OUT_OF_RANGE: i32 = -12;
pub const E_BAD_UNWIND: i32 = -13;
pub const E_OUT_OF_ORDER: i32 = -14;
pub const E_NEED_HISTORY: i32 = -15;
pub const E_INVALID_HISTORY: i32 = -16;

/// 1 MB of payload (or UTF-16 text) in, 8 MB of render/snapshot out. Both are
/// static pages of linear memory, so `v3_used_bytes` excludes them, exactly
/// like v2's `rogue_used_bytes` caveat.
const in_cap: usize = 1 << 20;
const out_cap: usize = 8 << 20;

var in_buf: [in_cap]u8 align(8) = undefined;
var out_buf: [out_cap]u8 align(8) = undefined;

/// Growable blob buffer for snapshot / restore / history payloads, which are
/// much larger than the fixed op buffers at scale (a 1M-char snapshot is ~17 MB).
/// Allocated on demand from the raw allocator (not the counting document
/// allocator, so `v3_used_bytes` stays document memory). JS writes/reads it via
/// `v3_snap_ptr()`; it is reused across calls and freed on init/deinit.
const raw_alloc = if (builtin.target.cpu.arch.isWasm())
    std.heap.wasm_allocator
else
    std.heap.page_allocator;
var snap_buf: ?[]align(8) u8 = null;

fn ensureSnapCap(len: usize) bool {
    if (len == 0) return false;
    if (snap_buf) |b| if (b.len >= len) return true;
    if (snap_buf) |b| {
        raw_alloc.free(b);
        snap_buf = null;
    }
    const b = raw_alloc.alignedAlloc(u8, .@"8", len) catch return false;
    snap_buf = b;
    return true;
}

fn freeSnap() void {
    if (snap_buf) |b| {
        raw_alloc.free(b);
        snap_buf = null;
    }
}

var doc: ?*Doc = null;
var out_len: u32 = 0;

var last_cursor: u64 = 0;

/// The open local-edit batch (`Doc.Batch`), applied as one MultiOp by
/// `v3_commit_batch` — the same call remote payloads use. Text and target
/// buffers are arena-allocated because `in_buf` is reused between calls in the
/// batch; dropping the arena and the batch aborts without touching the document.
var batch_on = false;
var batch: Doc.Batch = undefined;
var batch_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);

/// Counts live bytes so the host can report real CRDT memory instead of
/// `memory.buffer.byteLength`, which over-reports by the static buffers.
const Counting = struct {
    child: std.mem.Allocator,
    live: u64 = 0,

    fn init(child: std.mem.Allocator) Counting {
        return .{ .child = child };
    }

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.live += len;
        return p;
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(buf, alignment, new_len, ra)) return false;
        self.live = self.live - buf.len + new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(buf, alignment, new_len, ra) orelse return null;
        self.live = self.live - buf.len + new_len;
        return p;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.live -= buf.len;
        self.child.rawFree(buf, alignment, ra);
    }
};

var counting = Counting.init(if (builtin.target.cpu.arch.isWasm())
    std.heap.wasm_allocator
else
    std.heap.page_allocator);

/// Bumped per export call; the arena keeps its capacity, so a call loop does
/// not re-grow memory.
var arena = std.heap.ArenaAllocator.init(counting.allocator());

fn status(err: anyerror) i32 {
    return switch (err) {
        error.MissingDep => E_MISSING_DEP,
        error.MissingAnchor => E_MISSING_ANCHOR,
        error.MissingTarget => E_MISSING_TARGET,
        error.OutOfOrder => E_OUT_OF_ORDER,
        error.OutOfMemory => E_OOM,
        // A backlog past SEQ_WINDOW is a resync signal, not memory exhaustion.
        error.SeqOutOfRange => E_SEQ_OUT_OF_RANGE,
        error.UnknownId => E_UNKNOWN_ID,
        error.InvalidRange => E_INVALID_RANGE,
        error.TooManyDeps => E_TOO_MANY_DEPS,
        // A local target buffer that was too small, not a frontier ceiling.
        error.TooManyTargets => E_OVERFLOW,
        error.TooManyOps => E_TOO_MANY_OPS,
        error.NeedHistory => E_NEED_HISTORY,
        error.InvalidHistory, error.HistoryAlreadyLoaded => E_INVALID_HISTORY,
        error.InvalidUnapply => E_BAD_UNWIND,
        else => E_INVALID,
    };
}

fn packId(id: EventId) u64 {
    return (@as(u64, id.replica) << 32) | id.seq;
}

fn unpackId(id: u64) ?EventId {
    const replica: u16 = @truncate(id >> 32);
    const seq: u32 = @truncate(id);
    if (replica == 0 or seq == 0) return null;
    return .{ .replica = replica, .seq = seq };
}

// ── module and buffers ─────────────────────────────────────────────────────

export fn v3_in_ptr() [*]u8 {
    return &in_buf;
}

export fn v3_out_ptr() [*]u8 {
    return &out_buf;
}

export fn v3_in_cap() u32 {
    return in_cap;
}

export fn v3_out_cap() u32 {
    return out_cap;
}

/// Current output length in bytes, set by the last export that wrote output.
export fn v3_out_len() u32 {
    return out_len;
}

/// Pointer to the growable snapshot/history buffer (0 when none is allocated).
export fn v3_snap_ptr() u32 {
    if (snap_buf) |b| return @intCast(@intFromPtr(b.ptr));
    return 0;
}

export fn v3_snap_cap() u32 {
    if (snap_buf) |b| return @intCast(b.len);
    return 0;
}

/// Ensure the snapshot/history buffer can hold `len` bytes. Returns 0 on
/// success, E_INVALID for zero, E_OOM when linear memory cannot grow.
export fn v3_snap_reserve(len: u32) i32 {
    if (len == 0) return E_INVALID;
    if (!ensureSnapCap(len)) return E_OOM;
    return 0;
}

/// Serialize the full document into the growable snapshot buffer and return its
/// byte length. Unlike `v3_snapshot`, this is not bounded by `out_cap`.
export fn v3_snapshot_dyn() i32 {
    const d = doc orelse return E_STATE;
    if (batch_on) return E_STATE;
    var tmp = std.heap.ArenaAllocator.init(counting.allocator());
    defer tmp.deinit();
    const snap = d.snapshotAlloc(tmp.allocator()) catch |e| return status(e);
    const bytes = snapshot_codec.encode(tmp.allocator(), &snap) catch |e| return switch (e) {
        error.OutOfMemory => E_OOM,
        error.OutOfRange => E_OVERFLOW,
        else => E_INVALID,
    };
    if (!ensureSnapCap(bytes.len)) return E_OOM;
    @memcpy(snap_buf.?[0..bytes.len], bytes);
    return @intCast(bytes.len);
}

/// Replace the document with a snapshot from the growable buffer (JS writes it
/// via `v3_snap_ptr()` after `v3_snap_reserve(len)`). Same semantics as
/// `v3_restore`, without the 1 MB `in_cap`.
export fn v3_restore_dyn(len: u32) i32 {
    const b = snap_buf orelse return E_INVALID;
    if (len == 0 or len > b.len) return E_INVALID;
    return restoreBytes(b[0..len]);
}

/// Load snapshot-origin ops from the growable buffer (JS writes it via
/// `v3_snap_ptr()` after `v3_snap_reserve(len)`). Same semantics as
/// `v3_load_history`, without the 1 MB `in_cap`.
export fn v3_load_history_dyn(len: u32) i32 {
    const b = snap_buf orelse return E_INVALID;
    if (len == 0 or len > b.len) return E_INVALID;
    return loadHistoryBytes(b[0..len]);
}

/// Create the document. `cap` is the expected character count; the doc grows by
/// doubling from there. 0 on success.
export fn v3_init(replica: u16, cap: u32) i32 {
    // Tear down any open batch first, so an invalid call cannot orphan one.
    if (batch_on) {
        if (doc) |d| d.abortBatch(&batch);
    }
    batch_on = false;
    last_cursor = 0;
    _ = batch_arena.reset(.retain_capacity);
    if (replica == 0) return E_INVALID;
    freeSnap();
    if (doc) |d| {
        d.deinit();
        counting.allocator().destroy(d);
        doc = null;
    }
    // Re-init drops the previous call arena rather than leaking its chunks.
    arena.deinit();
    arena = std.heap.ArenaAllocator.init(counting.allocator());
    const d = counting.allocator().create(Doc) catch return E_OOM;
    d.* = Doc.init(counting.allocator(), replica, cap) catch {
        counting.allocator().destroy(d);
        return E_OOM;
    };
    doc = d;
    out_len = 0;
    return 0;
}

export fn v3_deinit() void {
    if (batch_on) {
        if (doc) |d| d.abortBatch(&batch);
    }
    batch_on = false;
    last_cursor = 0;
    _ = batch_arena.reset(.retain_capacity);
    freeSnap();
    if (doc) |d| {
        d.deinit();
        counting.allocator().destroy(d);
        doc = null;
    }
    arena.deinit();
    arena = std.heap.ArenaAllocator.init(counting.allocator());
    out_len = 0;
}

/// Reserve room for `chars` **additional** characters (the doc sizes to
/// `len + chars + 1`), for a large paste or a load that knows its size.
export fn v3_reserve(chars: u32) i32 {
    const d = doc orelse return E_STATE;
    d.reserveSlots(chars) catch |e| return status(e);
    return 0;
}

/// Live bytes held by the document (not the static buffers).
export fn v3_used_bytes() u32 {
    return @intCast(counting.live);
}

export fn v3_vis_len() u32 {
    const d = doc orelse return 0;
    return d.visibleLength();
}

export fn v3_total_len() u32 {
    const d = doc orelse return 0;
    return d.totalLength();
}

// ── apply / unapply ────────────────────────────────────────────────────────

/// Decode the units concatenated in `in_buf[0..len]` into ops that borrow the
/// buffer (insert text) or the call arena (target lists).
fn decodePayload(a: std.mem.Allocator, bytes: []const u8) ![]Op {
    var count: usize = 0;
    {
        var off: usize = 0;
        while (off < bytes.len) {
            var cur = try codec.Cursor.init(bytes[off..]);
            var i: u32 = 0;
            while (i < cur.header.op_count) : (i += 1) {
                _ = try cur.next();
                count += 1;
            }
            off += try cur.finish();
        }
    }
    // The smallest op record is ~4 bytes (1-char insert); anything larger is
    // malformed, not "too many ops to chunk".
    if (count == 0 or count > bytes.len / 4) return error.TooManyOps;

    const ops = try a.alloc(Op, count);
    var slot: usize = 0;
    var off: usize = 0;
    while (off < bytes.len) {
        var cur = try codec.Cursor.init(bytes[off..]);
        var i: u32 = 0;
        while (i < cur.header.op_count) : (i += 1) {
            const view = try cur.next();
            if (view.deps.len > doc_mod.MAX_DEPS) return error.TooManyDeps;
            switch (view.kind) {
                .insert => {
                    var op = doc_mod.InsertOp{
                        .id = view.id,
                        .rank = view.rank,
                        .anchor = view.anchor,
                        .text = view.text,
                    };
                    for (view.deps, 0..) |d, k| op.deps[k] = d;
                    op.deps_len = @intCast(view.deps.len);
                    ops[slot] = .{ .insert = op };
                },
                .hide, .show => {
                    const targets = try a.alloc(Target, @intCast(view.targets_count));
                    for (targets) |*t| t.* = try cur.nextTarget();
                    var op = doc_mod.VisOp{
                        .id = view.id,
                        .rank = view.rank,
                        .targets = targets,
                    };
                    for (view.deps, 0..) |d, k| op.deps[k] = d;
                    op.deps_len = @intCast(view.deps.len);
                    ops[slot] = if (view.kind == .hide) .{ .hide = op } else .{ .show = op };
                },
            }
            slot += 1;
        }
        off += try cur.finish();
    }
    return ops;
}

/// Start a local-edit batch. Positions passed to `v3_insert`/`v3_hide` are
/// pre-edit coordinates, exactly what the shell's diff emits.
export fn v3_begin_batch() i32 {
    const d = doc orelse return E_STATE;
    if (batch_on) return E_STATE;
    _ = batch_arena.reset(.retain_capacity);
    d.beginBatch(&batch);
    batch_on = true;
    return 0;
}

/// Drop the batch. Nothing was applied, so there is nothing to unwind.
export fn v3_abort_batch() void {
    if (batch_on) {
        if (doc) |d| d.abortBatch(&batch);
    }
    batch_on = false;
    _ = batch_arena.reset(.retain_capacity);
}

/// Apply the batch as one MultiOp and write the concatenated frames to
/// `out_buf`. Returns the payload byte length (0 if the batch is empty) or a
/// negative status; on failure `apply` has rolled the document back.
export fn v3_commit_batch() i32 {
    const d = doc orelse return E_STATE;
    if (!batch_on) return E_STATE;
    batch_on = false;
    defer _ = batch_arena.reset(.retain_capacity);
    if (batch.ops().len == 0) {
        d.abortBatch(&batch);
        out_len = 0;
        return 0;
    }

    // Encode before commit: commit consumes the batch. The whole batch is one
    // unit — shared replica/rank/dense seqs are in the unit header once.
    _ = arena.reset(.retain_capacity);
    const bytes = codec.encodeUnit(arena.allocator(), batch.ops()) catch |e| {
        d.abortBatch(&batch);
        return switch (e) {
            error.OutOfMemory => E_OOM,
            error.OutOfRange => E_OVERFLOW,
            else => E_INVALID,
        };
    };
    if (bytes.len > out_cap) {
        d.abortBatch(&batch);
        return E_OVERFLOW;
    }
    @memcpy(out_buf[0..bytes.len], bytes);

    // batchCommit rolls back and aborts on failure, and commits + aborts on success.
    _ = d.commitBatch(&batch) catch |e| return status(e);
    out_len = @intCast(bytes.len);
    return @intCast(bytes.len);
}

/// Apply one payload (frames concatenated in serialized order) as one unit.
/// Returns the number of events applied (already-applied ops are skipped), or a
/// negative status. On any error the payload is not partially applied.
export fn v3_apply(len: u32) i32 {
    const d = doc orelse return E_STATE;
    if (batch_on) return E_STATE;
    if (len == 0 or len > in_cap) return E_INVALID;
    _ = arena.reset(.retain_capacity);
    const ops = decodePayload(arena.allocator(), in_buf[0..len]) catch return E_INVALID;
    const applied = d.apply(MultiOp.init(ops)) catch |e| return status(e);
    return @intCast(applied);
}

/// Fold one payload (a rejected unit) as a bookkeeping-only ghost: its event
/// ids/ranks stay in the fold so later units' deps and canonical order see it,
/// but no content is applied and the document value is unchanged. Returns the
/// number of events newly skipped (0 = already applied/skipped), or a negative
/// status when the unit is out of order, lacks an applied dep, or is malformed.
export fn v3_skip(len: u32) i32 {
    const d = doc orelse return E_STATE;
    if (batch_on) return E_STATE;
    if (len == 0 or len > in_cap) return E_INVALID;
    _ = arena.reset(.retain_capacity);
    const ops = decodePayload(arena.allocator(), in_buf[0..len]) catch return E_INVALID;
    const skipped = d.skipUnit(MultiOp.init(ops)) catch |e| return status(e);
    return @intCast(skipped);
}

/// Un-apply the last `n` events. Returns the number actually removed, or a
/// negative status when the log does not hold that many (a partial unwind would
/// desync the caller). A restored snapshot whose origin history has not been
/// loaded returns E_NEED_HISTORY for a crossing attempt.
export fn v3_unapply(n: u32) i32 {
    const d = doc orelse return E_STATE;
    if (batch_on) return E_STATE;
    if (!d.historyPending() and n > d.appliedCount()) return E_BAD_UNWIND;
    const removed = d.unapply(n) catch |e| return status(e);
    return @intCast(removed);
}

// ── snapshot / restore / history loading ──────────────────────────────────

/// Serialize the full document as an opaque snapshot byte string in `out_buf`.
/// Returns the byte length, or a negative status.
export fn v3_snapshot() i32 {
    const d = doc orelse return E_STATE;
    if (batch_on) return E_STATE;
    var tmp = std.heap.ArenaAllocator.init(counting.allocator());
    defer tmp.deinit();
    const snap = d.snapshotAlloc(tmp.allocator()) catch |e| return status(e);
    const bytes = snapshot_codec.encode(tmp.allocator(), &snap) catch |e| return switch (e) {
        error.OutOfMemory => E_OOM,
        error.OutOfRange => E_OVERFLOW,
        else => E_INVALID,
    };
    if (bytes.len > out_cap) return E_OVERFLOW;
    @memcpy(out_buf[0..bytes.len], bytes);
    out_len = @intCast(bytes.len);
    return @intCast(bytes.len);
}

/// Replace the current document with a snapshot decoded from `in_buf[0..len]`,
/// keeping the initialized replica id. A replica that already appears in the
/// snapshot resumes its clock past its highest represented seq (snapshot
/// bootstrap can hand this client any snapshot, including one it wrote into).
/// 0 on success, negative status on error; a failed restore leaves the old
/// document untouched.
export fn v3_restore(len: u32) i32 {
    if (len == 0 or len > in_cap) return E_INVALID;
    return restoreBytes(in_buf[0..len]);
}

fn restoreBytes(bytes: []const u8) i32 {
    const d = doc orelse return E_STATE;
    if (batch_on) return E_STATE;
    var tmp = std.heap.ArenaAllocator.init(counting.allocator());
    defer tmp.deinit();
    const snap = snapshot_codec.decode(tmp.allocator(), bytes) catch |e| return switch (e) {
        error.OutOfMemory => E_OOM,
        else => E_INVALID,
    };
    const fresh = Doc.fromSnapshotResuming(counting.allocator(), &snap, d.replica) catch |e| return status(e);
    d.deinit();
    d.* = fresh;
    last_cursor = 0;
    _ = arena.reset(.retain_capacity);
    out_len = 0;
    return 0;
}

/// Load the restored snapshot's origin events from the concatenated op frames
/// in `in_buf[0..len]` so `v3_unapply` can cross the snapshot boundary. Returns
/// the number of snapshot-origin events loaded, or a negative status.
export fn v3_load_history(len: u32) i32 {
    if (len == 0 or len > in_cap) return E_INVALID;
    return loadHistoryBytes(in_buf[0..len]);
}

fn loadHistoryBytes(bytes: []const u8) i32 {
    const d = doc orelse return E_STATE;
    if (batch_on) return E_STATE;
    _ = arena.reset(.retain_capacity);
    const ops = decodePayload(arena.allocator(), bytes) catch return E_INVALID;
    d.loadHistory(ops) catch |e| return status(e);
    return @intCast(d.appliedCount());
}

/// Cursor from the last v3_undo / v3_redo (packed id; 0 = none).
export fn v3_cursor() u64 {
    return last_cursor;
}

fn emitStep(step: *Doc.Step) i32 {
    _ = arena.reset(.retain_capacity);
    const bytes = codec.encodeUnit(arena.allocator(), step.ops) catch |e| return switch (e) {
        error.OutOfMemory => E_OOM,
        error.OutOfRange => E_OVERFLOW,
        else => E_INVALID,
    };
    if (bytes.len > out_cap) return E_OVERFLOW;
    @memcpy(out_buf[0..bytes.len], bytes);
    out_len = @intCast(bytes.len);
    last_cursor = if (step.cursor) |c| packId(c) else 0;
    return @intCast(bytes.len);
}

/// Undo the newest op of this replica below `cursor` (0 = from the top), as a
/// fresh compensating op. Writes its frame to `out_buf`; returns the frame
/// length, 0 when there is nothing to undo, or a negative status (an unknown
/// cursor is E_UNKNOWN_ID).
export fn v3_undo(cursor: u64) i32 {
    last_cursor = 0;
    const d = doc orelse return E_STATE;
    if (batch_on) return E_STATE;
    var cur: ?EventId = null;
    if (cursor != 0) cur = unpackId(cursor) orelse return E_INVALID;
    var step = (d.undoOp(cur) catch |e| return status(e)) orelse {
        last_cursor = 0;
        out_len = 0;
        return 0;
    };
    defer d.freeStep(&step);
    return emitStep(&step);
}

/// Redo the op named by `cursor` as a fresh op. 0 when cursor is 0 or there is
/// nothing to redo.
export fn v3_redo(cursor: u64) i32 {
    last_cursor = 0;
    const d = doc orelse return E_STATE;
    if (batch_on) return E_STATE;
    if (cursor == 0) {
        last_cursor = 0;
        out_len = 0;
        return 0;
    }
    const cur = unpackId(cursor) orelse return E_INVALID;
    var step = (d.redoOp(cur) catch |e| return status(e)) orelse {
        last_cursor = 0;
        out_len = 0;
        return 0;
    };
    defer d.freeStep(&step);
    return emitStep(&step);
}

// ── local edits ────────────────────────────────────────────────────────────

/// Encode `op` into `out_buf`. The caller owns the arena: `op` may point into
/// it (a hide's target list), so this must not reset it — doing so let the
/// encoder allocate over the targets it was about to read.
fn emit(op: Op) i32 {
    const bytes = codec.encodeOne(arena.allocator(), op) catch |e| return switch (e) {
        error.OutOfMemory => E_OOM,
        error.OutOfRange => E_OVERFLOW,
        else => E_INVALID,
    };
    if (bytes.len > out_cap) return E_OVERFLOW;
    @memcpy(out_buf[0..bytes.len], bytes);
    out_len = @intCast(bytes.len);
    return @intCast(bytes.len);
}

/// Insert `chars` UTF-16 code units (little-endian, at most `in_cap`) at
/// visible index `at`. Inside a batch this only adds the op to the batch and
/// returns 1 (nothing is applied, nothing lands in `out_buf`); outside a batch
/// it applies immediately, writes the encoded frame to `out_buf`, and returns
/// the frame length.
export fn v3_insert(at: u32, buf_off: u32, byte_len: u32) i32 {
    const d = doc orelse return E_STATE;
    if (byte_len == 0 or byte_len % 2 != 0 or buf_off % 2 != 0) return E_INVALID;
    if (@as(u64, buf_off) + byte_len > in_cap) return E_INVALID;
    // buf_off is validated even, and in_buf is 8-aligned.
    const ptr: [*]align(2) const u16 = @ptrCast(@alignCast(&in_buf[buf_off]));
    const text = ptr[0 .. byte_len / 2];
    if (batch_on) {
        // Copied into the batch arena: `in_buf` is reused by the next call in
        // the batch.
        const owned = batch_arena.allocator().dupe(u16, text) catch return E_OOM;
        _ = d.insert(&batch, at, owned) catch |e| return status(e);
        return 1;
    }
    _ = arena.reset(.retain_capacity);
    const op = d.localInsert(at, text) catch |e| return status(e);
    return emit(.{ .insert = op });
}

/// Hide `len` visible characters starting at visible index `at`. Inside a batch
/// this only adds the op (returns 1); outside a batch it applies immediately
/// and writes the frame to `out_buf`.
export fn v3_hide(at: u32, len: u32) i32 {
    const d = doc orelse return E_STATE;
    if (len == 0) return E_INVALID;
    const cap: usize = @min(@as(usize, len), 65536);
    if (batch_on) {
        const buf = batch_arena.allocator().alloc(Target, cap) catch return E_OOM;
        _ = d.hide(&batch, at, len, buf) catch |e| return status(e);
        return 1;
    }
    _ = arena.reset(.retain_capacity);
    const targets = arena.allocator().alloc(Target, cap) catch return E_OOM;
    const op = d.localHide(at, len, targets) catch |e| return status(e);
    return emit(.{ .hide = op });
}

/// Show targets listed in `in_buf`: u32 count, then `count` records of
/// (u64 packed id, u32 len), little-endian. Inside a batch this only adds the
/// op (returns 1); outside a batch it applies immediately and writes the frame
/// to `out_buf`. This is the compensating-op primitive.
export fn v3_show(len: u32) i32 {
    const d = doc orelse return E_STATE;
    if (len < 4 or len > in_cap) return E_INVALID;
    const count = std.mem.readInt(u32, in_buf[0..4], .little);
    // u64: on wasm32 `usize` is u32 and `count * 12` can wrap past the guard.
    if (count == 0 or 4 + @as(u64, count) * 12 > len) return E_INVALID;

    const alloc = if (batch_on) batch_arena.allocator() else blk: {
        _ = arena.reset(.retain_capacity);
        break :blk arena.allocator();
    };
    const targets = alloc.alloc(Target, count) catch return E_OOM;
    for (targets, 0..) |*t, i| {
        const off = 4 + i * 12;
        const id = std.mem.readInt(u64, in_buf[off..][0..8], .little);
        const n = std.mem.readInt(u32, in_buf[off + 8 ..][0..4], .little);
        const parsed = unpackId(id) orelse return E_INVALID;
        t.* = .{ .id = parsed, .len = n };
    }
    if (batch_on) {
        _ = d.show(&batch, targets) catch |e| return status(e);
        return 1;
    }
    const op = d.localShow(targets) catch |e| return status(e);
    return emit(.{ .show = op });
}

// ── historical views ───────────────────────────────────────────────────────

fn writeAddressJson(buf: []u8, addr: *const doc_mod.Address) !usize {
    var w: std.Io.Writer = .fixed(buf);
    try w.writeByte('[');
    for (addr.entries.items, 0..) |e, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("[{d},{d}]", .{ e.replica, e.seq });
    }
    try w.writeByte(']');
    return w.end;
}

const AddressParser = struct {
    bytes: []const u8,
    i: usize = 0,

    fn skipWs(self: *AddressParser) void {
        while (self.i < self.bytes.len) : (self.i += 1) {
            switch (self.bytes[self.i]) {
                ' ', '\t', '\n', '\r' => {},
                else => return,
            }
        }
    }

    fn expect(self: *AddressParser, c: u8) !void {
        self.skipWs();
        if (self.i >= self.bytes.len or self.bytes[self.i] != c) return error.InvalidFormat;
        self.i += 1;
    }

    fn uint(self: *AddressParser, comptime T: type) !T {
        self.skipWs();
        const start = self.i;
        var value: u64 = 0;
        while (self.i < self.bytes.len) : (self.i += 1) {
            const c = self.bytes[self.i];
            if (c < '0' or c > '9') break;
            value = std.math.mul(u64, value, 10) catch return error.InvalidFormat;
            value = std.math.add(u64, value, c - '0') catch return error.InvalidFormat;
        }
        if (self.i == start or value > std.math.maxInt(T)) return error.InvalidFormat;
        return @intCast(value);
    }
};

fn parseAddress(allocator: std.mem.Allocator, bytes: []const u8) !doc_mod.Address {
    var addr = doc_mod.Address.init(allocator);
    errdefer addr.deinit();
    var p = AddressParser{ .bytes = bytes };
    try p.expect('[');
    p.skipWs();
    if (p.i < bytes.len and bytes[p.i] == ']') {
        p.i += 1;
        p.skipWs();
        if (p.i != bytes.len) return error.InvalidFormat;
        return addr;
    }
    while (true) {
        try p.expect('[');
        const rep = try p.uint(u16);
        try p.expect(',');
        const seq = try p.uint(u32);
        try p.expect(']');
        if (rep == 0 or seq == 0) return error.InvalidFormat;
        try addr.advance(rep, seq);
        p.skipWs();
        if (p.i >= bytes.len) return error.InvalidFormat;
        if (bytes[p.i] == ',') {
            p.i += 1;
            continue;
        }
        if (bytes[p.i] == ']') {
            p.i += 1;
            break;
        }
        return error.InvalidFormat;
    }
    p.skipWs();
    if (p.i != bytes.len) return error.InvalidFormat;
    return addr;
}

fn writeAddressOut(addr: *const doc_mod.Address) i32 {
    const n = writeAddressJson(out_buf[0..], addr) catch return E_OVERFLOW;
    out_len = @intCast(n);
    return @intCast(n);
}

/// Content address of the whole document as JSON `[[replica,seq],...]`.
export fn v3_addr_of() i32 {
    const d = doc orelse return E_STATE;
    var addr = d.addrOf(null, null) catch |e| return status(e);
    defer addr.deinit();
    return writeAddressOut(&addr);
}

/// Content address of the inclusive span `[start, end]` (packed ids) as JSON.
export fn v3_addr_of_range(start: u64, end: u64) i32 {
    const d = doc orelse return E_STATE;
    const s = unpackId(start) orelse return E_UNKNOWN_ID;
    const e = unpackId(end) orelse return E_UNKNOWN_ID;
    var addr = d.addrOf(s, e) catch |err| return status(err);
    defer addr.deinit();
    return writeAddressOut(&addr);
}

/// Render the whole document at a historical address (JSON in `in_buf`).
/// Read-only; returns UTF-16LE byte length in `out_buf`.
export fn v3_render_at(len: u32) i32 {
    const d = doc orelse return E_STATE;
    if (len == 0 or len > in_cap) return E_INVALID;
    _ = arena.reset(.retain_capacity);
    var addr = parseAddress(arena.allocator(), in_buf[0..len]) catch return E_INVALID;
    defer addr.deinit();
    const text = d.renderAtAlloc(arena.allocator(), &addr, null, null) catch |err| return status(err);
    if (text.len * 2 > out_cap) return E_OVERFLOW;
    const bytes = std.mem.sliceAsBytes(text);
    @memcpy(out_buf[0..bytes.len], bytes);
    out_len = @intCast(bytes.len);
    return @intCast(bytes.len);
}

/// Render the inclusive span `[start, end]` at a historical address.
export fn v3_render_at_range(len: u32, start: u64, end: u64) i32 {
    const d = doc orelse return E_STATE;
    if (len == 0 or len > in_cap) return E_INVALID;
    const s = unpackId(start) orelse return E_UNKNOWN_ID;
    const e = unpackId(end) orelse return E_UNKNOWN_ID;
    _ = arena.reset(.retain_capacity);
    var addr = parseAddress(arena.allocator(), in_buf[0..len]) catch return E_INVALID;
    defer addr.deinit();
    const text = d.renderAtAlloc(arena.allocator(), &addr, s, e) catch |err| return status(err);
    if (text.len * 2 > out_cap) return E_OVERFLOW;
    const bytes = std.mem.sliceAsBytes(text);
    @memcpy(out_buf[0..bytes.len], bytes);
    out_len = @intCast(bytes.len);
    return @intCast(bytes.len);
}

// ── render ─────────────────────────────────────────────────────────────────

export fn v3_render() i32 {
    const d = doc orelse return E_STATE;
    _ = arena.reset(.retain_capacity);
    const text = d.renderAlloc(arena.allocator()) catch return E_OOM;
    if (text.len * 2 > out_cap) return E_OVERFLOW;
    const bytes = std.mem.sliceAsBytes(text);
    @memcpy(out_buf[0..bytes.len], bytes);
    out_len = @intCast(bytes.len);
    return @intCast(bytes.len);
}

export fn v3_render_range(start: u64, end: u64) i32 {
    const d = doc orelse return E_STATE;
    const s = unpackId(start) orelse return E_INVALID;
    const e = unpackId(end) orelse return E_INVALID;
    _ = arena.reset(.retain_capacity);
    const text = d.renderRangeAlloc(arena.allocator(), s, e) catch |err| return status(err);
    if (text.len * 2 > out_cap) return E_OVERFLOW;
    const bytes = std.mem.sliceAsBytes(text);
    @memcpy(out_buf[0..bytes.len], bytes);
    out_len = @intCast(bytes.len);
    return @intCast(bytes.len);
}

// ── queries ────────────────────────────────────────────────────────────────

export fn v3_id_at(vis_ix: u32) u64 {
    const d = doc orelse return 0;
    const id = d.idAt(vis_ix) orelse return 0;
    return packId(id);
}

/// Visible index of a packed id, or -1 when it is hidden or unknown.
export fn v3_vis_ix(id: u64) i32 {
    const d = doc orelse return -1;
    const parsed = unpackId(id) orelse return -1;
    const ix = d.visIndexOf(parsed) orelse return -1;
    return @intCast(ix);
}

export fn v3_prev_vis(id: u64) u64 {
    const d = doc orelse return 0;
    const parsed = unpackId(id) orelse return 0;
    const p = d.prevVisibleId(parsed) orelse return 0;
    return packId(p);
}

export fn v3_next_vis(id: u64) u64 {
    const d = doc orelse return 0;
    const parsed = unpackId(id) orelse return 0;
    const n = d.nextVisibleId(parsed) orelse return 0;
    return packId(n);
}

/// Bounds of the payload in `in_buf[0..len]`: two u32 (min, max) in `out_buf`,
/// return 8. Valid before the payload is applied, which is how the JS layer
/// picks a DOM region to re-render.
export fn v3_op_bounds(len: u32) i32 {
    const d = doc orelse return E_STATE;
    if (len == 0 or len > in_cap) return E_INVALID;
    _ = arena.reset(.retain_capacity);
    const ops = decodePayload(arena.allocator(), in_buf[0..len]) catch return E_INVALID;

    var min: u32 = std.math.maxInt(u32);
    var max: u32 = 0;
    for (ops) |*op| {
        const b = d.opVisBounds(op) catch |e| return status(e);
        if (b.min < min) min = b.min;
        if (b.max > max) max = b.max;
    }
    std.mem.writeInt(u32, out_buf[0..4], min, .little);
    std.mem.writeInt(u32, out_buf[4..8], max, .little);
    out_len = 8;
    return 8;
}

// ── native tests: the same exports the browser calls ───────────────────────

const testing = std.testing;

fn writeText(text: []const u16) void {
    const bytes = std.mem.sliceAsBytes(text);
    @memcpy(in_buf[0..bytes.len], bytes);
}

fn readOut(allocator: std.mem.Allocator) ![]u16 {
    const bytes = try allocator.dupe(u8, out_buf[0..out_len]);
    defer allocator.free(bytes);
    const units = try allocator.alloc(u16, bytes.len / 2);
    @memcpy(std.mem.sliceAsBytes(units), bytes);
    return units;
}

test "abi: init, insert, render, apply from another replica" {
    const a = testing.allocator;
    try testing.expectEqual(@as(i32, 0), v3_init(1, 64));
    defer v3_deinit();

    writeText(&[_]u16{ 'h', 'e', 'y' });
    const frame_len = v3_insert(0, 0, 6);
    try testing.expect(frame_len > 0);
    try testing.expectEqual(@as(u32, 3), v3_vis_len());
    // Capture the frame before anything else writes out_buf.
    const frame = try a.dupe(u8, out_buf[0..@intCast(frame_len)]);
    defer a.free(frame);

    const rendered = v3_render();
    try testing.expect(rendered > 0);
    const text = try readOut(a);
    defer a.free(text);
    try testing.expectEqualSlices(u16, &[_]u16{ 'h', 'e', 'y' }, text);

    // The frame this replica emitted must apply to a fresh one.
    v3_deinit();
    try testing.expectEqual(@as(i32, 0), v3_init(2, 64));
    @memcpy(in_buf[0..frame.len], frame);
    try testing.expectEqual(@as(i32, 1), v3_apply(@intCast(frame.len)));
    try testing.expectEqual(@as(u32, 3), v3_vis_len());
    try testing.expectEqual(@as(i32, 6), v3_render());

    // Id helpers round-trip through the packed u64.
    const id = v3_id_at(0);
    try testing.expect(id != 0);
    try testing.expectEqual(@as(i32, 0), v3_vis_ix(id));
    try testing.expectEqual(@as(u64, 0), v3_prev_vis(id));
    try testing.expect(v3_next_vis(id) != 0);
}

test "abi: a payload with a missing dep applies nothing" {
    var op = doc_mod.InsertOp{
        .id = .{ .replica = 9, .seq = 1 },
        .rank = 1,
        .anchor = null,
        .text = &[_]u16{'z'},
    };
    op.deps[0] = .{ .replica = 7, .seq = 7 }; // never applied
    op.deps_len = 1;

    // Encode with a local arena: the module's arena is reset by v3_init.
    var local = std.heap.ArenaAllocator.init(testing.allocator);
    defer local.deinit();
    const frame = try codec.encodeOne(local.allocator(), .{ .insert = op });

    try testing.expectEqual(@as(i32, 0), v3_init(1, 64));
    defer v3_deinit();
    @memcpy(in_buf[0..frame.len], frame);
    try testing.expectEqual(E_MISSING_DEP, v3_apply(@intCast(frame.len)));
    try testing.expectEqual(@as(u32, 0), v3_total_len());
}

test "abi: hide emits a frame and unapply refuses more than the log holds" {
    try testing.expectEqual(@as(i32, 0), v3_init(1, 64));
    defer v3_deinit();

    writeText(&[_]u16{ 'a', 'b', 'c' });
    try testing.expect(v3_insert(0, 0, 6) > 0);

    const hide_len = v3_hide(1, 1);
    try testing.expect(hide_len > 0);
    try testing.expectEqual(@as(u32, 2), v3_vis_len());

    // The hidden frame decodes as a hide op.
    var cur = try codec.Cursor.init(out_buf[0..@intCast(hide_len)]);
    const view = try cur.next();
    try testing.expectEqual(codec.Kind.hide, view.kind);
    try testing.expectEqual(hide_len, @as(i32, @intCast(try cur.finish())));

    // Unapply exactly the hide, then the insert.
    try testing.expectEqual(@as(i32, 1), v3_unapply(1));
    try testing.expectEqual(@as(u32, 3), v3_vis_len());
    try testing.expectEqual(@as(i32, 1), v3_unapply(1));
    try testing.expectEqual(@as(u32, 0), v3_vis_len());
    try testing.expectEqual(E_BAD_UNWIND, v3_unapply(1));
}

test "abi: show, ranged render, op bounds and the counters" {
    try testing.expectEqual(@as(i32, 0), v3_init(1, 64));
    defer v3_deinit();

    writeText(&[_]u16{ 'a', 'b', 'c' });
    try testing.expect(v3_insert(0, 0, 6) > 0);
    const before = v3_used_bytes();
    try testing.expect(before > 0);

    const b_id = packId(.{ .replica = 1, .seq = 2 });
    try testing.expectEqual(@as(i32, 1), v3_vis_ix(b_id));

    // Ranged render is inclusive; the endpoints are packed ids.
    const a_id = packId(.{ .replica = 1, .seq = 1 });
    const c_id = packId(.{ .replica = 1, .seq = 3 });
    const ranged = v3_render_range(a_id, c_id);
    try testing.expectEqual(@as(i32, 6), ranged);
    const text = try readOut(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualSlices(u16, &[_]u16{ 'a', 'b', 'c' }, text);

    // Bounds of a hide payload, before it is applied, name the target.
    _ = arena.reset(.retain_capacity);
    var hide = doc_mod.VisOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 99,
        .targets = &[_]Target{.{ .id = .{ .replica = 1, .seq = 2 }, .len = 1 }},
    };
    hide.deps[0] = .{ .replica = 1, .seq = 1 };
    hide.deps_len = 1;
    const hide_frame = try codec.encodeOne(arena.allocator(), .{ .hide = hide });
    @memcpy(in_buf[0..hide_frame.len], hide_frame);
    try testing.expectEqual(@as(i32, 8), v3_op_bounds(@intCast(hide_frame.len)));
    // Bracketed by visible neighbours ("a" and "c"): 0..2.
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, out_buf[0..4], .little));
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, out_buf[4..8], .little));

    // A crafted target length is rejected, not turned into a slot index.
    hide.targets = &[_]Target{.{ .id = .{ .replica = 1, .seq = 2 }, .len = 0xffffffff }};
    const bad = try codec.encodeOne(arena.allocator(), .{ .hide = hide });
    @memcpy(in_buf[0..bad.len], bad);
    try testing.expectEqual(E_INVALID, v3_op_bounds(@intCast(bad.len)));

    // The show path: hide then show re-reveals.
    const hide_len = v3_hide(1, 1);
    try testing.expect(hide_len > 0);
    try testing.expectEqual(@as(u32, 2), v3_vis_len());

    var show_body: [16]u8 = undefined;
    std.mem.writeInt(u32, show_body[0..4], 1, .little);
    std.mem.writeInt(u64, show_body[4..12], b_id, .little);
    std.mem.writeInt(u32, show_body[12..16], 1, .little);
    @memcpy(in_buf[0..16], &show_body);
    try testing.expect(v3_show(16) > 0);
    try testing.expectEqual(@as(u32, 3), v3_vis_len());

    try testing.expect(v3_reserve(1000) == 0);
    try testing.expectEqual(@as(u32, 3), v3_total_len());
    try testing.expect(v3_used_bytes() >= before);
}

test "abi: a batch defers apply, commits as one payload, aborts free" {
    try testing.expectEqual(@as(i32, 0), v3_init(1, 64));
    defer v3_deinit();
    writeText(&[_]u16{ 'a', 'b', 'c', 'd', 'e', 'f' });
    const base_len = v3_insert(0, 0, 12);
    try testing.expect(base_len > 0);
    // Keep the first frame: a peer needs it before the batch payload.
    const base_frame = try testing.allocator.dupe(u8, out_buf[0..@intCast(base_len)]);
    defer testing.allocator.free(base_frame);
    try testing.expectEqual(@as(i32, 12), v3_render());

    // Begin: insert "XY" at 1 and hide old index 2 ('c') — pre-edit coordinates.
    try testing.expectEqual(@as(i32, 0), v3_begin_batch());
    writeText(&[_]u16{ 'X', 'Y' });
    try testing.expectEqual(@as(i32, 1), v3_insert(1, 0, 4));
    try testing.expectEqual(@as(i32, 1), v3_hide(2, 1));

    // Nothing applied yet; apply is refused while a batch is open.
    try testing.expectEqual(@as(i32, 12), v3_render());
    try testing.expectEqual(E_STATE, v3_apply(4));

    // Abort discards it: the doc never moved.
    v3_abort_batch();
    try testing.expectEqual(@as(i32, 12), v3_render());

    // Redo the batch and commit: one payload, applied as one unit.
    try testing.expectEqual(@as(i32, 0), v3_begin_batch());
    writeText(&[_]u16{ 'X', 'Y' });
    try testing.expectEqual(@as(i32, 1), v3_insert(1, 0, 4));
    try testing.expectEqual(@as(i32, 1), v3_hide(2, 1));
    const payload_len = v3_commit_batch();
    try testing.expect(payload_len > 0);
    // Copy before render overwrites out_buf.
    const payload = try testing.allocator.dupe(u8, out_buf[0..@intCast(payload_len)]);
    defer testing.allocator.free(payload);
    const rendered = v3_render();
    try testing.expectEqual(@as(i32, 14), rendered); // "aXYbdef"
    const text = try readOut(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualSlices(u16, &[_]u16{ 'a', 'X', 'Y', 'b', 'd', 'e', 'f' }, text);

    // The payload is one unit: a fresh replica applies it as one, and
    // redelivery is a no-op.
    v3_deinit();
    try testing.expectEqual(@as(i32, 0), v3_init(2, 64));
    @memcpy(in_buf[0..base_frame.len], base_frame);
    try testing.expectEqual(@as(i32, 1), v3_apply(@intCast(base_frame.len)));
    @memcpy(in_buf[0..payload.len], payload);
    try testing.expectEqual(@as(i32, 2), v3_apply(@intCast(payload.len)));
    try testing.expectEqual(@as(i32, 14), v3_render());
    @memcpy(in_buf[0..payload.len], payload);
    try testing.expectEqual(@as(i32, 0), v3_apply(@intCast(payload.len)));
}

test "abi: undo and redo emit compensating frames; bottom and unknown cursor" {
    try testing.expectEqual(@as(i32, 0), v3_init(1, 64));
    defer v3_deinit();
    writeText(&[_]u16{ 'a', 'b', 'c' });
    try testing.expect(v3_insert(0, 0, 6) > 0);
    try testing.expectEqual(@as(i32, 6), v3_render());

    // Undo from the top emits a hide frame; the doc is unchanged until the
    // caller applies it (the shell's applyOp computes render bounds pre-undo).
    const undo_len = v3_undo(0);
    try testing.expect(undo_len > 0);
    const undo_cursor = v3_cursor();
    try testing.expect(undo_cursor != 0);
    const undo_frame = try testing.allocator.dupe(u8, out_buf[0..@intCast(undo_len)]);
    defer testing.allocator.free(undo_frame);
    try testing.expectEqual(@as(i32, 6), v3_render());
    @memcpy(in_buf[0..undo_frame.len], undo_frame);
    try testing.expectEqual(@as(i32, 1), v3_apply(@intCast(undo_frame.len)));
    try testing.expectEqual(@as(i32, 0), v3_render());

    // Nothing below the undone op: cursor names the undone op itself.
    try testing.expectEqual(@as(i32, 0), v3_undo(undo_cursor));

    // Redo emits a show frame; applying it restores the text.
    const redo_len = v3_redo(undo_cursor);
    try testing.expect(redo_len > 0);
    const redo_frame = try testing.allocator.dupe(u8, out_buf[0..@intCast(redo_len)]);
    defer testing.allocator.free(redo_frame);
    try testing.expectEqual(@as(i32, 0), v3_render());
    @memcpy(in_buf[0..redo_frame.len], redo_frame);
    try testing.expectEqual(@as(i32, 1), v3_apply(@intCast(redo_frame.len)));
    try testing.expectEqual(@as(i32, 6), v3_render());

    // Unknown cursor is an error, not "nothing to undo".
    try testing.expectEqual(E_UNKNOWN_ID, v3_undo(packId(.{ .replica = 9, .seq = 9 })));
    try testing.expectEqual(E_UNKNOWN_ID, v3_redo(packId(.{ .replica = 9, .seq = 9 })));
    // Redo with no cursor is nothing to redo.
    try testing.expectEqual(@as(i32, 0), v3_redo(0));
}

test "abi: out-of-order apply returns E_OUT_OF_ORDER and leaves the doc intact" {
    var op1 = doc_mod.InsertOp{
        .id = .{ .replica = 1, .seq = 1 },
        .rank = 1,
        .anchor = null,
        .text = &[_]u16{'a'},
    };
    op1.deps_len = 0;
    var op2 = doc_mod.InsertOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 1,
        .anchor = null,
        .text = &[_]u16{'b'},
    };
    op2.deps_len = 0;

    var local = std.heap.ArenaAllocator.init(testing.allocator);
    defer local.deinit();
    const f1 = try codec.encodeOne(local.allocator(), .{ .insert = op1 });
    const f2 = try codec.encodeOne(local.allocator(), .{ .insert = op2 });

    try testing.expectEqual(@as(i32, 0), v3_init(9, 64));
    defer v3_deinit();

    // Higher key (replica 2) first; then the lower-key replica-1 op must be
    // refused as out of order, leaving the fold untouched.
    @memcpy(in_buf[0..f2.len], f2);
    try testing.expectEqual(@as(i32, 1), v3_apply(@intCast(f2.len)));
    const before = v3_used_bytes();
    @memcpy(in_buf[0..f1.len], f1);
    try testing.expectEqual(E_OUT_OF_ORDER, v3_apply(@intCast(f1.len)));
    try testing.expectEqual(@as(u32, 1), v3_total_len());
    try testing.expectEqual(before, v3_used_bytes());

    // Driver path: unwind the suffix, replay in canonical order.
    try testing.expectEqual(@as(i32, 1), v3_unapply(1));
    @memcpy(in_buf[0..f1.len], f1);
    try testing.expectEqual(@as(i32, 1), v3_apply(@intCast(f1.len)));
    @memcpy(in_buf[0..f2.len], f2);
    try testing.expectEqual(@as(i32, 1), v3_apply(@intCast(f2.len)));
    try testing.expectEqual(@as(u32, 2), v3_total_len());
    try testing.expectEqual(@as(i32, 4), v3_render());
    const text = try readOut(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualSlices(u16, &[_]u16{ 'b', 'a' }, text);
}

test "abi: snapshot and restore round-trip; failed restore keeps the doc intact" {
    const a = testing.allocator;
    try testing.expectEqual(@as(i32, 0), v3_init(1, 64));
    defer v3_deinit();
    writeText(&[_]u16{ 'a', 'b', 'c' });
    try testing.expect(v3_insert(0, 0, 6) > 0);
    try testing.expect(v3_hide(1, 1) > 0);
    try testing.expectEqual(@as(i32, 4), v3_render()); // "ac"

    const snap_len = v3_snapshot();
    try testing.expect(snap_len > 0);
    const snap = try a.dupe(u8, out_buf[0..@intCast(snap_len)]);
    defer a.free(snap);

    // Restore as a fresh replica (not present in the snapshot).
    v3_deinit();
    try testing.expectEqual(@as(i32, 0), v3_init(2, 64));
    @memcpy(in_buf[0..snap.len], snap);
    try testing.expectEqual(@as(i32, 0), v3_restore(@intCast(snap.len)));
    try testing.expectEqual(@as(u32, 3), v3_total_len());
    try testing.expectEqual(@as(u32, 2), v3_vis_len());
    try testing.expectEqual(@as(i32, 4), v3_render());
    const text = try readOut(a);
    defer a.free(text);
    try testing.expectEqualSlices(u16, &[_]u16{ 'a', 'c' }, text);
    try testing.expectEqual(@as(i32, 0), v3_undo(0)); // restored: no log

    // A malformed restore leaves the restored document untouched.
    @memcpy(in_buf[0..snap.len], snap);
    in_buf[0] = 'X';
    try testing.expectEqual(E_INVALID, v3_restore(@intCast(snap.len)));
    try testing.expectEqual(@as(u32, 3), v3_total_len());
    try testing.expectEqual(@as(i32, 4), v3_render());

    // Restoring as the author preserves next_seq: the next edit continues
    // sequence numbering rather than colliding with existing ids.
    v3_deinit();
    try testing.expectEqual(@as(i32, 0), v3_init(1, 64));
    @memcpy(in_buf[0..snap.len], snap);
    try testing.expectEqual(@as(i32, 0), v3_restore(@intCast(snap.len)));
    writeText(&[_]u16{'!'});
    try testing.expect(v3_insert(2, 0, 2) > 0);
    const next_id = v3_id_at(2);
    try testing.expectEqual(@as(u16, 1), @as(u16, @truncate(next_id >> 32)));
    try testing.expectEqual(@as(u32, 5), @as(u32, @truncate(next_id)));
}

test "abi: dynamic snapshot/restore handles snapshots past the old 1 MB input cap" {
    const a = testing.allocator;
    try testing.expectEqual(@as(i32, 0), v3_init(1, 130_000));
    defer v3_deinit();
    const n: usize = 120_000;
    // Four 30k runs: one op cannot span more than SEQ_WINDOW seqs.
    const chunk = n / 4;
    for (0..chunk) |i| std.mem.writeInt(u16, in_buf[i * 2 ..][0..2], 'a', .little);
    for (0..4) |k| {
        const at: u32 = @intCast(k * chunk);
        try testing.expect(v3_insert(at, 0, @intCast(chunk * 2)) > 0);
    }
    try testing.expectEqual(@as(u32, n), v3_vis_len());

    const len = v3_snapshot_dyn();
    try testing.expect(len > in_cap); // the old in_buf cap could not hold this
    const snap = try a.dupe(u8, snap_buf.?[0..@intCast(len)]);
    defer a.free(snap);

    v3_deinit();
    try testing.expectEqual(@as(i32, 0), v3_init(2, 130_000));
    // Old restore refuses past in_cap; the dynamic path reserves + restores it.
    try testing.expectEqual(E_INVALID, v3_restore(@intCast(snap.len)));
    try testing.expectEqual(@as(i32, 0), v3_snap_reserve(@intCast(snap.len)));
    @memcpy(snap_buf.?[0..snap.len], snap);
    try testing.expectEqual(@as(i32, 0), v3_restore_dyn(@intCast(snap.len)));
    try testing.expectEqual(@as(u32, n), v3_vis_len());
    try testing.expectEqual(@as(i32, @intCast(n * 2)), v3_render());
}

test "abi: restored snapshot loads history and unapply crosses the snapshot boundary" {
    const a = testing.allocator;
    try testing.expectEqual(@as(i32, 0), v3_init(1, 64));
    defer v3_deinit();
    writeText(&[_]u16{ 'a', 'b', 'c' });
    const ins_len = v3_insert(0, 0, 6);
    try testing.expect(ins_len > 0);
    const ins_frame = try a.dupe(u8, out_buf[0..@intCast(ins_len)]);
    defer a.free(ins_frame);
    const hide_len = v3_hide(1, 1);
    try testing.expect(hide_len > 0);
    const hide_frame = try a.dupe(u8, out_buf[0..@intCast(hide_len)]);
    defer a.free(hide_frame);
    try testing.expectEqual(@as(i32, 4), v3_render()); // "ac"

    const snap_len = v3_snapshot();
    try testing.expect(snap_len > 0);
    const snap = try a.dupe(u8, out_buf[0..@intCast(snap_len)]);
    defer a.free(snap);

    v3_deinit();
    try testing.expectEqual(@as(i32, 0), v3_init(2, 64));
    @memcpy(in_buf[0..snap.len], snap);
    try testing.expectEqual(@as(i32, 0), v3_restore(@intCast(snap.len)));
    // Crossing the snapshot boundary without loaded history is explicit.
    try testing.expectEqual(E_NEED_HISTORY, v3_unapply(1));

    var log_len: usize = 0;
    @memcpy(in_buf[log_len..][0..ins_frame.len], ins_frame);
    log_len += ins_frame.len;
    @memcpy(in_buf[log_len..][0..hide_frame.len], hide_frame);
    log_len += hide_frame.len;
    try testing.expectEqual(@as(i32, 2), v3_load_history(@intCast(log_len)));
    try testing.expectEqual(@as(i32, 1), v3_unapply(1)); // hide
    try testing.expectEqual(@as(i32, 6), v3_render()); // "abc"
    try testing.expectEqual(@as(i32, 1), v3_unapply(1)); // insert
    try testing.expectEqual(@as(i32, 0), v3_render());
    try testing.expectEqual(E_BAD_UNWIND, v3_unapply(1));
}

test "abi: addrOf and renderAt are read-only historical views" {
    const a = testing.allocator;
    try testing.expectEqual(@as(i32, 0), v3_init(1, 64));
    defer v3_deinit();
    writeText(&[_]u16{ 'a', 'b', 'c' });
    try testing.expect(v3_insert(0, 0, 6) > 0);
    const early_len = v3_addr_of();
    try testing.expect(early_len > 0);
    const early = try a.dupe(u8, out_buf[0..@intCast(early_len)]);
    defer a.free(early);

    try testing.expect(v3_hide(1, 1) > 0);
    const late_len = v3_addr_of();
    try testing.expect(late_len > 0);
    const late = try a.dupe(u8, out_buf[0..@intCast(late_len)]);
    defer a.free(late);
    try testing.expect(!std.mem.eql(u8, early, late));

    @memcpy(in_buf[0..early.len], early);
    try testing.expectEqual(@as(i32, 6), v3_render_at(@intCast(early.len)));
    const early_text = try readOut(a);
    defer a.free(early_text);
    try testing.expectEqualSlices(u16, &[_]u16{ 'a', 'b', 'c' }, early_text);

    @memcpy(in_buf[0..late.len], late);
    try testing.expectEqual(@as(i32, 4), v3_render_at(@intCast(late.len)));
    const late_text = try readOut(a);
    defer a.free(late_text);
    try testing.expectEqualSlices(u16, &[_]u16{ 'a', 'c' }, late_text);

    // Ranged historical render, inclusive endpoints.
    const b_id = packId(.{ .replica = 1, .seq = 2 });
    const c_id = packId(.{ .replica = 1, .seq = 3 });
    @memcpy(in_buf[0..early.len], early);
    try testing.expectEqual(@as(i32, 4), v3_render_at_range(@intCast(early.len), b_id, c_id));
    const range_text = try readOut(a);
    defer a.free(range_text);
    try testing.expectEqualSlices(u16, &[_]u16{ 'b', 'c' }, range_text);

    // addrOf for a range includes the span's history and excludes other slots.
    const a_id = packId(.{ .replica = 1, .seq = 1 });
    const range_addr_len = v3_addr_of_range(a_id, b_id);
    try testing.expect(range_addr_len > 0);
    try testing.expectEqualSlices(u8, "[[1,4]]", out_buf[0..@intCast(range_addr_len)]);
    const solo_addr_len = v3_addr_of_range(a_id, a_id);
    try testing.expect(solo_addr_len > 0);
    try testing.expectEqualSlices(u8, "[[1,1]]", out_buf[0..@intCast(solo_addr_len)]);

    // Unknown ids / inverted ranges / malformed addresses are errors.
    const ghost = packId(.{ .replica = 9, .seq = 9 });
    try testing.expectEqual(E_UNKNOWN_ID, v3_addr_of_range(ghost, b_id));
    try testing.expectEqual(E_INVALID_RANGE, v3_addr_of_range(c_id, a_id));
    @memcpy(in_buf[0..early.len], early);
    try testing.expectEqual(E_INVALID_RANGE, v3_render_at_range(@intCast(early.len), c_id, a_id));
    @memcpy(in_buf[0..3], "bad");
    try testing.expectEqual(E_INVALID, v3_render_at(3));
    try testing.expectEqual(E_INVALID, v3_render_at(0));
}

test "abi: v3_skip folds a rejected unit as a ghost and keeps later units applicable" {
    const a = testing.allocator;
    try testing.expectEqual(@as(i32, 0), v3_init(1, 64));
    defer v3_deinit();
    writeText(&[_]u16{'a'});
    const frame_a_len = v3_insert(0, 0, 2);
    try testing.expect(frame_a_len > 0);
    const frame_a = try a.dupe(u8, out_buf[0..@intCast(frame_a_len)]);
    defer a.free(frame_a);

    // A unit from replica 2 that depends on 'a'.
    var rejected = doc_mod.InsertOp{
        .id = .{ .replica = 2, .seq = 1 },
        .rank = 2,
        .anchor = null,
        .text = &[_]u16{'z'},
    };
    rejected.deps[0] = .{ .replica = 1, .seq = 1 };
    rejected.deps_len = 1;
    var local = std.heap.ArenaAllocator.init(testing.allocator);
    defer local.deinit();
    const rej_frame = try codec.encodeOne(local.allocator(), .{ .insert = rejected });

    @memcpy(in_buf[0..rej_frame.len], rej_frame);
    try testing.expectEqual(@as(i32, 1), v3_skip(@intCast(rej_frame.len)));
    // No content, same render; redelivery is a no-op.
    try testing.expectEqual(@as(u32, 1), v3_vis_len());
    try testing.expectEqual(@as(i32, 2), v3_render());
    try testing.expectEqual(@as(i32, 0), v3_skip(@intCast(rej_frame.len)));

    // A later unit depending on the skipped event applies.
    var later = doc_mod.InsertOp{
        .id = .{ .replica = 3, .seq = 1 },
        .rank = 3,
        .anchor = rejected.id,
        .text = &[_]u16{'y'},
    };
    later.deps[0] = rejected.id;
    later.deps_len = 1;
    const child_frame = try codec.encodeOne(local.allocator(), .{ .insert = later });
    @memcpy(in_buf[0..child_frame.len], child_frame);
    // Anchored to the rejected (absent) char: folds as a ghost, no error.
    try testing.expectEqual(@as(i32, 1), v3_apply(@intCast(child_frame.len)));
    try testing.expectEqual(@as(u32, 1), v3_vis_len());

    // Unapplying the log unwinds both ghosts (the skipped unit and the child
    // folded transitively) and then the real insert.
    try testing.expectEqual(@as(i32, 3), v3_unapply(3));
    try testing.expectEqual(@as(u32, 0), v3_vis_len());
}
