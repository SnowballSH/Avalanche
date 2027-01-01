const std = @import("std");
const platform = @import("../platform.zig");

const types = @import("../chess/types.zig");
const position = @import("../chess/position.zig");
const cuckoo = @import("../chess/cuckoo.zig");
const KeyHistory = @import("../chess/key_history.zig").KeyHistory;
const hce = @import("hce.zig");
const tt = @import("tt.zig");
const movepick = @import("movepick.zig");
const see = @import("see.zig");
const syzygy = @import("syzygy.zig");
const wdl_model = @import("wdl.zig");
const nnue = @import("nnue.zig");

const parameters = @import("parameters.zig");
const strength_model = @import("strength.zig");
const thread_pool = @import("thread_pool.zig");

pub const LINE_ENDING = if (@import("builtin").os.tag == .windows) "\r\n" else "\n";

pub var QuietLMR: [64][64]i32 = undefined;

pub fn init_lmr() void {
    for (1..64) |depth| {
        for (1..64) |moves| {
            const a = parameters.LMRWeight * @log(@as(f32, @floatFromInt(depth))) * @log(@as(f32, @floatFromInt(moves))) + parameters.LMRBias;
            QuietLMR[depth][moves] = @as(i32, @intFromFloat(@floor(a)));
        }
    }
}

const IterationResult = struct {
    /// Iterations in a row that kept the best move.
    stability: usize,
    /// The part of the nodes that went into the best move, null while it says too little.
    best_move_share: ?f32,
    previous_score: i32,
    score: i32,
};

/// Factors on the time planned for the move.
const TimeFactors = struct { soft_limit: f32, reserve: f32 };

fn percent(value: i32) f32 {
    return @as(f32, @floatFromInt(value)) / 100.0;
}

fn time_factors(iteration: IterationResult) TimeFactors {
    var factor = @max(
        percent(parameters.TmStabilityMin),
        percent(parameters.TmStabilityBase) - percent(parameters.TmStabilityMultiplier) * @as(f32, @floatFromInt(iteration.stability)),
    );
    if (iteration.best_move_share) |share| {
        factor *= std.math.clamp(
            (percent(parameters.NodeTmBase) - share) * percent(parameters.NodeTmMultiplier),
            percent(parameters.NodeTmMin),
            percent(parameters.NodeTmMax),
        );
    }
    const falls = iteration.previous_score - iteration.score > parameters.TmScoreDropThreshold;
    return .{ .soft_limit = if (falls) factor * percent(parameters.TmScoreDropMultiplier) else factor, .reserve = factor };
}

test "time: only a score that falls by more than the threshold earns more time, and only at the soft limit" {
    const threshold = parameters.TmScoreDropThreshold;
    const steady = time_factors(.{ .stability = 3, .best_move_share = 0.5, .previous_score = 50, .score = 50 });
    try std.testing.expectEqual(steady.reserve, steady.soft_limit);

    const falling = time_factors(.{ .stability = 3, .best_move_share = 0.5, .previous_score = 50, .score = 50 - threshold - 1 });
    try std.testing.expect(falling.soft_limit > steady.soft_limit);
    try std.testing.expectEqual(steady.reserve, falling.reserve);

    for ([_][2]i32{ .{ 50, 50 - threshold }, .{ 50, 50 + threshold + 1 }, .{ -hce.MateScore, 0 } }) |scores| {
        const previous_score, const score = scores;
        try std.testing.expectEqual(steady, time_factors(.{ .stability = 3, .best_move_share = 0.5, .previous_score = previous_score, .score = score }));
    }
}

test "time: a best move that stays and takes most of the nodes gets less time" {
    const steady = time_factors(.{ .stability = 3, .best_move_share = 0.5, .previous_score = 0, .score = 0 });
    try std.testing.expect(time_factors(.{ .stability = 0, .best_move_share = 0.5, .previous_score = 0, .score = 0 }).reserve > steady.reserve);
    try std.testing.expect(time_factors(.{ .stability = 3, .best_move_share = 0.9, .previous_score = 0, .score = 0 }).reserve < steady.reserve);
}

inline fn reserve_next_iteration(
    elapsed_ms: u64,
    max_millis: u64,
    depth: usize,
    stability: usize,
    score_delta: i32,
    factor: f32,
    iteration_cost: u64,
    previous_iteration_cost: u64,
    iteration_nodes: u64,
    previous_iteration_nodes: u64,
) bool {
    if (stability < 1 or score_delta > 24 or previous_iteration_cost == 0 or previous_iteration_nodes == 0) return false;
    const remaining = @max(@as(u64, 1), max_millis -| elapsed_ms);
    const time_growth = std.math.clamp(
        @as(f32, @floatFromInt(iteration_cost)) / @as(f32, @floatFromInt(previous_iteration_cost)),
        0.25,
        8.0,
    );
    const node_growth = std.math.clamp(
        @as(f32, @floatFromInt(iteration_nodes)) / @as(f32, @floatFromInt(previous_iteration_nodes)),
        0.25,
        8.0,
    );
    const efficiency_growth = std.math.clamp(time_growth / node_growth, 0.25, 4.0);
    const scale = @max(@as(f32, 1.0), @as(f32, @floatFromInt(iteration_cost)) * @sqrt(time_growth));
    const slack = std.math.clamp(@log(@as(f32, @floatFromInt(remaining)) / scale), -4.0, 4.0);
    const time_term = std.math.clamp(@log(time_growth), -2.0, 2.0);
    const node_term = std.math.clamp(@log(node_growth), -2.0, 2.0);
    const efficiency_term = std.math.clamp(@log(efficiency_growth), -1.4, 1.4);
    const depth_term = std.math.clamp((@as(f32, @floatFromInt(depth)) - 16.0) / 12.0, -1.0, 1.0);
    const stability_term = @as(f32, @floatFromInt(@min(stability, 8))) / 8.0;
    const score_term = @as(f32, @floatFromInt(@min(score_delta, 128))) / 128.0;
    const factor_term = std.math.clamp(factor, 0.5, 2.5) / 2.5;
    const completion_logit =
        0.831925 +
        1.278403 * slack +
        0.553568 * time_term +
        0.557034 * node_term -
        0.002354 * efficiency_term -
        0.398757 * depth_term -
        0.122777 * stability_term -
        0.073597 * score_term -
        1.064737 * factor_term;
    return completion_logit <= 0.0;
}

pub const MAX_PLY = 200;
const MAX_SEARCH_DEPTH: usize = MAX_PLY - 2;
pub const MAX_MOVES = types.MoveList.CAPACITY;
pub const MAX_MULTI_PV = MAX_MOVES;
pub const SEARCH_STACK_SIZE: usize = 64 * 1024 * 1024;

pub const RootLine = struct {
    score: i32 = -hce.MateScore,
    depth: usize = 0,
    seldepth: u32 = 0,
    pv: [MAX_PLY]types.Move = undefined,
    pv_len: usize = 0,

    fn better_than(_: void, a: RootLine, b: RootLine) bool {
        return a.score > b.score;
    }
};

pub const LIVE_INFO_DELAY_MS: u64 = 3000;

pub const ScoreBound = enum { exact, lower, upper };

const InfoStats = struct {
    nodes: u64,
    nps: u64,
    hashfull: u64,
    tbhits: u64,
    time_ms: u64,
};

inline fn mate_distance(score: i32) i32 {
    return @divTrunc(hce.MateScore - @as(i32, @intCast(@abs(score))) + 1, 2);
}

pub const TB_UCI_SCORE: i32 = 50000;
pub const TB_WIN_SCORE: i32 = hce.MateScore - hce.MaxMate - MAX_PLY;
const TB_SCORE_FLOOR: i32 = TB_WIN_SCORE - 2 * MAX_PLY;
const SCORE_PLY_ADJ: i32 = TB_WIN_SCORE - MAX_PLY;
const STORED_DRAW_SCORE: i32 = 0;

fn is_tablebase_or_mate(score: i32) bool {
    return @abs(score) >= TB_SCORE_FLOOR;
}

pub fn uci_centipawns(score: i32) i32 {
    if (!is_tablebase_or_mate(score)) return wdl_model.normalized(score);
    const plies_to_win = TB_WIN_SCORE - @as(i32, @intCast(@abs(score)));
    return if (score > 0) TB_UCI_SCORE - plies_to_win else plies_to_win - TB_UCI_SCORE;
}

fn shown_score(pos: *const position.Position, score: i32) i32 {
    if (wdl_model.SCORE_UNITS == .search or is_tablebase_or_mate(score)) return score;
    return std.math.clamp(hce.in_win_rate_model_units(pos, score), 1 - TB_SCORE_FLOOR, TB_SCORE_FLOOR - 1);
}

fn print_line(w: *std.Io.Writer, pos: *const position.Position, line: *const RootLine, multipv: usize, bound: ScoreBound, stats: InfoStats) void {
    const score = shown_score(pos, line.score);
    w.print("info depth {} seldepth {} multipv {} score ", .{ line.depth, line.seldepth, multipv }) catch {};
    if (hce.is_near_mate(score)) {
        w.print("mate {}", .{mate_distance(score) * @as(i32, if (score > 0) 1 else -1)}) catch {};
    } else {
        w.print("cp {}", .{uci_centipawns(score)}) catch {};
    }
    if (wdl_model.show_wdl) {
        const p = if (is_tablebase_or_mate(score))
            wdl_model.decisive(score)
        else
            wdl_model.predict(score, pos.absolute_ply());
        w.print(" wdl {} {} {}", .{ p.win, p.draw, p.loss }) catch {};
    }
    switch (bound) {
        .exact => {},
        .lower => w.writeAll(" lowerbound") catch {},
        .upper => w.writeAll(" upperbound") catch {},
    }
    w.print(" nodes {} nps {} hashfull {} tbhits {} time {} pv", .{ stats.nodes, stats.nps, stats.hashfull, stats.tbhits, stats.time_ms }) catch {};
    for (line.pv[0..line.pv_len]) |move| {
        w.writeByte(' ') catch {};
        move.uci_print(w, pos.chess960_notation());
    }
    w.writeAll(LINE_ENDING) catch {};
    w.flush() catch {};
}

pub const CORRHIST_SIZE: usize = 16384;
pub const CORRHIST_GRAIN: i32 = 256;
pub const CORRHIST_LIMIT: i32 = 32 * CORRHIST_GRAIN;
const CORRHIST_MAX_BONUS: i32 = CORRHIST_LIMIT / 4;
const CORRHIST_WEIGHT_SCALE: i32 = 8;
const PAWN_CORRHIST_WEIGHT: i32 = 8;
const NONPAWN_CORRHIST_WEIGHT: i32 = 6;

pub fn weighted_correction(pawn: i32, nonpawn_white: i32, nonpawn_black: i32) i32 {
    return @divTrunc(PAWN_CORRHIST_WEIGHT * pawn + NONPAWN_CORRHIST_WEIGHT * (nonpawn_white + nonpawn_black), CORRHIST_GRAIN * CORRHIST_WEIGHT_SCALE);
}

pub fn update_correction(entry: *i16, best_score: i32, static_eval: i32, depth: usize) void {
    const diff = std.math.clamp(best_score - static_eval, -CORRHIST_LIMIT, CORRHIST_LIMIT);
    const bonus = std.math.clamp(diff * @as(i32, @intCast(depth)), -CORRHIST_MAX_BONUS, CORRHIST_MAX_BONUS);
    const value: i32 = entry.*;
    entry.* = @intCast(value + bonus - @divTrunc(value * @as(i32, @intCast(@abs(bonus))), CORRHIST_LIMIT));
}

const FARTHEST_WINDOW_EDGE: i32 = 5000;

/// An edge of the aspiration window beyond every evaluation, or one that a decided score has passed, is opened at once.
fn widened_edge(edge: i32, score: i32, open: i32) i32 {
    return if (is_tablebase_or_mate(score) or @abs(edge) > FARTHEST_WINDOW_EDGE) open else edge;
}

/// What a node returns that the static evaluation alone puts above beta: halfway, for the evaluation was not searched.
/// See docs/SEARCH.md, "Score of a static fail high".
pub inline fn static_fail_high(beta: i32, eval: i32) i32 {
    if (is_tablebase_or_mate(beta) or is_tablebase_or_mate(eval)) return beta;
    return @divTrunc(beta + eval, 2);
}

/// Whether a table score with this bound says more about a position than its static evaluation does.
pub inline fn bounds_eval(flag: tt.Bound, table_score: i32, eval: i32) bool {
    if (@abs(table_score) >= SCORE_PLY_ADJ) return false;
    return switch (flag) {
        .Exact => true,
        .Lower => table_score > eval,
        .Upper => table_score < eval,
        else => false,
    };
}

pub inline fn is_prunable_quiet(move: types.Move, killers: [2]types.Move) bool {
    return !move.is_capture() and !move.is_promotion() and
        move.to_u16() != killers[0].to_u16() and move.to_u16() != killers[1].to_u16();
}

pub inline fn attacks_king(check_squares: *const position.Position.CheckSquares, piece: types.Piece, move: types.Move) bool {
    return (check_squares[piece.piece_type().index()] >> move.to) & 1 != 0;
}

/// Which moves a node leaves out once its pruning has given up on late quiet moves.
pub const LateQuiets = struct {
    killers: [2]types.Move,
    check_squares: *const position.Position.CheckSquares,
    mailbox: *const [types.N_SQUARES]types.Piece,

    pub inline fn skips(self: LateQuiets, move: types.Move) bool {
        return is_prunable_quiet(move, self.killers) and !attacks_king(self.check_squares, self.mailbox[move.from], move);
    }

    pub fn skips_all(self: LateQuiets, moves: []const types.Move) bool {
        for (moves) |move| {
            if (!self.skips(move)) return false;
        }
        return true;
    }
};

pub fn only_captures(moves: []const types.Move) bool {
    for (moves) |move| {
        if (!move.is_capture()) return false;
    }
    return true;
}

comptime {
    if (hce.MaxMate < 2 * @as(i32, MAX_PLY)) {
        @compileError("hce.MaxMate must be >= 2 * MAX_PLY: TT mate-score normalization adds ply on store and subtracts ply on probe, so a round-tripped mate loses up to two plies of magnitude and the mate band must cover twice the maximum ply");
    }
    if (MAX_PLY + 2 > nnue.STACK_CAP) {
        @compileError("nnue.STACK_CAP must exceed MAX_PLY: a search that rebased the accumulator stack would pop into the wrong frame");
    }
    if (position.MAX_HISTORY_PLY + 1 + MAX_PLY > position.HISTORY_CAPACITY) {
        @compileError("position.HISTORY_CAPACITY must cover the starting position, position.MAX_HISTORY_PLY game moves and MAX_PLY search plies: Position.history has one entry per position and Searcher.hash_history at most one key per entry, and position.zig cannot import search.zig to enforce this locally");
    }
}

pub const NodeType = enum {
    Root,
    PV,
    NonPV,
};

pub const MAX_THREADS = 512;
const STOP_CHECK_INTERVAL = 16;
pub const LIMIT_CHECK_INTERVAL = 1024;

comptime {
    if (LIMIT_CHECK_INTERVAL % STOP_CHECK_INTERVAL != 0) {
        @compileError("limits are only checked on nodes that also check the stop flag");
    }
}

pub const MAX_SEARCH_THREADS: usize = if (platform.has_threads) MAX_THREADS else 1;
pub var active_helpers: usize = 0;
pub var threads_configured: bool = false;

pub const DEFAULT_MOVE_OVERHEAD: u64 = 25;
pub const MAX_MOVE_OVERHEAD: u64 = 5000;
pub var move_overhead: u64 = DEFAULT_MOVE_OVERHEAD;

pub var contempt: i32 = 0;
pub const MAX_CONTEMPT: i32 = 100;

pub var helper_pool: thread_pool.ThreadPool = .{};

pub fn helpers_are_live() bool {
    return !helper_pool.all_idle();
}

inline fn helper(index: usize) *Searcher {
    return helper_pool.worker(index).searcher;
}

pub fn set_helper_count(n: usize) void {
    std.debug.assert(!helpers_are_live());
    helper_pool.resize(n);
    active_helpers = helper_pool.count();
}

pub fn helper_count() usize {
    return helper_pool.count();
}

pub fn thread_count() usize {
    return active_helpers + 1;
}

pub fn reset_helper_heuristics() void {
    helper_pool.reset_heuristics();
}

pub fn shutdown_helpers() void {
    helper_pool.deinit();
}

pub const PieceToHistory = [types.N_PIECE_KINDS][types.N_SQUARES]i16;
pub const ContinuationHistory = [types.N_PIECE_KINDS][types.N_SQUARES]PieceToHistory;
const PAWN_HISTORY_SIZE = 512;

/// The histories that order quiet moves, in one block because they are read at random at every node.
pub const MoveHistories = struct {
    main: [types.N_COLORS]QuietHistory,
    by_pawns: [PAWN_HISTORY_SIZE]PieceToHistory,
    continuation: ContinuationHistory,

    comptime {
        if (@sizeOf(MoveHistories) > HUGE_PAGE) @compileError("the move histories no longer fit one huge page");
    }
};
const HUGE_PAGE = 2 << 20;
pub const CONTINUATION_PLIES_AGO = [_]usize{ 0, 1, 3 };

pub const CrossThreadState = struct {
    stop: bool = false,
    pondering: bool = false,
    is_searching: bool = false,
    nodes: u64 = 0,
    tbhits: u64 = 0,
};

comptime {
    if (@sizeOf(CrossThreadState) > std.atomic.cache_line) {
        @compileError("CrossThreadState must fit one cache line");
    }
    if (@offsetOf(Searcher, "shared") != 0) {
        @compileError("Searcher.shared must be the searcher's first cache line");
    }
}

fn table_entries(comptime Entry: type, table: anytype) []Entry {
    return @alignCast(std.mem.bytesAsSlice(Entry, std.mem.asBytes(table)));
}

fn zero_or_halve(comptime Entry: type, table: anytype, comptime zero: bool) void {
    const entries = table_entries(Entry, table);
    if (zero) {
        @memset(entries, 0);
    } else {
        for (entries) |*entry| entry.* = @divTrunc(entry.*, 2);
    }
}

/// Indexed by whether the opponent attacks the origin square, the origin, whether it attacks the target square, and the target.
pub const QuietHistory = [2][64][2][64]i16;

pub inline fn quiet_history_entry(history: anytype, threatened: types.Bitboard, move: types.Move) @TypeOf(&history[0][0][0][0]) {
    const from_threatened: u1 = @truncate(threatened >> @as(u6, @intCast(move.from)));
    const to_threatened: u1 = @truncate(threatened >> @as(u6, @intCast(move.to)));
    return &history[from_threatened][move.from][to_threatened][move.to];
}

inline fn percent_of(value: i32, percentage: i32) i32 {
    return @divTrunc(value * percentage, 100);
}

/// Moves an entry towards `HistoryGravityMax` or its negative. It stays between them as long as no bonus exceeds that limit.
inline fn add_with_gravity(entry: *i16, bonus: i32) void {
    entry.* += @intCast(bonus - @divTrunc(@as(i32, entry.*) * @as(i32, @intCast(@abs(bonus))), parameters.HistoryGravityMax));
}

comptime {
    const greatest_percent = @max(
        100,
        parameters.limits_of("MainHistoryPercent").greatest,
        parameters.limits_of("PawnHistoryPercent").greatest,
        parameters.limits_of("UnansweredMainPercent").greatest,
        parameters.limits_of("UnansweredPawnPercent").greatest,
    );
    const greatest_quiet_bonus = percent_of(percent_of(parameters.limits_of("QuietBonusMax").greatest, @max(100, parameters.limits_of("QuietMalusPercent").greatest)), greatest_percent);
    const greatest_bonus = @max(greatest_quiet_bonus, parameters.limits_of("CaptureBonusMax").greatest, parameters.limits_of("EvalSwingMax").greatest);
    if (greatest_bonus > parameters.limits_of("HistoryGravityMax").least) @compileError("a history bonus can exceed the limit of the histories, which would make them oscillate");
}

pub const Searcher = struct {
    shared: CrossThreadState align(std.atomic.cache_line) = .{},

    min_depth: usize = 1,
    max_millis: u64 = 0,
    ideal_time: u64 = 0,
    force_thinking: bool = false,
    timer: types.Timer = undefined,

    soft_max_nodes: ?u64 = null,
    max_nodes: ?u64 = null,

    time_stop: bool = false,

    ply: u32 = 0,
    seldepth: u32 = 0,

    exclude_move: [MAX_PLY]types.Move = undefined,
    nmp_min_ply: u32 = 0,

    hash_history: KeyHistory = undefined,
    eval_history: [MAX_PLY]i32 = undefined,
    /// `Position.threatened` at the node of each ply.
    threatened_history: [MAX_PLY]types.Bitboard = undefined,
    /// The slot of the pawn history of each node on the way to this one.
    pawn_slot_history: [MAX_PLY]u16 = undefined,
    /// Plies by which the search of the node at each ply was reduced, 0 if it is a full search.
    reduction_history: [MAX_PLY + 1]i32 = @splat(0),
    /// Beta cutoffs at each ply since the node two plies above began its moves.
    cutoff_count: [MAX_PLY + 3]u8 = @splat(0),
    raw_eval_history: [MAX_PLY]i32 = undefined,
    move_history: [MAX_PLY]types.Move = undefined,
    moved_piece_history: [MAX_PLY]types.Piece = undefined,

    best_move: types.Move = undefined,
    pv: [MAX_PLY + 1][MAX_PLY]types.Move = undefined,
    pv_size: [MAX_PLY + 1]usize = undefined,

    killer: [MAX_PLY + 1][2]types.Move = undefined,

    counter_moves: [2][64][64]types.Move = undefined,
    move_histories: *align(platform.large_memory.ALIGNMENT) MoveHistories,
    capture_history: [12][64][6]i16 = undefined,
    pawn_correction: [2][CORRHIST_SIZE]i16 = undefined,
    nonpawn_correction: [2][2][CORRHIST_SIZE]i16 = undefined,

    root_board: *position.Position,
    ttable: *tt.TranspositionTable = &tt.GlobalTT,
    thread_id: usize = 0,
    silent_output: bool = false,
    age_pending: bool = false,
    root_evaluation_pending: bool = false,
    has_searched: bool = false,

    node_spent_table: [64][64]u64 = undefined,

    syzygy_root_active: bool = false,
    syzygy_root: syzygy.RootResult = undefined,

    multi_pv: usize = 1,
    strength: strength_model.Strength = .{},
    infinite: bool = false,
    mate_in: ?i32 = null,
    search_moves: [MAX_MOVES]types.Move = undefined,
    search_move_count: usize = 0,

    root_moves: [MAX_MOVES]types.Move = undefined,
    root_move_count: usize = 0,
    root_restricted: bool = false,
    root_excluded: [MAX_MULTI_PV]types.Move = undefined,
    root_excluded_count: usize = 0,
    lines: [MAX_MULTI_PV]RootLine = undefined,
    line_count: usize = 0,
    root_improvement: RootLine = .{},
    root_improved: bool = false,
    /// What the best move of the last iteration scored in this one, null until it has been searched.
    previous_best_score: ?i32 = null,
    exact_scores_only: bool = false,
    ponder_move: types.Move = types.Move.empty(),
    info_out: ?*std.Io.Writer = null,
    /// Of the main thread the same for all windows of an iteration, of a helper that of its job.
    iteration_depth: usize = 0,
    rng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0),
    rng_seeded: bool = false,

    pub fn init(self: *Searcher) void {
        const board = platform.allocator.create(position.Position) catch platform.fatal("out of memory: root position of a searcher", .{});
        board.init();
        self.* = .{
            .move_histories = platform.large_memory.create(MoveHistories, "search") catch platform.fatal("out of memory: move histories", .{}),
            .root_board = board,
        };
        self.hash_history = KeyHistory.init(platform.allocator, position.HISTORY_CAPACITY) catch platform.fatal("out of memory: key history of a searcher", .{});
        self.reset_heuristics(true);
    }

    pub fn new() Searcher {
        var s: Searcher = undefined;
        s.init();
        return s;
    }

    pub fn deinit(self: *Searcher) void {
        self.hash_history.deinit(platform.allocator);
        platform.large_memory.destroy(MoveHistories, self.move_histories);
        self.root_board.deinit();
        platform.allocator.destroy(self.root_board);
    }

    inline fn pack_static_eval(value: i32) i16 {
        return @as(i16, @intCast(@min(@as(i32, 32767), @max(@as(i32, tt.EVAL_NONE) + 1, value))));
    }

    inline fn pawn_correction_entry(self: *Searcher, pos: *const position.Position, comptime color: types.Color) *i16 {
        return &self.pawn_correction[@backingInt(color)][@as(usize, @intCast(pos.pawn_hash % CORRHIST_SIZE))];
    }

    inline fn nonpawn_correction_entry(self: *Searcher, pos: *const position.Position, comptime color: types.Color, comptime key_color: types.Color) *i16 {
        return &self.nonpawn_correction[@backingInt(color)][@backingInt(key_color)][@as(usize, @intCast(pos.nonpawn_hash[@backingInt(key_color)] % CORRHIST_SIZE))];
    }

    inline fn prefetch_child(self: *const Searcher, pos: *const position.Position, move: types.Move) void {
        const key = pos.prefetch_key_after(move);
        self.ttable.prefetch(key);
        pos.evaluator.nnue_evaluator.prefetch_evaluation(key);
    }

    inline fn prefetch_corrections(self: *Searcher, pos: *const position.Position, comptime color: types.Color) void {
        @prefetch(self.pawn_correction_entry(pos, color), .{});
        @prefetch(self.nonpawn_correction_entry(pos, color, .White), .{});
        @prefetch(self.nonpawn_correction_entry(pos, color, .Black), .{});
    }

    inline fn corrected_eval(self: *Searcher, pos: *const position.Position, comptime color: types.Color, raw_eval: i32) i32 {
        const correction = weighted_correction(
            self.pawn_correction_entry(pos, color).*,
            self.nonpawn_correction_entry(pos, color, .White).*,
            self.nonpawn_correction_entry(pos, color, .Black).*,
        );
        return std.math.clamp(raw_eval + correction, -SCORE_PLY_ADJ + 1, SCORE_PLY_ADJ - 1);
    }

    inline fn continuation_history(self: *const Searcher, ply: u32, piece: types.Piece, move: types.Move, comptime plies_ago: u32) i32 {
        if (ply < plies_ago + 1) return 0;
        const prev = self.move_history[ply - plies_ago - 1];
        if (prev.to_u16() == 0) return 0;
        return self.move_histories.continuation[self.moved_piece_history[ply - plies_ago - 1].pure_index()][prev.to][piece.pure_index()][move.to];
    }

    inline fn pawn_slot(pos: *const position.Position) u16 {
        return @intCast(pos.pawn_hash % PAWN_HISTORY_SIZE);
    }

    pub inline fn pawn_history_of(self: *Searcher, pos: *const position.Position) *PieceToHistory {
        return &self.move_histories.by_pawns[pawn_slot(pos)];
    }

    inline fn quiet_history(self: *Searcher, color: types.Color, threatened: types.Bitboard, move: types.Move) *i16 {
        return quiet_history_entry(&self.move_histories.main[@backingInt(color)], threatened, move);
    }

    /// The opponent's quiet move is judged by what it did to the static evaluation, whatever the search of this node finds.
    pub fn credit_eval_swing(self: *Searcher, mover: types.Color, static_eval: i32) void {
        const move_ply = self.ply - 1;
        const move = self.move_history[move_ply];
        const eval_before = self.eval_history[move_ply];
        const was_in_check = eval_before <= -hce.MateScore + MAX_PLY;
        if (move.to_u16() == 0 or move.is_capture() or move.is_promotion() or was_in_check) return;

        const mover_loss = static_eval + eval_before;
        const bonus = std.math.clamp(parameters.EvalSwingOffset - parameters.EvalSwingMultiplier * mover_loss, -parameters.EvalSwingMax, parameters.EvalSwingMax);
        add_with_gravity(self.quiet_history(mover, self.threatened_history[move_ply], move), bonus);
    }

    fn capture_bonus(lesson_depth: i32) i32 {
        return std.math.clamp(lesson_depth * parameters.CaptureBonusMultiplier - parameters.CaptureBonusOffset, 0, parameters.CaptureBonusMax);
    }

    fn quiet_bonus(lesson_depth: i32) i32 {
        return std.math.clamp(lesson_depth * parameters.QuietBonusMultiplier - parameters.QuietBonusOffset, 0, parameters.QuietBonusMax);
    }

    /// A quiet move refuted this node: it gains in every quiet history, and those tried before it lose.
    pub fn credit_quiets(self: *Searcher, pos: *const position.Position, color: types.Color, threatened: types.Bitboard, tried: []const types.Move, best_move: types.Move, bonus: i32, with_continuation: bool) void {
        const pawn_history = self.pawn_history_of(pos);
        const malus = percent_of(-bonus, parameters.QuietMalusPercent);
        for (tried) |move| {
            const credit = if (move.to_u16() == best_move.to_u16()) bonus else malus;
            const piece = pos.mailbox[move.from].pure_index();
            add_with_gravity(self.quiet_history(color, threatened, move), percent_of(credit, parameters.MainHistoryPercent));
            add_with_gravity(&pawn_history[piece][move.to], percent_of(credit, parameters.PawnHistoryPercent));
            if (with_continuation) self.credit_continuations(self.ply, piece, move, credit);
        }
    }

    /// The opponent's quiet move has no answer that reaches alpha. The bonus is what this node's own best move would have had.
    pub fn credit_unanswered_move(self: *Searcher, mover: types.Color, bonus: i32) void {
        const move_ply = self.ply - 1;
        const move = self.move_history[move_ply];
        if (move.to_u16() == 0 or move.is_capture() or move.is_promotion()) return;

        const piece = self.moved_piece_history[move_ply].pure_index();
        add_with_gravity(self.quiet_history(mover, self.threatened_history[move_ply], move), percent_of(bonus, parameters.UnansweredMainPercent));
        add_with_gravity(&self.move_histories.by_pawns[self.pawn_slot_history[move_ply]][piece][move.to], percent_of(bonus, parameters.UnansweredPawnPercent));
        self.credit_continuations(move_ply, piece, move, bonus);
    }

    /// Credits a quiet move made or tried at `ply` in the continuation histories of the moves before it.
    fn credit_continuations(self: *Searcher, ply: u32, piece: usize, move: types.Move, bonus: i32) void {
        for (CONTINUATION_PLIES_AGO) |plies_ago| {
            if (ply < plies_ago + 1) break;
            const earlier_ply = ply - plies_ago - 1;
            const earlier = self.move_history[earlier_ply];
            if (earlier.to_u16() == 0) continue;
            add_with_gravity(&self.move_histories.continuation[self.moved_piece_history[earlier_ply].pure_index()][earlier.to][piece][move.to], bonus);
        }
    }

    /// By how many plies a move is extended whose alternatives all stay below the singular window by `shortfall`. More than
    /// one ply makes the line longer than planned, so a line that has reached the depth of the iteration gets one at most.
    pub fn singular_extension(self: *const Searcher, shortfall: i32, is_capture: bool) i32 {
        if (self.ply >= self.iteration_depth or shortfall <= parameters.SEDoubleMargin) return 1;
        return if (!is_capture and shortfall > parameters.SETripleMargin) 3 else 2;
    }

    /// A late move was searched at reduced depth on the assumption that it is bad for its side. The static evaluation
    /// after it, compared with the one before, says whether that was right.
    pub fn depth_in_hindsight(self: *Searcher, depth: usize, static_eval: i32, in_check: bool) usize {
        const reduction = self.reduction_history[self.ply];
        // The searches a node starts at its own ply are not the reduced one.
        self.reduction_history[self.ply] = 0;
        if (in_check or reduction < 2) return depth;
        const mover_loss = static_eval + self.eval_history[self.ply - 1];
        if (reduction >= 3 and mover_loss <= 0) return depth + 1;
        if (depth >= 2 and mover_loss > parameters.HindsightMargin) return depth - 1;
        return depth;
    }

    pub inline fn capture_history_entry(self: *Searcher, pos: *const position.Position, move: types.Move) *i16 {
        const victim = pos.mailbox[move.to];
        const victim_type = if (victim == types.Piece.NO_PIECE) types.PieceType.Pawn else victim.piece_type();
        return &self.capture_history[pos.mailbox[move.from].pure_index()][move.to][victim_type.index()];
    }

    inline fn qsearch_store(self: *Searcher, pos: *position.Position, score: i32, static_eval_val: i32, move: types.Move, flag: tt.Bound) void {
        if (self.tt_store_is_ambiguous(score, flag)) return;

        var stored = score;
        if (stored > SCORE_PLY_ADJ and stored <= hce.MateScore) {
            stored += @as(i32, @intCast(self.ply));
        } else if (stored < -SCORE_PLY_ADJ and stored >= -hce.MateScore) {
            stored -= @as(i32, @intCast(self.ply));
        }
        self.ttable.set(pos.hash, tt.Item{
            .score = stored,
            .static_eval = pack_static_eval(static_eval_val),
            .bestmove = move,
            .flag = flag,
            .depth = 0,
            .was_pv = 0,
            .key = @as(u32, @truncate(pos.hash)),
            .age = self.ttable.age,
        });
    }

    pub fn reset_heuristics(self: *Searcher, comptime total_reset: bool) void {
        self.nmp_min_ply = 0;

        const no_move = types.Move.empty();
        @memset(table_entries(types.Move, &self.killer), no_move);
        @memset(table_entries(types.Move, &self.counter_moves), no_move);
        @memset(table_entries(types.Move, &self.pv), no_move);
        @memset(&self.pv_size, 0);
        @memset(&self.exclude_move, no_move);
        @memset(&self.move_history, no_move);
        @memset(&self.moved_piece_history, types.Piece.NO_PIECE);
        @memset(&self.eval_history, 0);
        @memset(&self.raw_eval_history, 0);
        @memset(&self.reduction_history, 0);
        @memset(&self.cutoff_count, 0);

        zero_or_halve(i16, &self.move_histories.main, total_reset);
        zero_or_halve(i16, &self.move_histories.by_pawns, total_reset);
        zero_or_halve(i16, &self.move_histories.continuation, total_reset);
        zero_or_halve(i16, &self.capture_history, total_reset);
        if (total_reset) {
            @memset(table_entries(i16, &self.pawn_correction), 0);
            @memset(table_entries(i16, &self.nonpawn_correction), 0);
        }
    }

    pub fn new_game(self: *Searcher) void {
        self.age_pending = false;
        self.has_searched = false;
        self.reset_heuristics(true);
    }

    inline fn stop_requested(self: *Searcher) bool {
        if (@atomicLoad(bool, &self.shared.stop, .monotonic)) return true;
        if (platform.host_stop_requested()) {
            @atomicStore(bool, &self.shared.stop, true, .monotonic);
            return true;
        }
        return false;
    }

    inline fn must_unwind(self: *Searcher) bool {
        if (self.max_nodes) |limit| {
            if (self.shared.nodes >= limit) return true;
        }
        if (self.shared.nodes % STOP_CHECK_INTERVAL != 0) return false;
        if (self.shared.nodes % LIMIT_CHECK_INTERVAL != 0) return @atomicLoad(bool, &self.shared.stop, .monotonic);
        return self.stop_requested() or self.hard_limit_reached();
    }

    inline fn record_node(self: *Searcher) void {
        platform.atomic_store(u64, &self.shared.nodes, self.shared.nodes + 1, .monotonic);
    }

    pub inline fn total_nodes(self: *const Searcher) u64 {
        var total = self.shared.nodes;
        if (self.thread_id == 0) {
            for (0..active_helpers) |i| total += platform.atomic_load(u64, &helper(i).shared.nodes, .monotonic);
        }
        return total;
    }

    pub inline fn hard_limit_reached(self: *Searcher) bool {
        if (self.thread_id != 0) return false;
        if (self.max_nodes) |limit| {
            if (self.total_nodes() >= limit) return true;
        }
        return self.uses_clock() and self.max_millis > 0 and self.timer.read() / std.time.ns_per_ms >= self.max_millis;
    }

    inline fn soft_limit_reached(self: *Searcher, factor: f32) bool {
        if (self.thread_id != 0) return false;
        if (self.iteration_depth <= self.min_depth) return false;
        if (self.soft_max_nodes) |limit| {
            if (self.total_nodes() >= limit) return true;
        }
        return self.uses_clock() and self.timer.read() / std.time.ns_per_ms >= @min(self.max_millis, @as(u64, @intFromFloat(@floor(@as(f32, @floatFromInt(self.ideal_time)) * factor))));
    }

    inline fn contempt_score(self: *Searcher) i32 {
        return if (self.ply % 2 == 0) -contempt else contempt;
    }

    inline fn tt_score(self: *Searcher, eval: i32, flag: tt.Bound) i32 {
        if (contempt != 0 and flag == tt.Bound.Exact and eval == STORED_DRAW_SCORE) {
            return self.contempt_score();
        }
        return eval;
    }

    /// The score of a table entry as seen from the current ply.
    inline fn table_score(self: *Searcher, entry: tt.Item) i32 {
        const ply: i32 = @intCast(self.ply);
        const score = if (entry.score > SCORE_PLY_ADJ and entry.score <= hce.MateScore)
            entry.score - ply
        else if (entry.score < -SCORE_PLY_ADJ and entry.score >= -hce.MateScore)
            entry.score + ply
        else
            entry.score;
        return self.tt_score(score, entry.flag);
    }

    inline fn tt_store_is_ambiguous(self: *Searcher, score: i32, flag: tt.Bound) bool {
        return contempt != 0 and
            (score == self.contempt_score() or (flag == tt.Bound.Exact and score == STORED_DRAW_SCORE));
    }

    inline fn draw_score(self: *Searcher, pos: *position.Position, comptime color: types.Color, in_check: bool, threefold: bool) ?i32 {
        if (!self.is_draw(pos, threefold)) return null;
        return self.drawn_position_score(pos, color, in_check);
    }

    fn drawn_position_score(self: *Searcher, pos: *position.Position, comptime color: types.Color, in_check: bool) i32 {
        @branchHint(.cold);
        if (in_check) {
            var moves: types.MoveList = .{};
            pos.generate_legal_moves(color, &moves);
            if (moves.len == 0) {
                return -hce.MateScore + @as(i32, @intCast(self.ply));
            }
        }

        return self.contempt_score();
    }

    pub fn iterative_deepening(self: *Searcher, pos: *position.Position, comptime color: types.Color, max_depth: ?u8) i32 {
        return self.iterative_deepening_mode(pos, color, .scaled, max_depth);
    }

    pub fn iterative_deepening_mode(self: *Searcher, pos: *position.Position, comptime color: types.Color, comptime mode: hce.EvalMode, max_depth: ?u8) i32 {
        var out_buf: [4096]u8 = undefined;
        var out_file = platform.Stdout.init(&out_buf);
        const out = out_file.writer();
        self.info_out = out;
        defer self.info_out = null;
        @atomicStore(bool, &self.shared.is_searching, true, .release);
        pos.evaluator.nnue_evaluator.reset_depth(pos);
        self.time_stop = false;
        self.reset_heuristics(false);
        self.shared.nodes = 0;
        self.shared.tbhits = 0;
        self.best_move = types.Move.empty();
        self.ponder_move = types.Move.empty();
        self.line_count = 0;
        self.root_excluded_count = 0;

        if (self.thread_id == 0) {
            for (&self.node_spent_table) |*row| {
                @memset(row, 0);
            }
        }

        self.timer = types.Timer.start();

        self.probe_root_tablebase(pos);
        self.build_root_moves(pos, color);

        if (self.root_move_count == 0) {
            const in_check = pos.in_check(color);
            const terminal: i32 = if (in_check)
                -hce.MateScore
            else
                self.contempt_score();
            if (!self.silent_output) {
                out.print("info depth 0 score ", .{}) catch {};
                if (in_check) {
                    out.writeAll("mate 0") catch {};
                } else {
                    out.print("cp {}", .{wdl_model.normalized(terminal)}) catch {};
                }
                if (wdl_model.show_wdl) {
                    const p = if (in_check)
                        wdl_model.decisive(terminal)
                    else
                        wdl_model.Prediction{ .win = 0, .draw = 1000, .loss = 0 };
                    out.print(" wdl {} {} {}", .{ p.win, p.draw, p.loss }) catch {};
                }
                out.writeAll(LINE_ENDING) catch {};
                out.flush() catch {};
            }
            self.wait_for_release();
            self.ttable.do_age();
            @atomicStore(bool, &self.shared.is_searching, false, .release);
            if (!self.silent_output) {
                out.writeAll("bestmove 0000" ++ LINE_ENDING) catch {};
                out.flush() catch {};
            }
            return terminal;
        }

        var prev_score = -hce.MateScore;
        var score = -hce.MateScore;
        var bm = types.Move.empty();

        var stability: usize = 0;
        var previous_iteration_end_ms: u64 = 0;
        var previous_iteration_cost: u64 = 0;
        var previous_iteration_nodes: u64 = 0;
        var previous_iteration_node_cost: u64 = 0;

        std.debug.assert(active_helpers <= helper_pool.count());
        for (0..active_helpers) |i| {
            const h = helper(i);
            h.shared.nodes = 0;
            h.shared.tbhits = 0;
            h.age_pending = h.has_searched;
            h.adopt_root(self, pos);
        }

        const limited = self.strength.is_limited();
        const pv_target = @min(
            if (limited) @max(self.multi_pv, self.strength.candidate_count()) else self.multi_pv,
            self.root_move_count,
        );

        var tdepth: usize = 1;
        var bound: usize = max_depth orelse MAX_SEARCH_DEPTH;
        if (limited) {
            bound = @min(bound, self.strength.max_depth());
        }
        outer: while (tdepth <= bound) {
            var pv_index: usize = 0;
            var interrupted = false;
            while (pv_index < pv_target) : (pv_index += 1) {
                self.root_excluded_count = pv_index;
                const line_seed = if (pv_index < self.line_count) self.lines[pv_index].score else score;
                const line_score = self.search_root_line(pos, color, mode, tdepth, line_seed) orelse {
                    interrupted = true;
                    break;
                };
                self.record_line(pv_index, line_score, tdepth);
                self.root_excluded[pv_index] = self.lines[pv_index].pv[0];
            }
            self.root_excluded_count = 0;
            if (interrupted) {
                // Lines not re-searched at this depth carry incomparable scores.
                if (pv_index > 0) {
                    self.line_count = pv_index;
                } else if (pv_target == 1 and self.improves_on_the_previous_best()) {
                    self.lines[0] = self.root_improvement;
                    self.line_count = 1;
                } else break :outer;
            }
            self.sort_lines();

            score = self.lines[0].score;
            if (self.lines[0].pv[0].to_u16() != bm.to_u16()) {
                stability = 0;
            } else {
                stability += 1;
            }

            bm = self.lines[0].pv[0];

            const is_mate_score = hce.is_near_mate(score);
            if (is_mate_score and !self.force_thinking and max_depth == null and bound == MAX_SEARCH_DEPTH) {
                bound = tdepth + 2;
            }

            if (!self.silent_output) {
                self.report_iteration(out, pos, if (interrupted and pv_index == 0) .lower else .exact, self.collect_stats());
            }

            if (interrupted) break;

            if (self.mate_in) |moves| {
                if (score > 0 and is_mate_score and mate_distance(score) <= moves) break;
            }

            const share_is_known = tdepth >= parameters.NodeTmDepth and self.shared.nodes > 0;
            const factors = time_factors(.{
                .stability = stability,
                .best_move_share = if (share_is_known) @as(f32, @floatFromInt(self.node_spent_table[bm.from][bm.to])) / @as(f32, @floatFromInt(self.shared.nodes)) else null,
                .previous_score = prev_score,
                .score = score,
            });

            const elapsed_ms = self.timer.read() / std.time.ns_per_ms;
            const iteration_cost = @max(@as(u64, 1), elapsed_ms -| previous_iteration_end_ms);
            const iteration_nodes = @max(@as(u64, 1), self.shared.nodes -| previous_iteration_nodes);
            const normal_stop = self.stop_requested() or self.soft_limit_reached(factors.soft_limit);
            const score_delta: i32 = @intCast(@abs(score - prev_score));
            const reserve_stop = !normal_stop and self.uses_clock() and self.ideal_time < self.max_millis and
                reserve_next_iteration(
                    elapsed_ms,
                    self.max_millis,
                    tdepth,
                    stability,
                    score_delta,
                    factors.reserve,
                    iteration_cost,
                    previous_iteration_cost,
                    iteration_nodes,
                    previous_iteration_node_cost,
                );
            previous_iteration_end_ms = elapsed_ms;
            previous_iteration_cost = iteration_cost;
            previous_iteration_nodes = self.shared.nodes;
            previous_iteration_node_cost = iteration_nodes;
            prev_score = score;

            if (normal_stop or reserve_stop) {
                break;
            }

            tdepth += 1;
        }

        var chosen_line: ?*const RootLine = if (self.line_count > 0 and self.lines[0].pv[0].to_u16() == bm.to_u16()) &self.lines[0] else null;
        if (limited and self.line_count > 0) {
            chosen_line = &self.lines[self.pick_weakened_line()];
            bm = chosen_line.?.pv[0];
        }

        const searched = bm.to_u16() != 0;
        if (!searched) {
            bm = self.root_moves[0];
        }

        self.best_move = bm;
        if (searched and !self.silent_output) {
            self.ponder_move = self.find_ponder_move(pos, color, bm, chosen_line);
        }

        self.wait_for_release();
        self.ttable.do_age();
        @atomicStore(bool, &self.shared.is_searching, false, .release);

        if (!self.silent_output) {
            out.writeAll("bestmove ") catch {};
            bm.uci_print(out, pos.chess960_notation());
            if (self.ponder_move.to_u16() != 0) {
                out.writeAll(" ponder ") catch {};
                self.ponder_move.uci_print(out, pos.chess960_notation());
            }
            out.writeAll(LINE_ENDING) catch {};
            out.flush() catch {};
        }

        return score;
    }

    pub fn improves_on_the_previous_best(self: *const Searcher) bool {
        const score_to_match = self.previous_best_score orelse return false;
        return self.root_improved and self.root_improvement.score >= score_to_match and !self.exact_scores_only;
    }

    pub fn withdraw_root_improvement(self: *Searcher) void {
        self.root_improved = false;
        self.previous_best_score = null;
    }

    fn search_root_line(self: *Searcher, pos: *position.Position, comptime color: types.Color, comptime mode: hce.EvalMode, tdepth: usize, previous_score: i32) ?i32 {
        self.ply = 0;
        self.seldepth = 0;
        self.iteration_depth = tdepth;
        self.withdraw_root_improvement();

        var alpha = -hce.MateScore;
        var beta = hce.MateScore;
        var delta = hce.MateScore;
        var depth = tdepth;

        if (depth >= parameters.AspirationDepth) {
            const window = @max(parameters.AspirationWindow, 1);
            if (!hce.is_near_mate(previous_score)) {
                alpha = @max(previous_score - window, -hce.MateScore);
                beta = @min(previous_score + window, hce.MateScore);
                delta = window;
            }
        }

        var asp_iters: u32 = 0;
        while (true) {
            asp_iters += 1;
            if (asp_iters > 64) {
                alpha = -hce.MateScore;
                beta = hce.MateScore;
            }
            if (platform.has_threads and depth > 1) {
                self.helpers(pos, color, mode, depth, alpha, beta);
            }

            self.nmp_min_ply = 0;

            const score = self.negamax(pos, color, mode, depth, alpha, beta, false, NodeType.Root, false);

            if (platform.has_threads and depth > 1) {
                self.stop_helpers();
            }

            if (!self.time_stop and score <= alpha) self.withdraw_root_improvement();
            if (self.time_stop or self.stop_requested() or self.hard_limit_reached()) {
                return null;
            }

            if (score <= alpha or score >= beta) {
                self.report_aspiration_failure(pos, score, tdepth, if (score <= alpha) .upper else .lower);
            }

            if (score <= alpha) {
                beta = @divTrunc(alpha + beta, 2);
                alpha = widened_edge(alpha - delta, score, -hce.MateScore);
            } else if (score >= beta) {
                beta = widened_edge(beta + delta, score, hce.MateScore);
                if (depth > 1 and (tdepth < 4 or depth > tdepth - 4)) {
                    depth -= 1;
                }
            } else {
                return score;
            }

            delta += @max(@divTrunc(delta * parameters.AspirationDeltaPercent, 100), 1);
        }
    }

    fn record_line(self: *Searcher, index: usize, score: i32, depth: usize) void {
        self.capture_root_line(&self.lines[index], score, depth);
        self.line_count = @max(self.line_count, index + 1);
    }

    fn capture_root_line(self: *const Searcher, line: *RootLine, score: i32, depth: usize) void {
        line.score = score;
        line.depth = depth;
        line.seldepth = self.seldepth;
        if (self.pv_size[0] > 0 and self.pv[0][0].to_u16() == self.best_move.to_u16()) {
            line.pv_len = self.pv_size[0];
            @memcpy(line.pv[0..line.pv_len], self.pv[0][0..line.pv_len]);
        } else {
            line.pv_len = 1;
            line.pv[0] = self.best_move;
        }
    }

    fn collect_stats(self: *Searcher) InfoStats {
        const nodes = self.total_nodes();
        var tbhits: u64 = self.shared.tbhits;
        for (0..active_helpers) |i| tbhits += platform.atomic_load(u64, &helper(i).shared.tbhits, .monotonic);
        const elapsed_ms = self.timer.read() / std.time.ns_per_ms;
        return .{
            .nodes = nodes,
            .nps = nodes * 1000 / @max(@as(u64, 1), elapsed_ms),
            .hashfull = self.ttable.hashfull(),
            .tbhits = tbhits,
            .time_ms = elapsed_ms,
        };
    }

    fn report_iteration(self: *const Searcher, w: *std.Io.Writer, pos: *const position.Position, bound: ScoreBound, stats: InfoStats) void {
        for (self.lines[0..@min(self.line_count, self.multi_pv)], 1..) |*line, multipv| {
            print_line(w, pos, line, multipv, bound, stats);
        }
    }

    inline fn reports_live_info(self: *const Searcher) bool {
        return self.thread_id == 0 and !self.silent_output and
            self.timer.read() / std.time.ns_per_ms >= LIVE_INFO_DELAY_MS;
    }

    fn report_aspiration_failure(self: *Searcher, pos: *const position.Position, score: i32, depth: usize, bound: ScoreBound) void {
        if (self.root_excluded_count > 0 or self.multi_pv > 1 or self.strength.is_limited() or !self.reports_live_info()) return;
        const w = self.info_out orelse return;
        var line: RootLine = .{};
        self.capture_root_line(&line, score, depth);
        print_line(w, pos, &line, 1, bound, self.collect_stats());
    }

    fn report_current_move(self: *const Searcher, pos: *const position.Position, move: types.Move, number: usize, depth: usize) void {
        const w = self.info_out orelse return;
        w.print("info depth {} currmove ", .{depth}) catch {};
        move.uci_print(w, pos.chess960_notation());
        w.print(" currmovenumber {}" ++ LINE_ENDING, .{number + self.root_excluded_count}) catch {};
        w.flush() catch {};
    }

    fn sort_lines(self: *Searcher) void {
        std.sort.insertion(RootLine, self.lines[0..self.line_count], {}, RootLine.better_than);
    }

    fn pick_weakened_line(self: *Searcher) usize {
        const count = @min(self.line_count, self.strength.candidate_count());
        var scores: [MAX_MOVES]i32 = undefined;
        for (self.lines[0..count], scores[0..count]) |line, *s| s.* = line.score;
        if (!self.rng_seeded) {
            const seed: u96 = @bitCast(self.timer.start_ns);
            self.rng = std.Random.DefaultPrng.init(@truncate(seed));
            self.rng_seeded = true;
        }
        return self.strength.pick(scores[0..count], self.rng.random());
    }

    fn find_ponder_move(self: *Searcher, pos: *position.Position, comptime color: types.Color, bm: types.Move, line: ?*const RootLine) types.Move {
        if (line) |l| {
            if (l.pv_len >= 2 and l.pv[0].to_u16() == bm.to_u16()) return l.pv[1];
        }
        if (bm.to_u16() == 0) return types.Move.empty();

        pos.play_move(color, bm);
        defer pos.undo_move(color, bm);
        const entry = self.ttable.get(pos.hash) orelse return types.Move.empty();
        var replies: types.MoveList = .{};
        pos.generate_legal_moves(comptime color.invert(), &replies);
        for (replies.items()) |reply| {
            if (reply.to_u16() == entry.bestmove.to_u16()) return reply;
        }
        return types.Move.empty();
    }

    fn wait_for_release(self: *Searcher) void {
        while (!self.stop_requested() and (self.infinite or self.is_pondering())) {
            platform.sleep_ms(1);
        }
    }

    pub inline fn is_pondering(self: *Searcher) bool {
        if (platform.host_ponderhit_requested()) self.ponderhit();
        return @atomicLoad(bool, &self.shared.pondering, .acquire);
    }

    pub fn ponderhit(self: *Searcher) void {
        @atomicStore(bool, &self.shared.pondering, false, .release);
    }

    inline fn uses_clock(self: *Searcher) bool {
        return !self.force_thinking and !self.is_pondering();
    }

    fn probe_root_tablebase(self: *Searcher, pos: *position.Position) void {
        self.syzygy_root_active = false;
        if (syzygy.active() and syzygy.no_castling_rights(pos) and
            syzygy.piece_count(pos) <= syzygy.max_pieces())
        {
            const repeated = self.count_repetitions(pos) > 1;
            if (syzygy.probe_root(pos, repeated)) |rr| {
                if (rr.count > 0) {
                    self.shared.tbhits += 1;
                    self.syzygy_root = rr;
                    self.syzygy_root_active = true;
                }
            }
        }
    }

    fn build_root_moves(self: *Searcher, pos: *position.Position, comptime color: types.Color) void {
        var legal: types.MoveList = .{};
        pos.generate_legal_moves(color, &legal);
        const legal_count = legal.len;

        if (self.search_move_count > 0) {
            keep_moves(&legal, self.search_moves[0..self.search_move_count]);
        }
        if (self.syzygy_root_active) {
            self.filter_tb_optimal(&legal);
        }
        @memcpy(self.root_moves[0..legal.len], legal.items());
        self.root_move_count = legal.len;
        self.root_restricted = self.root_move_count < legal_count;
    }

    fn keep_moves(list: *types.MoveList, allowed: []const types.Move) void {
        const moves = list.mutable_items();
        var kept: usize = 0;
        for (moves) |m| {
            if (contains_move(allowed, m)) {
                moves[kept] = m;
                kept += 1;
            }
        }
        if (kept > 0) list.truncate(kept);
    }

    inline fn contains_move(moves: []const types.Move, move: types.Move) bool {
        for (moves) |m| {
            if (m.to_u16() == move.to_u16()) return true;
        }
        return false;
    }

    inline fn is_root_excluded(self: *const Searcher, move: types.Move) bool {
        return contains_move(self.root_excluded[0..self.root_excluded_count], move);
    }

    fn filter_root_moves(self: *Searcher, list: *types.MoveList) void {
        const moves = list.mutable_items();
        var kept: usize = 0;
        for (moves) |m| {
            if (self.root_restricted and !contains_move(self.root_moves[0..self.root_move_count], m)) continue;
            if (self.is_root_excluded(m)) continue;
            moves[kept] = m;
            kept += 1;
        }
        list.truncate(kept);
    }

    pub fn is_draw(self: *Searcher, pos: *position.Position, threefold: bool) bool {
        const fifty = pos.history[pos.game_ply].fifty;
        if (fifty >= 100 or hce.is_material_draw(pos)) {
            return true;
        }
        return has_earlier_occurrences(self.hash_history.items, pos.hash, fifty, if (threefold) 2 else 1);
    }

    pub fn has_earlier_occurrences(keys: []const u64, key: u64, fifty: u16, needed: u8) bool {
        std.debug.assert(needed > 0);
        if (keys.len < 3) {
            return false;
        }

        const oldest = (keys.len - 3) -| (@as(usize, fifty) + 1);
        var missing = needed;
        var index = keys.len - 3;
        while (true) : (index -= 2) {
            if (keys[index] == key) {
                missing -= 1;
                if (missing == 0) {
                    return true;
                }
            }
            if (index < oldest + 2) {
                return false;
            }
        }
    }

    fn count_repetitions(self: *Searcher, pos: *position.Position) usize {
        var n: usize = 0;
        for (self.hash_history.items) |h| {
            if (h == pos.hash) n += 1;
        }
        return n;
    }

    fn filter_tb_optimal(self: *Searcher, list: *types.MoveList) void {
        const moves = list.mutable_items();
        var kept: usize = 0;
        for (moves) |m| {
            if (self.root_move_is_tb_optimal(m)) {
                moves[kept] = m;
                kept += 1;
            }
        }
        if (kept > 0) list.truncate(kept);
    }

    fn root_move_is_tb_optimal(self: *Searcher, m: types.Move) bool {
        const promo: syzygy.PromoKind = if (!m.is_promotion()) .none else switch (m.get_flags().promote_type()) {
            .Knight => .knight,
            .Bishop => .bishop,
            .Rook => .rook,
            .Queen => .queen,
            else => unreachable,
        };
        for (self.syzygy_root.moves[0..self.syzygy_root.count]) |rm| {
            if (rm.from == m.from and rm.to == m.to and rm.promo == promo) {
                return true;
            }
        }
        return false;
    }

    pub fn helpers(self: *Searcher, pos: *position.Position, comptime color: types.Color, comptime mode: hce.EvalMode, depth: usize, alpha: i32, beta: i32) void {
        for (0..active_helpers) |i| {
            const h = helper(i);
            h.copy_root_exclusions(self);
            std.debug.assert(h.root_board.hash == pos.hash and h.hash_history.items.len == self.hash_history.items.len);
            @atomicStore(bool, &h.shared.stop, false, .monotonic);
            helper_pool.start_search(i, .{
                .color = color,
                .mode = mode,
                .depth = if (h.thread_id % 2 == 1) depth + 1 else depth,
                .alpha = alpha,
                .beta = beta,
            });
        }
    }

    pub fn adopt_root(self: *Searcher, main: *const Searcher, pos: *const position.Position) void {
        self.root_board.copy_game_state(pos);
        self.root_evaluation_pending = true;
        self.hash_history.clear();
        self.hash_history.append_slice(main.hash_history.items) catch unreachable;
        self.ttable = main.ttable;
        self.root_move_count = main.root_move_count;
        self.root_restricted = main.root_restricted;
        @memcpy(self.root_moves[0..main.root_move_count], main.root_moves[0..main.root_move_count]);
    }

    fn copy_root_exclusions(self: *Searcher, main: *const Searcher) void {
        self.root_excluded_count = main.root_excluded_count;
        @memcpy(self.root_excluded[0..main.root_excluded_count], main.root_excluded[0..main.root_excluded_count]);
    }

    pub fn start_helper(self: *Searcher, color: types.Color, mode: hce.EvalMode, depth: usize, alpha: i32, beta: i32) void {
        self.has_searched = true;
        if (self.age_pending) {
            self.age_pending = false;
            self.reset_heuristics(false);
        }
        if (self.root_evaluation_pending) {
            self.root_evaluation_pending = false;
            self.root_board.rebuild_evaluation();
        }
        self.time_stop = false;
        self.best_move = types.Move.empty();
        self.timer = types.Timer.start();
        self.force_thinking = true;
        self.iteration_depth = depth;
        self.ply = 0;
        self.seldepth = 0;

        switch (color) {
            inline else => |c| switch (mode) {
                inline else => |m| _ = self.negamax(self.root_board, c, m, depth, alpha, beta, false, NodeType.Root, false),
            },
        }
    }

    pub fn stop_helpers(_: *Searcher) void {
        for (0..active_helpers) |i| @atomicStore(bool, &helper(i).shared.stop, true, .monotonic);
        for (0..active_helpers) |i| helper_pool.worker(i).wait_idle();
    }

    pub fn negamax(self: *Searcher, pos: *position.Position, comptime color: types.Color, comptime mode: hce.EvalMode, initial_depth: usize, initial_alpha: i32, initial_beta: i32, is_null_or_singular: bool, comptime node: NodeType, cutnode: bool) i32 {
        var alpha = initial_alpha;
        var beta = initial_beta;
        var depth = initial_depth;
        const opp_color = if (color == types.Color.White) types.Color.Black else types.Color.White;

        self.pv_size[self.ply] = 0;

        if (self.must_unwind()) {
            self.time_stop = true;
            return 0;
        }

        self.seldepth = @max(self.seldepth, self.ply);

        const is_root = node == NodeType.Root;
        const on_pv: bool = node != NodeType.NonPV;

        self.prefetch_corrections(pos, color);

        const in_check = pos.in_check(color);

        if (self.ply == MAX_PLY) {
            return if (in_check) self.contempt_score() else hce.evaluate_mode(pos, color, mode);
        }

        if (!is_root) {
            if (self.draw_score(pos, color, in_check, on_pv)) |draw| {
                return draw;
            }
        }

        if (depth == 0) {
            return self.quiesce(pos, color, mode, alpha, beta, in_check);
        }

        if (!is_root) {
            const r_alpha = @max(-hce.MateScore + @as(i32, @intCast(self.ply)), alpha);
            const r_beta = @min(hce.MateScore - @as(i32, @intCast(self.ply)) - 1, beta);

            if (r_alpha >= r_beta) {
                return r_alpha;
            }
        }

        self.record_node();

        const upcoming_draw = self.contempt_score();
        var alpha_to_beat = initial_alpha;
        if (!is_root and alpha < upcoming_draw and
            cuckoo.has_upcoming_repetition(pos, self.hash_history.items))
        {
            alpha = upcoming_draw;
            alpha_to_beat = alpha;
            if (alpha >= beta) {
                return alpha;
            }
        }

        var hashmove = types.Move.empty();
        var tthit = false;
        var tt_eval: i32 = 0;
        const entry = self.ttable.get(pos.hash);

        if (entry != null) {
            tthit = true;
            tt_eval = self.table_score(entry.?);
            hashmove = entry.?.bestmove;
            if (is_root and !self.is_root_excluded(hashmove)) {
                self.best_move = hashmove;
            }

            if (!is_null_or_singular and !on_pv and !is_root and entry.?.depth >= depth) {
                if (pos.history[pos.game_ply].fifty < 90) {
                    switch (entry.?.flag) {
                        .Exact => return tt_eval,
                        .Lower => if (tt_eval >= beta) return tt_eval,
                        .Upper => if (tt_eval <= alpha) return tt_eval,
                        else => {},
                    }
                }
            }
        }

        var tb_min: i32 = -hce.MateScore;
        var tb_max: i32 = hce.MateScore;
        if (syzygy.active() and !is_root and !is_null_or_singular and
            self.exclude_move[self.ply].to_u16() == 0 and
            @as(i32, @intCast(depth)) >= syzygy.probe_depth and
            pos.history[pos.game_ply].fifty == 0 and
            syzygy.no_castling_rights(pos) and
            syzygy.piece_count(pos) <= syzygy.max_pieces())
        {
            if (syzygy.probe_wdl(pos)) |wdl| {
                platform.atomic_store(u64, &self.shared.tbhits, self.shared.tbhits + 1, .monotonic);
                const tb_flag: tt.Bound, const tb_score: i32 = switch (wdl) {
                    .win => .{ tt.Bound.Lower, TB_WIN_SCORE - @as(i32, @intCast(self.ply)) },
                    .loss => .{ tt.Bound.Upper, @as(i32, @intCast(self.ply)) - TB_WIN_SCORE },
                    .draw => .{ tt.Bound.Exact, self.contempt_score() },
                };
                const cutoff = switch (tb_flag) {
                    tt.Bound.Exact => true,
                    tt.Bound.Lower => tb_score >= beta,
                    tt.Bound.Upper => tb_score <= alpha,
                    else => false,
                };
                if (cutoff) {
                    var stored_tb = if (wdl == .draw) STORED_DRAW_SCORE else tb_score;
                    if (stored_tb > SCORE_PLY_ADJ) {
                        stored_tb += @as(i32, @intCast(self.ply));
                    } else if (stored_tb < -SCORE_PLY_ADJ) {
                        stored_tb -= @as(i32, @intCast(self.ply));
                    }
                    self.ttable.set(pos.hash, tt.Item{
                        .score = stored_tb,
                        .static_eval = tt.EVAL_NONE,
                        .bestmove = types.Move.empty(),
                        .flag = tb_flag,
                        .depth = @as(u8, @intCast(@min(depth, 255))),
                        .was_pv = 0,
                        .key = @as(u32, @truncate(pos.hash)),
                        .age = self.ttable.age,
                    });
                    return tb_score;
                }
                if (tb_flag == tt.Bound.Lower) {
                    alpha = @max(alpha, tb_score);
                    tb_min = @max(tb_min, tb_score);
                } else if (tb_flag == tt.Bound.Upper) {
                    beta = @min(beta, tb_score);
                    tb_max = @min(tb_max, tb_score);
                }
            }
        }

        const raw_eval: i32 = if (in_check) -hce.MateScore + @as(i32, @intCast(self.ply)) else if (tthit and entry.?.static_eval != tt.EVAL_NONE) entry.?.static_eval else if (self.exclude_move[self.ply].to_u16() != 0) self.raw_eval_history[self.ply] else if (is_null_or_singular) -self.raw_eval_history[self.ply - 1] else hce.evaluate_mode(pos, color, mode);
        const static_eval: i32 = if (in_check) raw_eval else self.corrected_eval(pos, color, raw_eval);

        var best_score: i32 = static_eval;

        self.eval_history[self.ply] = static_eval;
        self.raw_eval_history[self.ply] = raw_eval;

        depth = self.depth_in_hindsight(depth, static_eval, in_check);

        const improving = !in_check and self.ply >= 2 and static_eval > self.eval_history[self.ply - 2];
        const tt_was_pv = tthit and entry.?.was_pv != 0;

        const has_non_pawns = pos.has_non_pawns_color(color);

        if (!in_check and !is_null_or_singular and self.ply >= 1) {
            self.credit_eval_swing(opp_color, static_eval);
        }

        const entry_is_shallow = !tthit or @as(usize, entry.?.depth) + parameters.IIRTTDepthMargin < depth;
        if (depth >= parameters.IIRDepth and !in_check and entry_is_shallow and self.exclude_move[self.ply].to_u16() == 0 and (on_pv or cutnode)) {
            depth -= 1;
        }

        if (!in_check and !on_pv and self.exclude_move[self.ply].to_u16() == 0) {
            const eval: i32 = if (tthit and bounds_eval(entry.?.flag, tt_eval, static_eval)) tt_eval else static_eval;

            if (@as(i32, @intCast(@abs(beta))) < hce.MateScore - hce.MaxMate and depth <= parameters.RFPDepth and !tt_was_pv) {
                var n = @as(i32, @intCast(depth)) * parameters.RFPMultiplier;
                if (improving) {
                    n -= parameters.RFPImprovingDeduction;
                }
                if (eval - n >= beta) {
                    return static_fail_high(beta, eval);
                }
            }

            var nmp_static_eval = eval;
            if (improving) {
                nmp_static_eval += parameters.NMPImprovingMargin;
            }

            if (!is_null_or_singular and depth >= parameters.NMPDepth and self.ply >= self.nmp_min_ply and nmp_static_eval >= beta and has_non_pawns) {
                var r = parameters.NMPBase + ((depth * parameters.NMPDepthFactor) >> 8);
                r += @as(usize, @intCast(@max(@as(i32, 0), @min(parameters.NMPBetaMax, @divTrunc((eval - beta), parameters.NMPBetaDivisor)))));
                r = @min(r, depth);

                self.move_history[self.ply] = types.Move.empty();
                self.moved_piece_history[self.ply] = types.Piece.NO_PIECE;
                self.ply += 1;
                pos.play_null_move();
                self.ttable.prefetch(pos.hash);
                var null_score = -self.negamax(pos, opp_color, mode, depth - r, -beta, -beta + 1, true, NodeType.NonPV, !cutnode);
                self.ply -= 1;
                pos.undo_null_move();

                if (self.time_stop) {
                    return 0;
                }

                if (null_score >= beta) {
                    if (null_score >= SCORE_PLY_ADJ) {
                        null_score = beta;
                    }

                    if (depth < parameters.NMPVerifyDepth or self.nmp_min_ply > 0) {
                        return null_score;
                    }

                    self.nmp_min_ply = self.ply + @as(u32, @intCast((depth - r) * parameters.NMPVerifyPlyFactor / 100));

                    const verif_score = self.negamax(pos, color, mode, depth - r, beta - 1, beta, false, NodeType.NonPV, false);

                    self.nmp_min_ply = 0;

                    if (self.time_stop) {
                        return 0;
                    }

                    if (verif_score >= beta) {
                        return verif_score;
                    }
                }
            }

            if (depth <= parameters.RazoringDepth and eval - parameters.RazoringBase + parameters.RazoringMargin * @as(i32, @intCast(depth)) < alpha) {
                if (self.must_unwind()) {
                    self.time_stop = true;
                    return 0;
                }
                return self.quiesce(pos, color, mode, alpha, beta, false);
            }

            if (!is_null_or_singular and depth >= parameters.ProbCutDepth and
                depth > parameters.ProbCutReduction and
                @as(i32, @intCast(@abs(beta))) < hce.MateScore - hce.MaxMate)
            {
                const probcut_beta = beta + parameters.ProbCutMargin;

                if (!(tthit and entry.?.depth >= depth -| parameters.ProbCutTTDepthMargin and
                    tt_eval < probcut_beta))
                {
                    var pc_movelist: types.MoveList = undefined;
                    pc_movelist.len = 0;
                    pos.generate_q_moves(color, &pc_movelist);

                    for (pc_movelist.items()) |move| {
                        if (!see.see_threshold(pos, move, probcut_beta - static_eval)) {
                            continue;
                        }

                        self.move_history[self.ply] = move;
                        self.moved_piece_history[self.ply] = pos.mailbox[move.from];
                        self.ply += 1;
                        pos.play_move(color, move);
                        self.hash_history.append(pos.hash) catch unreachable;
                        self.ttable.prefetch(pos.hash);

                        var qscore = -self.quiescence_search(pos, opp_color, mode, -probcut_beta, -probcut_beta + 1);

                        if (qscore >= probcut_beta) {
                            qscore = -self.negamax(pos, opp_color, mode, depth - parameters.ProbCutReduction, -probcut_beta, -probcut_beta + 1, false, NodeType.NonPV, !cutnode);
                        }

                        self.ply -= 1;
                        pos.undo_move(color, move);
                        _ = self.hash_history.pop();

                        if (self.time_stop) {
                            return 0;
                        }

                        if (qscore >= probcut_beta) {
                            if (!self.tt_store_is_ambiguous(qscore, tt.Bound.Lower)) {
                                var stored = qscore;
                                if (stored > SCORE_PLY_ADJ and stored <= hce.MateScore) {
                                    stored += @as(i32, @intCast(self.ply));
                                } else if (stored < -SCORE_PLY_ADJ and stored >= -hce.MateScore) {
                                    stored -= @as(i32, @intCast(self.ply));
                                }
                                self.ttable.set(pos.hash, tt.Item{
                                    .score = stored,
                                    .static_eval = pack_static_eval(raw_eval),
                                    .bestmove = move,
                                    .flag = tt.Bound.Lower,
                                    .depth = @as(u8, @intCast(@min(depth - parameters.ProbCutReduction + 1, 255))),
                                    .was_pv = 0,
                                    .key = @as(u32, @truncate(pos.hash)),
                                    .age = self.ttable.age,
                                });
                            }
                            return qscore;
                        }
                    }
                }
            }
        }

        var movelist: types.MoveList = undefined;
        movelist.len = 0;
        pos.generate_legal_moves(color, &movelist);
        const threatened = pos.threatened;
        self.threatened_history[self.ply] = threatened;
        self.pawn_slot_history[self.ply] = pawn_slot(pos);
        if (is_root and (self.root_restricted or self.root_excluded_count > 0)) {
            self.filter_root_moves(&movelist);
        }

        var quiet_moves: types.MoveList = undefined;
        quiet_moves.len = 0;
        var capture_moves: types.MoveList = undefined;
        capture_moves.len = 0;

        self.killer[self.ply + 1][0] = types.Move.empty();
        self.cutoff_count[self.ply + 2] = 0;
        self.killer[self.ply + 1][1] = types.Move.empty();

        if (movelist.len == 0) {
            if (in_check) {
                return -hce.MateScore + @as(i32, @intCast(self.ply));
            } else {
                return self.contempt_score();
            }
        }

        var picker: movepick.MovePicker = undefined;
        const check_squares = pos.check_squares(color);
        picker.context.set(self, pos, hashmove, &check_squares, parameters.MovepickSEEMargin, is_null_or_singular);
        picker.init(&movelist);

        var best_move = types.Move.empty();
        best_score = -hce.MateScore + @as(i32, @intCast(self.ply));

        var skip_quiet = false;

        var quiet_count: usize = 0;
        var legals: usize = 0;

        while (picker.next()) |move| {
            const index = picker.index();
            if (move.to_u16() == self.exclude_move[self.ply].to_u16()) {
                continue;
            }

            const killers = self.killer[self.ply];
            const is_capture = move.is_capture();
            const is_killer = move.to_u16() == killers[0].to_u16() or move.to_u16() == killers[1].to_u16();

            if (!is_capture) {
                quiet_count += 1;
            }

            const is_important = is_killer or move.is_promotion();
            const prunable_quiet = is_prunable_quiet(move, killers);
            const late_quiets: LateQuiets = .{ .killers = killers, .check_squares = &check_squares, .mailbox = &pos.mailbox };

            if (skip_quiet and late_quiets.skips(move)) {
                if (late_quiets.skips_all(picker.unpicked())) {
                    break;
                }
                continue;
            }

            self.prefetch_child(pos, move);

            const escapes_mate = best_score > -hce.MateScore + hce.MaxMate;
            if (!is_root and index > 1 and !in_check and escapes_mate and has_non_pawns) {
                const lmr_depth: i32 = @max(@as(i32, @intCast(depth)) - 1 - QuietLMR[@min(depth, 63)][@min(index, 63)], 0);

                if (!is_important and depth <= parameters.SEEPruningDepth) {
                    const see_margin = if (is_capture)
                        -parameters.SEENoisyMargin * @as(i32, @intCast(depth)) * @as(i32, @intCast(depth))
                    else
                        -parameters.SEEQuietMargin * lmr_depth;
                    if (!see.see_threshold(pos, move, see_margin)) {
                        continue;
                    }
                }

                if (prunable_quiet and depth <= parameters.LMPDepth) {
                    var late = parameters.LMPBase + parameters.LMPMultiplier * depth * depth / 100;
                    if (improving) {
                        late += parameters.LMPImprovingBase + depth * parameters.LMPImprovingPercent / 100;
                    }

                    if (quiet_count > late) {
                        skip_quiet = true;
                    }

                    if (depth <= parameters.HistPruningDepth and
                        self.quiet_history(color, threatened, move).* < -parameters.HistPruningMargin * @as(i32, @intCast(depth)))
                    {
                        skip_quiet = true;
                    }
                }

                if (prunable_quiet and depth <= parameters.FPDepth and
                    @as(i32, @intCast(@abs(alpha))) < hce.MateScore - hce.MaxMate and
                    static_eval + parameters.FPBase + parameters.FPMargin * lmr_depth <= alpha)
                {
                    skip_quiet = true;
                }
            }

            legals += 1;
            if (is_root and self.reports_live_info()) {
                self.report_current_move(pos, move, legals, self.iteration_depth);
            }

            var extension: i32 = 0;

            // zig fmt: off
            if (self.ply > 0
                and !is_root
                and self.ply < self.iteration_depth * 2
                and depth >= parameters.SEDepth
                and tthit
                and entry.?.flag != tt.Bound.Upper
                and @as(i32, @intCast(@abs(tt_eval))) < SCORE_PLY_ADJ
                and hashmove.to_u16() == move.to_u16()
                and entry.?.depth >= depth -| parameters.SETTDepthMargin
            ) {
            // zig fmt: on
                const margin = @as(i32, @intCast(depth * parameters.SEBetaMultiplier / 100));
                const singular_beta = @max(tt_eval - margin, -hce.MateScore + hce.MaxMate);

                self.exclude_move[self.ply] = hashmove;
                const singular_score = self.negamax(pos, color, mode, (depth - 1) / 2, singular_beta - 1, singular_beta, true, NodeType.NonPV, cutnode);
                self.exclude_move[self.ply] = types.Move.empty();
                if (singular_score < singular_beta) {
                    extension = self.singular_extension(singular_beta - singular_score, move.is_capture());
                } else if (singular_beta >= beta) {
                    return singular_beta;
                } else if (tt_eval >= beta) {
                    extension = -parameters.SEFailHighReduction;
                } else if (cutnode) {
                    extension = -parameters.SECutnodeReduction;
                }
            }

            const settled = on_pv and !is_root and alpha > initial_alpha and best_move.to_u16() != 0 and depth > 2 and depth < 12;
            const new_depth = @as(usize, @intCast(@as(i32, @intCast(depth)) + extension - 1 - @intFromBool(settled)));

            const nodes_before = self.shared.nodes;

            const is_winning_capture = is_capture and picker.current_is_winning_capture();

            self.move_history[self.ply] = move;
            self.moved_piece_history[self.ply] = pos.mailbox[move.from];
            self.ply += 1;
            pos.play_move(color, move);
            self.hash_history.append(pos.hash) catch unreachable;

            var score: i32 = 0;
            const min_lmr_move: usize = if (on_pv) parameters.LMRMinMovePV else parameters.LMRMinMoveNonPV;
            if (on_pv and legals == 1) {
                score = -self.negamax(pos, opp_color, mode, new_depth, -beta, -alpha, false, NodeType.PV, false);
            } else {
                var do_full_search = true;
                if (!in_check and depth >= parameters.LMRDepth and index >= min_lmr_move and !is_winning_capture) {
                    var reduction: i32 = QuietLMR[@min(depth, 63)][@min(index, 63)];

                    if (self.thread_id % 2 == 1) {
                        reduction -= 1;
                    }

                    if (improving) {
                        reduction -= parameters.LMRImproving;
                    }

                    if (!on_pv) {
                        reduction += parameters.LMRNonPV;
                    }

                    if (cutnode) {
                        reduction += parameters.LMRCutnode;
                    }

                    if (tthit and @as(usize, @intCast(entry.?.depth)) >= depth) {
                        reduction -= parameters.LMRTTDepth;
                    }

                    if (self.cutoff_count[self.ply] > parameters.LMRCutoffCount) {
                        reduction += 1;
                    }

                    if (!is_capture and hashmove.is_capture()) {
                        reduction += parameters.LMRHashCapture;
                    }

                    if (pos.in_check(opp_color)) {
                        reduction -= parameters.LMRCheck;
                    }

                    if (@abs(static_eval - raw_eval) > parameters.LMRCorrectionMargin) {
                        reduction -= 1;
                    }

                    var lmr_history: i32 = self.quiet_history(color, threatened, move).*;
                    if (!is_capture and !is_null_or_singular) {
                        const moved_piece = self.moved_piece_history[self.ply - 1];
                        lmr_history += self.continuation_history(self.ply - 1, moved_piece, move, 0) + self.continuation_history(self.ply - 1, moved_piece, move, 1);
                    }
                    reduction -= @divTrunc(lmr_history, parameters.LMRHistoryDivisor);

                    const rd: usize = @as(usize, @intCast(std.math.clamp(@as(i32, @intCast(new_depth)) - reduction, 1, new_depth + 1)));

                    self.reduction_history[self.ply] = @as(i32, @intCast(new_depth)) - @as(i32, @intCast(rd));
                    score = -self.negamax(pos, opp_color, mode, rd, -alpha - 1, -alpha, false, NodeType.NonPV, true);
                    self.reduction_history[self.ply] = 0;

                    do_full_search = score > alpha and rd < new_depth;
                }

                if (do_full_search) {
                    score = -self.negamax(pos, opp_color, mode, new_depth, -alpha - 1, -alpha, false, NodeType.NonPV, !cutnode);
                }

                if (on_pv and score > alpha and score < beta) {
                    score = -self.negamax(pos, opp_color, mode, new_depth, -beta, -alpha, false, NodeType.PV, false);
                }
            }

            self.ply -= 1;
            pos.undo_move(color, move);
            _ = self.hash_history.pop();

            if (is_capture) {
                capture_moves.append(move);
            } else {
                quiet_moves.append(move);
            }

            if (is_root and self.thread_id == 0) {
                self.node_spent_table[move.from][move.to] += self.shared.nodes - nodes_before;
            }

            if (self.time_stop) {
                return 0;
            }

            if (is_root) {
                if (self.line_count > 0 and move.to_u16() == self.lines[0].pv[0].to_u16()) self.previous_best_score = score;
                if (self.root_improved and score <= alpha and move.to_u16() == self.root_improvement.pv[0].to_u16()) self.root_improved = false;
            }

            if (score > best_score) {
                best_score = score;

                if (is_root) {
                    self.best_move = move;
                }

                if (!is_null_or_singular) {
                    self.pv[self.ply][0] = move;
                    std.mem.copyForwards(types.Move, self.pv[self.ply][1..(self.pv_size[self.ply + 1] + 1)], self.pv[self.ply + 1][0..(self.pv_size[self.ply + 1])]);
                    self.pv_size[self.ply] = self.pv_size[self.ply + 1] + 1;
                }

                if (score > alpha) {
                    best_move = move;
                    alpha = score;

                    if (is_root and self.thread_id == 0) {
                        self.capture_root_line(&self.root_improvement, score, self.iteration_depth);
                        self.root_improved = true;
                    }

                    if (alpha >= beta) {
                        self.cutoff_count[self.ply] +|= 1;
                        break;
                    }
                }
            }
        }

        // A result that the static evaluation did not foresee teaches as much as one a ply deeper.
        const lesson_depth: i32 = @intCast(if (static_eval <= alpha) depth + 1 else depth);

        if (alpha >= beta) {
            const bonus = capture_bonus(lesson_depth);
            for (capture_moves.items()) |m| {
                add_with_gravity(self.capture_history_entry(pos, m), if (m.to_u16() == best_move.to_u16()) bonus else -bonus);
            }
        }

        if (alpha >= beta and !best_move.is_capture() and !best_move.is_promotion()) {
            var temp = self.killer[self.ply][0];
            if (temp.to_u16() != best_move.to_u16()) {
                self.killer[self.ply][0] = best_move;
                self.killer[self.ply][1] = temp;
            }

            if (!is_null_or_singular and self.ply >= 1) {
                const last = self.move_history[self.ply - 1];
                self.counter_moves[@backingInt(color)][last.from][last.to] = best_move;
            }

            self.credit_quiets(pos, color, threatened, quiet_moves.items(), best_move, quiet_bonus(lesson_depth), !is_null_or_singular);
        }

        // The repetition is there also if the move that repeats was pruned.
        if (alpha_to_beat > initial_alpha and best_score < alpha_to_beat) {
            best_score = alpha_to_beat;
            self.pv_size[self.ply] = 0;
        }
        best_score = std.math.clamp(best_score, tb_min, tb_max);

        if (best_score <= initial_alpha and self.ply >= 1 and self.exclude_move[self.ply].to_u16() == 0) {
            self.credit_unanswered_move(opp_color, quiet_bonus(lesson_depth));
        }

        if (self.exclude_move[self.ply].to_u16() == 0 and !(is_root and self.root_excluded_count > 0)) {
            if (!in_check and
                !(is_root and self.root_restricted) and
                !(best_score > alpha_to_beat and (best_move.is_capture() or best_move.is_promotion())) and
                !(best_score >= initial_beta and best_score <= static_eval) and
                !(best_score <= alpha_to_beat and best_score >= static_eval))
            {
                update_correction(self.pawn_correction_entry(pos, color), best_score, static_eval, depth);
                update_correction(self.nonpawn_correction_entry(pos, color, .White), best_score, static_eval, depth);
                update_correction(self.nonpawn_correction_entry(pos, color, .Black), best_score, static_eval, depth);
            }

            const tt_flag = if (tb_min != -hce.MateScore and best_score == tb_min)
                tt.Bound.Lower
            else if (tb_max != hce.MateScore and best_score == tb_max)
                tt.Bound.Upper
            else if (best_score >= initial_beta)
                tt.Bound.Lower
            else if (best_score <= alpha_to_beat)
                tt.Bound.Upper
            else
                tt.Bound.Exact;

            if (self.tt_store_is_ambiguous(best_score, tt_flag)) {
                return best_score;
            }

            var stored_eval = best_score;
            if (stored_eval > SCORE_PLY_ADJ and stored_eval <= hce.MateScore) {
                stored_eval += @as(i32, @intCast(self.ply));
            } else if (stored_eval < -SCORE_PLY_ADJ and stored_eval >= -hce.MateScore) {
                stored_eval -= @as(i32, @intCast(self.ply));
            }

            self.ttable.set(pos.hash, tt.Item{
                .score = stored_eval,
                .static_eval = pack_static_eval(raw_eval),
                .bestmove = if (best_move.to_u16() != 0) best_move else hashmove,
                .flag = tt_flag,
                .depth = @as(u8, @intCast(@min(depth, 255))),
                .was_pv = @intFromBool(on_pv or tt_was_pv),
                .key = @as(u32, @truncate(pos.hash)),
                .age = self.ttable.age,
            });
        }

        return best_score;
    }

    pub inline fn quiescence_search(self: *Searcher, pos: *position.Position, comptime color: types.Color, comptime mode: hce.EvalMode, alpha: i32, beta: i32) i32 {
        if (self.must_unwind()) {
            self.time_stop = true;
            return 0;
        }

        self.pv_size[self.ply] = 0;

        self.prefetch_corrections(pos, color);

        const in_check = pos.in_check(color);

        if (self.ply == MAX_PLY) {
            return if (in_check) self.contempt_score() else hce.evaluate_mode(pos, color, mode);
        }

        if (self.draw_score(pos, color, in_check, true)) |draw| {
            return draw;
        }

        return self.quiesce(pos, color, mode, alpha, beta, in_check);
    }

    /// The quiescence search of a node that is not drawn and not at the last ply. `negamax` has already tested that
    /// when it gets here with no depth left. It counts the node, so the limits must have been tested since the last count.
    fn quiesce(self: *Searcher, pos: *position.Position, comptime color: types.Color, comptime mode: hce.EvalMode, initial_alpha: i32, beta: i32, in_check: bool) i32 {
        var alpha = initial_alpha;
        const opp_color = if (color == types.Color.White) types.Color.Black else types.Color.White;

        self.record_node();

        var movelist: types.MoveList = undefined;
        movelist.len = 0;
        if (contempt != 0) {
            if (in_check) {
                pos.generate_legal_moves(color, &movelist);
                if (movelist.len == 0) {
                    return -hce.MateScore + @as(i32, @intCast(self.ply));
                }
            } else {
                pos.generate_q_moves(color, &movelist);
                if (movelist.len == 0) {
                    var legal: types.MoveList = .{};
                    pos.generate_legal_moves(color, &legal);
                    if (legal.len == 0) {
                        return self.contempt_score();
                    }
                }
            }
        }

        var best_score = -hce.MateScore + @as(i32, @intCast(self.ply));
        var raw_eval = best_score;
        const entry = self.ttable.get(pos.hash);
        const tt_eval: i32 = if (entry) |found| self.table_score(found) else 0;
        if (!in_check) {
            raw_eval = hce.evaluate_mode(pos, color, mode);
            best_score = self.corrected_eval(pos, color, raw_eval);
            if (entry != null and bounds_eval(entry.?.flag, tt_eval, best_score)) best_score = tt_eval;

            if (best_score >= beta) {
                return static_fail_high(beta, best_score);
            }
            if (best_score > alpha) {
                alpha = best_score;
            }
        }

        var hashmove = types.Move.empty();
        var best_move = types.Move.empty();

        if (entry != null) {
            hashmove = entry.?.bestmove;
            switch (entry.?.flag) {
                .Exact => return tt_eval,
                .Lower => if (tt_eval >= beta) return tt_eval,
                .Upper => if (tt_eval <= alpha) return tt_eval,
                else => {},
            }
        }

        if (contempt == 0) {
            if (in_check) {
                pos.generate_legal_moves(color, &movelist);
                if (movelist.len == 0) {
                    return -hce.MateScore + @as(i32, @intCast(self.ply));
                }
            } else {
                pos.generate_q_moves(color, &movelist);
            }
        }

        var picker: movepick.MovePicker = undefined;
        const check_squares: position.Position.CheckSquares = if (in_check) pos.check_squares(color) else @splat(0);
        const exchange_margin = if (in_check) parameters.MovepickSEEMargin else @min(parameters.MovepickSEEMargin, parameters.QSSEEMargin);
        picker.context.set(self, pos, hashmove, &check_squares, exchange_margin, false);
        picker.init(&movelist);

        while (picker.next()) |move| {
            const is_capture = move.is_capture();

            if (!in_check and is_capture) {
                if (!picker.current_is_winning_capture()) {
                    if (only_captures(picker.unpicked())) {
                        break;
                    }
                    continue;
                }
                // The picker does not evaluate the exchange of these two.
                if ((move.to_u16() == hashmove.to_u16() or move.get_flags() == .EN_PASSANT) and !see.see_threshold(pos, move, -parameters.QSSEEMargin)) {
                    continue;
                }
            }

            self.prefetch_child(pos, move);

            self.move_history[self.ply] = move;
            self.moved_piece_history[self.ply] = pos.mailbox[move.from];
            self.ply += 1;
            pos.play_move(color, move);
            self.hash_history.append(pos.hash) catch unreachable;
            const score = -self.quiescence_search(pos, opp_color, mode, -beta, -alpha);
            self.ply -= 1;
            pos.undo_move(color, move);
            _ = self.hash_history.pop();

            if (self.time_stop) {
                return 0;
            }

            if (score > best_score) {
                best_score = score;
                if (score > alpha) {
                    best_move = move;
                    if (score >= beta) {
                        self.qsearch_store(pos, best_score, raw_eval, best_move, tt.Bound.Lower);
                        return if (self.tt_store_is_ambiguous(best_score, tt.Bound.Lower))
                            best_score
                        else
                            beta;
                    }

                    alpha = score;
                }
            }
        }

        if (best_move.to_u16() != 0) {
            self.qsearch_store(pos, best_score, raw_eval, best_move, tt.Bound.Upper);
        }

        return best_score;
    }
};

test "contempt only reinterprets exact TT zero" {
    const old_contempt = contempt;
    defer contempt = old_contempt;

    var s: Searcher = undefined;
    s.ply = 0;

    contempt = 0;
    try std.testing.expectEqual(@as(i32, 0), s.tt_score(0, tt.Bound.Exact));

    contempt = 100;
    try std.testing.expectEqual(@as(i32, -100), s.tt_score(0, tt.Bound.Exact));
    try std.testing.expectEqual(@as(i32, 0), s.tt_score(0, tt.Bound.Lower));
    try std.testing.expectEqual(@as(i32, 0), s.tt_score(0, tt.Bound.Upper));
    try std.testing.expectEqual(@as(i32, 23), s.tt_score(23, tt.Bound.Exact));

    s.ply = 1;
    try std.testing.expectEqual(@as(i32, 100), s.tt_score(0, tt.Bound.Exact));
}

test "contempt skips numerically ambiguous generic TT stores" {
    const old_contempt = contempt;
    defer contempt = old_contempt;

    var s: Searcher = undefined;
    s.ply = 0;

    contempt = 0;
    try std.testing.expect(!s.tt_store_is_ambiguous(-100, tt.Bound.Exact));
    try std.testing.expect(!s.tt_store_is_ambiguous(0, tt.Bound.Exact));

    contempt = 100;
    try std.testing.expect(s.tt_store_is_ambiguous(-100, tt.Bound.Exact));
    try std.testing.expect(s.tt_store_is_ambiguous(-100, tt.Bound.Lower));
    try std.testing.expect(s.tt_store_is_ambiguous(0, tt.Bound.Exact));
    try std.testing.expect(!s.tt_store_is_ambiguous(0, tt.Bound.Lower));
    try std.testing.expect(!s.tt_store_is_ambiguous(23, tt.Bound.Exact));
}

const InfoLineCase = struct {
    pos: position.Position,
    line: RootLine,

    const STATS = InfoStats{ .nodes = 10, .nps = 20, .hashfull = 3, .tbhits = 0, .time_ms = 500 };
    const STATS_AND_PV = " nodes 10 nps 20 hashfull 3 tbhits 0 time 500 pv e2e4" ++ LINE_ENDING;

    fn init(self: *InfoLineCase, score: i32) void {
        self.pos.uci_chess960 = false;
        self.pos.castling = .{};
        self.pos.start_ply = 0;
        self.pos.game_ply = 24;
        self.pos.history[self.pos.game_ply].fifty = 0;
        @memset(&self.pos.piece_bitboards, 0);
        self.line = .{ .score = score, .depth = 9, .seldepth = 12, .pv_len = 1 };
        self.line.pv[0] = types.Move.new_from_to(.e2, .e4);
    }

    fn print(self: *const InfoLineCase, buffer: []u8, multipv: usize, bound: ScoreBound) []const u8 {
        var w = std.Io.Writer.fixed(buffer);
        print_line(&w, &self.pos, &self.line, multipv, bound, STATS);
        return w.buffered();
    }
};

/// 42 without pieces on the board, in the units of the win-rate model: 42 * 700 / 860.
const BARE_KINGS_42 = 34;

test "aspiration window: an edge is opened by a decided score or beyond every evaluation" {
    try std.testing.expectEqual(@as(i32, -112), widened_edge(-112, -150, -hce.MateScore));
    try std.testing.expectEqual(@as(i32, 112), widened_edge(112, 150, hce.MateScore));
    for ([_]i32{ hce.MateScore - 9, TB_WIN_SCORE - 9 }) |decided| {
        try std.testing.expectEqual(-hce.MateScore, widened_edge(288, -decided, -hce.MateScore));
        try std.testing.expectEqual(hce.MateScore, widened_edge(-288, decided, hce.MateScore));
    }
    try std.testing.expectEqual(-hce.MateScore, widened_edge(-FARTHEST_WINDOW_EDGE - 1, -900, -hce.MateScore));
    try std.testing.expectEqual(hce.MateScore, widened_edge(FARTHEST_WINDOW_EDGE + 1, 900, hce.MateScore));
}

test "info line: a score is shown in the units of the win-rate model, a mate and a tablebase win as they are" {
    if (wdl_model.SCORE_UNITS == .search) return error.SkipZigTest;
    const pos = try std.testing.allocator.create(position.Position);
    defer std.testing.allocator.destroy(pos);
    pos.init();
    defer pos.deinit();
    pos.set_fen(types.DEFAULT_FEN);
    try std.testing.expectEqual(@as(i32, 909), shown_score(pos, 860));
    try std.testing.expectEqual(@as(i32, -909), shown_score(pos, -860));
    try std.testing.expectEqual(@as(i32, TB_SCORE_FLOOR - 1), shown_score(pos, TB_SCORE_FLOOR - 1));
    for ([_]i32{ TB_WIN_SCORE - 7, 7 - TB_WIN_SCORE, hce.MateScore - 3, 0 }) |score| {
        try std.testing.expectEqual(score, shown_score(pos, score));
    }
    pos.set_fen("4k3/pppppppp/8/8/8/8/PPPPPPPP/4K3 w - - 0 1");
    try std.testing.expectEqual(@as(i32, 700), shown_score(pos, 860));
    pos.set_fen("4k3/pppppppp/8/8/8/8/PPPPPPPP/4K3 w - - 60 90");
    try std.testing.expectEqual(@as(i32, 400), shown_score(pos, 560));
    pos.set_fen("4k3/pppppppp/8/8/8/8/PPPPPPPP/4K3 w - - 65535 90");
    try std.testing.expectEqual(@as(i32, 200), shown_score(pos, 360));
}

test "info line: the bound follows the score, and follows wdl when wdl is shown, as Stockfish prints them" {
    const old_show_wdl = wdl_model.show_wdl;
    defer wdl_model.show_wdl = old_show_wdl;

    var case: InfoLineCase = undefined;
    case.init(42);
    var buf: [256]u8 = undefined;
    var expected_buf: [256]u8 = undefined;

    wdl_model.show_wdl = false;
    try std.testing.expectEqualStrings(
        std.fmt.comptimePrint("info depth 9 seldepth 12 multipv 1 score cp {} lowerbound", .{comptime uci_centipawns(BARE_KINGS_42)}) ++ InfoLineCase.STATS_AND_PV,
        case.print(&buf, 1, .lower),
    );
    try std.testing.expect(std.mem.find(u8, case.print(&buf, 2, .exact), std.fmt.comptimePrint("multipv 2 score cp {} nodes", .{comptime uci_centipawns(BARE_KINGS_42)})) != null);

    wdl_model.show_wdl = true;
    const p = wdl_model.predict(BARE_KINGS_42, case.pos.absolute_ply());
    var expected = std.Io.Writer.fixed(&expected_buf);
    try expected.print("info depth 9 seldepth 12 multipv 1 score cp {} wdl {} {} {} upperbound", .{ uci_centipawns(BARE_KINGS_42), p.win, p.draw, p.loss });
    try expected.writeAll(InfoLineCase.STATS_AND_PV);
    try std.testing.expectEqualStrings(expected.buffered(), case.print(&buf, 1, .upper));
}

test "info line: a tablebase score that lost two maximum plies in the transposition table is still reported as decisive" {
    const old_show_wdl = wdl_model.show_wdl;
    defer wdl_model.show_wdl = old_show_wdl;
    wdl_model.show_wdl = true;

    var case: InfoLineCase = undefined;
    case.init(TB_WIN_SCORE - 2 * MAX_PLY);
    var buf: [256]u8 = undefined;
    const won = wdl_model.decisive(case.line.score);
    var expected_buf: [64]u8 = undefined;
    var expected = std.Io.Writer.fixed(&expected_buf);
    try expected.print("score cp {} wdl {} {} {} nodes", .{ TB_UCI_SCORE - 2 * MAX_PLY, won.win, won.draw, won.loss });
    try std.testing.expect(std.mem.find(u8, case.print(&buf, 1, .exact), expected.buffered()) != null);
}

const WriteProbe = struct {
    interface: std.Io.Writer,
    writes: usize = 0,
    writes_ending_inside_a_line: usize = 0,

    fn init(buffer: []u8) WriteProbe {
        return .{ .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const probe: *WriteProbe = @fieldParentPtr("interface", w);
        var last_byte: ?u8 = if (w.end > 0) w.buffer[w.end - 1] else null;
        var consumed: usize = 0;
        for (data, 0..) |bytes, i| {
            const repeats = if (i == data.len - 1) splat else 1;
            if (bytes.len == 0 or repeats == 0) continue;
            last_byte = bytes[bytes.len - 1];
            consumed += bytes.len * repeats;
        }
        w.end = 0;
        if (last_byte) |byte| {
            probe.writes += 1;
            if (byte != '\n') probe.writes_ending_inside_a_line += 1;
        }
        return consumed;
    }
};

fn set_root_lines(s: *Searcher, line_count: usize, multi_pv: usize) void {
    s.multi_pv = multi_pv;
    s.line_count = line_count;
    for (s.lines[0..line_count]) |*line| {
        line.* = .{ .score = 42, .depth = 9, .seldepth = 12, .pv_len = 1 };
        line.pv[0] = types.Move.new_from_to(.e2, .e4);
    }
}

test "info lines: candidates searched beyond MultiPV for a limited strength are not reported" {
    var case: InfoLineCase = undefined;
    case.init(42);
    var s: Searcher = undefined;
    set_root_lines(&s, 7, 2);

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    s.report_iteration(&w, &case.pos, .exact, InfoLineCase.STATS);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, w.buffered(), LINE_ENDING));
    try std.testing.expect(std.mem.find(u8, w.buffered(), "multipv 2 ") != null);
    try std.testing.expect(std.mem.find(u8, w.buffered(), "multipv 3 ") == null);
}

test "info lines: every line of an iteration reaches the output as one whole write" {
    var case: InfoLineCase = undefined;
    case.init(42);
    var s: Searcher = undefined;
    const line_count = 12;
    set_root_lines(&s, line_count, line_count);

    var one_line_buf: [256]u8 = undefined;
    const line_len = case.print(&one_line_buf, 1, .exact).len;
    var buf: [256]u8 = undefined;
    try std.testing.expect(line_len <= buf.len and line_count * line_len > buf.len);

    var probe = WriteProbe.init(&buf);
    s.report_iteration(&probe.interface, &case.pos, .exact, InfoLineCase.STATS);
    try std.testing.expectEqual(@as(usize, 0), probe.writes_ending_inside_a_line);
    try std.testing.expectEqual(@as(usize, line_count), probe.writes);
}

test "uci score: tablebase scores map to the fixed band by plies to the win" {
    try std.testing.expectEqual(TB_UCI_SCORE - 7, uci_centipawns(TB_WIN_SCORE - 7));
    try std.testing.expectEqual(7 - TB_UCI_SCORE, uci_centipawns(7 - TB_WIN_SCORE));
    try std.testing.expect(uci_centipawns(3000) < uci_centipawns(TB_WIN_SCORE - MAX_PLY));
}

test "uci score: a tablebase score keeps the fixed band after losing two maximum plies in the transposition table" {
    const round_tripped = TB_WIN_SCORE - 2 * MAX_PLY;
    try std.testing.expectEqual(TB_UCI_SCORE - 2 * MAX_PLY, uci_centipawns(round_tripped));
    try std.testing.expectEqual(2 * MAX_PLY - TB_UCI_SCORE, uci_centipawns(-round_tripped));
    try std.testing.expectEqual(wdl_model.normalized(round_tripped - 1), uci_centipawns(round_tripped - 1));
}
