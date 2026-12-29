const std = @import("std");
const types = @import("../chess/types.zig");
const movepick = @import("../engine/movepick.zig");
const position = @import("../chess/position.zig");
const search = @import("../engine/search.zig");
const support = @import("support.zig");

const CAPACITY = types.MoveList.CAPACITY;
const BLOCK_LENS = [_]usize{ 4, 8, 16 };

const QUIET_FLAGS = [_]types.MoveFlags{ .QUIET, .DOUBLE_PUSH, .OO, .OOO };
const PROMOTION_FLAGS = [_]types.MoveFlags{ .PR_KNIGHT, .PR_BISHOP, .PR_ROOK, .PR_QUEEN };
const CAPTURE_FLAGS = [_]types.MoveFlags{ .CAPTURE, .EN_PASSANT };
const PROMOTION_CAPTURE_FLAGS = [_]types.MoveFlags{ .PC_KNIGHT, .PC_BISHOP, .PC_ROOK, .PC_QUEEN };

const Script = struct {
    moves: [CAPACITY]types.Move = undefined,
    scored: [CAPACITY]movepick.ScoredMove = undefined,
    exchange_wins: [CAPACITY]bool = undefined,
    exchange_queries: [CAPACITY]u32 = @splat(0),

    fn move_of(id: usize, flags: types.MoveFlags) types.Move {
        return @bitCast((@as(u16, @intCast(id + 1)) << 4) | @backingInt(flags));
    }

    fn id_of(move: types.Move) usize {
        return (move.to_u16() >> 4) - 1;
    }

    fn eager_score(self: *const Script, id: usize) i32 {
        const scored = self.scored[id];
        const lost = scored.kind == .assumes_winning_exchange and !self.exchange_wins[id];
        return if (lost) scored.score - movepick.SORT_WINNING_CAPTURE else scored.score;
    }

    fn list(self: *const Script, len: usize) types.MoveList {
        var moves: types.MoveList = .{};
        for (self.moves[0..len]) |move| moves.append(move);
        return moves;
    }
};

const ScriptedContext = struct {
    script: *Script,

    pub fn score(self: *const ScriptedContext, move: types.Move) movepick.ScoredMove {
        return self.script.scored[Script.id_of(move)];
    }

    pub fn exchange_wins(self: *const ScriptedContext, move: types.Move) bool {
        const id = Script.id_of(move);
        self.script.exchange_queries[id] += 1;
        return self.script.exchange_wins[id];
    }
};

fn ScriptedPicker(comptime block_len: usize) type {
    return movepick.PickerOver(ScriptedContext, block_len);
}

const ReferenceOrder = struct {
    moves: [CAPACITY]types.Move = undefined,
    scores: [CAPACITY]i32 = undefined,
    len: usize,

    fn init(script: *const Script, len: usize) ReferenceOrder {
        var order: ReferenceOrder = .{ .len = len };
        for (0..len) |id| {
            order.moves[id] = script.moves[id];
            order.scores[id] = script.eager_score(id);
        }
        return order;
    }

    fn pick(self: *ReferenceOrder, step: usize) types.Move {
        var cur_move = self.moves[step];
        var cur_score = self.scores[step];
        for (self.moves[step + 1 .. self.len], self.scores[step + 1 .. self.len]) |*move, *score| {
            if (cur_score < score.*) {
                std.mem.swap(types.Move, move, &cur_move);
                std.mem.swap(i32, score, &cur_score);
            }
        }
        self.moves[step] = cur_move;
        self.scores[step] = cur_score;
        return cur_move;
    }

    fn is_winning_capture(self: *const ReferenceOrder, step: usize) bool {
        return self.scores[step] >= movepick.SORT_WINNING_CAPTURE_FLOOR;
    }
};

const Searched = struct {
    moves: [CAPACITY]types.Move = undefined,
    indices: [CAPACITY]usize = undefined,
    len: usize = 0,

    fn add(self: *Searched, index: usize, move: types.Move) void {
        self.moves[self.len] = move;
        self.indices[self.len] = index;
        self.len += 1;
    }

    fn expect_equal(expected: *const Searched, actual: *const Searched) !void {
        try std.testing.expectEqualSlices(usize, expected.indices[0..expected.len], actual.indices[0..actual.len]);
        for (expected.moves[0..expected.len], actual.moves[0..actual.len]) |e, a| {
            try std.testing.expectEqual(e.to_u16(), a.to_u16());
        }
    }
};

fn expect_same_moves(expected: []const types.Move, actual: []const types.Move) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| try std.testing.expectEqual(e.to_u16(), a.to_u16());
}

fn percent(random: std.Random) u8 {
    const levels = [_]u8{ 0, 5, 30, 70, 95, 100 };
    return levels[random.uintLessThan(usize, levels.len)];
}

fn chance(random: std.Random, of_hundred: u8) bool {
    return random.uintLessThan(u8, 100) < of_hundred;
}

fn random_flags(random: std.Random, capture: bool, promotion: bool) types.MoveFlags {
    const kind = random.uintLessThan(usize, 4);
    if (capture and promotion) return PROMOTION_CAPTURE_FLAGS[kind];
    if (promotion) return PROMOTION_FLAGS[kind];
    if (capture) return CAPTURE_FLAGS[kind % CAPTURE_FLAGS.len];
    return QUIET_FLAGS[kind];
}

fn random_palette(random: std.Random, palette: []i32) void {
    const anchors = [_]i32{
        0,
        movepick.SORT_KILLER_1,
        movepick.SORT_KILLER_2,
        movepick.SORT_COUNTER_MOVE,
        movepick.SORT_WINNING_CAPTURE_FLOOR,
        movepick.SORT_WINNING_CAPTURE,
        movepick.SORT_WINNING_CAPTURE + movepick.SORT_WINNING_CAPTURE_FLOOR,
        2 * movepick.SORT_WINNING_CAPTURE,
    };
    for (palette) |*value| {
        const anchor = anchors[random.uintLessThan(usize, anchors.len)];
        const spread: i32 = switch (random.uintLessThan(u8, 4)) {
            0 => 0,
            1 => random.intRangeAtMost(i32, -1, 1),
            2 => random.intRangeAtMost(i32, -700, 700),
            else => random.intRangeAtMost(i32, -40_000, 40_000),
        };
        value.* = anchor + spread;
    }
}

fn random_script(random: std.Random, script: *Script, len: usize) void {
    var palette_storage: [12]i32 = undefined;
    const palette = palette_storage[0..random.intRangeAtMost(usize, 1, palette_storage.len)];
    random_palette(random, palette);
    const pending_percent = percent(random);
    const winning_percent = percent(random);
    const capture_percent = percent(random);
    const promotion_percent = percent(random) / 4;

    for (0..len) |id| {
        script.moves[id] = Script.move_of(id, random_flags(random, chance(random, capture_percent), chance(random, promotion_percent)));
        script.scored[id] = .{
            .score = palette[random.uintLessThan(usize, palette.len)],
            .kind = if (chance(random, pending_percent)) .assumes_winning_exchange else .exact,
        };
        script.exchange_wins[id] = chance(random, winning_percent);
        script.exchange_queries[id] = 0;
    }
    if (len > 0 and random.boolean()) {
        const promotion_bonus = [_]i32{ 0, movepick.SORT_KNIGHT_PROMOTION, movepick.SORT_QUEEN_PROMOTION };
        script.scored[random.uintLessThan(usize, len)] = .{
            .score = movepick.SORT_HASH + promotion_bonus[random.uintLessThan(usize, promotion_bonus.len)],
            .kind = .hash_move,
        };
    }
}

fn random_len(random: std.Random, trial: usize) usize {
    return switch (trial % 16) {
        0 => random.intRangeAtMost(usize, 200, CAPACITY),
        1 => random.uintAtMost(usize, 3),
        else => random.uintAtMost(usize, 70),
    };
}

fn random_killers(random: std.Random, script: *const Script, len: usize) [2]types.Move {
    var killers: [2]types.Move = @splat(types.Move.empty());
    for (&killers) |*killer| {
        if (len > 0 and random.boolean()) killer.* = script.moves[random.uintLessThan(usize, len)];
    }
    return killers;
}

fn expect_same_order(comptime Picker: type, random: std.Random, script: *Script, len: usize) !void {
    var list = script.list(len);
    var picker: Picker = undefined;
    picker.init(.{ .script = script }, &list);
    var reference = ReferenceOrder.init(script, len);

    const picks = if (random.boolean()) len else random.uintAtMost(usize, len);
    const ask_percent = percent(random);
    if (chance(random, ask_percent)) try expect_same_moves(reference.moves[0..len], picker.unpicked());
    for (0..picks) |step| {
        const expected = reference.pick(step);
        const move = picker.next() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(expected.to_u16(), move.to_u16());
        try std.testing.expectEqual(step, picker.index());
        if (chance(random, ask_percent)) try expect_same_moves(reference.moves[step + 1 .. len], picker.unpicked());
        if (chance(random, ask_percent)) {
            try std.testing.expectEqual(reference.is_winning_capture(step), picker.current_is_winning_capture());
            try std.testing.expectEqual(reference.is_winning_capture(step), picker.current_is_winning_capture());
        }
    }
    if (picks == len) try std.testing.expectEqual(@as(?types.Move, null), picker.next());

    for (0..len) |id| {
        const queries = script.exchange_queries[id];
        try std.testing.expect(queries <= 1);
        if (script.scored[id].kind != .assumes_winning_exchange) try std.testing.expectEqual(@as(u32, 0), queries);
    }
}

const RandomBoard = struct {
    check_squares: position.Position.CheckSquares,
    mailbox: [types.N_SQUARES]types.Piece,

    fn init(random: std.Random) RandomBoard {
        var board: RandomBoard = undefined;
        for (&board.check_squares) |*squares| squares.* = random.int(u64) & random.int(u64) & random.int(u64);
        for (&board.mailbox) |*piece| piece.* = types.Piece.new(.White, random.enumValue(types.PieceType));
        return board;
    }

    fn late_quiets(self: *const RandomBoard, killers: [2]types.Move) search.LateQuiets {
        return .{ .killers = killers, .check_squares = &self.check_squares, .mailbox = &self.mailbox };
    }
};

fn expect_quiet_pruning_exit_is_exact(comptime Picker: type, random: std.Random, script: *Script, len: usize) !bool {
    const board = RandomBoard.init(random);
    const late_quiets = board.late_quiets(random_killers(random, script, len));
    const prune_after = random.uintAtMost(usize, len);

    var reference = ReferenceOrder.init(script, len);
    var expected: Searched = .{};
    for (0..len) |step| {
        const move = reference.pick(step);
        if (step > prune_after and late_quiets.skips(move)) continue;
        expected.add(step, move);
    }

    var list = script.list(len);
    var picker: Picker = undefined;
    picker.init(.{ .script = script }, &list);
    var actual: Searched = .{};
    var left_early = false;
    while (picker.next()) |move| {
        const index = picker.index();
        if (index > prune_after and late_quiets.skips(move)) {
            if (late_quiets.skips_all(picker.unpicked())) {
                left_early = picker.unpicked().len > 0;
                break;
            }
            continue;
        }
        actual.add(index, move);
    }
    try expected.expect_equal(&actual);
    return left_early;
}

fn expect_losing_capture_exit_is_exact(comptime Picker: type, script: *Script, len: usize) !bool {
    var reference = ReferenceOrder.init(script, len);
    var expected: Searched = .{};
    for (0..len) |step| {
        const move = reference.pick(step);
        if (move.is_capture() and step > 0 and !reference.is_winning_capture(step)) continue;
        expected.add(step, move);
    }

    var list = script.list(len);
    var picker: Picker = undefined;
    picker.init(.{ .script = script }, &list);
    var actual: Searched = .{};
    var left_early = false;
    while (picker.next()) |move| {
        if (move.is_capture() and picker.index() > 0) {
            if (!picker.current_is_winning_capture()) {
                if (search.only_captures(picker.unpicked())) {
                    left_early = picker.unpicked().len > 0;
                    break;
                }
                continue;
            }
        }
        actual.add(picker.index(), move);
    }
    try expected.expect_equal(&actual);
    return left_early;
}

test "move picker: lazy exchanges and the deferred hash move keep the eager pick order" {
    var prng = std.Random.DefaultPrng.init(0x6d6f7665_7069636b);
    const random = prng.random();
    var script: Script = .{};

    inline for (BLOCK_LENS) |block_len| {
        for (0..15_000) |trial| {
            const len = random_len(random, trial);
            random_script(random, &script, len);
            try expect_same_order(ScriptedPicker(block_len), random, &script, len);
        }
    }
}

test "move picker: a hash move that is the only pick costs no exchange evaluation" {
    var script: Script = .{};
    const len = 9;
    for (0..len) |id| {
        script.moves[id] = Script.move_of(id, .CAPTURE);
        script.scored[id] = .{ .score = movepick.SORT_WINNING_CAPTURE + @as(i32, @intCast(id)), .kind = .assumes_winning_exchange };
        script.exchange_wins[id] = id % 2 == 0;
    }
    script.scored[5] = .{ .score = movepick.SORT_HASH, .kind = .hash_move };

    var list = script.list(len);
    var picker: ScriptedPicker(4) = undefined;
    picker.init(.{ .script = &script }, &list);

    try std.testing.expectEqual(script.moves[5].to_u16(), picker.next().?.to_u16());
    try std.testing.expect(picker.current_is_winning_capture());
    for (script.exchange_queries[0..len]) |queries| try std.testing.expectEqual(@as(u32, 0), queries);
}

test "move loops: leaving early searches the moves the full loops search" {
    var prng = std.Random.DefaultPrng.init(0x6561726c_79657869);
    const random = prng.random();
    var script: Script = .{};
    var quiet_exits: usize = 0;
    var capture_exits: usize = 0;

    inline for (BLOCK_LENS) |block_len| {
        for (0..10_000) |trial| {
            const len = random_len(random, trial);
            random_script(random, &script, len);
            quiet_exits += @intFromBool(try expect_quiet_pruning_exit_is_exact(ScriptedPicker(block_len), random, &script, len));
            capture_exits += @intFromBool(try expect_losing_capture_exit_is_exact(ScriptedPicker(block_len), &script, len));
        }
    }
    try std.testing.expect(quiet_exits > 3000);
    try std.testing.expect(capture_exits > 5000);
}

test "move loops: only plain quiet moves that are not killers are prunable" {
    const killer = Script.move_of(7, .QUIET);
    const killers = [_][2]types.Move{
        .{ types.Move.empty(), types.Move.empty() },
        .{ killer, types.Move.empty() },
        .{ types.Move.empty(), killer },
    };
    for (killers) |pair| {
        for (QUIET_FLAGS) |flags| {
            const move = Script.move_of(3, flags);
            try std.testing.expect(search.is_prunable_quiet(move, pair));
            try std.testing.expect(!search.only_captures(&.{move}));
        }
        const is_killer = pair[0].to_u16() == killer.to_u16() or pair[1].to_u16() == killer.to_u16();
        try std.testing.expectEqual(!is_killer, search.is_prunable_quiet(killer, pair));

        const plain = Script.move_of(3, .QUIET);
        for (PROMOTION_FLAGS) |flags| {
            const move = Script.move_of(3, flags);
            try std.testing.expect(!search.is_prunable_quiet(move, pair));
            try std.testing.expect(!search.only_captures(&.{move}));
        }
        for (CAPTURE_FLAGS) |flags| {
            const move = Script.move_of(3, flags);
            try std.testing.expect(!search.is_prunable_quiet(move, pair));
            try std.testing.expect(search.only_captures(&.{ move, move }));
            try std.testing.expect(!search.only_captures(&.{ move, plain }));
        }
        for (PROMOTION_CAPTURE_FLAGS) |flags| {
            const move = Script.move_of(3, flags);
            try std.testing.expect(!search.is_prunable_quiet(move, pair));
            try std.testing.expect(search.only_captures(&.{move}));
        }
    }
    try std.testing.expect(search.only_captures(&.{}));
}

test "late quiet moves: the plain ones are skipped, a direct check, a killer and a capture are not" {
    var f = try support.SearchFixture.init("6k1/3q1ppp/8/8/8/8/3R1PPP/R3N1K1 w - - 0 1");
    defer f.deinit();
    const check_squares = f.pos.check_squares(.White);
    const plain = [_]types.Move{ try f.move("a1a7"), try f.move("g2g3"), try f.move("e1f3") };
    const check = try f.move("a1a8");
    const killer = try f.move("h2h3");
    const capture = try f.move("d2d7");
    const late_quiets: search.LateQuiets = .{ .killers = .{ types.Move.empty(), killer }, .check_squares = &check_squares, .mailbox = &f.pos.mailbox };

    for (plain) |move| try std.testing.expect(late_quiets.skips(move));
    try std.testing.expect(late_quiets.skips_all(&plain));
    try std.testing.expect(late_quiets.skips_all(&.{}));
    for ([_]types.Move{ check, killer, capture }) |move| {
        try std.testing.expect(!late_quiets.skips(move));
        try std.testing.expect(!late_quiets.skips_all(&.{ plain[0], move }));
    }
}

test "move order: a check that loses nothing comes before the other quiet moves, one that does not" {
    for ([_]struct { fen: []const u8, first: bool }{
        .{ .fen = "6k1/5ppp/8/8/8/8/5PPP/R5K1 w - - 0 1", .first = true },
        .{ .fen = "3r2k1/5ppp/8/8/8/8/5PPP/R5K1 w - - 0 1", .first = false },
    }) |case| {
        var f = try support.SearchFixture.init(case.fen);
        defer f.deinit();
        f.searcher.reset_heuristics(true);
        const check = try f.move("a1a8");
        const other = try f.move("g1f1");
        try std.testing.expectEqual(case.first, first_pick(&f).to_u16() == check.to_u16());

        f.searcher.pawn_history_of(f.pos)[types.Piece.WHITE_KING.pure_index()][other.to] = 1000;
        try std.testing.expectEqual(if (case.first) check.to_u16() else other.to_u16(), first_pick(&f).to_u16());
    }
}

test "move list: appending past the capacity drops the surplus" {
    var list: types.MoveList = .{};
    for (0..CAPACITY + 13) |id| list.append(Script.move_of(id, .QUIET));

    try std.testing.expectEqual(@as(usize, CAPACITY), list.len);
    for (list.items(), 0..) |move, id| try std.testing.expectEqual(Script.move_of(id, .QUIET).to_u16(), move.to_u16());
}

test "pawn history: a quiet move is raised in the pawn structure it was good in, and in no other" {
    var f = try support.SearchFixture.init(types.DEFAULT_FEN);
    defer f.deinit();
    const s = f.searcher;
    s.reset_heuristics(true);
    const developing = try f.move("b1c3");
    s.pawn_history_of(f.pos)[types.Piece.WHITE_KNIGHT.pure_index()][developing.to] = 1000;

    try std.testing.expectEqual(developing.to_u16(), first_pick(&f).to_u16());
    for ([_][]const u8{ "e2e3", "e7e6" }) |text| _ = try support.play_uci(f.pos, text);
    try std.testing.expect(first_pick(&f).to_u16() != developing.to_u16());
}

fn first_pick(f: *support.SearchFixture) types.Move {
    var moves = f.pos.legal_moves();
    var picker: movepick.MovePicker = undefined;
    const check_squares = switch (f.pos.turn) {
        inline else => |turn| f.pos.check_squares(turn),
    };
    picker.init(.at(f.searcher, f.pos, types.Move.empty(), check_squares, false), &moves);
    return picker.next().?;
}
