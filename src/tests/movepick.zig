const std = @import("std");
const types = @import("../chess/types.zig");
const movepick = @import("../engine/movepick.zig");
const parameters = @import("../engine/parameters.zig");
const position = @import("../chess/position.zig");
const search = @import("../engine/search.zig");
const support = @import("support.zig");

const CAPACITY = types.MoveList.CAPACITY;
const BLOCK_LENS = [_]usize{ 4, 8, 16 };

const QUIET_FLAGS = [_]types.MoveFlags{ .QUIET, .DOUBLE_PUSH, .OO, .OOO };
const PROMOTION_FLAGS = [_]types.MoveFlags{ .PR_KNIGHT, .PR_BISHOP, .PR_ROOK, .PR_QUEEN };
const CAPTURE_FLAGS = [_]types.MoveFlags{ .CAPTURE, .EN_PASSANT };
const PROMOTION_CAPTURE_FLAGS = [_]types.MoveFlags{ .PC_KNIGHT, .PC_BISHOP, .PC_ROOK, .PC_QUEEN };

const Asked = struct {
    score: u32 = 0,
    quiet_score: u32 = 0,
    exchange: u32 = 0,
};

const Script = struct {
    moves: [CAPACITY]types.Move = undefined,
    hash_move: types.Move = types.Move.empty(),
    scores: [CAPACITY]i32 = undefined,
    quiet_scores: [CAPACITY]i32 = undefined,
    exchange_wins: [CAPACITY]bool = undefined,
    asked: [CAPACITY]Asked = @splat(.{}),

    fn move_of(id: usize, flags: types.MoveFlags) types.Move {
        return @bitCast((@as(u16, @intCast(id + 1)) << 4) | @backingInt(flags));
    }

    fn id_of(move: types.Move) usize {
        return (move.to_u16() >> 4) - 1;
    }

    fn true_score(self: *const Script, id: usize) i32 {
        const score = self.scores[id];
        if (score == movepick.UNSCORED) return self.quiet_scores[id];
        return if (self.moves[id].is_capture() and !self.exchange_wins[id]) score - movepick.SORT_WINNING_CAPTURE else score;
    }

    fn list(self: *const Script, len: usize) types.MoveList {
        var moves: types.MoveList = .{};
        for (self.moves[0..len]) |move| moves.append(move);
        return moves;
    }
};

const ScriptedContext = struct {
    script: *Script,

    pub fn hash_move(self: *const ScriptedContext) types.Move {
        return self.script.hash_move;
    }

    pub fn are_plain_quiets(self: *const ScriptedContext, moves: movepick.MoveBlock) @Vector(movepick.MOVE_BLOCK_LEN, bool) {
        var are_plain: [movepick.MOVE_BLOCK_LEN]bool = @splat(false);
        for (&are_plain, @as([movepick.MOVE_BLOCK_LEN]u16, moves)) |*is_plain, move| {
            const id = (move >> 4) -% 1;
            is_plain.* = id < CAPACITY and self.script.scores[id] == movepick.UNSCORED;
        }
        return are_plain;
    }

    pub fn score(self: *const ScriptedContext, move: types.Move) i32 {
        const id = Script.id_of(move);
        self.script.asked[id].score += 1;
        return self.script.scores[id];
    }

    pub fn quiet_score(self: *const ScriptedContext, move: types.Move) i32 {
        const id = Script.id_of(move);
        self.script.asked[id].quiet_score += 1;
        return self.script.quiet_scores[id];
    }

    pub fn exchange_wins(self: *const ScriptedContext, move: types.Move) bool {
        const id = Script.id_of(move);
        self.script.asked[id].exchange += 1;
        return self.script.exchange_wins[id];
    }
};

fn ScriptedPicker(comptime block_len: usize) type {
    return movepick.PickerOver(ScriptedContext, block_len);
}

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

fn random_palette(random: std.Random, palette: []i32, anchors: []const i32) void {
    for (palette) |*value| {
        const anchor = anchors[random.uintLessThan(usize, anchors.len)];
        const spread: i32 = switch (random.uintLessThan(u8, 4)) {
            0 => 0,
            1 => random.intRangeAtMost(i32, 0, 1),
            2 => random.intRangeAtMost(i32, 0, 700),
            else => random.intRangeAtMost(i32, 0, 40_000),
        };
        value.* = anchor + spread;
    }
}

const QUIET_ANCHORS = [_]i32{ -300_000, -20_000, 0, movepick.SORT_WINNING_CAPTURE_FLOOR - movepick.SORT_WINNING_CAPTURE, 300_000 };
const CAPTURE_ANCHORS = [_]i32{ movepick.SORT_WINNING_CAPTURE_FLOOR, movepick.SORT_WINNING_CAPTURE };
const SPECIAL_ANCHORS = [_]i32{ movepick.SORT_COUNTER_MOVE, movepick.SORT_KNIGHT_PROMOTION, movepick.SORT_KILLER_2, movepick.SORT_KILLER_1, movepick.SORT_QUEEN_PROMOTION };

fn random_script(random: std.Random, script: *Script, len: usize) void {
    var palettes: [3][5]i32 = undefined;
    const size = random.intRangeAtMost(usize, 1, palettes[0].len);
    for (&palettes, [_][]const i32{ &QUIET_ANCHORS, &CAPTURE_ANCHORS, &SPECIAL_ANCHORS }) |*palette, anchors| random_palette(random, palette[0..size], anchors);
    const winning_percent = percent(random);
    const capture_percent = percent(random);
    const promotion_percent = percent(random) / 4;
    const special_percent = percent(random) / 4;

    script.asked = @splat(.{});
    for (0..len) |id| {
        const move = Script.move_of(id, random_flags(random, chance(random, capture_percent), chance(random, promotion_percent)));
        const is_special = move.is_promotion() or chance(random, special_percent);
        const chosen = random.uintLessThan(usize, size);
        script.moves[id] = move;
        script.scores[id] = if (move.is_capture()) palettes[1][chosen] else if (is_special) palettes[2][chosen] else movepick.UNSCORED;
        script.quiet_scores[id] = palettes[0][chosen];
        script.exchange_wins[id] = chance(random, winning_percent);
    }
    script.hash_move = switch (random.uintLessThan(u8, 4)) {
        0, 1 => if (len > 0) script.moves[random.uintLessThan(usize, len)] else types.Move.empty(),
        2 => types.Move.empty(),
        else => Script.move_of(CAPACITY + 5, .QUIET),
    };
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

fn expect_best_first(comptime Picker: type, random: std.Random, script: *Script, len: usize) !void {
    var list = script.list(len);
    var picker: Picker = undefined;
    @memset(&picker.keys, std.math.maxInt(i32));
    picker.context = .{ .script = script };
    picker.init(&list);
    const is_hash_move_listed = std.mem.findScalar(u16, @ptrCast(script.moves[0..len]), script.hash_move.to_u16()) != null;

    var is_picked: [CAPACITY]bool = @splat(false);
    var last_score: i32 = std.math.maxInt(i32);
    const picks = if (random.boolean()) len else random.uintAtMost(usize, len);
    for (0..picks) |step| {
        const move = picker.next() orelse return error.TestUnexpectedResult;
        const id = Script.id_of(move);
        try std.testing.expect(!is_picked[id]);
        is_picked[id] = true;
        try std.testing.expectEqual(step, picker.index());
        if (step == 0 and is_hash_move_listed) {
            try std.testing.expectEqual(script.hash_move.to_u16(), move.to_u16());
            for (script.asked[0..len]) |asked| try std.testing.expectEqual(Asked{}, asked);
            try std.testing.expect(picker.current_is_winning_capture());
        } else {
            try std.testing.expect(script.true_score(id) <= last_score);
            last_score = script.true_score(id);
            try std.testing.expectEqual(last_score >= movepick.SORT_WINNING_CAPTURE_FLOOR, picker.current_is_winning_capture());
        }
        try std.testing.expectEqual(len - step - 1, picker.unpicked().len);
        for (picker.unpicked()) |unpicked| try std.testing.expect(!is_picked[Script.id_of(unpicked)]);
    }
    if (picks == len) try std.testing.expectEqual(@as(?types.Move, null), picker.next());

    for (script.asked[0..len], 0..) |asked, id| {
        if (!is_picked[id] and picks > 0) try std.testing.expect(script.true_score(id) <= last_score);
        try std.testing.expect(asked.score <= 1 and asked.quiet_score <= 1 and asked.exchange <= 1);
        if (script.scores[id] == movepick.UNSCORED) try std.testing.expectEqual(@as(u32, 0), asked.score);
        if (asked.quiet_score > 0) try std.testing.expect(last_score < movepick.SORT_COUNTER_MOVE and script.scores[id] == movepick.UNSCORED);
        if (asked.exchange > 0) try std.testing.expect(last_score <= script.scores[id] and script.moves[id].is_capture());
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

fn search_with_pruned_quiets(comptime Picker: type, script: *Script, len: usize, late_quiets: search.LateQuiets, prune_after: usize, may_leave: bool, searched: *Searched) bool {
    var list = script.list(len);
    var picker: Picker = undefined;
    picker.context = .{ .script = script };
    picker.init(&list);
    while (picker.next()) |move| {
        const index = picker.index();
        if (index > prune_after and late_quiets.skips(move)) {
            if (may_leave and late_quiets.skips_all(picker.unpicked())) return picker.unpicked().len > 0;
            continue;
        }
        searched.add(index, move);
    }
    return false;
}

fn expect_quiet_pruning_exit_is_exact(comptime Picker: type, random: std.Random, script: *Script, len: usize) !bool {
    const board = RandomBoard.init(random);
    const late_quiets = board.late_quiets(random_killers(random, script, len));
    const prune_after = random.uintAtMost(usize, len);
    var expected: Searched = .{};
    var actual: Searched = .{};
    _ = search_with_pruned_quiets(Picker, script, len, late_quiets, prune_after, false, &expected);
    const left_early = search_with_pruned_quiets(Picker, script, len, late_quiets, prune_after, true, &actual);
    try expected.expect_equal(&actual);
    return left_early;
}

fn search_without_losing_captures(comptime Picker: type, script: *Script, len: usize, may_leave: bool, searched: *Searched) bool {
    var list = script.list(len);
    var picker: Picker = undefined;
    picker.context = .{ .script = script };
    picker.init(&list);
    while (picker.next()) |move| {
        if (move.is_capture() and !picker.current_is_winning_capture()) {
            if (may_leave and search.only_captures(picker.unpicked())) return picker.unpicked().len > 0;
            continue;
        }
        searched.add(picker.index(), move);
    }
    return false;
}

fn expect_losing_capture_exit_is_exact(comptime Picker: type, script: *Script, len: usize) !bool {
    var expected: Searched = .{};
    var actual: Searched = .{};
    _ = search_without_losing_captures(Picker, script, len, false, &expected);
    const left_early = search_without_losing_captures(Picker, script, len, true, &actual);
    try expected.expect_equal(&actual);
    return left_early;
}

test "move picker: the hash move, then the best move left, and nothing is asked before it is needed" {
    var prng = std.Random.DefaultPrng.init(0x6d6f7665_7069636b);
    const random = prng.random();
    var script: Script = .{};

    inline for (BLOCK_LENS) |block_len| {
        for (0..15_000) |trial| {
            const len = random_len(random, trial);
            random_script(random, &script, len);
            try expect_best_first(ScriptedPicker(block_len), random, &script, len);
        }
    }
}

test "move picker: of equal moves the first in the list is picked" {
    var script: Script = .{};
    const len = 11;
    for (0..len) |id| {
        script.moves[id] = Script.move_of(id, .QUIET);
        script.scores[id] = movepick.UNSCORED;
        script.quiet_scores[id] = 7;
    }
    var list = script.list(len);
    var picker: ScriptedPicker(4) = undefined;
    picker.context = .{ .script = &script };
    picker.init(&list);

    for (0..len) |id| try std.testing.expectEqual(script.moves[id].to_u16(), picker.next().?.to_u16());
}

test "move picker: plain quiet moves are the ones that are no capture, no promotion and no favourite of the node" {
    for ([_][]const u8{ types.KIWIPETE_FEN, "1n2k3/P6P/8/3pP3/8/b7/1P4PP/R3K2R w KQ d6 0 1" }) |fen| {
        var f = try support.SearchFixture.init(fen);
        defer f.deinit();
        const favourites = [_]types.Move{ try f.move("e1c1"), try f.move("g2g3"), try f.move("a1b1") };
        f.searcher.killer[0] = favourites[0..2].*;
        var moves = f.pos.legal_moves();
        var picker: movepick.MovePicker = undefined;
        const no_checks: position.Position.CheckSquares = @splat(0);
        picker.context.set(f.searcher, f.pos, types.Move.empty(), &no_checks, parameters.MovepickSEEMargin, false);
        picker.init(&moves);
        picker.context.counter_move = favourites[2];

        var block: [movepick.MOVE_BLOCK_LEN]u16 = @splat(0);
        for (moves.items(), 0..) |move, i| {
            block[i % block.len] = move.to_u16();
            const are_plain: [movepick.MOVE_BLOCK_LEN]bool = picker.context.are_plain_quiets(block);
            const is_favourite = for (favourites) |favourite| {
                if (favourite.to_u16() == move.to_u16()) break true;
            } else false;
            try std.testing.expectEqual(!move.is_capture() and !move.is_promotion() and !is_favourite, are_plain[i % block.len]);
        }
    }
}

test "move order: quiet moves are ordered by what the search of the capture before them taught" {
    var f = try support.SearchFixture.init("6k1/5ppp/8/3p4/8/8/3R1PPP/6K1 w - - 0 1");
    defer f.deinit();
    f.searcher.reset_heuristics(true);
    const capture = try f.move("d2d5");
    const taught = try f.move("d2d4");
    var moves = f.pos.legal_moves();
    const threatened = f.pos.threatened;
    var picker: movepick.MovePicker = undefined;
    const check_squares = f.pos.check_squares(.White);
    picker.context.set(f.searcher, f.pos, types.Move.empty(), &check_squares, parameters.MovepickSEEMargin, false);
    picker.init(&moves);
    try std.testing.expectEqual(capture.to_u16(), picker.next().?.to_u16());

    support.play(f.pos, capture);
    _ = f.pos.legal_moves();
    support.undo(f.pos, capture);
    search.quiet_history_entry(&f.searcher.move_histories.main[@backingInt(types.Color.White)], threatened, taught).* = 1000;

    try std.testing.expectEqual(taught.to_u16(), picker.next().?.to_u16());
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
    picker.context.set(f.searcher, f.pos, types.Move.empty(), &check_squares, parameters.MovepickSEEMargin, false);
    picker.init(&moves);
    return picker.next().?;
}
