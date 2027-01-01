const std = @import("std");
const types = @import("../chess/types.zig");
const tables = @import("../chess/tables.zig");
const cuckoo = @import("../chess/cuckoo.zig");
const position = @import("../chess/position.zig");
const perft = @import("../chess/perft.zig");
const utils = @import("../chess/utils.zig");
const hce = @import("../engine/hce.zig");
const search = @import("../engine/search.zig");
const see = @import("../engine/see.zig");
const support = @import("support.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

const MoveList = types.MoveList;

const WALK_FENS = [_][]const u8{
    types.DEFAULT_FEN,
    types.KIWIPETE_FEN,
    types.ENDGAME_FEN,
    "r3k2r/Pppp1ppp/1b3nbN/nP6/BBP1P3/q4N2/Pp1P2PP/R2Q1RK1 w kq - 0 1",
    "rnbq1k1r/pp1Pbppp/2p5/8/2B5/8/PPP1NnPP/RNBQK2R w KQ - 1 8",
    "r4rk1/1pp1qppp/p1np1n2/2b1p1B1/2B1P1b1/P1NP1N2/1PP1QPPP/R4RK1 w - - 0 10",
    "4k3/1p1p1p1p/8/P1P1P1P1/1p1p1p1p/8/P1P1P1P1/4K3 w - - 0 1",
    "3rr1k1/pp3pp1/1qn2np1/8/3p4/PP1R1P2/2P1NQPP/R1B3K1 b - - 0 1",
    "qnbnr1kr/ppp1b1pp/4p3/3p1p2/8/2NPP3/PPP1BPPP/QNB1R1KR w HEhe - 1 9",
};

fn walk_random_games(seed: u128, walks_per_fen: usize, max_ply: usize, context: anytype, comptime visit: anytype) !void {
    support.init_tables();
    const pos = try support.new_position();
    defer support.destroy_position(pos);

    var prng = utils.PRNG.new(seed);

    for (WALK_FENS) |fen| {
        for (0..walks_per_fen) |_| {
            pos.set_fen(fen);
            for (0..max_ply) |_| {
                const moves = pos.legal_moves();
                try visit(context, pos, moves.items());
                if (moves.len == 0) break;
                support.play(pos, moves.items()[@intCast(prng.rand64() % moves.len)]);
            }
        }
    }
}

const reference_see = struct {
    fn pinned_pieces(pos: *position.Position, comptime color: types.Color, occ: types.Bitboard) types.Bitboard {
        const opp = comptime color.invert();
        const king_bb = pos.piece_bitboards[types.Piece.new_comptime(color, .King).index()] & occ;
        if (king_bb == 0) return 0;

        const king_sq: types.Square = @fromBackingInt(@intCast(types.lsb(king_bb)));
        const us = pos.all_pieces(color) & occ;
        const them = pos.all_pieces(opp) & occ;
        var candidates = tables.get_rook_attacks(king_sq, them) & pos.orthogonal_sliders(opp) & occ;
        candidates |= tables.get_bishop_attacks(king_sq, them) & pos.diagonal_sliders(opp) & occ;

        var pinned: types.Bitboard = 0;
        while (candidates != 0) {
            const pinner = types.pop_lsb(&candidates);
            const between = tables.SquaresBetween[king_sq.index()][pinner.index()] & us;
            if (between != 0 and (between & (between - 1)) == 0) pinned |= between;
        }
        return pinned;
    }

    fn legal_attackers(pos: *position.Position, comptime color: types.Color, target: types.Square, occ: types.Bitboard, attackers: types.Bitboard) types.Bitboard {
        var legal = attackers;
        var pinned = pinned_pieces(pos, color, occ) & attackers;
        if (pinned == 0) return legal;

        const king_bb = pos.piece_bitboards[types.Piece.new_comptime(color, .King).index()] & occ;
        const king_sq: types.Square = @fromBackingInt(@intCast(types.lsb(king_bb)));
        while (pinned != 0) {
            const sq = types.pop_lsb(&pinned);
            if (tables.LineOf[king_sq.index()][sq.index()] & types.SquareIndexBB[target.index()] == 0) {
                legal &= ~types.SquareIndexBB[sq.index()];
            }
        }
        return legal;
    }

    fn threshold(pos: *position.Position, move: types.Move, bound: i32) bool {
        if (move.is_castle()) return bound <= 0;

        const from = move.from;
        const to = move.to;
        const target = move.get_to();
        const mover = pos.mailbox[from].color();
        const is_ep = move.get_flags() == types.MoveFlags.EN_PASSANT;
        const victim = pos.mailbox[to];
        const victim_value: i32 = if (is_ep)
            see.SeeWeight[types.PieceType.Pawn.index()]
        else if (victim == types.Piece.NO_PIECE)
            0
        else
            see.SeeWeight[victim.piece_type().index()];

        var swap = victim_value - bound;
        if (swap < 0) return false;
        swap -= see.SeeWeight[pos.mailbox[from].piece_type().index()];
        if (swap >= 0) return true;

        const white_pieces = pos.all_pieces(.White);
        const black_pieces = pos.all_pieces(.Black);

        var occ = (white_pieces | black_pieces) ^ types.SquareIndexBB[from];
        if (is_ep) {
            const captured: usize = if (mover == .White) @as(usize, to) - 8 else @as(usize, to) + 8;
            occ ^= types.SquareIndexBB[captured];
        }
        occ |= types.SquareIndexBB[to];
        var attackers = (pos.attackers_from(.White, target, occ) | pos.attackers_from(.Black, target, occ)) & occ;

        const bishops = pos.diagonal_sliders(.White) | pos.diagonal_sliders(.Black);
        const rooks = pos.orthogonal_sliders(.White) | pos.orthogonal_sliders(.Black);

        var stm = mover.invert();
        while (true) {
            attackers &= occ;
            const pseudo_attackers = attackers & (if (stm == .White) white_pieces else black_pieces);
            const my_attackers = if (stm == .White)
                legal_attackers(pos, .White, target, occ, pseudo_attackers)
            else
                legal_attackers(pos, .Black, target, occ, pseudo_attackers);
            if (my_attackers == 0) break;

            var pt: usize = 0;
            while (pt <= 5) : (pt += 1) {
                if (my_attackers & (pos.piece_bitboards[pt] | pos.piece_bitboards[pt + 8]) != 0) break;
            }

            stm = stm.invert();
            swap = -swap - 1 - see.SeeWeight[pt];
            if (swap >= 0) {
                if (pt == 5 and attackers & (if (stm == .White) white_pieces else black_pieces) != 0) {
                    stm = stm.invert();
                }
                break;
            }

            occ ^= types.SquareIndexBB[@intCast(types.lsb(my_attackers & (pos.piece_bitboards[pt] | pos.piece_bitboards[pt + 8])))];
            if (pt == 0 or pt == 2 or pt == 4) attackers |= tables.get_bishop_attacks(target, occ) & bishops;
            if (pt == 3 or pt == 4) attackers |= tables.get_rook_attacks(target, occ) & rooks;
        }
        return stm != mover;
    }
};

fn weight(piece_type: types.PieceType) i32 {
    return see.SeeWeight[piece_type.index()];
}

const SEE_THRESHOLDS = blk: {
    const exchanged = [_]types.PieceType{ .Pawn, .Knight, .Bishop, .Rook, .Queen };
    const beyond_any_exchange = 2 * weight(.Queen) + 1;
    var bounds: []const i32 = &.{ -beyond_any_exchange, -1, 0, 1, beyond_any_exchange };
    for (exchanged, 0..) |piece_type, lighter_count| {
        const whole = weight(piece_type);
        bounds = bounds ++ [_]i32{ -whole - 1, -whole, whole, whole + 1 };
        for (exchanged[0..lighter_count]) |lighter| {
            const difference = whole - weight(lighter);
            bounds = bounds ++ [_]i32{ -difference, difference };
        }
    }
    break :blk bounds[0..bounds.len].*;
};

fn expect_see_matches_reference(prng: *utils.PRNG, pos: *position.Position, moves: []const types.Move) !void {
    for (moves) |move| {
        for (SEE_THRESHOLDS) |bound| {
            try expectEqual(reference_see.threshold(pos, move, bound), see.see_threshold(pos, move, bound));
        }
        const random_bound = @as(i32, @intCast(prng.rand64() % 2401)) - 1200;
        try expectEqual(reference_see.threshold(pos, move, random_bound), see.see_threshold(pos, move, random_bound));
    }
}

test "see: threshold matches the reference exchange on every move of random games" {
    var prng = utils.PRNG.new(0x5EE_7E57_0B0A_2D00_C0FF_EE11);
    try walk_random_games(0xB0A2D_5EE_D1FF_E2E7_1A1, 12, 80, &prng, expect_see_matches_reference);
}

fn king_captures(pos: *const position.Position, moves: []const types.Move) MoveList {
    var out: MoveList = .{};
    for (moves) |move| {
        if (move.is_capture() and pos.mailbox[move.from].piece_type() == .King) out.append(move);
    }
    return out;
}

fn expect_same_king_captures(_: void, pos: *position.Position, legal: []const types.Move) !void {
    var captures: MoveList = .{};
    switch (pos.turn) {
        .White => pos.generate_q_moves(.White, &captures),
        .Black => pos.generate_q_moves(.Black, &captures),
    }
    try expectEqualSlices(types.Move, king_captures(pos, legal).items(), king_captures(pos, captures.items()).items());
}

test "movegen: the capture generator finds the legal generator's king captures in the same order" {
    try walk_random_games(0xC0DE_CAFE_F00D_0BAD_5EED, 40, 160, {}, expect_same_king_captures);
}

fn expect_threatened_squares(_: void, pos: *position.Position, _: []const types.Move) !void {
    const us = pos.turn;
    const them = us.invert();
    const king = pos.piece_bitboards[types.Piece.new(us, .King).index()];
    const occupied_without_king = (pos.all_pieces(.White) | pos.all_pieces(.Black)) ^ king;
    for (0..types.N_SQUARES) |sq| {
        const square: types.Square = @fromBackingInt(@intCast(sq));
        const attackers = switch (them) {
            .White => pos.attackers_from(.White, square, occupied_without_king),
            .Black => pos.attackers_from(.Black, square, occupied_without_king),
        };
        try expectEqual(attackers != 0, pos.threatened >> @intCast(sq) & 1 != 0);
    }
}

fn expect_no_threatened_squares_after_captures(_: void, pos: *position.Position, _: []const types.Move) !void {
    var captures: types.MoveList = .{};
    switch (pos.turn) {
        .White => pos.generate_q_moves(.White, &captures),
        .Black => pos.generate_q_moves(.Black, &captures),
    }
    try expectEqual(@as(types.Bitboard, 0), pos.threatened);
}

test "movegen: the capture generator does not leave the attacked squares of an earlier position" {
    try walk_random_games(0x57A1E_A77AC45, 4, 60, {}, expect_no_threatened_squares_after_captures);
}

test "movegen: the legal generator leaves the squares the opponent attacks" {
    try walk_random_games(0x7E57_A77A_C4ED_5EED, 20, 120, {}, expect_threatened_squares);
}

fn reference_material_draw(pos: *const position.Position) bool {
    const all = pos.all_pieces(.White) | pos.all_pieces(.Black);
    const kings = pos.piece_bitboards[types.Piece.WHITE_KING.index()] | pos.piece_bitboards[types.Piece.BLACK_KING.index()];
    if (kings == all) return true;

    inline for ([_]types.Piece{ .WHITE_BISHOP, .BLACK_BISHOP, .WHITE_KNIGHT, .BLACK_KNIGHT }) |minor| {
        const bb = pos.piece_bitboards[minor.index()];
        if (@popCount(bb) == 1 and bb | kings == all) return true;
    }
    return false;
}

const DirectChecks = struct { given: usize = 0, not_given: usize = 0 };

fn expect_direct_checks(counts: *DirectChecks, pos: *position.Position, moves: []const types.Move) !void {
    switch (pos.turn) {
        inline else => |mover| {
            const opponent = comptime mover.invert();
            const king = pos.piece_bitboards[types.Piece.new_comptime(opponent, .King).index()];
            const check_squares = pos.check_squares(mover);
            for (moves) |move| {
                if (move.is_capture() or move.is_promotion() or move.is_castle()) continue;
                const piece = pos.mailbox[move.from];
                const to: types.Square = @fromBackingInt(@intCast(move.to));
                support.play(pos, move);
                const occupied = pos.all_pieces(.White) | pos.all_pieces(.Black);
                const attacks = if (piece.piece_type() == .Pawn) tables.get_pawn_attacks(mover, to) else tables.get_attacks(piece.piece_type(), to, occupied);
                support.undo(pos, move);
                const gives_check = attacks & king != 0;
                try expectEqual(gives_check, search.attacks_king(&check_squares, piece, move));
                if (gives_check) counts.given += 1 else counts.not_given += 1;
            }
        },
    }
}

test "check squares: they name exactly the quiet moves whose own piece attacks the king" {
    var counts: DirectChecks = .{};
    try walk_random_games(0xC4EC_5C0A_4E55_EED5, 20, 120, &counts, expect_direct_checks);
    try expect(counts.given > 1000);
    try expect(counts.not_given > 100_000);
}

test "draw: material draws match the reference on random sparse positions" {
    support.init_tables();
    const pos = try support.new_position();
    defer support.destroy_position(pos);

    const extras = "NBnbNBnbPRQprq";
    var prng = utils.PRNG.new(0x0DD_BA11_5EED_FACE);
    for (0..4000) |_| {
        var board: [64]u8 = @splat('.');
        board[@intCast(prng.rand64() % 64)] = 'K';
        var placed: usize = 0;
        const wanted = 1 + prng.rand64() % 4;
        while (placed < wanted) {
            const sq: usize = @intCast(prng.rand64() % 64);
            if (board[sq] != '.') continue;
            board[sq] = if (placed == 0) 'k' else extras[@intCast(prng.rand64() % extras.len)];
            placed += 1;
        }

        var fen_buf: [96]u8 = undefined;
        var fen = std.Io.Writer.fixed(&fen_buf);
        for (0..8) |rank| {
            if (rank != 0) try fen.writeByte('/');
            for (board[rank * 8 ..][0..8]) |piece| try fen.writeByte(if (piece == '.') '1' else piece);
        }
        try fen.writeAll(" w - - 0 1");
        pos.set_fen(fen.buffered());
        try expectEqual(reference_material_draw(pos), hce.is_material_draw(pos));
    }
}

fn reference_has_earlier_occurrences(keys: []const u64, key: u64, fifty: u16, needed: u8) bool {
    if (keys.len > 1) {
        var index: i16 = @as(i16, @intCast(keys.len)) - 3;
        const limit: i16 = index - @as(i16, @intCast(fifty)) - 1;
        var count: u8 = 0;
        while (index >= limit and index >= 0) : (index -= 2) {
            if (keys[@intCast(index)] == key) {
                count += 1;
                if (count >= needed) return true;
            }
        }
    }
    return false;
}

test "draw: the repetition scan matches the reference on random key histories" {
    var prng = utils.PRNG.new(0x2E9E_A7ED_C0DE_5EED);
    var keys: [48]u64 = undefined;
    for (0..200_000) |_| {
        const len: usize = @intCast(prng.rand64() % (keys.len + 1));
        for (keys[0..len]) |*key| key.* = prng.rand64() % 3;
        const fifty: u16 = @intCast(prng.rand64() % 100);
        const key = prng.rand64() % 3;
        inline for (.{ 1, 2 }) |needed| {
            try expectEqual(
                reference_has_earlier_occurrences(keys[0..len], key, fifty, needed),
                search.Searcher.has_earlier_occurrences(keys[0..len], key, fifty, needed),
            );
        }
    }
}

const Snapshot = struct {
    piece_bitboards: [types.N_PIECES]types.Bitboard,
    occupancy: [types.N_COLORS]types.Bitboard,
    mailbox: [types.N_SQUARES]types.Piece,
    turn: types.Color,
    game_ply: u32,
    keys: position.Keys,
    undo: position.UndoInfo,

    fn of(pos: *const position.Position) Snapshot {
        return .{
            .piece_bitboards = pos.piece_bitboards,
            .occupancy = pos.occupancy,
            .mailbox = pos.mailbox,
            .turn = pos.turn,
            .game_ply = pos.game_ply,
            .keys = pos.keys(),
            .undo = pos.history[pos.game_ply],
        };
    }
};

fn occupancy_of_pieces(pos: *const position.Position) [types.N_COLORS]types.Bitboard {
    var occupancy: [types.N_COLORS]types.Bitboard = .{ 0, 0 };
    for (pos.mailbox, 0..) |piece, sq| {
        if (piece != types.Piece.NO_PIECE) occupancy[@backingInt(piece.color())] |= types.SquareIndexBB[sq];
    }
    return occupancy;
}

fn attackers_of_king_to_move(pos: *const position.Position) types.Bitboard {
    return switch (pos.turn) {
        .White => pos.king_attackers(.White),
        .Black => pos.king_attackers(.Black),
    };
}

fn expect_moves_round_trip(fresh: *position.Position, pos: *position.Position, moves: []const types.Move) !void {
    var fen_buf: [position.FEN_CAPACITY]u8 = undefined;
    fresh.set_fen(pos.write_fen(&fen_buf));
    try expectEqual(fresh.keys(), pos.keys());
    try expectEqual(occupancy_of_pieces(pos), pos.occupancy);
    try expectEqual(attackers_of_king_to_move(pos), pos.history[pos.game_ply].king_attackers);

    const before = Snapshot.of(pos);
    for (moves) |move| {
        support.play(pos, move);
        support.undo(pos, move);
        try expectEqual(before, Snapshot.of(pos));
    }
    if (before.undo.king_attackers == 0) {
        pos.play_null_move();
        try expectEqual(attackers_of_king_to_move(pos), pos.history[pos.game_ply].king_attackers);
        pos.undo_null_move();
        try expectEqual(before, Snapshot.of(pos));
    }
}

test "make/unmake: keys, occupancy and king attackers match the board, and undoing any move restores the position" {
    const fresh = try support.new_position();
    defer support.destroy_position(fresh);
    try walk_random_games(0x0D0_0BAD_F00D_A11_0E5, 6, 120, fresh, expect_moves_round_trip);
}

fn set_up(pos: *position.Position, fen: []const u8) MoveList {
    pos.set_fen(fen);
    return pos.legal_moves();
}

const SeeCase = struct {
    fen: []const u8,
    move: []const u8,
    value: i32,
};

const SEE_CASES = [_]SeeCase{
    .{ .fen = "4k3/8/8/4n3/8/8/8/4R1K1 w - - 0 1", .move = "e1e5", .value = weight(.Knight) },
    .{ .fen = "4k3/8/8/4q3/8/8/8/4R1K1 w - - 0 1", .move = "e1e5", .value = weight(.Queen) },
    .{ .fen = "4k3/8/8/4p3/3P4/8/8/6K1 w - - 0 1", .move = "d4e5", .value = weight(.Pawn) },
    .{ .fen = "4r2k/8/8/4r3/8/8/8/4R1K1 w - - 0 1", .move = "e1e5", .value = 0 },
    .{ .fen = "4k3/8/3p4/4p3/8/8/8/4Q1K1 w - - 0 1", .move = "e1e5", .value = weight(.Pawn) - weight(.Queen) },
    .{ .fen = "4k3/8/3p4/4p3/8/2B5/8/6K1 w - - 0 1", .move = "c3e5", .value = weight(.Pawn) - weight(.Bishop) },
    // The pawn that would recapture is pinned to its king by the rook.
    .{ .fen = "4k3/4p3/3p4/8/8/8/7Q/4R1K1 w - - 0 1", .move = "h2d6", .value = weight(.Pawn) },
    // The bishop is pinned by the queen and takes on the line of the pin; the rook behind it
    // then makes the queen's recapture a loss.
    .{ .fen = "3r3k/6b1/8/8/8/5N2/8/Q6K w - - 0 1", .move = "f3d4", .value = -weight(.Knight) },
    // The pawn's recapture leaves the rook alone between its king and the bishop, so the
    // rook is pinned for the rest of the exchange.
    .{ .fen = "7k/6r1/5p2/6n1/8/5N2/8/BK4R1 w - - 0 1", .move = "f3g5", .value = weight(.Pawn) },
    // En passant: the bishop behind the capturing pawn joins the exchange.
    .{ .fen = "4k3/3p4/8/2pP4/8/8/6B1/4K3 w - c6 0 2", .move = "d5c6", .value = weight(.Pawn) },
    // The king is the last attacker of an undefended rook, ...
    .{ .fen = "4k3/8/8/8/8/3r4/3PK3/8 b - - 0 1", .move = "d3d2", .value = weight(.Pawn) - weight(.Rook) },
    // ... of a rook defended through the square it came from, ...
    .{ .fen = "3rk3/8/8/8/8/3r4/3PK3/8 b - - 0 1", .move = "d3d2", .value = weight(.Pawn) },
    // ... and of a rook that the other king defends.
    .{ .fen = "8/8/8/8/8/2k5/3pK3/3R4 w - - 0 1", .move = "d1d2", .value = weight(.Pawn) },
};

test "see: the exact value of free, defended and even captures, of pins before and during the exchange, en passant and king recaptures" {
    support.init_tables();
    const pos = try support.new_position();
    defer support.destroy_position(pos);
    var prng = utils.PRNG.new(0x5EE_CA5E_5EED);

    for (SEE_CASES) |case| {
        const moves = set_up(pos, case.fen);
        try expect_see_matches_reference(&prng, pos, moves.items());

        const move = try support.parse_move(pos, case.move);
        try expect(see.see_threshold(pos, move, case.value));
        try expect(!see.see_threshold(pos, move, case.value + 1));
    }
}

fn squares(comptime list: []const types.Square) types.Bitboard {
    var bb: types.Bitboard = 0;
    for (list) |sq| bb |= types.SquareIndexBB[sq.index()];
    return bb;
}

test "fen: set_fen finds the pieces attacking the king of the side to move" {
    support.init_tables();
    const pos = try support.new_position();
    defer support.destroy_position(pos);

    const cases = [_]struct { fen: []const u8, attackers: types.Bitboard }{
        .{ .fen = types.DEFAULT_FEN, .attackers = 0 },
        .{ .fen = "rnb1kbnr/pppp1ppp/8/4p3/4PP1q/8/PPPP2PP/RNBQKBNR w KQkq - 1 3", .attackers = squares(&.{.h4}) },
        .{ .fen = "4k3/8/8/8/8/5n2/8/r3K3 w - - 0 1", .attackers = squares(&.{ .a1, .f3 }) },
        .{ .fen = "4k3/4R3/8/8/8/8/8/4K3 b - - 0 1", .attackers = squares(&.{.e7}) },
    };
    for (cases) |case| {
        pos.set_fen(case.fen);
        try expectEqual(case.attackers, pos.history[pos.game_ply].king_attackers);
        const attacked = switch (pos.turn) {
            .White => pos.in_check(.White),
            .Black => pos.in_check(.Black),
        };
        try expectEqual(case.attackers != 0, attacked);
    }
}

test "fen: write_fen reproduces the FEN a position was set from" {
    support.init_tables();
    const pos = try support.new_position();
    defer support.destroy_position(pos);

    const fens = [_][]const u8{
        "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1",
        "rnbqkbnr/pppp1ppp/8/8/3pP3/8/PPPP1PPP/RNBQKBNR b KQkq e3 0 3",
        "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w Kq - 5 20",
        "8/2p5/3p4/KP5r/1R3p1k/8/4P1P1/8 b - - 99 151",
    };
    var buf: [position.FEN_CAPACITY]u8 = undefined;
    for (fens) |fen| {
        pos.set_fen(fen);
        try std.testing.expectEqualStrings(fen, pos.write_fen(&buf));
    }
}

fn has_en_passant_capture(moves: []const types.Move) bool {
    for (moves) |move| {
        if (move.get_flags() == .EN_PASSANT) return true;
    }
    return false;
}

test "fen: set_fen keeps an en-passant square that a pawn of the side to move can capture on" {
    support.init_tables();
    const pos = try support.new_position();
    defer support.destroy_position(pos);

    const cases = [_]struct { fen: []const u8, square: types.Square }{
        .{ .fen = "4k3/8/8/3Pp3/8/8/8/4K3 w - e6 0 1", .square = .e6 },
        .{ .fen = "4k3/8/8/8/3pP3/8/8/4K3 b - e3 0 1", .square = .e3 },
    };
    for (cases) |case| {
        const moves = set_up(pos, case.fen);
        try expectEqual(case.square, pos.history[pos.game_ply].ep_sq);
        try expect(has_en_passant_capture(moves.items()));
    }
}

test "fen: set_fen drops an en-passant square that no double push can have left" {
    support.init_tables();
    const pos = try support.new_position();
    defer support.destroy_position(pos);
    const without_square = try support.new_position();
    defer support.destroy_position(without_square);

    const cases = [_]struct { placement: []const u8, square: []const u8 }{
        .{ .placement = "8/8/8/3Pk3/8/8/8/4K3 w -", .square = "e6" },
        .{ .placement = "4k3/8/8/3P4/8/8/8/4K3 w -", .square = "e6" },
        .{ .placement = "4k3/8/8/3PP3/8/8/8/4K3 w -", .square = "e6" },
        .{ .placement = "4k3/8/4n3/3Pp3/8/8/8/4K3 w -", .square = "e6" },
        .{ .placement = "4k3/4p3/8/3Pp3/8/8/8/4K3 w -", .square = "e6" },
        .{ .placement = "4k3/8/8/8/8/3Pp3/8/4K3 w -", .square = "e4" },
        .{ .placement = "4k3/8/8/8/3pp3/8/8/4K3 b -", .square = "e3" },
    };
    var buf: [position.FEN_CAPACITY]u8 = undefined;
    for (cases) |case| {
        const moves = set_up(pos, try std.mem.print(&buf, "{s} {s} 0 1", .{ case.placement, case.square }));
        try expectEqual(types.Square.NO_SQUARE, pos.history[pos.game_ply].ep_sq);
        try expect(!has_en_passant_capture(moves.items()));

        without_square.set_fen(try std.mem.print(&buf, "{s} - 0 1", .{case.placement}));
        try expectEqual(without_square.keys(), pos.keys());
    }
}

test "fen: a fullmove number beyond the largest the ply counter can hold is read as that one" {
    support.init_tables();
    const pos = try support.new_position();
    defer support.destroy_position(pos);

    inline for (.{ "2147483649", "3000000000", "4294967295", "99999999999999999999" }) |fullmove| {
        pos.set_fen("4k3/8/8/8/8/8/4P3/4K3 b - - 0 " ++ fullmove);
        try expectEqual(position.MAX_FULLMOVE, pos.absolute_ply() / 2 + 1);
        _ = try support.play_uci(pos, "e8d8");
        try expectEqual(position.MAX_FULLMOVE + 1, pos.absolute_ply() / 2 + 1);
    }

    pos.set_fen("4k3/8/8/8/8/8/4P3/4K3 w - - 0 0");
    try expectEqual(@as(u32, 0), pos.absolute_ply());
}

test "fen: a position given without a fullmove number is at move 1" {
    support.init_tables();
    const pos = try support.new_position();
    defer support.destroy_position(pos);

    pos.set_fen("4k3/8/8/8/8/8/4P3/4K3 w - -");
    try expectEqual(@as(u32, 0), pos.absolute_ply());
    pos.set_fen("4k3/8/8/8/8/8/4P3/4K3 b - -");
    try expectEqual(@as(u32, 1), pos.absolute_ply());
}

test "perft: positions are counted in 64 bits on every target" {
    const pos: *position.Position = undefined;
    try expectEqual(u64, @TypeOf(perft.perft(.White, pos, 0)));
}

test "make/unmake: castling in which king and rook swap squares" {
    support.init_tables();
    const pos = try support.new_position();
    defer support.destroy_position(pos);
    const fresh = try support.new_position();
    defer support.destroy_position(fresh);

    const cases = [_]struct { fen: []const u8, king_to: types.Square, rook_to: types.Square }{
        .{ .fen = "4k3/8/8/8/8/8/8/5KR1 w G - 0 1", .king_to = .g1, .rook_to = .f1 },
        .{ .fen = "4k3/8/8/8/8/8/8/2RK4 w C - 0 1", .king_to = .c1, .rook_to = .d1 },
        .{ .fen = "5kr1/8/8/8/8/8/8/4K3 b g - 0 1", .king_to = .g8, .rook_to = .f8 },
    };
    for (cases) |case| {
        const moves = set_up(pos, case.fen);
        try expect_moves_round_trip(fresh, pos, moves.items());

        const castle = for (moves.items()) |move| {
            if (move.is_castle()) break move;
        } else return error.TestExpectedCastlingMove;
        const mover = pos.turn;
        support.play(pos, castle);
        try expectEqual(types.Piece.new(mover, .King), pos.mailbox[case.king_to.index()]);
        try expectEqual(types.Piece.new(mover, .Rook), pos.mailbox[case.rook_to.index()]);
        try expectEqual(@as(usize, 3), @popCount(pos.occupancy[0] | pos.occupancy[1]));

        try expect_moves_round_trip(fresh, pos, pos.legal_moves().items());
    }
}

test "move parsing: text that is not a legal move of the position is no move" {
    const pos = try support.position_at("4k3/P7/8/8/8/8/4P3/4K3 w - - 0 1");
    defer support.destroy_position(pos);

    for ([_][]const u8{ "", "e2", "0000", "a1a1", "e2e5", "e2e9", "i2i4", "e2e4q", "a7a8k" }) |text| {
        try expect(types.Move.parse(pos, text) == null);
    }
    try expectEqual(types.MoveFlags.DOUBLE_PUSH, types.Move.parse(pos, "e2e4").?.get_flags());
    try expectEqual(types.MoveFlags.PR_ROOK, types.Move.parse(pos, "a7a8r").?.get_flags());
}

fn walked_attacks(square: usize, occ: types.Bitboard, comptime steps: [4][2]i8) types.Bitboard {
    var attacks: types.Bitboard = 0;
    for (steps) |step| {
        var file: i8 = @intCast(square % 8);
        var rank: i8 = @intCast(square / 8);
        while (true) {
            file += step[0];
            rank += step[1];
            if (file < 0 or file > 7 or rank < 0 or rank > 7) break;
            const reached = @as(types.Bitboard, 1) << @intCast(rank * 8 + file);
            attacks |= reached;
            if (occ & reached != 0) break;
        }
    }
    return attacks;
}

test "sliding attacks: computed and looked up, they are those of a walk along the lines" {
    support.init_tables();
    tables.init_rook_attacks();
    tables.init_bishop_attacks();
    var prng = std.Random.DefaultPrng.init(0x51DE);
    const random = prng.random();
    for (0..types.N_SQUARES) |sq| {
        const square: types.Square = @fromBackingInt(@intCast(sq));
        for (0..2_000) |round| {
            const sparse = random.int(u64) & random.int(u64);
            const occ = switch (round) {
                0 => 0,
                1 => std.math.maxInt(u64),
                else => if (round % 2 == 0) sparse else sparse & random.int(u64),
            };
            const straight = walked_attacks(sq, occ, .{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } });
            const diagonal = walked_attacks(sq, occ, .{ .{ 1, 1 }, .{ 1, -1 }, .{ -1, 1 }, .{ -1, -1 } });
            try expectEqual(straight, tables.computed_rook_attacks(square, occ));
            try expectEqual(straight, tables.looked_up_rook_attacks(square, occ));
            try expectEqual(diagonal, tables.computed_bishop_attacks(square, occ));
            try expectEqual(diagonal, tables.looked_up_bishop_attacks(square, occ));
        }
    }
}

test "upcoming repetition: only a move of the side to move goes back to an earlier position" {
    support.init_search();
    const pos = try support.new_position();
    defer support.destroy_position(pos);

    const ROOKS = "r6k/8/8/8/8/8/P7/R6K b - - 0 1";
    for ([_]struct { fen: []const u8 = ROOKS, moves: []const []const u8, repeats: bool }{
        .{ .moves = &.{ "h8g8", "a1c1", "g8h8" }, .repeats = true },
        .{ .moves = &.{ "h8g8", "a1c1" }, .repeats = false },
        .{ .moves = &.{ "h8g8", "a2a3", "g8h8" }, .repeats = false },
        .{ .moves = &.{ "h8g8", "a1c1", "g8g7", "c1f1", "g7h8" }, .repeats = true },
        .{ .moves = &.{ "h8g8", "a1c1", "g8g7", "c1c4", "g7h8" }, .repeats = false },
        // Back at a8 the black rook would repeat the first position, but White is to move.
        .{ .moves = &.{ "a8b8", "h1g1", "b8c8", "g1h1", "c8d8" }, .repeats = false },
        // With the bishop between a1 and e1 the rook cannot go back in one move.
        .{ .fen = "7k/8/8/8/8/8/8/R6K b - - 0 1", .moves = &.{ "h8g8", "a1a3", "g8g7", "a3e3", "g7h7", "e3e1", "h7h8" }, .repeats = true },
        .{ .fen = "7k/8/8/8/8/8/8/R1B4K b - - 0 1", .moves = &.{ "h8g8", "a1a3", "g8g7", "a3e3", "g7h7", "e3e1", "h7h8" }, .repeats = false },
    }) |case| {
        pos.set_fen(case.fen);
        var history: [8]u64 = undefined;
        history[0] = pos.hash;
        for (case.moves, 1..) |text, ply| {
            _ = try support.play_uci(pos, text);
            history[ply] = pos.hash;
        }
        try expectEqual(case.repeats, cuckoo.has_upcoming_repetition(pos, history[0 .. case.moves.len + 1]));
    }
}
