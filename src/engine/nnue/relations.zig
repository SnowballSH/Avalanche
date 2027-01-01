//! Huoshi v3. Row numbering must match training/src/huoshi.rs.
const std = @import("std");
const arch = @import("arch.zig");
const types = @import("../../chess/types.zig");
const tables = @import("../../chess/tables.zig");
const Position = @import("../../chess/position.zig").Position;
const Weights = [arch.relation_count][arch.HIDDEN_SIZE]i8;
const invalid = 65535;

/// A threat's row is `pair_start` + `source_start` + `target_rank`: the rows of an attacker and a victim are ordered by the
/// attacker's square, then by the attacked square. One table over all four would be 2 MB of cache misses.
var pair_start: [16][16]u16 = undefined;
var source_start: [16][64]u16 = undefined;
var target_rank: [16][64][64]u8 = undefined;

/// Two pieces of one type attack each other, which is one row: that of the lower square.
inline fn threat_row(attacker: u8, from: usize, victim: u8, to: usize) u16 {
    if ((attacker ^ victim) & 7 == 0 and from > to) return ordered_row(victim, to, attacker, from);
    return ordered_row(attacker, from, victim, to);
}

inline fn ordered_row(attacker: u8, from: usize, victim: u8, to: usize) u16 {
    return pair_start[attacker][victim] + source_start[attacker][from] + target_rank[attacker][from][to];
}

inline fn targets(a: types.Piece, s: types.Square, occ: u64) u64 {
    return switch (a) {
        .WHITE_PAWN => tables.get_pawn_attacks(.White, s),
        .BLACK_PAWN => tables.get_pawn_attacks(.Black, s),
        .WHITE_KING, .BLACK_KING, .NO_PIECE => 0,
        else => tables.get_attacks(a.piece_type(), s, occ),
    };
}

// Called after attack tables are ready, before search threads start.
pub fn init() void {
    @memset(std.mem.asBytes(&pair_start), 255);
    var next: u16 = 0;
    for ([_]usize{ 0, 8 }) |color| {
        for (0..5) |kind| {
            const a = color + kind;
            var rows: u16 = 0;
            for (0..64) |from| {
                if (kind == 0 and (from < 8 or from >= 56)) continue;
                source_start[a][from] = rows;
                var mask = targets(@fromBackingInt(@intCast(a)), @fromBackingInt(@intCast(from)), 0);
                var rank: u8 = 0;
                while (mask != 0) : (rank += 1) target_rank[a][from][types.pop_lsb(&mask).index()] = rank;
                rows += rank;
            }
            for ([_]usize{ 0, 8 }) |side| {
                for (0..5) |victim| {
                    if (kind == 0 and victim != 1 and victim != 3) continue;
                    if ((kind == 2 or kind == 3) and victim == 4) continue;
                    pair_start[a][side + victim] = next;
                    next += rows;
                }
            }
        }
    }
    std.debug.assert(next == 59808);
}

const Ids = [2]u16;
// The FEN reader also accepts composed positions with excess material.
// Each of 62 non-kings has at most eight hits. Six pawn ranks give
// 8 * C(6,2) same-file and 7 * 6 * 6 neighboring-file pairs.
const capacity = (if (arch.threats) 62 * 8 else 0) + (if (arch.pairs) 372 else 0);
const List = struct {
    rows: [capacity]Ids = undefined,
    len: usize = 0,
    // Issue both prefetches as soon as a changed row is known. Reference
    // enumeration can collect indices without loading the network.
    preload: ?*const Weights = null,
    fn push(self: *List, ids: Ids) void {
        if (self.preload) |weights| {
            inline for (0..2) |side| {
                const row: [*]const i8 = &weights[ids[side]];
                inline for (0..arch.HIDDEN_SIZE / 64) |line| @prefetch(row + 64 * line, .{ .locality = 2 });
            }
        }
        self.rows[self.len] = ids;
        self.len += 1;
    }
    fn slice(self: *const List) []const Ids {
        return self.rows[0..self.len];
    }
};
fn pair(a: u16, b: u16) u16 {
    const h = @max(a, b);
    return @intCast(arch.threat_count + h * (h - 1) / 2 + @min(a, b));
}
fn flips(pos: anytype) [2]u8 {
    const right: u64 = 0xf0f0f0f0f0f0f0f0;
    return .{ if (pos.piece_bitboards[5] & right != 0) 7 else 0, if (pos.piece_bitboards[13] & right != 0) 63 else 56 };
}

fn collect(pos: *const Position, flip: [2]u8, list: *List) void {
    const occ = pos.all_all_pieces();
    if (arch.threats) {
        var sources = occ & ~(pos.piece_bitboards[5] | pos.piece_bitboards[13]);
        while (sources != 0) {
            const sq = types.pop_lsb(&sources);
            const from = sq.index();
            const pc = pos.mailbox[from];
            const a = pc.index();
            var hits = targets(pc, sq, occ) & occ;
            while (hits != 0) {
                const to = types.pop_lsb(&hits).index();
                const v = pos.mailbox[to].index();
                if ((a ^ v) & 7 == 0 and from > to) continue;
                if (pair_start[a][v] == invalid) continue;
                list.push(.{ threat_row(a, from ^ flip[0], v, to ^ flip[0]), threat_row(a ^ 8, from ^ flip[1], v ^ 8, to ^ flip[1]) });
            }
        }
    }
    if (arch.pairs) {
        var pawns = pos.piece_bitboards[0] | pos.piece_bitboards[8];
        while (pawns != 0) {
            const from = types.pop_lsb(&pawns).index();
            const c = pos.mailbox[from].index() * 6;
            var others = pawns;
            while (others != 0) {
                const to = types.pop_lsb(&others).index();
                if (@abs(@as(i16, from & 7) - @as(i16, to & 7)) > 1) continue;
                const d = pos.mailbox[to].index() * 6;
                list.push(.{ pair((from ^ flip[0]) - 8 + c, (to ^ flip[0]) - 8 + d), pair((from ^ flip[1]) - 8 + 48 - c, (to ^ flip[1]) - 8 + 48 - d) });
            }
        }
    }
}

pub fn reference(pos: *const Position, weights: *const Weights, white: *arch.Accumulator, black: *arch.Accumulator) void {
    if (arch.relations == 0) return;
    var list: List = .{};
    collect(pos, flips(pos), &list);
    for (list.slice()) |ids| {
        for (white, black, weights[ids[0]], weights[ids[1]]) |*w, *b, x, y| {
            w.* +%= x;
            b.* +%= y;
        }
    }
}

const BLOCK = 128;
const Block = @Vector(BLOCK, i16);

/// The part of a position that the relations depend on. It can be taken back to a position whose sums were never needed.
pub const Board = struct {
    mailbox: [64]types.Piece,
    piece_bitboards: @FieldType(Position, "piece_bitboards"),

    pub fn of(pos: *const Position) Board {
        return .{ .mailbox = pos.mailbox, .piece_bitboards = pos.piece_bitboards };
    }

    pub fn put(self: *Board, piece: types.Piece, square: types.Square) void {
        self.mailbox[square.index()] = piece;
        self.piece_bitboards[piece.index()] |= types.SquareIndexBB[square.index()];
    }

    pub fn take(self: *Board, piece: types.Piece, square: types.Square) void {
        self.mailbox[square.index()] = .NO_PIECE;
        self.piece_bitboards[piece.index()] &= ~types.SquareIndexBB[square.index()];
    }

    fn occupied(self: *const Board) u64 {
        var all: u64 = 0;
        for (self.piece_bitboards[0..6], self.piece_bitboards[8..14]) |white, black| all |= white | black;
        return all;
    }
};

// Compare old and new attack masks only for potentially affected sources.
// Captures can replace a target without changing its occupancy.
const Frame = struct {
    sums: [2]arch.Accumulator align(64),
    occ: u64,
    sources: u64,
    board: [64]types.Piece,
    flip: [2]u8,
    pawns: [2]u64,

    inline fn threats(self: *const Frame, from: u8, mask: u64, list: *List) void {
        var hits = mask;
        const a = self.board[from].index();
        while (hits != 0) {
            const to = types.pop_lsb(&hits).index();
            const v = self.board[to].index();
            if ((a ^ v) & 7 == 0 and from > to) continue;
            if (pair_start[a][v] == invalid) continue;
            list.push(.{ threat_row(a, from ^ self.flip[0], v, to ^ self.flip[0]), threat_row(a ^ 8, from ^ self.flip[1], v ^ 8, to ^ self.flip[1]) });
        }
    }

    fn pawn_changes(self: *const Frame, mask: u64, list: *List) void {
        var changed = mask & (self.pawns[0] | self.pawns[1]);
        var available = self.pawns[0] | self.pawns[1];
        while (changed != 0) {
            const from = types.pop_lsb(&changed).index();
            available &= ~(@as(u64, 1) << @intCast(from));
            const c = self.board[from].index() * 6;
            const file = types.MaskFile[from & 7];
            var others = available & (file | ((file & ~types.MaskFile[7]) << 1) | ((file & ~types.MaskFile[0]) >> 1));
            while (others != 0) {
                const to = types.pop_lsb(&others).index();
                const d = self.board[to].index() * 6;
                list.push(.{ pair((from ^ self.flip[0]) - 8 + c, (to ^ self.flip[0]) - 8 + d), pair((from ^ self.flip[1]) - 8 + 48 - c, (to ^ self.flip[1]) - 8 + 48 - d) });
            }
        }
    }

    pub noinline fn update(self: *Frame, pos: *const Board, parent: ?*const Frame, weights: *const Weights) void {
        self.flip = flips(pos);
        self.pawns = .{ pos.piece_bitboards[0], pos.piece_bitboards[8] };
        self.board = pos.mailbox;
        const prev = if (parent) |p| if (std.meta.eql(p.flip, self.flip)) p else null else null;
        var adds: List = undefined;
        adds.len = 0;
        adds.preload = weights;
        var subs: List = undefined;
        subs.len = 0;
        subs.preload = weights;
        if (arch.threats) {
            const occ = pos.occupied();
            self.sources = occ & ~(pos.piece_bitboards[5] | pos.piece_bitboards[13]);
            const changed: u64 = if (prev) |old| blk: {
                // Wasm SIMD needs one 16-byte comparison per bitmask. Packing
                // a 64-lane comparison directly loses changed squares there.
                const lanes = if (arch.wasm_simd) 16 else 64;
                const Vec = @Vector(lanes, u8);
                const Mask = @Int(.unsigned, lanes);
                var bits: u64 = 0;
                inline for (0..64 / lanes) |block| {
                    const start = block * lanes;
                    const before: Vec = @bitCast(old.board[start..][0..lanes].*);
                    const after: Vec = @bitCast(self.board[start..][0..lanes].*);
                    const mask: Mask = @bitCast(before != after);
                    bits |= @as(u64, mask) << start;
                }
                break :blk bits;
            } else ~@as(u64, 0);
            self.occ = occ;
            var sources = self.sources;
            if (prev) |old| {
                const bb = &pos.piece_bitboards;
                const queens = bb[4] | bb[12];
                const diagonal = bb[2] | bb[10] | queens;
                const orthogonal = bb[3] | bb[11] | queens;
                const knights = bb[1] | bb[9];
                // A stationary slider whose targets changed sees at least the
                // nearest changed square on that ray under either occupancy.
                var affected = changed | (tables.get_pawn_attacks_bb(.Black, changed) & bb[0]) |
                    (tables.get_pawn_attacks_bb(.White, changed) & bb[8]);
                var squares = changed;
                while (squares != 0) {
                    const sq = types.pop_lsb(&squares);
                    affected |= (tables.get_attacks(.Knight, sq, occ) & knights) |
                        (tables.get_bishop_attacks(sq, occ) & diagonal) |
                        (tables.get_rook_attacks(sq, occ) & orthogonal);
                }
                sources &= affected;
                var removed = old.sources & changed;
                while (removed != 0) {
                    const sq = types.pop_lsb(&removed);
                    const from = sq.index();
                    old.threats(from, targets(old.board[from], sq, old.occ) & old.occ, &subs);
                }
            }
            while (sources != 0) {
                const sq = types.pop_lsb(&sources);
                const from = sq.index();
                const new = targets(self.board[from], sq, occ) & occ;
                if (prev != null and (changed & (@as(u64, 1) << @intCast(from))) == 0) {
                    const old = prev.?;
                    const before = targets(self.board[from], sq, old.occ) & old.occ;
                    const diff = (new ^ before) | changed;
                    self.threats(from, new & diff, &adds);
                    old.threats(from, before & diff, &subs);
                } else self.threats(from, new, &adds);
            }
        }
        if (arch.pairs) {
            if (prev) |old| {
                const mask = (old.pawns[0] ^ self.pawns[0]) | (old.pawns[1] ^ self.pawns[1]);
                if (mask != 0) {
                    old.pawn_changes(mask, &subs);
                    self.pawn_changes(mask, &adds);
                }
            } else self.pawn_changes(~@as(u64, 0), &adds);
        }
        for (0..2) |side| self.sum_rows(side, if (prev) |old| &old.sums[side] else null, adds.slice(), subs.slice(), weights);
    }

    fn sum_rows(self: *Frame, side: usize, before: ?*const arch.Accumulator, adds: []const Ids, subs: []const Ids, weights: *const Weights) void {
        var i: usize = 0;
        while (i < arch.HIDDEN_SIZE) : (i += BLOCK) {
            var total: Block = if (before) |old| old[i..][0..BLOCK].* else @splat(0);
            // t - a = ~(~t + a): with two loops that add, the compiler keeps the sums in their registers.
            if (subs.len > 0) total = ~add_rows(~total, side, i, subs, weights);
            self.sums[side][i..][0..BLOCK].* = add_rows(total, side, i, adds, weights);
        }
    }

    inline fn add_rows(start: Block, side: usize, i: usize, ids: []const Ids, weights: *const Weights) Block {
        var total = start;
        // By pointer: a copied pair goes through the stack on x86.
        for (ids) |*row| {
            const v: @Vector(BLOCK, i8) = weights[row[side]][i..][0..BLOCK].*;
            total +%= @as(Block, v);
        }
        return total;
    }

    pub inline fn same_pawns(self: *const Frame, pos: *const Board) bool {
        return self.pawns[0] == pos.piece_bitboards[0] and self.pawns[1] == pos.piece_bitboards[8] and std.meta.eql(self.flip, flips(pos));
    }
};

pub fn Cache(comptime n: usize) type {
    return struct { frames: [n]Frame };
}

test "Huoshi rows match Bullet under different king mirrors" {
    if (arch.relations == 0) return error.SkipZigTest;
    const support = @import("../../tests/support.zig");
    support.init_tables();
    const pos = try support.position_at("1r4k1/2b2p2/3n2p1/2P1r3/1P2B3/1R3N2/5P2/2K1Q3 w - - 0 1");
    defer support.destroy_position(pos);
    const expected = [_]Ids{ .{ 214, 29941 }, .{ 1778, 33501 }, .{ 3128, 31479 }, .{ 4501, 36714 }, .{ 6185, 33910 }, .{ 8423, 42312 }, .{ 9316, 43211 }, .{ 15437, 53890 }, .{ 15441, 53886 }, .{ 18354, 56797 }, .{ 31151, 2784 }, .{ 32163, 428 }, .{ 36858, 4357 }, .{ 37979, 5476 }, .{ 38590, 12145 }, .{ 38881, 11854 }, .{ 40379, 13940 }, .{ 60150, 62880 }, .{ 63468, 63822 }, .{ 64091, 63815 }, .{ 64172, 59846 } };
    var list: List = .{};
    collect(pos, flips(pos), &list);
    var count: usize = 0;
    for (expected) |ids| {
        const pp = ids[0] >= 59808;
        if (if (pp) !arch.pairs else !arch.threats) continue;
        const offset: u16 = if (!arch.threats) 59808 else 0;
        for (list.slice()) |actual| {
            if (actual[0] == ids[0] - offset and actual[1] == ids[1] - offset) break;
        } else return error.MissingRelation;
        count += 1;
    }
    try std.testing.expectEqual(count, list.len);
}

test "Huoshi rows of two pieces of one type belong to the lower square, whatever their colours" {
    if (!arch.threats) return error.SkipZigTest;
    const support = @import("../../tests/support.zig");
    support.init_tables();
    // The white knight is on the lower square in White's view, the black one in Black's.
    const pos = try support.position_at("k7/8/8/3n4/8/2N5/8/K7 w - - 0 1");
    defer support.destroy_position(pos);
    var list: List = .{};
    collect(pos, flips(pos), &list);
    try std.testing.expectEqualSlices(Ids, &.{.{ 2433, 2492 }}, list.slice());
}
