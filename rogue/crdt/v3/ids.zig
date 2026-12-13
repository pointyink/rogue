const std = @import("std");

/// v3 identity: a dense per-replica sequence. The serialized order key is
/// (rank, seq, replica); rank is a Lamport height shipped with the op.
pub const EventId = struct {
    replica: u16,
    seq: u32,

    pub fn eql(self: EventId, other: EventId) bool {
        return self.replica == other.replica and self.seq == other.seq;
    }

    /// Pack into a u64 for maps: replica in the high 32 bits, seq in the low.
    pub fn key(self: EventId) u64 {
        return (@as(u64, self.replica) << 32) | @as(u64, self.seq);
    }

    pub fn fromKey(k: u64) EventId {
        return .{ .replica = @truncate(k >> 32), .seq = @truncate(k) };
    }
};

/// Compare two serialized-order keys: rank, then replica, then seq.
pub fn compare(rank_a: u32, seq_a: u32, rep_a: u16, rank_b: u32, seq_b: u32, rep_b: u16) std.math.Order {
    if (rank_a != rank_b) return std.math.order(rank_a, rank_b);
    if (rep_a != rep_b) return std.math.order(rep_a, rep_b);
    return std.math.order(seq_a, seq_b);
}

/// Lamport height: one more than the greatest parent rank. Roots are 1.
pub fn rankFromParents(ranks: []const u32) u32 {
    var max: u32 = 0;
    for (ranks) |r| max = @max(max, r);
    return max + 1;
}

test "EventId key round trips" {
    const id = EventId{ .replica = 7, .seq = 1234 };
    try std.testing.expect(id.eql(EventId.fromKey(id.key())));
    try std.testing.expectEqual(@as(u16, 7), EventId.fromKey(id.key()).replica);
    try std.testing.expectEqual(@as(u32, 1234), EventId.fromKey(id.key()).seq);
}

test "compare orders rank, then replica, then seq" {
    try std.testing.expectEqual(std.math.Order.lt, compare(1, 5, 9, 2, 1, 1));
    try std.testing.expectEqual(std.math.Order.lt, compare(1, 5, 2, 1, 6, 3));
    try std.testing.expectEqual(std.math.Order.lt, compare(1, 5, 2, 1, 6, 2));
    try std.testing.expectEqual(std.math.Order.eq, compare(1, 5, 2, 1, 5, 2));
}

test "rankFromParents is the max plus one" {
    try std.testing.expectEqual(@as(u32, 1), rankFromParents(&[_]u32{}));
    try std.testing.expectEqual(@as(u32, 6), rankFromParents(&[_]u32{ 3, 5, 2 }));
}
