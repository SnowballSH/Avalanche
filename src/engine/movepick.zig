//! Move ordering of the search. See docs/SEARCH.md ("Move picking").
const std = @import("std");
const builtin = @import("builtin");
const types = @import("../chess/types.zig");
const position = @import("../chess/position.zig");
const search = @import("search.zig");
const see = @import("see.zig");
const parameters = @import("parameters.zig");

pub const MVV_LVA = [6][6]i32{ .{ 205, 204, 203, 202, 201, 200 }, .{ 305, 304, 303, 302, 301, 300 }, .{ 405, 404, 403, 402, 401, 400 }, .{ 505, 504, 503, 502, 501, 500 }, .{ 605, 604, 603, 602, 601, 600 }, .{ 705, 704, 703, 702, 701, 700 } };

pub const SORT_HASH: i32 = 6_000_000;
pub const SORT_WINNING_CAPTURE: i32 = 1_000_000;
pub const SORT_LOSING_CAPTURE: i32 = 0;
pub const SORT_WINNING_CAPTURE_FLOOR: i32 = SORT_WINNING_CAPTURE + std.math.minInt(CaptureHistoryEntry);
pub const CAPTURE_VICTIM_SCALE: i32 = 32;
pub const SORT_QUIET: i32 = 0;
pub const SORT_KILLER_1: i32 = 900_000;
pub const SORT_KILLER_2: i32 = 800_000;
pub const SORT_COUNTER_MOVE: i32 = 600_000;
pub const SORT_QUEEN_PROMOTION: i32 = 1_000_000;
pub const SORT_KNIGHT_PROMOTION: i32 = 650_000;
const CONT_HIST_WEIGHT_SCALE: i32 = 128;
const CAPTURE_OR_PROMOTION: u16 = @backingInt(types.MoveFlags.CAPTURE) | @backingInt(types.MoveFlags.PR_KNIGHT);

const CaptureHistoryEntry = std.meta.Child(@typeInfo(@TypeOf(search.Searcher.capture_history_entry)).@"fn".return_type.?);

/// The score of a quiet move that waits for `quiet_score`. Less than any other.
pub const UNSCORED: i32 = -(1 << 23);

const MAX_BLOCK_LEN = 16;
const NATIVE_BLOCK_LEN = @min(std.simd.suggestVectorLength(i32) orelse 4, MAX_BLOCK_LEN);

/// A score and the slot of its move in one integer. The greatest key is the first move with the greatest score.
const Key = packed struct(i32) {
    slots_behind: u8,
    score: i24,

    const LEAST: i32 = std.math.minInt(i32);

    comptime {
        std.debug.assert(types.MoveList.CAPACITY == 1 << 8);
    }

    inline fn of(score: i32, slot: usize) i32 {
        return @bitCast(Key{ .slots_behind = ~@as(u8, @intCast(slot)), .score = @intCast(score) });
    }

    inline fn slot_of(key: i32) usize {
        return ~@as(Key, @bitCast(key)).slots_behind;
    }

    inline fn score_of(key: i32) i32 {
        return @as(Key, @bitCast(key)).score;
    }
};

/// The keys past the last move of a list, up to the end of the last block read, are as low as those of unscored moves.
const KEYS_CAPACITY = types.MoveList.CAPACITY + 2 * MAX_BLOCK_LEN;
const UNSCORED_KEYS: [KEYS_CAPACITY]i32 = blk: {
    var keys: [KEYS_CAPACITY]i32 = @splat(Key.LEAST);
    for (keys[0..types.MoveList.CAPACITY], 0..) |*key, slot| key.* = Key.of(UNSCORED, slot);
    break :blk keys;
};

pub const MOVE_BLOCK_LEN = @min(std.simd.suggestVectorLength(u16) orelse 8, 32);
pub const MoveBlock = @Vector(MOVE_BLOCK_LEN, u16);

comptime {
    std.debug.assert(types.MoveList.CAPACITY % MOVE_BLOCK_LEN == 0);
}

const MoveMask = @Int(.unsigned, MOVE_BLOCK_LEN);

/// `Context` knows the hash move and tells the plain quiet moves of a block (`are_plain_quiets`), which it scores with
/// `quiet_score`. It scores the others with `score`, a capture as if its exchange won, which `exchange_wins` tells.
pub fn PickerOver(comptime Context: type, comptime block_len: usize) type {
    comptime std.debug.assert(block_len >= 1 and block_len <= MAX_BLOCK_LEN);

    return struct {
        const Self = @This();
        const Block = @Vector(block_len, i32);
        const Scored = enum { nothing, all_but_quiets, everything };

        context: Context,
        moves: []types.Move,
        keys: [KEYS_CAPACITY]i32,
        scored: Scored,
        picked: usize,

        /// `context` is filled in place before this, not passed and copied (docs/SEARCH.md, "Move picking").
        pub fn init(self: *Self, list: *types.MoveList) void {
            self.moves = list.mutable_items();
            self.scored = .nothing;
            self.picked = 0;
        }

        pub inline fn next(self: *Self) ?types.Move {
            const step = self.picked;
            if (step == self.moves.len) return null;
            self.picked = step + 1;
            if (step == 0) {
                if (self.slot_of_hash_move()) |slot| {
                    self.keys[0] = Key.of(SORT_HASH, 0);
                    const move = self.moves[slot];
                    self.moves[slot] = self.moves[0];
                    self.moves[0] = move;
                    return move;
                }
            }
            return self.pick_best(step);
        }

        pub inline fn index(self: *const Self) usize {
            return self.picked - 1;
        }

        pub inline fn current_is_winning_capture(self: *const Self) bool {
            return Key.score_of(self.keys[self.index()]) >= SORT_WINNING_CAPTURE_FLOOR;
        }

        pub inline fn unpicked(self: *const Self) []const types.Move {
            return self.moves[self.picked..];
        }

        inline fn slot_of_hash_move(self: *const Self) ?usize {
            const hash_move = self.context.hash_move().to_u16();
            if (hash_move == 0) return null;
            return std.mem.findScalar(u16, @ptrCast(self.moves), hash_move);
        }

        fn pick_best(self: *Self, step: usize) types.Move {
            var key = if (self.scored == .nothing) self.score_all_but_quiets(step) else self.greatest_key(step);
            while (true) {
                const slot = Key.slot_of(key);
                const score = Key.score_of(key);
                if (score < SORT_COUNTER_MOVE and self.scored == .all_but_quiets) {
                    key = @max(key, self.score_quiets(step));
                    continue;
                }
                const move = self.moves[slot];
                if (score >= SORT_WINNING_CAPTURE_FLOOR and move.is_capture() and !self.context.exchange_wins(move)) {
                    self.keys[slot] = Key.of(losing_score(score), slot);
                    key = self.greatest_key(step);
                    continue;
                }
                self.moves[slot] = self.moves[step];
                self.keys[slot] = Key.of(Key.score_of(self.keys[step]), slot);
                self.moves[step] = move;
                self.keys[step] = key;
                return move;
            }
        }

        inline fn greatest_key(self: *const Self, first: usize) i32 {
            var greatest: Block = self.keys[first..][0..block_len].*;
            var start = first + block_len;
            while (start < self.moves.len) : (start += block_len) {
                greatest = @max(greatest, @as(Block, self.keys[start..][0..block_len].*));
            }
            return @reduce(.Max, greatest);
        }

        inline fn losing_score(winning_score: i32) i32 {
            return @min(winning_score - (SORT_WINNING_CAPTURE - SORT_LOSING_CAPTURE), SORT_WINNING_CAPTURE_FLOOR - 1);
        }

        /// Both scoring functions return the greatest key they write. To read it back at once would wait for the stores.
        fn score_all_but_quiets(self: *Self, first: usize) i32 {
            var unscored = first;
            while (unscored < self.moves.len + block_len - 1) : (unscored += block_len) {
                self.keys[unscored..][0..block_len].* = UNSCORED_KEYS[unscored..][0..block_len].*;
            }
            var greatest = Key.LEAST;
            // The whole array of the list, so that the last block can be read past the last move.
            const encoded: *const [types.MoveList.CAPACITY]u16 = @ptrCast(self.moves.ptr);
            var quiets = self.moves.len - first;
            var start: usize = 0;
            while (start < self.moves.len) : (start += MOVE_BLOCK_LEN) {
                const block: MoveBlock = encoded[start..][0..MOVE_BLOCK_LEN].*;
                var special = ~@as(MoveMask, @bitCast(self.context.are_plain_quiets(block)));
                special &= slots_below(self.moves.len, start) & ~slots_below(first, start);
                quiets -= @popCount(special);
                while (special != 0) : (special &= special - 1) {
                    const slot = start + @ctz(special);
                    const key = Key.of(self.context.score(self.moves[slot]), slot);
                    self.keys[slot] = key;
                    greatest = @max(greatest, key);
                }
            }
            self.scored = if (quiets == 0) .everything else .all_but_quiets;
            return greatest;
        }

        inline fn slots_below(end: usize, start: usize) MoveMask {
            const count = end -| start;
            return if (count >= MOVE_BLOCK_LEN) std.math.maxInt(MoveMask) else (@as(MoveMask, 1) << @intCast(count)) - 1;
        }

        fn score_quiets(self: *Self, first: usize) i32 {
            self.scored = .everything;
            var greatest = Key.LEAST;
            for (self.moves[first..], self.keys[first..self.moves.len], first..) |move, *key, slot| {
                if (Key.score_of(key.*) != UNSCORED) continue;
                key.* = Key.of(self.context.quiet_score(move), slot);
                greatest = @max(greatest, key.*);
            }
            return greatest;
        }
    };
}

pub const MovePicker = PickerOver(SearchContext, NATIVE_BLOCK_LEN);

const SearchContext = struct {
    const Self = @This();
    const ContinuationTable = search.PieceToHistory;
    const ContinuationEntry = std.meta.Child(std.meta.Child(ContinuationTable));
    const CONTINUATION_WEIGHT_NAMES = [search.CONTINUATION_PLIES_AGO.len][]const u8{ "ContHistWeight1", "ContHistWeight2", "ContHistWeight4" };

    searcher: *search.Searcher,
    pos: *position.Position,
    threatened: types.Bitboard,
    hashmove: types.Move,
    killers: [2]types.Move,
    counter_move: types.Move,
    history: *const search.QuietHistory,
    pawn_history: *const search.PieceToHistory,
    check_squares: *const position.Position.CheckSquares,
    exchange_margin: i32,
    continuations: [search.CONTINUATION_PLIES_AGO.len]?*const ContinuationTable,
    continuation_weights: [search.CONTINUATION_PLIES_AGO.len]i32,

    pub fn set(self: *Self, searcher: *search.Searcher, pos: *position.Position, hashmove: types.Move, check_squares: *const position.Position.CheckSquares, exchange_margin: i32, without_continuation_history: bool) void {
        const ply = searcher.ply;
        const last = if (ply > 0) searcher.move_history[ply - 1] else types.Move.empty();
        self.* = .{
            .searcher = searcher,
            .pos = pos,
            .hashmove = hashmove,
            .threatened = pos.threatened,
            .killers = searcher.killer[ply],
            .counter_move = if (ply >= 1) searcher.counter_moves[@backingInt(pos.turn)][last.from][last.to] else types.Move.empty(),
            .history = &searcher.move_histories.main[@backingInt(pos.turn)],
            .pawn_history = searcher.pawn_history_of(pos),
            .check_squares = check_squares,
            .exchange_margin = exchange_margin,
            .continuations = @splat(null),
            .continuation_weights = .{ parameters.ContHistWeight1, parameters.ContHistWeight2, parameters.ContHistWeight4 },
        };
        if (without_continuation_history) return;
        for (search.CONTINUATION_PLIES_AGO, &self.continuations) |plies_ago, *table| {
            if (ply < plies_ago + 1) continue;
            const prev = searcher.move_history[ply - plies_ago - 1];
            if (prev.to_u16() == 0) continue;
            table.* = &searcher.move_histories.continuation[searcher.moved_piece_history[ply - plies_ago - 1].pure_index()][prev.to];
        }
    }

    pub inline fn hash_move(self: *const Self) types.Move {
        return self.hashmove;
    }

    pub inline fn exchange_wins(self: *const Self, move: types.Move) bool {
        return move.get_flags() == .EN_PASSANT or see.see_threshold(self.pos, move, -self.exchange_margin);
    }

    pub inline fn are_plain_quiets(self: *const Self, moves: MoveBlock) @Vector(MOVE_BLOCK_LEN, bool) {
        const capture_or_promotion: MoveBlock = @splat(CAPTURE_OR_PROMOTION);
        var is_special = moves & capture_or_promotion;
        inline for (.{ self.killers[0], self.killers[1], self.counter_move }) |favourite| {
            is_special |= @select(u16, moves == @as(MoveBlock, @splat(favourite.to_u16())), capture_or_promotion, @as(MoveBlock, @splat(0)));
        }
        return is_special == @as(MoveBlock, @splat(0));
    }

    pub inline fn score(self: *const Self, move: types.Move) i32 {
        const pos = self.pos;
        var bonus: i32 = 0;
        if (move.is_promotion()) {
            if (move.get_flags().promote_type() == types.PieceType.Queen) {
                bonus = SORT_QUEEN_PROMOTION;
            } else if (move.get_flags().promote_type() == types.PieceType.Knight) {
                bonus = SORT_KNIGHT_PROMOTION;
            }
        }
        if (move.is_capture()) {
            const victim = pos.mailbox[move.to];
            const victim_attacker = if (victim == types.Piece.NO_PIECE) MVV_LVA[0][0] else MVV_LVA[victim.piece_type().index()][pos.mailbox[move.from].piece_type().index()];
            return bonus + SORT_WINNING_CAPTURE + victim_attacker * CAPTURE_VICTIM_SCALE + self.searcher.capture_history_entry(pos, move).*;
        }

        if (self.killers[0].to_u16() == move.to_u16()) return bonus + SORT_KILLER_1;
        if (self.killers[1].to_u16() == move.to_u16()) return bonus + SORT_KILLER_2;
        if (self.counter_move.to_u16() == move.to_u16()) return bonus + SORT_COUNTER_MOVE;

        return bonus + self.quiet_score(move);
    }

    pub fn quiet_score(self: *const Self, move: types.Move) i32 {
        const pos = self.pos;
        var result = SORT_QUIET + search.quiet_history_entry(self.history, self.threatened, move).*;
        const piece = pos.mailbox[move.from].pure_index();
        result += self.pawn_history[piece][move.to];
        for (self.continuations, self.continuation_weights) |continuation, weight| {
            const table = continuation orelse continue;
            result += @divTrunc(@as(i32, table[piece][move.to]) * weight, CONT_HIST_WEIGHT_SCALE);
        }
        if (search.attacks_king(self.check_squares, pos.mailbox[move.from], move) and see.see_threshold(pos, move, 0)) result += parameters.SafeCheckBonus;
        return result;
    }

    comptime {
        const least_bonus = @min(0, SORT_KNIGHT_PROMOTION, SORT_QUEEN_PROMOTION);
        const greatest_bonus = @max(0, SORT_KNIGHT_PROMOTION, SORT_QUEEN_PROMOTION);
        const greatest_bonus_short_of_queen = @max(0, SORT_KNIGHT_PROMOTION);

        var least_victim_attacker: i32 = std.math.maxInt(i32);
        var greatest_victim_attacker: i32 = std.math.minInt(i32);
        for (MVV_LVA) |by_attacker| {
            least_victim_attacker = @min(least_victim_attacker, std.mem.min(i32, &by_attacker));
            greatest_victim_attacker = @max(greatest_victim_attacker, std.mem.max(i32, &by_attacker));
        }
        const least_capture = least_victim_attacker * CAPTURE_VICTIM_SCALE + std.math.minInt(CaptureHistoryEntry);
        const greatest_capture = greatest_victim_attacker * CAPTURE_VICTIM_SCALE + std.math.maxInt(CaptureHistoryEntry);

        if (least_bonus + SORT_WINNING_CAPTURE + least_capture < SORT_WINNING_CAPTURE_FLOOR) {
            @compileError("a capture whose exchange wins can score below SORT_WINNING_CAPTURE_FLOOR");
        }
        if (greatest_bonus_short_of_queen + SORT_LOSING_CAPTURE + greatest_capture >= SORT_WINNING_CAPTURE_FLOOR) {
            @compileError("a capture whose exchange loses can reach SORT_WINNING_CAPTURE_FLOOR without promoting to a queen");
        }

        const greatest_history = parameters.limits_of("HistoryGravityMax").greatest;
        var greatest_continuation: i32 = 0;
        for (CONTINUATION_WEIGHT_NAMES) |weight_name| {
            greatest_continuation += @divTrunc(-std.math.minInt(ContinuationEntry) * parameters.limits_of(weight_name).greatest, CONT_HIST_WEIGHT_SCALE);
        }
        const greatest_quiet = SORT_QUIET + 2 * greatest_history + greatest_continuation + parameters.limits_of("SafeCheckBonus").greatest;
        const greatest_before_bonus = @max(SORT_WINNING_CAPTURE + greatest_capture, SORT_KILLER_1, SORT_KILLER_2, SORT_COUNTER_MOVE, greatest_quiet);
        if (greatest_quiet >= SORT_COUNTER_MOVE) {
            @compileError("a quiet move that is not scored yet can outscore a move the picker returns before it scores the quiet ones");
        }
        if (@max(SORT_HASH, greatest_bonus + greatest_before_bonus) > std.math.maxInt(@FieldType(Key, "score")) or -greatest_quiet <= UNSCORED) {
            @compileError("a score does not fit into the key of a move, or can be as low as that of a move without one");
        }
    }
};
