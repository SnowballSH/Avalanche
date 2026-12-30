const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");

pub const KingAttacks = [64]types.Bitboard{
    0x302,              0x705,              0xe0a,              0x1c14,
    0x3828,             0x7050,             0xe0a0,             0xc040,
    0x30203,            0x70507,            0xe0a0e,            0x1c141c,
    0x382838,           0x705070,           0xe0a0e0,           0xc040c0,
    0x3020300,          0x7050700,          0xe0a0e00,          0x1c141c00,
    0x38283800,         0x70507000,         0xe0a0e000,         0xc040c000,
    0x302030000,        0x705070000,        0xe0a0e0000,        0x1c141c0000,
    0x3828380000,       0x7050700000,       0xe0a0e00000,       0xc040c00000,
    0x30203000000,      0x70507000000,      0xe0a0e000000,      0x1c141c000000,
    0x382838000000,     0x705070000000,     0xe0a0e0000000,     0xc040c0000000,
    0x3020300000000,    0x7050700000000,    0xe0a0e00000000,    0x1c141c00000000,
    0x38283800000000,   0x70507000000000,   0xe0a0e000000000,   0xc040c000000000,
    0x302030000000000,  0x705070000000000,  0xe0a0e0000000000,  0x1c141c0000000000,
    0x3828380000000000, 0x7050700000000000, 0xe0a0e00000000000, 0xc040c00000000000,
    0x203000000000000,  0x507000000000000,  0xa0e000000000000,  0x141c000000000000,
    0x2838000000000000, 0x5070000000000000, 0xa0e0000000000000, 0x40c0000000000000,
};

pub const KnightAttacks = [64]types.Bitboard{
    0x20400,            0x50800,            0xa1100,            0x142200,
    0x284400,           0x508800,           0xa01000,           0x402000,
    0x2040004,          0x5080008,          0xa110011,          0x14220022,
    0x28440044,         0x50880088,         0xa0100010,         0x40200020,
    0x204000402,        0x508000805,        0xa1100110a,        0x1422002214,
    0x2844004428,       0x5088008850,       0xa0100010a0,       0x4020002040,
    0x20400040200,      0x50800080500,      0xa1100110a00,      0x142200221400,
    0x284400442800,     0x508800885000,     0xa0100010a000,     0x402000204000,
    0x2040004020000,    0x5080008050000,    0xa1100110a0000,    0x14220022140000,
    0x28440044280000,   0x50880088500000,   0xa0100010a00000,   0x40200020400000,
    0x204000402000000,  0x508000805000000,  0xa1100110a000000,  0x1422002214000000,
    0x2844004428000000, 0x5088008850000000, 0xa0100010a0000000, 0x4020002040000000,
    0x400040200000000,  0x800080500000000,  0x1100110a00000000, 0x2200221400000000,
    0x4400442800000000, 0x8800885000000000, 0x100010a000000000, 0x2000204000000000,
    0x4020000000000,    0x8050000000000,    0x110a0000000000,   0x22140000000000,
    0x44280000000000,   0x0088500000000000, 0x0010a00000000000, 0x20400000000000,
};

pub const WhitePawnAttacks = [64]types.Bitboard{
    0x200,              0x500,              0xa00,              0x1400,
    0x2800,             0x5000,             0xa000,             0x4000,
    0x20000,            0x50000,            0xa0000,            0x140000,
    0x280000,           0x500000,           0xa00000,           0x400000,
    0x2000000,          0x5000000,          0xa000000,          0x14000000,
    0x28000000,         0x50000000,         0xa0000000,         0x40000000,
    0x200000000,        0x500000000,        0xa00000000,        0x1400000000,
    0x2800000000,       0x5000000000,       0xa000000000,       0x4000000000,
    0x20000000000,      0x50000000000,      0xa0000000000,      0x140000000000,
    0x280000000000,     0x500000000000,     0xa00000000000,     0x400000000000,
    0x2000000000000,    0x5000000000000,    0xa000000000000,    0x14000000000000,
    0x28000000000000,   0x50000000000000,   0xa0000000000000,   0x40000000000000,
    0x200000000000000,  0x500000000000000,  0xa00000000000000,  0x1400000000000000,
    0x2800000000000000, 0x5000000000000000, 0xa000000000000000, 0x4000000000000000,
    0x0,                0x0,                0x0,                0x0,
    0x0,                0x0,                0x0,                0x0,
};

pub const BlackPawnAttacks = [64]types.Bitboard{
    0x0,              0x0,              0x0,              0x0,
    0x0,              0x0,              0x0,              0x0,
    0x2,              0x5,              0xa,              0x14,
    0x28,             0x50,             0xa0,             0x40,
    0x200,            0x500,            0xa00,            0x1400,
    0x2800,           0x5000,           0xa000,           0x4000,
    0x20000,          0x50000,          0xa0000,          0x140000,
    0x280000,         0x500000,         0xa00000,         0x400000,
    0x2000000,        0x5000000,        0xa000000,        0x14000000,
    0x28000000,       0x50000000,       0xa0000000,       0x40000000,
    0x200000000,      0x500000000,      0xa00000000,      0x1400000000,
    0x2800000000,     0x5000000000,     0xa000000000,     0x4000000000,
    0x20000000000,    0x50000000000,    0xa0000000000,    0x140000000000,
    0x280000000000,   0x500000000000,   0xa00000000000,   0x400000000000,
    0x2000000000000,  0x5000000000000,  0xa000000000000,  0x14000000000000,
    0x28000000000000, 0x50000000000000, 0xa0000000000000, 0x40000000000000,
};

/// How the attacks of a slider along a line are found. See docs/BOARD.md, "Sliding attacks".
pub const LineMethod = enum { reversed_bits, reversed_bytes, nearest_blockers };

const LINE_METHOD: LineMethod = switch (builtin.cpu.arch) {
    .aarch64 => .reversed_bits,
    .x86_64 => .reversed_bytes,
    else => .nearest_blockers,
};

/// Two lines through a square, without the square itself.
const LinePair = [2]types.Bitboard;

const RookLines: [types.N_SQUARES]LinePair = blk: {
    var lines: [types.N_SQUARES]LinePair = undefined;
    for (&lines, 0..) |*pair, sq| pair.* = lines_without(sq, types.MaskFile[types.file_plain(sq)], types.MaskRank[types.rank_plain(sq)]);
    break :blk lines;
};

const BishopLines: [types.N_SQUARES]LinePair = blk: {
    var lines: [types.N_SQUARES]LinePair = undefined;
    for (&lines, 0..) |*pair, sq| pair.* = lines_without(sq, types.MaskDiagonal[types.diagonal_plain(sq)], types.MaskAntiDiagonal[types.anti_diagonal_plain(sq)]);
    break :blk lines;
};

fn lines_without(square: usize, first: types.Bitboard, second: types.Bitboard) LinePair {
    return .{ first & ~types.SquareIndexBB[square], second & ~types.SquareIndexBB[square] };
}

/// The squares a slider reaches along a line that does not contain its own square.
inline fn attacks_along(comptime method: LineMethod, line: types.Bitboard, square: types.Square, occ: types.Bitboard) types.Bitboard {
    const slider = @as(types.Bitboard, 1) << @intCast(square.index());
    const blockers = occ & line;
    return line & switch (method) {
        .reversed_bits => (blockers -% slider) ^ @bitReverse(@bitReverse(blockers) -% @bitReverse(slider)),
        .reversed_bytes => (blockers -% slider) ^ @byteSwap(@byteSwap(blockers) -% @byteSwap(slider)),
        .nearest_blockers => blk: {
            const above = blockers & (0 -% slider);
            const below = blockers & (slider -% 1);
            const nearest_above = above & (0 -% above);
            const nearest_below = @as(types.Bitboard, 1 << 63) >> @intCast(@clz(below | 1));
            break :blk (nearest_above << 1) -% nearest_below;
        },
    };
}

/// A byte swap mirrors a line that has one square on each rank, so a rank needs another method.
inline fn along_rank(comptime method: LineMethod) LineMethod {
    return if (method == .reversed_bytes) .nearest_blockers else method;
}

pub inline fn rank_attacks(square: types.Square, occ: types.Bitboard) types.Bitboard {
    return attacks_along(comptime along_rank(LINE_METHOD), RookLines[square.index()][1], square, occ);
}

pub inline fn rook_attacks_by(comptime method: LineMethod, square: types.Square, occ: types.Bitboard) types.Bitboard {
    const lines = &RookLines[square.index()];
    return attacks_along(method, lines[0], square, occ) | attacks_along(comptime along_rank(method), lines[1], square, occ);
}

pub inline fn bishop_attacks_by(comptime method: LineMethod, square: types.Square, occ: types.Bitboard) types.Bitboard {
    const lines = &BishopLines[square.index()];
    return attacks_along(method, lines[0], square, occ) | attacks_along(method, lines[1], square, occ);
}

pub inline fn get_rook_attacks(square: types.Square, occ: types.Bitboard) types.Bitboard {
    return rook_attacks_by(LINE_METHOD, square, occ);
}

pub inline fn get_bishop_attacks(square: types.Square, occ: types.Bitboard) types.Bitboard {
    return bishop_attacks_by(LINE_METHOD, square, occ);
}

pub var SquaresBetween: [64][64]types.Bitboard = std.mem.zeroes([64][64]types.Bitboard);

pub fn init_squares_between() void {
    for (0..types.N_SQUARES) |sq1| {
        for (0..types.N_SQUARES) |sq2| {
            const sqs = types.SquareIndexBB[sq1] | types.SquareIndexBB[sq2];
            if (types.file_plain(sq1) == types.file_plain(sq2) or types.rank_plain(sq1) == types.rank_plain(sq2)) {
                SquaresBetween[sq1][sq2] = get_rook_attacks(@as(types.Square, @fromBackingInt(@intCast(sq1))), sqs) & get_rook_attacks(@as(types.Square, @fromBackingInt(@intCast(sq2))), sqs);
            } else if (types.diagonal_plain(sq1) == types.diagonal_plain(sq2) or types.anti_diagonal_plain(sq1) == types.anti_diagonal_plain(sq2)) {
                SquaresBetween[sq1][sq2] = get_bishop_attacks(@as(types.Square, @fromBackingInt(@intCast(sq1))), sqs) & get_bishop_attacks(@as(types.Square, @fromBackingInt(@intCast(sq2))), sqs);
            } else {
                SquaresBetween[sq1][sq2] = 0;
            }
        }
    }
}

pub var LineOf: [64][64]types.Bitboard = std.mem.zeroes([64][64]types.Bitboard);

pub fn init_line_between() void {
    for (0..types.N_SQUARES) |sq1| {
        for (0..types.N_SQUARES) |sq2| {
            if (types.file_plain(sq1) == types.file_plain(sq2) or types.rank_plain(sq1) == types.rank_plain(sq2)) {
                LineOf[sq1][sq2] = get_rook_attacks(@as(types.Square, @fromBackingInt(@intCast(sq1))), 0) & get_rook_attacks(@as(types.Square, @fromBackingInt(@intCast(sq2))), 0) | types.SquareIndexBB[sq1] | types.SquareIndexBB[sq2];
            } else if (types.diagonal_plain(sq1) == types.diagonal_plain(sq2) or types.anti_diagonal_plain(sq1) == types.anti_diagonal_plain(sq2)) {
                LineOf[sq1][sq2] = get_bishop_attacks(@as(types.Square, @fromBackingInt(@intCast(sq1))), 0) & get_bishop_attacks(@as(types.Square, @fromBackingInt(@intCast(sq2))), 0) | types.SquareIndexBB[sq1] | types.SquareIndexBB[sq2];
            } else {
                LineOf[sq1][sq2] = 0;
            }
        }
    }
}

pub var PseudoLegalAttacks: [types.N_PT][64]types.Bitboard = std.mem.zeroes([types.N_PT][64]types.Bitboard);
pub var PawnAttacks: [types.N_COLORS][64]types.Bitboard = std.mem.zeroes([types.N_COLORS][64]types.Bitboard);

pub fn init_pseudo_legal() void {
    PawnAttacks[@backingInt(types.Color.White)] = WhitePawnAttacks;
    PawnAttacks[@backingInt(types.Color.Black)] = BlackPawnAttacks;
    PseudoLegalAttacks[@backingInt(types.PieceType.Knight)] = KnightAttacks;
    PseudoLegalAttacks[@backingInt(types.PieceType.King)] = KingAttacks;

    for (0..types.N_SQUARES) |sq| {
        PseudoLegalAttacks[@backingInt(types.PieceType.Bishop)][sq] = get_bishop_attacks(@as(types.Square, @fromBackingInt(@intCast(sq))), 0);
        PseudoLegalAttacks[@backingInt(types.PieceType.Rook)][sq] = get_rook_attacks(@as(types.Square, @fromBackingInt(@intCast(sq))), 0);
        PseudoLegalAttacks[@backingInt(types.PieceType.Queen)][sq] = PseudoLegalAttacks[@backingInt(types.PieceType.Bishop)][sq] | PseudoLegalAttacks[@backingInt(types.PieceType.Rook)][sq];
    }
}

pub fn init_all() void {
    init_squares_between();
    init_line_between();
    init_pseudo_legal();
}

pub inline fn get_attacks(pt: types.PieceType, sq: types.Square, occ: types.Bitboard) types.Bitboard {
    return switch (pt) {
        types.PieceType.Rook => get_rook_attacks(sq, occ),
        types.PieceType.Bishop => get_bishop_attacks(sq, occ),
        types.PieceType.Queen => get_rook_attacks(sq, occ) | get_bishop_attacks(sq, occ),
        else => PseudoLegalAttacks[@backingInt(pt)][sq.index()],
    };
}

pub inline fn get_pawn_attacks(comptime color: types.Color, sq: types.Square) types.Bitboard {
    return PawnAttacks[@backingInt(color)][sq.index()];
}

pub inline fn get_pawn_attacks_bb(comptime color: types.Color, bb: types.Bitboard) types.Bitboard {
    return if (color == types.Color.White)
        types.shift_bitboard(bb, types.Direction.NorthWest) | types.shift_bitboard(bb, types.Direction.NorthEast)
    else
        types.shift_bitboard(bb, types.Direction.SouthWest) | types.shift_bitboard(bb, types.Direction.SouthEast);
}
