//! See "Compact feature rows" in docs/NNUE.md.

const std = @import("std");
const arch = @import("arch.zig");

const HIDDEN_SIZE = arch.HIDDEN_SIZE;
const WideRow = [HIDDEN_SIZE]i16;

pub const MAX_CORRECTIONS = 47;

const Correction = extern struct {
    column: u16,
    excess: i16,
};

pub const CompactRow = extern struct {
    low: [HIDDEN_SIZE]i8 align(64),
    correction_count: u32,
    corrections: [MAX_CORRECTIONS]Correction,

    /// False if the row has more weights outside an i8 than it can correct.
    fn encode(self: *CompactRow, wide: *const WideRow) bool {
        self.correction_count = 0;
        for (&self.low, wide, 0..) |*low, weight, column| {
            low.* = std.math.lossyCast(i8, weight);
            if (low.* == weight) continue;
            if (self.correction_count == MAX_CORRECTIONS) return false;
            self.corrections[self.correction_count] = .{ .column = @intCast(column), .excess = weight - low.* };
            self.correction_count += 1;
        }
        return true;
    }

    pub inline fn correct(self: *const CompactRow, comptime added: bool, accumulator: *arch.Accumulator) void {
        for (self.corrections[0..self.correction_count]) |correction| {
            const sum = &accumulator[correction.column];
            if (added) sum.* +%= correction.excess else sum.* -%= correction.excess;
        }
    }

    pub inline fn correct_both(self: *const CompactRow, comptime added: bool, accumulator: *arch.Accumulator, copy: *arch.Accumulator) void {
        for (self.corrections[0..self.correction_count]) |correction| {
            const sum = if (added) accumulator[correction.column] +% correction.excess else accumulator[correction.column] -% correction.excess;
            accumulator[correction.column] = sum;
            copy[correction.column] = sum;
        }
    }
};

comptime {
    std.debug.assert(@sizeOf(CompactRow) % 64 == 0);
    std.debug.assert(@sizeOf(CompactRow) == HIDDEN_SIZE + 4 * (MAX_CORRECTIONS + 1));
}

/// The number of weights outside an i8 in the row that has most of them. Above `MAX_CORRECTIONS` a network has no compact form.
pub fn most_corrections(wide: []const i16) usize {
    std.debug.assert(wide.len % HIDDEN_SIZE == 0);
    var most: usize = 0;
    var rows = std.mem.window(i16, wide, HIDDEN_SIZE, HIDDEN_SIZE);
    while (rows.next()) |row| {
        var needed: usize = 0;
        for (row) |weight| needed += @intFromBool(std.math.cast(i8, weight) == null);
        most = @max(most, needed);
    }
    return most;
}

/// False if some row cannot be represented; `rows` is then unusable.
pub fn encode_all(rows: []CompactRow, wide: []const i16) bool {
    std.debug.assert(wide.len == rows.len * HIDDEN_SIZE);
    for (rows, 0..) |*row, i| {
        if (!row.encode(wide[i * HIDDEN_SIZE ..][0..HIDDEN_SIZE])) return false;
    }
    return true;
}

fn expect_decodes_to(row: *const CompactRow, wide: *const WideRow) !void {
    var added: arch.Accumulator = @splat(0);
    var removed: arch.Accumulator = @splat(0);
    for (&added, &removed, row.low) |*plus, *minus, low| {
        plus.* = low;
        minus.* = -@as(i16, low);
    }
    row.correct(true, &added);
    row.correct(false, &removed);
    for (added, removed, wide) |plus, minus, weight| {
        try std.testing.expectEqual(weight, plus);
        try std.testing.expectEqual(-weight, minus);
    }
}

test "compact rows: every weight is recovered exactly, up to the largest number of corrections" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var wide: WideRow = undefined;
    var row: CompactRow = undefined;
    for ([_]usize{ 0, 1, 15, 16, MAX_CORRECTIONS }) |outliers| {
        for (&wide) |*weight| weight.* = random.int(i8);
        for (0..outliers) |i| {
            const extremes = [_]i16{ 128, -129, 505, -505 };
            wide[(i * 21) % HIDDEN_SIZE] = extremes[i % extremes.len];
        }
        try std.testing.expect(row.encode(&wide));
        try std.testing.expectEqual(outliers, row.correction_count);
        try expect_decodes_to(&row, &wide);
    }
}

test "compact rows: a row with too many wide weights is refused" {
    var wide: WideRow = @splat(0);
    for (wide[0 .. MAX_CORRECTIONS + 1]) |*weight| weight.* = 128;
    var row: CompactRow = undefined;
    try std.testing.expect(!row.encode(&wide));
}

test "compact rows: the largest number of corrections decides whether a network has a compact form" {
    var wide: [2 * HIDDEN_SIZE]i16 = @splat(-128);
    try std.testing.expectEqual(0, most_corrections(&wide));
    for ([_]usize{ MAX_CORRECTIONS, MAX_CORRECTIONS + 1 }) |outliers| {
        @memset(wide[HIDDEN_SIZE..][0..outliers], 128);
        try std.testing.expectEqual(outliers, most_corrections(&wide));
        var rows: [2]CompactRow = undefined;
        try std.testing.expectEqual(outliers <= MAX_CORRECTIONS, encode_all(&rows, &wide));
    }
}
