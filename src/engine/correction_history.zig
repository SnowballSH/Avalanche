//! What the search finds the evaluation to miss, by pawn structure and by the pieces of each side.
//! See docs/SEARCH.md "Correction history" and docs/THREADS.md "Correction histories".

const std = @import("std");
const platform = @import("../platform.zig");
const types = @import("../chess/types.zig");
const position = @import("../chess/position.zig");
const large_memory = platform.large_memory;

pub const SLOTS_PER_THREAD: usize = 16384;
/// More threads than this do not write to one table.
pub const MAX_THREADS_PER_TABLE: usize = 32;

pub const GRAIN: i32 = 256;
pub const LIMIT: i32 = 32 * GRAIN;
const MAX_BONUS: i32 = LIMIT / 4;
const WEIGHT_SCALE: i32 = 8;
const PAWN_WEIGHT: i32 = 8;
const NONPAWN_WEIGHT: i32 = 6;

pub fn weighted_correction(pawn: i32, nonpawn_white: i32, nonpawn_black: i32) i32 {
    return @divTrunc(PAWN_WEIGHT * pawn + NONPAWN_WEIGHT * (nonpawn_white + nonpawn_black), GRAIN * WEIGHT_SCALE);
}

/// Of two threads that update one entry at the same moment one may be ignored. The entry stays within `LIMIT`.
pub fn update(entry: *i16, best_score: i32, static_eval: i32, depth: usize) void {
    const diff = std.math.clamp(best_score - static_eval, -LIMIT, LIMIT);
    const bonus = std.math.clamp(diff * @as(i32, @intCast(depth)), -MAX_BONUS, MAX_BONUS);
    const value = read(entry);
    platform.atomic_store(i16, entry, @intCast(value + bonus - @divTrunc(value * @as(i32, @intCast(@abs(bonus))), LIMIT)), .monotonic);
}

inline fn read(entry: *const i16) i32 {
    return platform.atomic_load(i16, entry, .monotonic);
}

/// All entries by side to move, `nonpawn` then by the color of the key.
const Slot = struct {
    pawn: [types.N_COLORS]i16,
    nonpawn: [types.N_COLORS][types.N_COLORS]i16,
};

pub const CorrectionHistory = struct {
    /// None, or a power of two.
    slots: []align(large_memory.ALIGNMENT) Slot = large_memory.empty(Slot),

    /// Makes room for what `threads` threads learn. A table of another size is replaced by a cleared one.
    pub fn resize(self: *CorrectionHistory, threads: usize) void {
        const size = if (threads == 0) 0 else SLOTS_PER_THREAD * std.math.ceilPowerOfTwoAssert(usize, threads);
        if (size == self.slots.len) return;
        self.deinit();
        if (size == 0) return;
        self.slots = large_memory.alloc(Slot, size, "corrections") catch platform.fatal("out of memory: correction history", .{});
        self.clear();
    }

    pub fn deinit(self: *CorrectionHistory) void {
        if (self.slots.len > 0) large_memory.free(Slot, self.slots);
        self.* = .{};
    }

    pub fn clear(self: CorrectionHistory) void {
        @memset(std.mem.sliceAsBytes(self.slots), 0);
    }

    inline fn slot(self: CorrectionHistory, key: u64) *Slot {
        return &self.slots[@as(usize, @truncate(key)) & (self.slots.len - 1)];
    }

    pub inline fn pawn_entry(self: CorrectionHistory, pos: *const position.Position, comptime color: types.Color) *i16 {
        return &self.slot(pos.pawn_hash).pawn[@backingInt(color)];
    }

    pub inline fn nonpawn_entry(self: CorrectionHistory, pos: *const position.Position, comptime color: types.Color, comptime key_color: types.Color) *i16 {
        return &self.slot(pos.nonpawn_hash[@backingInt(key_color)]).nonpawn[@backingInt(color)][@backingInt(key_color)];
    }

    pub inline fn prefetch(self: CorrectionHistory, pos: *const position.Position, comptime color: types.Color) void {
        @prefetch(self.pawn_entry(pos, color), .{});
        @prefetch(self.nonpawn_entry(pos, color, .White), .{});
        @prefetch(self.nonpawn_entry(pos, color, .Black), .{});
    }

    pub inline fn correction(self: CorrectionHistory, pos: *const position.Position, comptime color: types.Color) i32 {
        return weighted_correction(
            read(self.pawn_entry(pos, color)),
            read(self.nonpawn_entry(pos, color, .White)),
            read(self.nonpawn_entry(pos, color, .Black)),
        );
    }

    pub fn learn(self: CorrectionHistory, pos: *const position.Position, comptime color: types.Color, best_score: i32, static_eval: i32, depth: usize) void {
        update(self.pawn_entry(pos, color), best_score, static_eval, depth);
        update(self.nonpawn_entry(pos, color, .White), best_score, static_eval, depth);
        update(self.nonpawn_entry(pos, color, .Black), best_score, static_eval, depth);
    }
};
