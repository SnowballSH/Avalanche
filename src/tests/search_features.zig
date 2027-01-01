const std = @import("std");
const position = @import("../chess/position.zig");
const types = @import("../chess/types.zig");
const support = @import("support.zig");
const bench = @import("../engine/bench.zig");
const hce = @import("../engine/hce.zig");
const parameters = @import("../engine/parameters.zig");
const search = @import("../engine/search.zig");
const strength = @import("../engine/strength.zig");
const tt = @import("../engine/tt.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn expect_consistent_lines(searcher: *const search.Searcher) !void {
    const lines = searcher.lines[0..searcher.line_count];
    try expect(lines.len > 0);
    try expectEqual(lines[0].pv[0].to_u16(), searcher.best_move.to_u16());
    for (lines, 0..) |line, i| {
        try expectEqual(lines[0].depth, line.depth);
        if (i > 0) try expect(lines[i - 1].score >= line.score);
        for (lines[0..i]) |earlier| {
            try expect(earlier.pv[0].to_u16() != line.pv[0].to_u16());
        }
    }
}

test "move list: a set-up position with more moves than a list holds is cut at the capacity and searched" {
    var fixture = try support.SearchFixture.init("QQQQQQQQ/Q6Q/Q6Q/Q6Q/Q6Q/Q1k4Q/Q6Q/KQQQQQQQ w - - 0 1");
    defer fixture.deinit();
    try expectEqual(@as(usize, types.MoveList.CAPACITY), fixture.pos.legal_moves().len);

    fixture.pos.set_fen("knQQQQQQ/pp5Q/Q6Q/Q6Q/Q6Q/Q6Q/Q6Q/KQQQQQQQ w - - 0 1");
    const moves = fixture.pos.legal_moves();
    try expectEqual(@as(usize, types.MoveList.CAPACITY), moves.len);

    _ = fixture.run(3);
    var best_is_listed = false;
    for (moves.items()) |move| {
        if (move.to_u16() == fixture.searcher.best_move.to_u16()) best_is_listed = true;
    }
    try expect(best_is_listed);
}

test "multipv: completed search reports distinct lines sorted by score" {
    var f = try support.SearchFixture.init("r1bqkbnr/pppp1ppp/2n5/4p3/4P3/5N2/PPPP1PPP/RNBQKB1R w KQkq - 2 3");
    defer f.deinit();

    f.searcher.multi_pv = 4;
    _ = f.run(6);
    try expectEqual(@as(usize, 4), f.searcher.line_count);
    try expect_consistent_lines(f.searcher);
}

test "multipv: interrupted iterations never mix depths or promote stale lines" {
    var f = try support.SearchFixture.init("2kr3r/ppp1qppp/2n1bn2/3p4/3P4/2N1PN2/PP3PPP/R2QKB1R w KQ - 0 10");
    defer f.deinit();

    f.searcher.multi_pv = 3;
    var nodes: u64 = 1500;
    while (nodes < 60_000) : (nodes = nodes * 5 / 4) {
        f.searcher.max_nodes = nodes;
        f.searcher.soft_max_nodes = nodes;
        _ = f.run(null);
        try expect_consistent_lines(f.searcher);
    }
}

const Iteration = struct { best_move: u16, nodes: u64 };

fn iterate(f: *support.SearchFixture, depth: u8) Iteration {
    f.renew_searcher();
    _ = f.run(depth);
    return .{ .best_move = f.searcher.best_move.to_u16(), .nodes = f.searcher.total_nodes() };
}

fn count_moves_taken_from_cut_off_iteration(f: *support.SearchFixture, depth: u8, before: Iteration, after: Iteration) !usize {
    var taken: usize = 0;
    var budget = before.nodes;
    while (budget + search.LIMIT_CHECK_INTERVAL < after.nodes) : (budget += search.LIMIT_CHECK_INTERVAL) {
        f.renew_searcher();
        f.searcher.max_nodes = budget;
        _ = f.run(null);
        try expect(f.searcher.total_nodes() < after.nodes);
        try expect_consistent_lines(f.searcher);

        const played = f.searcher.best_move.to_u16();
        if (f.searcher.lines[0].depth < depth) {
            try expectEqual(before.best_move, played);
        } else if (played == after.best_move) {
            taken += 1;
            f.renew_searcher();
            f.searcher.max_nodes = budget;
            f.searcher.exact_scores_only = true;
            _ = f.run(null);
            try expectEqual(before.best_move, f.searcher.best_move.to_u16());
        }
    }
    return taken;
}

fn a_cut_off_iteration_changes_the_move(fen: []const u8, first_depth: u8, last_depth: u8) !bool {
    var f = try support.SearchFixture.init(fen);
    defer f.deinit();
    var before = iterate(&f, first_depth - 1);
    for (first_depth..last_depth + 1) |depth| {
        const after = iterate(&f, @intCast(depth));
        if (after.best_move != before.best_move and
            try count_moves_taken_from_cut_off_iteration(&f, @intCast(depth), before, after) > 0) return true;
        before = after;
    }
    return false;
}

test "search: a better move found by an iteration that is cut off is played" {
    // A small tree that shows the case. The others are searched only where a change of the search or the network has taken it away.
    if (try a_cut_off_iteration_changes_the_move(bench.FENS[6], 8, 8)) return;
    for (bench.FENS) |fen| {
        if (try a_cut_off_iteration_changes_the_move(fen, 10, 13)) return;
    }
    return error.NoMoveTakenFromACutOffIteration;
}

fn name_as_hash_move(f: *support.SearchFixture, move: types.Move) void {
    var entry = f.searcher.ttable.get(f.pos.hash).?;
    entry.bestmove = move;
    entry.flag = .Exact;
    f.searcher.ttable.set(f.pos.hash, entry);
}

fn search_root_until(f: *support.SearchFixture, depth: usize, node_limit: ?u64) void {
    const s = f.searcher;
    s.withdraw_root_improvement();
    s.time_stop = false;
    s.max_nodes = node_limit;
    switch (f.pos.turn) {
        inline else => |color| _ = s.negamax(f.pos, color, .scaled, depth, -hce.MateScore, hce.MateScore, false, .Root, false),
    }
}

/// Whether some node limit cuts the search of this depth off between a first
/// move, which is not the old best move, and the old best move.
fn cuts_off_before_the_old_best(f: *support.SearchFixture, depth: usize, first_move: types.Move) bool {
    const s = f.searcher;
    var budget: u64 = search.LIMIT_CHECK_INTERVAL;
    while (true) : (budget += search.LIMIT_CHECK_INTERVAL) {
        name_as_hash_move(f, first_move);
        search_root_until(f, depth, s.total_nodes() + budget);
        if (!s.time_stop) return false;
        if (s.root_improved and s.previous_best_score == null) return true;
    }
}

test "search: a cut-off iteration that has not reached the old best move does not replace it" {
    for (7..11) |depth| {
        var f = try support.SearchFixture.init(types.KIWIPETE_FEN);
        defer f.deinit();
        const s = f.searcher;
        _ = f.run(6);
        const old_best = s.lines[0].pv[0];
        const older_move = for (f.pos.legal_moves().items()) |move| {
            if (move.to_u16() != old_best.to_u16()) break move;
        } else unreachable;

        if (!cuts_off_before_the_old_best(&f, depth, older_move)) continue;
        try expectEqual(older_move.to_u16(), s.root_improvement.pv[0].to_u16());
        try expect(!s.improves_on_the_previous_best());

        search_root_until(&f, depth, null);
        try expect(s.improves_on_the_previous_best());
        s.exact_scores_only = true;
        return expect(!s.improves_on_the_previous_best());
    }
    return error.NoIterationCutOffBeforeTheOldBestMove;
}

fn search_root_window(f: *support.SearchFixture, depth: usize, alpha: i32, beta: i32) void {
    switch (f.pos.turn) {
        inline else => |color| _ = f.searcher.negamax(f.pos, color, .scaled, depth, alpha, beta, false, .Root, false),
    }
}

test "search: a move that a later window of the iteration refutes does not replace the old best move" {
    const losing_the_queen = "h5h6";
    var f = try support.SearchFixture.init("rnbqkbnr/pppp1p1p/6p1/4p2Q/4P3/8/PPPP1PPP/RNB1KBNR w KQkq - 0 3");
    defer f.deinit();
    const s = f.searcher;
    _ = f.run(4);
    s.lines[0].pv[0] = try f.move(losing_the_queen);

    name_as_hash_move(&f, s.lines[0].pv[0]);
    s.withdraw_root_improvement();
    search_root_window(&f, 4, -200, -199);
    try expect(s.improves_on_the_previous_best());

    const matched = s.previous_best_score;
    s.previous_best_score = s.root_improvement.score + 1;
    try expect(!s.improves_on_the_previous_best());
    s.previous_best_score = matched;

    search_root_window(&f, 4, 2000, 2001);
    try expect(!s.improves_on_the_previous_best());
}

test "go nodes: a search on one thread stops at the limit to the node" {
    const lines = [_][]const u8{
        "r2qr1k1/pb1nbppp/1pn1p3/2ppP3/3P4/2PB1NN1/PP3PPP/R1BQR1K1 w - - 4 12",
        "2rr2k1/1p4bp/p1q1p1p1/4Pp1n/2PB4/1PN3P1/P3Q2P/2RR2K1 w - f6 0 20",
    };
    for (lines) |line| {
        var f = try support.SearchFixture.init(line);
        defer f.deinit();
        for (0..17) |checks| {
            for ([_]u64{ 0, 1, 15, 100, search.LIMIT_CHECK_INTERVAL - 1 }) |nodes_after_a_check| {
                const limit = checks * search.LIMIT_CHECK_INTERVAL + nodes_after_a_check;
                if (limit == 0) continue;
                f.renew_searcher();
                f.searcher.max_nodes = limit;
                _ = f.run(null);
                try expectEqual(limit, f.searcher.total_nodes());
            }
        }
    }
}

test "go mate: stops once a short enough mate is proven" {
    var f = try support.SearchFixture.init("r1bqkb1r/pppp1ppp/2n2n2/4p2Q/2B1P3/8/PPPP1PPP/RNB1K1NR w KQkq - 4 4");
    defer f.deinit();

    f.searcher.mate_in = 1;
    _ = f.run(null);
    try expectEqual((try f.move("h5f7")).to_u16(), f.searcher.best_move.to_u16());
    try expect(f.searcher.lines[0].depth < 10);
}

test "searchmoves: only the listed root moves are searched" {
    var f = try support.SearchFixture.init(types.DEFAULT_FEN);
    defer f.deinit();

    const allowed = [_]types.Move{ try f.move("a2a3"), try f.move("h2h4") };
    @memcpy(f.searcher.search_moves[0..allowed.len], &allowed);
    f.searcher.search_move_count = allowed.len;
    f.searcher.multi_pv = 5;
    _ = f.run(5);

    try expectEqual(@as(usize, allowed.len), f.searcher.line_count);
    for (f.searcher.lines[0..f.searcher.line_count]) |line| {
        try expect(line.pv[0].to_u16() == allowed[0].to_u16() or line.pv[0].to_u16() == allowed[1].to_u16());
    }
}

test "strength: a limited engine searches shallowly but plays a legal candidate" {
    var f = try support.SearchFixture.init(types.DEFAULT_FEN);
    defer f.deinit();

    f.searcher.strength = strength.Strength.from_skill_level(3);
    _ = f.run(30);

    try expectEqual(f.searcher.strength.max_depth(), f.searcher.lines[0].depth);
    try expectEqual(f.searcher.strength.candidate_count(), f.searcher.line_count);
    var found = false;
    for (f.searcher.lines[0..f.searcher.line_count]) |line| {
        found = found or line.pv[0].to_u16() == f.searcher.best_move.to_u16();
    }
    try expect(found);
}

test "bench: the node count is the same after a search has filled the engine's hash table" {
    var f = try support.SearchFixture.init(types.DEFAULT_FEN);
    defer f.deinit();

    const depth = 4;
    const fresh = bench.count_nodes(depth);
    _ = f.run(depth + 2);
    try expectEqual(fresh, bench.count_nodes(depth));
}

test "helpers: a helper's job leaves is_searching to the UCI thread and the main searcher" {
    var f = try support.SearchFixture.init(types.DEFAULT_FEN);
    defer f.deinit();
    _ = f.run(1);

    const helper = try std.testing.allocator.create(search.Searcher);
    defer std.testing.allocator.destroy(helper);
    helper.init();
    defer helper.deinit();
    helper.thread_id = 1;
    helper.adopt_root(f.searcher, f.pos);

    helper.shared.is_searching = true;
    helper.start_helper(f.pos.turn, .scaled, 2, -hce.MateScore, hce.MateScore);
    try expect(helper.shared.is_searching);
}

test "static fail high: halfway between beta and the evaluation, but beta next to a mate or tablebase score" {
    try expectEqual(@as(i32, 150), search.static_fail_high(100, 200));
    try expectEqual(@as(i32, -50), search.static_fail_high(-100, 0));
    try expectEqual(@as(i32, 100), search.static_fail_high(100, 100));
    for ([_]i32{ -hce.MateScore + 10, 10 - search.TB_WIN_SCORE }) |lost| {
        try expectEqual(lost, search.static_fail_high(lost, -100));
        try expectEqual(@as(i32, 100), search.static_fail_high(100, -lost));
    }
}

test "table score: replaces the evaluation only on the side its bound speaks for, and never as a mate or tablebase score" {
    const cases = [_]struct { flag: tt.Bound, score: i32, better: bool }{
        .{ .flag = .Exact, .score = 10, .better = true },
        .{ .flag = .Exact, .score = 90, .better = true },
        .{ .flag = .Lower, .score = 90, .better = true },
        .{ .flag = .Lower, .score = 10, .better = false },
        .{ .flag = .Upper, .score = 10, .better = true },
        .{ .flag = .Upper, .score = 90, .better = false },
        .{ .flag = .Exact, .score = search.TB_WIN_SCORE, .better = false },
        .{ .flag = .Upper, .score = -hce.MateScore + 5, .better = false },
    };
    for (cases) |case| try expectEqual(case.better, search.bounds_eval(case.flag, case.score, 50));
}

test "eval swing: a quiet move gains history if the evaluation rose for its side and loses it if it fell" {
    var f = try support.SearchFixture.init(types.DEFAULT_FEN);
    defer f.deinit();
    const s = f.searcher;
    s.reset_heuristics(true);

    const move = try f.move("e2e4");
    const target_attacked = types.SquareIndexBB[move.to];
    s.ply = 1;
    s.move_history[0] = move;
    s.eval_history[0] = 20;
    s.threatened_history[0] = target_attacked;
    const entry = search.quiet_history_entry(&s.move_histories.main[0], target_attacked, move);
    const other = search.quiet_history_entry(&s.move_histories.main[0], 0, move);

    s.credit_eval_swing(.White, -300);
    try expect(entry.* > 0);
    entry.* = 0;
    s.credit_eval_swing(.White, 300);
    try expect(entry.* < 0);
    try expectEqual(@as(i16, 0), other.*);

    const punished = entry.*;
    s.eval_history[0] = -hce.MateScore;
    s.credit_eval_swing(.White, -300);
    try expectEqual(punished, entry.*);

    s.eval_history[0] = 20;
    const capture = types.Move.new_from_to_flag(.e2, .e4, .CAPTURE);
    const as_capture = search.quiet_history_entry(&s.move_histories.main[0], target_attacked, capture);
    s.move_history[0] = capture;
    s.credit_eval_swing(.White, -300);
    try expectEqual(punished, as_capture.*);
}

test "hindsight: a reduced search is deepened if the move was no loss, shortened if it was, and only once" {
    var f = try support.SearchFixture.init(types.DEFAULT_FEN);
    defer f.deinit();
    const s = f.searcher;
    s.reset_heuristics(true);
    s.ply = 1;
    s.eval_history[0] = 20;

    const cases = [_]struct { reduction: i32, eval: i32, in_check: bool = false, from: usize = 5, depth: usize }{
        .{ .reduction = 0, .eval = -300, .depth = 5 },
        .{ .reduction = 3, .eval = -20, .depth = 6 },
        .{ .reduction = 2, .eval = -20, .depth = 5 },
        .{ .reduction = 2, .eval = 300, .depth = 4 },
        .{ .reduction = 3, .eval = 0, .depth = 5 },
        .{ .reduction = 3, .eval = 300, .in_check = true, .depth = 5 },
        .{ .reduction = 2, .eval = 300, .from = 1, .depth = 1 },
    };
    for (cases) |case| {
        s.reduction_history[1] = case.reduction;
        try expectEqual(case.depth, s.depth_in_hindsight(case.from, case.eval, case.in_check));
        try expectEqual(@as(i32, 0), s.reduction_history[1]);
    }
}

test "reset_heuristics: ageing halves the histories towards zero, keeps the corrections and clears every per-ply row" {
    var f = try support.SearchFixture.init(types.DEFAULT_FEN);
    defer f.deinit();

    const s = f.searcher;
    const move = try f.move("e2e4");
    const last_ply = search.MAX_PLY;
    const last_key = search.CORRHIST_SIZE - 1;
    s.killer[last_ply] = .{ move, move };
    s.pv[last_ply][search.MAX_PLY - 1] = move;
    s.pv_size[last_ply] = 1;
    s.counter_moves[1][63][63] = move;
    s.move_histories.main[1][1][63][1][63] = -7;
    s.move_histories.continuation[11][63][11][63] = 9;
    s.capture_history[11][63][5] = -5;
    s.pawn_correction[1][last_key] = 33;
    s.nonpawn_correction[1][1][last_key] = -33;
    @memset(&s.reduction_history, 3);
    @memset(&s.cutoff_count, 5);

    s.reset_heuristics(false);
    try expect(std.mem.allEqual(i32, &s.reduction_history, 0));
    try expect(std.mem.allEqual(u8, &s.cutoff_count, 0));
    try expectEqual(types.Move.empty().to_u16(), s.killer[last_ply][0].to_u16());
    try expectEqual(types.Move.empty().to_u16(), s.killer[last_ply][1].to_u16());
    try expectEqual(types.Move.empty().to_u16(), s.pv[last_ply][search.MAX_PLY - 1].to_u16());
    try expectEqual(@as(usize, 0), s.pv_size[last_ply]);
    try expectEqual(types.Move.empty().to_u16(), s.counter_moves[1][63][63].to_u16());
    try expectEqual(@as(i16, @divTrunc(-7, 2)), s.move_histories.main[1][1][63][1][63]);
    try expectEqual(@as(i16, @divTrunc(9, 2)), s.move_histories.continuation[11][63][11][63]);
    try expectEqual(@as(i16, @divTrunc(-5, 2)), s.capture_history[11][63][5]);
    try expectEqual(@as(i16, 33), s.pawn_correction[1][last_key]);
    try expectEqual(@as(i16, -33), s.nonpawn_correction[1][1][last_key]);

    s.reset_heuristics(true);
    try expectEqual(@as(i16, 0), s.move_histories.main[1][1][63][1][63]);
    try expectEqual(@as(i16, 0), s.move_histories.continuation[11][63][11][63]);
    try expectEqual(@as(i16, 0), s.capture_history[11][63][5]);
    try expectEqual(@as(i16, 0), s.pawn_correction[1][last_key]);
    try expectEqual(@as(i16, 0), s.nonpawn_correction[1][1][last_key]);
}

const DrawnScores = struct { quiescence: i32, negamax: i32 };

fn scores_of_drawn_position(fen: []const u8) !DrawnScores {
    var fixture = try support.SearchFixture.init(fen);
    defer fixture.deinit();

    const searcher = fixture.searcher;
    const pos = fixture.pos;
    return switch (pos.turn) {
        inline else => |color| .{
            .quiescence = searcher.quiescence_search(pos, color, .scaled, -hce.MateScore, hce.MateScore),
            .negamax = searcher.negamax(pos, color, .scaled, 1, -hce.MateScore, hce.MateScore, false, .PV, false),
        },
    };
}

test "search: after a hundred plies without progress a side in check is mated if it has no move and drawn if it has one" {
    const old_contempt = search.contempt;
    defer search.contempt = old_contempt;
    search.contempt = 100;

    const mated = try scores_of_drawn_position("7k/6Q1/6K1/8/8/8/8/8 b - - 100 1");
    try expectEqual(-hce.MateScore, mated.quiescence);
    try expectEqual(-hce.MateScore, mated.negamax);

    const drawn_in_check = try scores_of_drawn_position("7k/8/6K1/8/8/8/8/7R b - - 100 1");
    try expectEqual(-search.contempt, drawn_in_check.quiescence);
    try expectEqual(-search.contempt, drawn_in_check.negamax);

    const drawn = try scores_of_drawn_position("7k/8/6K1/8/8/8/8/6R1 b - - 100 1");
    try expectEqual(-search.contempt, drawn.quiescence);
    try expectEqual(-search.contempt, drawn.negamax);
}

test "search: a node whose moves all fail low names no best move of its own and keeps the hash move" {
    var fixture = try support.SearchFixture.init("r1bqkbnr/pppp1ppp/2n5/4p3/4P3/5N2/PPPP1PPP/RNBQKB1R w KQkq - 2 3");
    defer fixture.deinit();
    const pos = fixture.pos;
    const depth = 6;
    const unreachable_alpha = 1500;
    const table = &tt.GlobalTT;

    _ = fixture.searcher.negamax(pos, .White, .scaled, depth, unreachable_alpha, unreachable_alpha + 1, false, .NonPV, false);
    const without_hash_move = table.get(pos.hash) orelse return error.TestUnexpectedResult;
    try expectEqual(tt.Bound.Upper, without_hash_move.flag);
    try expectEqual(types.Move.empty().to_u16(), without_hash_move.bestmove.to_u16());

    var seeded = without_hash_move;
    seeded.bestmove = try fixture.move("a2a3");
    seeded.depth = 1;
    table.clear();
    table.set(pos.hash, seeded);
    _ = fixture.searcher.negamax(pos, .White, .scaled, depth, unreachable_alpha, unreachable_alpha + 1, false, .NonPV, false);
    const with_hash_move = table.get(pos.hash) orelse return error.TestUnexpectedResult;
    try expectEqual(@as(u8, depth), with_hash_move.depth);
    try expectEqual(seeded.bestmove.to_u16(), with_hash_move.bestmove.to_u16());
}

fn negamax_below_the_root(f: *support.SearchFixture, comptime node: search.NodeType, depth: usize, alpha: i32, beta: i32) i32 {
    const s = f.searcher;
    s.ply = 1;
    s.time_stop = false;
    return switch (f.pos.turn) {
        inline else => |turn| s.negamax(f.pos, turn, .scaled, depth, alpha, beta, false, node, false),
    };
}

fn play_below_the_root(f: *support.SearchFixture, moves: []const []const u8) !void {
    const s = f.searcher;
    for (moves) |text| {
        s.move_history[0] = try support.play_uci(f.pos, text);
        try s.hash_history.append(f.pos.hash);
    }
    s.moved_piece_history[0] = f.pos.mailbox[s.move_history[0].to];
}

test "search: a repetition that is offered is worth a draw, also where the moves that repeat are pruned" {
    for (1..9) |depth| {
        var f = try support.SearchFixture.init("1r4k1/5ppp/8/8/8/7P/4QPP1/6K1 w - - 0 1");
        defer f.deinit();
        try play_below_the_root(&f, &.{ "g1h1", "b8a8", "h1g1" });
        try expectEqual(@as(i32, 0), negamax_below_the_root(&f, .PV, depth, -5000, 5000));
    }
}

test "search: a draw by a repetition on offer does not show the line of a losing move" {
    var f = try support.SearchFixture.init("k7/8/8/8/8/8/4Q3/7K w - - 0 1");
    defer f.deinit();
    const s = f.searcher;
    try play_below_the_root(&f, &.{ "h1h2", "a8a7", "h2h1" });

    // The search leaves out the move that repeats, as if it had been pruned.
    s.exclude_move[1] = types.Move.new_from_to(.a7, .a8);
    try expectEqual(@as(i32, 0), negamax_below_the_root(&f, .PV, 4, -5000, 5000));
    try expectEqual(@as(usize, 0), s.pv_size[1]);
}

test "search: no move better than a repetition that is offered leaves an upper bound in the table" {
    var f = try support.SearchFixture.init("k7/8/8/8/8/8/4Q3/7K w - - 0 1");
    defer f.deinit();
    const s = f.searcher;
    try play_below_the_root(&f, &.{ "h1h2", "a8a7", "h2h1" });

    try expectEqual(@as(i32, 0), negamax_below_the_root(&f, .PV, 4, -5000, 5000));
    try expectEqual(tt.Bound.Upper, s.ttable.get(f.pos.hash).?.flag);
}

const SCORE_OF_THE_HASH_MOVE = 60;

fn nodes_with_a_singular_hash_move(ply: u32, depth: usize, iteration_depth: usize) !u64 {
    var f = try support.SearchFixture.init("2kr3r/ppp1qppp/2n1bn2/3p4/3P4/2N1PN2/PP3PPP/R2QKB1R w KQ - 0 10");
    defer f.deinit();
    const s = f.searcher;
    _ = f.run(1);
    var entry = s.ttable.get(f.pos.hash).?;
    entry.depth = @intCast(depth);
    entry.flag = .Lower;
    entry.score = SCORE_OF_THE_HASH_MOVE;
    s.ttable.set(f.pos.hash, entry);
    s.iteration_depth = iteration_depth;
    s.time_stop = false;
    s.ply = ply;
    const before = s.total_nodes();
    _ = s.negamax(f.pos, .White, .scaled, depth, SCORE_OF_THE_HASH_MOVE, SCORE_OF_THE_HASH_MOVE + 1, false, .NonPV, false);
    return s.total_nodes() - before;
}

test "search: whether a hash move is tested for being singular does not depend on the depth left at its ply" {
    const depth: usize = @intCast(parameters.SEDepth);
    const early = 4;
    const late: u32 = @intCast(2 * depth);
    const tested = try nodes_with_a_singular_hash_move(early, depth, 30);
    try expectEqual(tested, try nodes_with_a_singular_hash_move(late, depth, 30));

    const too_short_for_a_test = early / 2;
    try expect(tested != try nodes_with_a_singular_hash_move(early, depth, too_short_for_a_test));
}

const MATED_MOVES_COME_FIRST = 15000;

fn is_checkmated(pos: *position.Position) bool {
    const in_check = switch (pos.turn) {
        inline else => |turn| pos.in_check(turn),
    };
    return in_check and pos.legal_moves().len == 0;
}

fn allows_mate_in_one(pos: *position.Position, move: types.Move) bool {
    support.play(pos, move);
    defer support.undo(pos, move);
    for (pos.legal_moves().items()) |reply| {
        support.play(pos, reply);
        defer support.undo(pos, reply);
        if (is_checkmated(pos)) return true;
    }
    return false;
}

test "search: moves are not pruned while every move searched so far is mated" {
    var f = try support.SearchFixture.init("7r/kp1R4/p7/5P2/4Q2P/4K3/2P1N3/4q3 b - - 4 3");
    defer f.deinit();
    const s = f.searcher;

    var saves_itself = false;
    const moves = f.pos.legal_moves();
    const threatened = f.pos.threatened;
    for (moves.items()) |move| {
        if (!allows_mate_in_one(f.pos, move)) {
            saves_itself = true;
        } else if (!move.is_capture()) {
            search.quiet_history_entry(&s.move_histories.main[@backingInt(f.pos.turn)], threatened, move).* = MATED_MOVES_COME_FIRST;
        }
    }
    try expect(saves_itself);

    for (1..6) |depth| {
        var alpha: i32 = -1000;
        while (alpha <= -500) : (alpha += 10) {
            s.ttable.clear();
            try expect(negamax_below_the_root(&f, .NonPV, depth, alpha, alpha + 1) > -hce.MateScore + hce.MaxMate);
        }
    }
}

fn nodes_far_above_beta(was_pv: u1) !u64 {
    var f = try support.SearchFixture.init("rnb1kbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1");
    defer f.deinit();
    const s = f.searcher;
    _ = f.run(1);
    var entry = s.ttable.get(f.pos.hash).?;
    entry.flag = .Upper;
    entry.depth = 0;
    entry.was_pv = was_pv;
    s.ttable.set(f.pos.hash, entry);
    const before = s.total_nodes();
    try expect(negamax_below_the_root(&f, .NonPV, 3, 0, 1) >= 1);
    if (was_pv == 1) try expectEqual(was_pv, s.ttable.get(f.pos.hash).?.was_pv);
    return s.total_nodes() - before;
}

test "reverse futility: a node far above beta returns at once, unless the table knows it as a PV node" {
    try expectEqual(@as(u64, 1), try nodes_far_above_beta(0));
    try expect(try nodes_far_above_beta(1) > 1);
}

test "unanswered move: a quiet move gains in the main, the pawn and the continuation history, a capture in none" {
    var f = try support.SearchFixture.init(types.DEFAULT_FEN);
    defer f.deinit();
    const s = f.searcher;
    s.reset_heuristics(true);

    const move = try f.move("g1f3");
    s.ply = 2;
    s.move_history[0] = types.Move.new_from_to(.e7, .e5);
    s.moved_piece_history[0] = .BLACK_PAWN;
    s.move_history[1] = move;
    s.moved_piece_history[1] = .WHITE_KNIGHT;
    s.threatened_history[1] = 0;
    s.pawn_slot_history[1] = 7;
    const main = search.quiet_history_entry(&s.move_histories.main[0], 0, move);
    const continuation = &s.move_histories.continuation[types.Piece.BLACK_PAWN.pure_index()][@backingInt(types.Square.e5)][types.Piece.WHITE_KNIGHT.pure_index()][move.to];

    const by_pawns = &s.move_histories.by_pawns[7][types.Piece.WHITE_KNIGHT.pure_index()][move.to];

    for ([_]types.Move{ move, types.Move.new_from_to_flag(.g1, .f3, .CAPTURE) }) |credited| {
        s.move_history[1] = credited;
        s.credit_unanswered_move(.White, 100);
        try expectEqual(parameters.UnansweredMainPercent, main.*);
        try expectEqual(parameters.UnansweredPawnPercent, by_pawns.*);
        try expectEqual(@as(i16, 100), continuation.*);
    }
}

test "refutation by a quiet move: it gains in every quiet history, those tried before it lose less" {
    var f = try support.SearchFixture.init(types.DEFAULT_FEN);
    defer f.deinit();
    const s = f.searcher;
    const refutation = try f.move("g1f3");
    const tried = try f.move("b1a3");
    const knight = types.Piece.WHITE_KNIGHT.pure_index();

    for ([_]bool{ true, false }) |with_continuation| {
        s.reset_heuristics(true);
        s.ply = 1;
        s.move_history[0] = types.Move.new_from_to(.e7, .e5);
        s.moved_piece_history[0] = .BLACK_PAWN;
        s.credit_quiets(f.pos, .White, 0, &.{ tried, refutation }, refutation, 1000, with_continuation);
        const by_pawns = &s.pawn_history_of(f.pos)[knight];
        const continuation = &s.move_histories.continuation[types.Piece.BLACK_PAWN.pure_index()][@backingInt(types.Square.e5)][knight];
        for ([_]types.Move{ refutation, tried }, [_]i32{ 100, -parameters.QuietMalusPercent }) |move, percent| {
            try expectEqual(@divTrunc(10 * percent * parameters.MainHistoryPercent, 100), search.quiet_history_entry(&s.move_histories.main[0], 0, move).*);
            try expectEqual(@divTrunc(10 * percent * parameters.PawnHistoryPercent, 100), by_pawns[move.to]);
            try expectEqual(if (with_continuation) 10 * percent else 0, continuation[move.to]);
        }
    }
}

fn history_of_a_move_answered_by_a_draw(depth: usize, alpha: i32) !i16 {
    var f = try support.SearchFixture.init("1r4k1/5ppp/8/8/8/7P/4QPP1/6K1 w - - 0 1");
    defer f.deinit();
    const s = f.searcher;
    s.reset_heuristics(true);
    try play_below_the_root(&f, &.{ "g1h1", "b8a8", "h1g1" });
    s.eval_history[0] = -hce.MateScore;
    s.threatened_history[0] = 0;
    s.pawn_slot_history[0] = 0;

    _ = negamax_below_the_root(&f, .PV, depth, alpha, 5000);
    return search.quiet_history_entry(&s.move_histories.main[0], 0, s.move_history[0]).*;
}

test "unanswered move: a repetition above alpha is an answer, also where the move that repeats is pruned" {
    for (2..9) |depth| {
        try expectEqual(@as(i16, 0), try history_of_a_move_answered_by_a_draw(depth, -100));
        try expect(try history_of_a_move_answered_by_a_draw(depth, 100) > 0);
    }
}

test "singular extension: two or three plies only until the line has reached the depth of the iteration" {
    var f = try support.SearchFixture.init(types.DEFAULT_FEN);
    defer f.deinit();
    const s = f.searcher;
    s.iteration_depth = 12;

    const clearly = parameters.SEDoubleMargin + 1;
    const by_far = parameters.SETripleMargin + 1;
    const cases = [_]struct { ply: u32, shortfall: i32, is_capture: bool = false, extension: i32 }{
        .{ .ply = 11, .shortfall = 1, .extension = 1 },
        .{ .ply = 11, .shortfall = clearly - 1, .extension = 1 },
        .{ .ply = 11, .shortfall = clearly, .extension = 2 },
        .{ .ply = 11, .shortfall = by_far, .extension = 3 },
        .{ .ply = 11, .shortfall = by_far, .is_capture = true, .extension = 2 },
        .{ .ply = 12, .shortfall = clearly, .extension = 1 },
        .{ .ply = 12, .shortfall = by_far, .extension = 1 },
    };
    for (cases) |case| {
        s.ply = case.ply;
        try expectEqual(case.extension, s.singular_extension(case.shortfall, case.is_capture));
    }
}
