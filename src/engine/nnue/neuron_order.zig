//! Orders the neuron pairs of a multi-layer network for speed. See "Neuron order" in docs/NNUE.md.

const std = @import("std");
const arch = @import("arch.zig");
const head_multi = @import("head_multi.zig");
const weights = @import("../weights.zig");

const Allocator = std.mem.Allocator;
const Net = weights.Network(.multi);
const PAIRS = head_multi.PAIRS;
const SIDES = 2;
const BLOCK = 4;
const BLOCKS = PAIRS / BLOCK;

/// `order[k]` is the pair of the original network that becomes pair `k`.
pub const Order = [PAIRS]u16;

pub const unchanged: Order = blk: {
    @setEvalBranchQuota(PAIRS * 4);
    var order: Order = undefined;
    for (&order, 0..) |*pair, k| pair.* = k;
    break :blk order;
};

/// Which pairs were active, one bit per accumulator seen.
pub const Activity = struct {
    const Word = u64;

    words: [PAIRS][]Word,
    samples: usize = 0,

    pub fn init(allocator: Allocator, positions: usize) !Activity {
        const length = std.math.divCeil(usize, SIDES * positions, @bitSizeOf(Word)) catch unreachable;
        const storage = try allocator.alloc(Word, PAIRS * length);
        @memset(storage, 0);
        var self: Activity = .{ .words = undefined };
        for (&self.words, 0..) |*row, pair| row.* = storage[pair * length ..][0..length];
        return self;
    }

    pub fn deinit(self: *Activity, allocator: Allocator) void {
        allocator.free(self.words[0].ptr[0 .. PAIRS * self.words[0].len]);
    }

    pub fn record(self: *Activity, activations: *const head_multi.Activations) void {
        for (0..SIDES) |side| {
            const bit = @as(Word, 1) << @intCast(self.samples % @bitSizeOf(Word));
            for (&self.words, activations[side * PAIRS ..][0..PAIRS]) |row, activation| {
                if (activation != 0) row[self.samples / @bitSizeOf(Word)] |= bit;
            }
            self.samples += 1;
        }
    }

    fn times_active(self: *const Activity, pair: usize) usize {
        var count: usize = 0;
        for (self.words[pair]) |word| count += @popCount(word);
        return count;
    }

    /// How often at least one pair of the block is active: the work the block causes.
    fn block_cost(self: *const Activity, pairs: *const [BLOCK]u16) usize {
        const a, const b, const c, const d = .{ self.words[pairs[0]], self.words[pairs[1]], self.words[pairs[2]], self.words[pairs[3]] };
        var count: usize = 0;
        for (a, b, c, d) |w, x, y, z| count += @popCount(w | x | y | z);
        return count;
    }

    pub fn blocks_per_position(self: *const Activity, order: *const Order) f64 {
        var total: usize = 0;
        for (0..BLOCKS) |block| total += self.block_cost(order[block * BLOCK ..][0..BLOCK]);
        return @as(f64, @floatFromInt(SIDES * total)) / @as(f64, @floatFromInt(self.samples));
    }
};

/// Puts pairs that are active together into one block: each block starts with the most active pair left
/// and takes those that add the least to its cost for their own activity.
fn fill_greedily(activity: *const Activity, allocator: Allocator) !Order {
    var active: [PAIRS]usize = undefined;
    for (&active, 0..) |*count, pair| count.* = activity.times_active(pair);
    var free: [PAIRS]bool = @splat(true);
    const covered = try allocator.alloc(Activity.Word, activity.words[0].len);
    defer allocator.free(covered);

    var order: Order = undefined;
    for (&order, 0..) |*slot, k| {
        if (k % BLOCK == 0) @memset(covered, 0);
        var best: ?usize = null;
        var best_cost: i64 = 0;
        for (0..PAIRS) |pair| {
            if (!free[pair]) continue;
            var added: usize = 0;
            if (k % BLOCK != 0) {
                for (activity.words[pair], covered) |word, seen| added += @popCount(word & ~seen);
            }
            const cost = @as(i64, @intCast(added)) - @as(i64, @intCast(active[pair]));
            if (best == null or cost < best_cost) {
                best = pair;
                best_cost = cost;
            }
        }
        slot.* = @intCast(best.?);
        free[best.?] = false;
        for (covered, activity.words[best.?]) |*seen, word| seen.* |= word;
    }
    return order;
}

/// A greedy filling, then `swaps` random exchanges between two blocks, each kept unless it costs more.
pub fn find(activity: *const Activity, allocator: Allocator, random: std.Random, swaps: usize) !Order {
    var order = try fill_greedily(activity, allocator);
    var costs: [BLOCKS]usize = undefined;
    for (&costs, 0..) |*cost, block| cost.* = activity.block_cost(order[block * BLOCK ..][0..BLOCK]);

    for (0..swaps) |_| {
        const i = random.uintLessThan(usize, PAIRS);
        const j = random.uintLessThan(usize, PAIRS);
        const block_i, const block_j = .{ i / BLOCK, j / BLOCK };
        if (block_i == block_j) continue;
        std.mem.swap(u16, &order[i], &order[j]);
        const cost_i = activity.block_cost(order[block_i * BLOCK ..][0..BLOCK]);
        const cost_j = activity.block_cost(order[block_j * BLOCK ..][0..BLOCK]);
        if (cost_i + cost_j <= costs[block_i] + costs[block_j]) {
            costs[block_i] = cost_i;
            costs[block_j] = cost_j;
        } else {
            std.mem.swap(u16, &order[i], &order[j]);
        }
    }
    return order;
}

/// Both halves of the accumulator move together, so every product, and with it every evaluation, stays the same.
pub fn apply(net: *const Net, order: *const Order, reordered: *Net) void {
    @memcpy(std.mem.asBytes(reordered), std.mem.asBytes(net));
    for (&net.relations, &reordered.relations) |*from, *to| {
        for (order, 0..) |pair, k| {
            to[k] = from[pair];
            to[PAIRS + k] = from[PAIRS + pair];
        }
    }
    for (0..weights.INPUT_SIZE + 1) |row| {
        const from: *const arch.Accumulator = if (row == weights.INPUT_SIZE) &net.layer_1_bias else net.layer_1[row * arch.HIDDEN_SIZE ..][0..arch.HIDDEN_SIZE];
        const to: *arch.Accumulator = if (row == weights.INPUT_SIZE) &reordered.layer_1_bias else reordered.layer_1[row * arch.HIDDEN_SIZE ..][0..arch.HIDDEN_SIZE];
        for (order, 0..) |pair, k| {
            to[k] = from[pair];
            to[PAIRS + k] = from[PAIRS + @as(usize, pair)];
        }
    }
    for (&reordered.head.l1_weights, &net.head.l1_weights) |*to, *from| {
        for (0..SIDES) |side| {
            for (order, 0..) |pair, k| {
                const source = side * PAIRS + pair;
                const target = side * PAIRS + k;
                for (&to[target / BLOCK], &from[source / BLOCK]) |*to_output, *from_output| to_output[target % BLOCK] = from_output[source % BLOCK];
            }
        }
    }
}

test "neuron order: pairs that are active together end up in one block" {
    const allocator = std.testing.allocator;
    const POSITIONS = 400;
    var activity: Activity = try .init(allocator, POSITIONS);
    defer activity.deinit(allocator);
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();

    // Pairs `k`, `k + BLOCKS`, `k + 2 * BLOCKS` and `k + 3 * BLOCKS` are active together.
    var activations: head_multi.Activations align(64) = undefined;
    for (0..POSITIONS) |_| {
        for (0..SIDES) |side| {
            for (0..BLOCKS) |group| {
                const active = random.uintLessThan(u8, 10) == 0;
                for (0..BLOCK) |member| activations[side * PAIRS + group + member * BLOCKS] = @intFromBool(active);
            }
        }
        activity.record(&activations);
    }
    const order = try find(&activity, allocator, random, 1000);
    for (0..BLOCKS) |block| {
        for (order[block * BLOCK ..][0..BLOCK]) |pair| try std.testing.expectEqual(order[block * BLOCK] % BLOCKS, pair % BLOCKS);
    }
    try std.testing.expect(activity.blocks_per_position(&order) < 0.4 * activity.blocks_per_position(&unchanged));
}
