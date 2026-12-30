const std = @import("std");
const platform = @import("../platform.zig");
const types = @import("../chess/types.zig");
const position = @import("../chess/position.zig");
const search = @import("../engine/search.zig");
const correction_history = @import("../engine/correction_history.zig");
const numa = @import("../engine/numa.zig");
const tt = @import("../engine/tt.zig");
const support = @import("support.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn expect_same_evaluation(a: *position.Position, b: *position.Position) !void {
    const acc_a = a.evaluator.nnue_evaluator.accumulator(a);
    const acc_b = b.evaluator.nnue_evaluator.accumulator(b);
    try expect(std.mem.eql(i16, &acc_a.white, &acc_b.white));
    try expect(std.mem.eql(i16, &acc_a.black, &acc_b.black));
    try expectEqual(a.evaluator.nnue_evaluator.evaluate(a.turn, a), b.evaluator.nnue_evaluator.evaluate(b.turn, b));
}

fn expect_matches_fresh(pos: *position.Position) !void {
    var fen_buf: [position.FEN_CAPACITY]u8 = undefined;
    const fresh = try support.new_position();
    defer support.destroy_position(fresh);
    fresh.set_fen(pos.write_fen(&fen_buf));
    try expectEqual(fresh.hash, pos.hash);
    try expectEqual(fresh.pawn_hash, pos.pawn_hash);
    try expectEqual(fresh.nonpawn_hash, pos.nonpawn_hash);
    try expectEqual(fresh.castling_rights(), pos.castling_rights());
    try expect_same_evaluation(fresh, pos);
}

const RootCase = struct { fen: []const u8, moves: []const []const u8 };

const ROOT_CASES = [_]RootCase{
    .{ .fen = types.DEFAULT_FEN, .moves = &.{} },
    .{ .fen = types.DEFAULT_FEN, .moves = &.{ "e2e4", "e7e5", "e1e2", "e8e7", "e2d3", "e7d6" } },
    .{ .fen = "r3k2r/pppq1ppp/2npbn2/2b1p3/2B1P3/2NPBN2/PPPQ1PPP/R3K2R w KQkq - 4 8", .moves = &.{ "e1c1", "e8g8", "c1b1", "g8h8" } },
    .{ .fen = "8/5k2/3p4/1p1Pp2p/pP2Pp1P/P4P1K/8/8 b - - 99 50", .moves = &.{ "f7e8", "h3g2", "e8d8", "g2f1", "d8c7" } },
    .{ .fen = "4k3/8/8/8/8/8/4P3/R3K2R w KQ - 0 1", .moves = &.{ "e1g1", "e8d7", "g1h1", "d7c6", "h1g1", "c6b5" } },
    .{ .fen = types.DEFAULT_FEN, .moves = &.{"g1f3"} },
};

fn enter_root(s: *search.Searcher, pos: *position.Position, case: RootCase) !void {
    pos.set_fen(case.fen);
    s.hash_history.clear();
    try s.hash_history.append(pos.hash);
    for (case.moves) |move| {
        _ = try support.play_uci(pos, move);
        try s.hash_history.append(pos.hash);
    }
}

test "smp root: adopted root evaluates like a fresh set_fen" {
    support.init_tables();

    const main = try support.new_position();
    defer support.destroy_position(main);
    const helper = try support.new_position();
    defer support.destroy_position(helper);

    for (ROOT_CASES) |case| {
        main.set_fen(case.fen);
        for (case.moves) |move| _ = try support.play_uci(main, move);

        helper.copy_game_state(main);
        helper.rebuild_evaluation();

        try expectEqual(main.hash, helper.hash);
        try expectEqual(main.pawn_hash, helper.pawn_hash);
        try expectEqual(main.nonpawn_hash, helper.nonpawn_hash);
        try expectEqual(main.turn, helper.turn);
        try expectEqual(main.history[main.game_ply], helper.history[helper.game_ply]);
        try expect_same_evaluation(main, helper);
        try expect_matches_fresh(helper);

        const helper_moves = helper.legal_moves();
        for (helper_moves.items()) |move| {
            support.play(helper, move);
            try expect_matches_fresh(helper);
            support.undo(helper, move);
        }
        try expectEqual(main.hash, helper.hash);
        try expect_same_evaluation(main, helper);
    }
}

const PLIES_LEFT_FROM_AN_EARLIER_GAME = 40;

test "smp root: helper sees a repetition from before the root" {
    support.init_search();

    const pos = try support.new_position();
    defer support.destroy_position(pos);
    pos.set_fen(types.DEFAULT_FEN);

    var main = search.Searcher.new();
    defer main.deinit();
    var helper = search.Searcher.new();
    defer helper.deinit();
    for (0..PLIES_LEFT_FROM_AN_EARLIER_GAME) |_| try helper.hash_history.append(pos.hash);

    try main.hash_history.append(pos.hash);
    for ([_][]const u8{ "g1f3", "g8f6", "f3g1" }) |move| {
        _ = try support.play_uci(pos, move);
        try main.hash_history.append(pos.hash);
    }

    helper.adopt_root(&main, pos, main.corrections);
    helper.root_board.rebuild_evaluation();
    try expect(!helper.is_draw(helper.root_board, false));

    _ = try support.play_uci(pos, "f6g8");
    try main.hash_history.append(pos.hash);

    helper.adopt_root(&main, pos, main.corrections);
    helper.root_board.rebuild_evaluation();
    try expectEqual(main.hash_history.items.len, helper.hash_history.items.len);
    try expect(helper.is_draw(helper.root_board, false));
    try expect(!helper.is_draw(helper.root_board, true));
}

test "smp root: multi-threaded search returns legal moves and helpers end on the root" {
    if (comptime !platform.has_threads) return error.SkipZigTest;
    support.init_engine();
    const policy = numa.policy;
    defer numa.policy = policy;
    numa.policy = .none;

    search.set_helper_count(3);
    defer search.set_helper_count(0);
    try expectEqual(@as(usize, 3), search.helper_count());

    const pos = try support.new_position();
    defer support.destroy_position(pos);
    var s = search.Searcher.new();
    defer s.deinit();
    s.force_thinking = true;
    s.silent_output = true;

    var helper_nodes: u64 = 0;
    for (ROOT_CASES) |case| {
        tt.GlobalTT.clear();
        try enter_root(&s, pos, case);
        const root_hash = pos.hash;

        s.shared.stop = false;
        switch (pos.turn) {
            .White => _ = s.iterative_deepening(pos, .White, 9),
            .Black => _ = s.iterative_deepening(pos, .Black, 9),
        }

        try expectEqual(root_hash, pos.hash);
        var legal = false;
        const root_moves = pos.legal_moves();
        for (root_moves.items()) |move| {
            if (move.to_u16() == s.best_move.to_u16()) legal = true;
        }
        try expect(legal);

        for (0..search.helper_count()) |i| {
            const h = search.helper_pool.worker(i).searcher;
            helper_nodes += h.shared.nodes;
            try expectEqual(root_hash, h.root_board.hash);
            try expectEqual(s.hash_history.items.len, h.hash_history.items.len);
            try expectEqual(@as(u16, 0), h.root_board.evaluator.nnue_evaluator.depth);
            try expect_matches_fresh(h.root_board);
            try expectEqual(s.corrections.slots.ptr, h.corrections.slots.ptr);
        }
        try expectEqual(4 * correction_history.SLOTS_PER_THREAD, s.own_corrections.slots.len);
    }
    try expect(helper_nodes > 0);
}

test "smp root: every group of threads searches with the corrections of its first thread, however the threads and the main searcher change" {
    if (comptime !platform.has_threads) return error.SkipZigTest;
    support.init_engine();
    const policy = numa.policy;
    defer numa.policy = policy;
    numa.policy = .none;
    defer search.set_helper_count(0);

    const pos = try support.new_position();
    defer support.destroy_position(pos);
    // Both live to the end, so that their tables never have the same address.
    var main_searchers = [_]search.Searcher{ search.Searcher.new(), search.Searcher.new() };
    defer for (&main_searchers) |*s| s.deinit();

    const two_groups = correction_history.MAX_THREADS_PER_TABLE;
    const second_group = 17;
    for ([_]usize{ two_groups, 1, two_groups, 0 }) |helpers| {
        search.set_helper_count(helpers);
        for (&main_searchers) |*s| {
            s.force_thinking = true;
            s.silent_output = true;
            s.shared.stop = false;
            tt.GlobalTT.clear();
            try enter_root(s, pos, ROOT_CASES[0]);
            _ = s.iterative_deepening(pos, .White, 4);

            try expectEqual(s.own_corrections.slots.ptr, s.corrections.slots.ptr);
            try expect(s.corrections.slots.len >= search.helper_pool.main_corrections_users * correction_history.SLOTS_PER_THREAD);
            for (0..helpers) |i| {
                const owner = if (i + 1 < second_group) s else search.helper_pool.worker(second_group - 1).searcher;
                const h = search.helper_pool.worker(i).searcher;
                try expectEqual(owner.own_corrections.slots.ptr, h.corrections.slots.ptr);
                try expectEqual(owner.own_corrections.slots.len, h.corrections.slots.len);
            }
        }
    }
}

test "smp root: a new game clears the corrections that a helper owns" {
    if (comptime !platform.has_threads) return error.SkipZigTest;
    support.init_engine();
    const policy = numa.policy;
    defer numa.policy = policy;
    numa.policy = .none;

    search.set_helper_count(correction_history.MAX_THREADS_PER_TABLE);
    defer search.set_helper_count(0);

    const owner = search.helper_pool.worker(16).searcher;
    const last = &owner.own_corrections.slots[owner.own_corrections.slots.len - 1];
    last.pawn = .{ 5, -5 };
    search.reset_helper_heuristics();
    try expectEqual([2]i16{ 0, 0 }, last.pawn);
}

test "smp root: the node budget is compared with the nodes of every thread" {
    if (comptime !platform.has_threads) return error.SkipZigTest;
    platform.io = std.testing.io;
    support.init_search();

    search.set_helper_count(2);
    defer search.set_helper_count(0);

    var s = search.Searcher.new();
    defer s.deinit();
    s.force_thinking = true;

    const budget: u64 = 50_000;
    s.max_nodes = budget;
    const helper = search.helper_pool.worker(1).searcher;
    defer helper.shared.nodes = 0;

    helper.shared.nodes = budget - 1;
    try expect(!s.hard_limit_reached());
    helper.shared.nodes = budget;
    try expectEqual(budget, s.total_nodes());
    try expect(s.hard_limit_reached());
}

test "smp root: a node budget ends a search that the main thread alone would continue" {
    if (comptime !platform.has_threads) return error.SkipZigTest;
    support.init_engine();

    search.set_helper_count(3);
    defer search.set_helper_count(0);

    const pos = try support.new_position();
    defer support.destroy_position(pos);
    var s = search.Searcher.new();
    defer s.deinit();
    s.force_thinking = true;
    s.silent_output = true;

    const budget: u64 = 200_000;
    s.max_nodes = budget;
    s.soft_max_nodes = budget;
    for (ROOT_CASES[1..3]) |case| {
        tt.GlobalTT.clear();
        try enter_root(&s, pos, case);
        s.shared.stop = false;
        switch (pos.turn) {
            .White => _ = s.iterative_deepening(pos, .White, null),
            .Black => _ = s.iterative_deepening(pos, .Black, null),
        }

        var helper_nodes: u64 = 0;
        for (0..search.helper_count()) |i| helper_nodes += search.helper_pool.worker(i).searcher.shared.nodes;
        try expectEqual(s.shared.nodes + helper_nodes, s.total_nodes());
        try expect(s.total_nodes() >= budget);
        try expect(s.shared.nodes < budget);
    }
}
