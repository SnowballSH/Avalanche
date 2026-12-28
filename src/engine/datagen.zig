//! See docs/DATAGEN.md.

const std = @import("std");
const platform = @import("../platform.zig");
const types = @import("../chess/types.zig");
const utils = @import("../chess/utils.zig");
const position = @import("../chess/position.zig");
const hce = @import("hce.zig");
const search = @import("search.zig");
const see = @import("see.zig");
const tt = @import("tt.zig");
const options = @import("datagen/options.zig");
const adjudicator = @import("datagen/adjudicator.zig");
const viriformat = @import("datagen/viriformat.zig");

pub const Format = options.Format;

const DRAWN_AFTER_PLY: usize = 500;
const LONGEST_GAME_PLIES = @max(options.MAX_RANDOM_PLIES, DRAWN_AFTER_PLY + 1) + 1;

comptime {
    if (LONGEST_GAME_PLIES > position.MAX_HISTORY_PLY) {
        @compileError("a datagen game must fit position.MAX_HISTORY_PLY: a position and a searcher's key history hold that many game plies before a search");
    }
}

pub const Summary = struct {
    positions: u64 = 0,
    games: u64 = 0,
    white_wins: u64 = 0,
    draws: u64 = 0,
    black_wins: u64 = 0,
    discarded_games: u64 = 0,
    seconds: f64 = 0,
    seed: u64 = 0,
    /// 1024ths of the network's output in the recorded scores, before the fifty-move counter.
    network_scale: i32 = hce.DEFAULT_NETWORK_SCALE,
    raw_eval: bool = false,
};

pub const Output = struct {
    file: std.Io.File,
    lock: std.Io.Mutex = .init,
    totals: Summary = .{},
    positions_target: u64,
    stop: std.atomic.Value(bool) = .init(false),

    const WRITE_BUFFER_SIZE = 8192;

    fn write_game(self: *Output, parts: []const []const u8, positions: u64, outcome: adjudicator.Outcome) !void {
        self.lock.lockUncancelable(platform.io);
        defer self.lock.unlock(platform.io);

        var buffer: [WRITE_BUFFER_SIZE]u8 = undefined;
        var file_writer = self.file.writerStreaming(platform.io, &buffer);
        for (parts) |part| try file_writer.interface.writeAll(part);
        try file_writer.interface.flush();

        self.totals.positions += positions;
        self.totals.games += 1;
        switch (outcome) {
            .white_win => self.totals.white_wins += 1,
            .draw => self.totals.draws += 1,
            .black_win => self.totals.black_wins += 1,
        }
        if (self.positions_target != 0 and self.totals.positions >= self.positions_target) {
            self.stop.store(true, .release);
        }
    }

    fn record_discarded_game(self: *Output) void {
        self.lock.lockUncancelable(platform.io);
        defer self.lock.unlock(platform.io);
        self.totals.discarded_games += 1;
    }

    fn stopped(self: *Output) bool {
        return self.stop.load(.acquire);
    }
};

pub const DatagenConfig = struct {
    format: Format = .viri,
    soft_nodes: u64 = 10000,
    hard_node_multiplier: u64 = 8,
    random_plies_min: u64 = 8,
    random_plies_range: u64 = 3,
    book_random_plies_min: u64 = 0,
    book_random_plies_range: u64 = 3,
    random_move_see_threshold: i32 = -200,
    datagen_tt_mb: u64 = 4,
    opening_reject_threshold: i32 = 600,
    thresholds: adjudicator.Thresholds = .{},
    positions_target: u64 = 0,
    raw_eval: bool = false,
    max_consecutive_discards: u64 = 10_000,

    pub fn hard_nodes(self: DatagenConfig) u64 {
        return self.soft_nodes * self.hard_node_multiplier;
    }

    pub fn from_options(o: options.Options) DatagenConfig {
        return .{
            .format = o.format,
            .soft_nodes = o.soft_nodes,
            .hard_node_multiplier = o.hard_multiplier,
            .random_plies_min = o.plies.min,
            .random_plies_range = o.plies.range,
            .book_random_plies_min = o.book_plies.min,
            .book_random_plies_range = o.book_plies.range,
            .random_move_see_threshold = o.random_see,
            .datagen_tt_mb = o.tt_mb,
            .positions_target = o.positions,
            .raw_eval = o.raw_eval,
        };
    }
};

const ChessBoard = extern struct {
    occ: u64,
    pcs: [16]u8,
    score: i16,
    result: u8,
    ksq: u8,
    opp_ksq: u8,
    extra: [3]u8,
};

comptime {
    if (@sizeOf(ChessBoard) != 32) @compileError("ChessBoard must be 32 bytes");
}

const PendingRecord = struct {
    board: ChessBoard,
    mover: types.Color,
};

fn pos_to_chessboard(pos: *position.Position, white_relative_score: i32) PendingRecord {
    const stm = pos.turn;

    const w_pawn = pos.piece_bitboards[types.Piece.WHITE_PAWN.index()];
    const w_knight = pos.piece_bitboards[types.Piece.WHITE_KNIGHT.index()];
    const w_bishop = pos.piece_bitboards[types.Piece.WHITE_BISHOP.index()];
    const w_rook = pos.piece_bitboards[types.Piece.WHITE_ROOK.index()];
    const w_queen = pos.piece_bitboards[types.Piece.WHITE_QUEEN.index()];
    const w_king = pos.piece_bitboards[types.Piece.WHITE_KING.index()];
    const b_pawn = pos.piece_bitboards[types.Piece.BLACK_PAWN.index()];
    const b_knight = pos.piece_bitboards[types.Piece.BLACK_KNIGHT.index()];
    const b_bishop = pos.piece_bitboards[types.Piece.BLACK_BISHOP.index()];
    const b_rook = pos.piece_bitboards[types.Piece.BLACK_ROOK.index()];
    const b_queen = pos.piece_bitboards[types.Piece.BLACK_QUEEN.index()];
    const b_king = pos.piece_bitboards[types.Piece.BLACK_KING.index()];

    var white_occ = w_pawn | w_knight | w_bishop | w_rook | w_queen | w_king;
    var black_occ = b_pawn | b_knight | b_bishop | b_rook | b_queen | b_king;

    var piece_bbs: [6]u64 = .{
        w_pawn | b_pawn,
        w_knight | b_knight,
        w_bishop | b_bishop,
        w_rook | b_rook,
        w_queen | b_queen,
        w_king | b_king,
    };

    if (stm == types.Color.Black) {
        white_occ = @byteSwap(white_occ);
        black_occ = @byteSwap(black_occ);
        for (&piece_bbs) |*bb| {
            bb.* = @byteSwap(bb.*);
        }
    }

    const friendly_occ = if (stm == types.Color.White) white_occ else black_occ;
    const enemy_occ = if (stm == types.Color.White) black_occ else white_occ;
    const occ = friendly_occ | enemy_occ;

    var pcs: [16]u8 = @splat(0);
    var idx: usize = 0;
    var occ_iter = occ;
    while (occ_iter != 0) {
        const sq_bit = occ_iter & (~occ_iter +% 1);
        occ_iter &= occ_iter - 1;

        const color_bits: u8 = if ((sq_bit & enemy_occ) != 0) 8 else 0;

        var piece_type: u8 = 0;
        for (piece_bbs, 0..) |bb, pt| {
            if ((sq_bit & bb) != 0) {
                piece_type = @as(u8, @intCast(pt));
                break;
            }
        }

        const nibble = color_bits | piece_type;
        pcs[idx / 2] |= nibble << @as(u3, @intCast(4 * (idx & 1)));
        idx += 1;
    }

    const our_king_sq: u8 = blk: {
        const kb = if (stm == types.Color.White) w_king else @byteSwap(b_king);
        break :blk @as(u8, @intCast(@ctz(kb)));
    };
    const opp_king_sq: u8 = blk: {
        const kb = if (stm == types.Color.White) b_king else @byteSwap(w_king);
        break :blk @as(u8, @intCast(@ctz(kb))) ^ 56;
    };

    const clamped = viriformat.clamp_eval(white_relative_score);
    const score: i16 = if (stm == types.Color.White) clamped else -clamped;

    return PendingRecord{
        .board = ChessBoard{
            .occ = occ,
            .pcs = pcs,
            .score = score,
            .result = 0,
            .ksq = our_king_sq,
            .opp_ksq = opp_king_sq,
            .extra = .{ 0, 0, 0 },
        },
        .mover = stm,
    };
}

pub const Worker = struct {
    id: u64,
    timer: types.Timer,
    count: u64,
    game_count: u64,
    searchers: [2]search.Searcher,
    ttables: [2]*tt.TranspositionTable,
    output: *Output,
    failure: ?anyerror = null,
    prng: utils.PRNG,
    openings: ?[]const []const u8,
    config: DatagenConfig,

    pub fn new(output: *Output, seed: u128, id: u64, openings: ?[]const []const u8, config: DatagenConfig) !Worker {
        const white_tt = try create_table(config.datagen_tt_mb);
        errdefer destroy_table(white_tt);
        const black_tt = try create_table(config.datagen_tt_mb);

        return Worker{
            .id = id,
            .timer = undefined,
            .count = 0,
            .game_count = 0,
            .searchers = .{
                new_searcher(config, white_tt),
                new_searcher(config, black_tt),
            },
            .ttables = .{ white_tt, black_tt },
            .output = output,
            .prng = utils.PRNG.new(seed),
            .openings = openings,
            .config = config,
        };
    }

    pub fn deinit(self: *Worker) void {
        for (&self.searchers) |*s| {
            s.deinit();
        }
        for (self.ttables) |table| destroy_table(table);
    }

    fn create_table(mb: u64) !*tt.TranspositionTable {
        const table = try platform.allocator.create(tt.TranspositionTable);
        errdefer platform.allocator.destroy(table);
        table.* = tt.TranspositionTable.new();
        table.reset(mb);
        if (table.data.len == 0) return error.OutOfMemory;
        return table;
    }

    fn destroy_table(table: *tt.TranspositionTable) void {
        table.deinit();
        platform.allocator.destroy(table);
    }

    fn new_searcher(config: DatagenConfig, table: *tt.TranspositionTable) search.Searcher {
        var s = search.Searcher.new();
        s.max_millis = 999999999;
        s.ideal_time = 999999999;
        s.max_nodes = config.hard_nodes();
        s.soft_max_nodes = config.soft_nodes;
        s.min_depth = 1;
        s.silent_output = true;
        s.ttable = table;
        return s;
    }

    const SearchResult = struct {
        score: i32,
        best_move: types.Move,
    };

    fn active_searcher(self: *Worker, turn: types.Color) *search.Searcher {
        return &self.searchers[@as(usize, @backingInt(turn))];
    }

    fn reset_search_state_for_game(self: *Worker, pos: *position.Position) void {
        for (&self.searchers) |*s| {
            s.reset_heuristics(true);
            @atomicStore(bool, &s.shared.stop, false, .monotonic);
            s.time_stop = false;
            s.force_thinking = false;
            s.hash_history.clear();
            s.hash_history.append(pos.hash) catch unreachable;
            s.ttable.do_age();
        }
    }

    fn note_game_position(self: *Worker, pos: *position.Position) void {
        for (&self.searchers) |*s| {
            s.hash_history.append(pos.hash) catch unreachable;
        }
    }

    fn is_current_position_draw(self: *Worker, pos: *position.Position) bool {
        return self.active_searcher(pos.turn).is_draw(pos, true);
    }

    fn completed_no_iteration(searcher: *const search.Searcher) bool {
        return searcher.line_count == 0;
    }

    fn search_position(self: *Worker, pos: *position.Position) !SearchResult {
        var s = self.active_searcher(pos.turn);
        s.time_stop = false;
        s.force_thinking = false;
        s.exact_scores_only = true;
        @atomicStore(bool, &s.shared.stop, false, .monotonic);

        const score: i32 = switch (pos.turn) {
            inline else => |turn| switch (self.config.raw_eval) {
                inline else => |raw| s.iterative_deepening_mode(pos, turn, if (raw) .raw else .scaled, null),
            },
        };
        if (completed_no_iteration(s)) return error.NodeBudgetBelowDepthOne;
        const white_score = if (pos.turn == types.Color.White) score else -score;

        @atomicStore(bool, &s.shared.stop, false, .monotonic);
        s.time_stop = false;
        s.force_thinking = false;

        return .{
            .score = white_score,
            .best_move = s.best_move,
        };
    }

    fn play_move(pos: *position.Position, move: types.Move) void {
        if (pos.turn == types.Color.White) {
            pos.play_move(types.Color.White, move);
        } else {
            pos.play_move(types.Color.Black, move);
        }
    }

    fn random_ply_count(self: *Worker, using_book: bool) usize {
        const min = if (using_book) self.config.book_random_plies_min else self.config.random_plies_min;
        const range = if (using_book) self.config.book_random_plies_range else self.config.random_plies_range;
        const extra = if (range == 0) 0 else self.prng.rand64() % range;
        return @as(usize, @intCast(min + extra));
    }

    fn random_move_passes(self: *Worker, pos: *position.Position, move: types.Move) bool {
        const flags = move.get_flags();
        if (flags == types.MoveFlags.OO or flags == types.MoveFlags.OOO or flags == types.MoveFlags.EN_PASSANT or move.is_promotion()) {
            return true;
        }
        return see.see_threshold(pos, move, self.config.random_move_see_threshold);
    }

    fn pick_random_opening_move(self: *Worker, pos: *position.Position, moves: []const types.Move) types.Move {
        const fallback_index = @as(usize, @intCast(self.prng.rand64() % @as(u64, @intCast(moves.len))));
        const fallback = moves[fallback_index];

        var accepted: u64 = 0;
        var chosen = types.Move.empty();
        for (moves) |move| {
            if (!self.random_move_passes(pos, move)) continue;
            accepted += 1;
            if (self.prng.rand64() % accepted == 0) {
                chosen = move;
            }
        }

        return if (chosen.to_u16() != 0) chosen else fallback;
    }

    const GameFate = enum { written, discarded };

    pub fn play_viri_game(self: *Worker) !GameFate {
        var pos: position.Position = undefined;
        pos.init();
        defer pos.deinit();

        const using_book = self.openings != null;
        if (self.openings) |openings| {
            const line = openings[self.prng.rand64() % openings.len];
            pos.set_fen(line);
        } else {
            pos.set_fen(types.DEFAULT_FEN);
        }

        self.reset_search_state_for_game(&pos);

        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();

        var move_scores: std.ArrayList(viriformat.MoveScorePair) = try .initCapacity(arena.allocator(), 256);

        var outcome: adjudicator.Outcome = .draw;
        var adjudication = adjudicator.Adjudicator.init(self.config.thresholds);
        var ply: usize = 0;
        const cfg = self.config;

        const random_plies = self.random_ply_count(using_book);

        var initial_board: ?viriformat.PackedBoard = null;

        while (true) : (ply += 1) {
            const movelist = pos.legal_moves();
            const in_check = if (pos.turn == types.Color.White) pos.in_check(types.Color.White) else pos.in_check(types.Color.Black);
            if (adjudicator.terminal(movelist.len, in_check, pos.turn, self.is_current_position_draw(&pos))) |ended| {
                outcome = ended;
                break;
            }

            if (ply < random_plies) {
                const move = self.pick_random_opening_move(&pos, movelist.items());
                play_move(&pos, move);
                self.note_game_position(&pos);
                continue;
            }

            var opening_search: ?SearchResult = null;
            if (initial_board == null) {
                const screened = try self.search_position(&pos);
                if (screened.score > cfg.opening_reject_threshold or screened.score < -cfg.opening_reject_threshold) {
                    return .discarded;
                }
                initial_board = viriformat.PackedBoard.pack(&pos, screened.score);
                opening_search = screened;
            }

            const result = opening_search orelse try self.search_position(&pos);
            const white_score = result.score;
            const best_move = result.best_move;

            try move_scores.append(arena.allocator(), .{
                .move = viriformat.encode_move(best_move),
                .score = viriformat.clamp_eval(white_score),
            });

            play_move(&pos, best_move);
            self.note_game_position(&pos);

            if (adjudication.observe(white_score, ply)) |adjudicated| {
                outcome = adjudicated;
                break;
            }

            if (ply > DRAWN_AFTER_PLY) {
                outcome = .draw;
                break;
            }
        }

        if (initial_board == null or move_scores.items.len == 0) return .discarded;

        var board = initial_board.?;
        board.wdl = @backingInt(outcome);

        try self.output.write_game(
            &.{ std.mem.asBytes(&board), std.mem.sliceAsBytes(move_scores.items), std.mem.asBytes(&viriformat.TERMINATOR) },
            move_scores.items.len,
            outcome,
        );
        self.count += move_scores.items.len;
        self.game_count += 1;
        return .written;
    }

    pub fn play_bullet_game(self: *Worker) !GameFate {
        var pos: position.Position = undefined;
        pos.init();
        defer pos.deinit();

        const using_book = self.openings != null;
        if (self.openings) |openings| {
            const line = openings[self.prng.rand64() % openings.len];
            pos.set_fen(line);
        } else {
            pos.set_fen(types.DEFAULT_FEN);
        }

        self.reset_search_state_for_game(&pos);

        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();

        var records: std.ArrayList(PendingRecord) = try .initCapacity(arena.allocator(), 128);

        var outcome: adjudicator.Outcome = .draw;
        var adjudication = adjudicator.Adjudicator.init(self.config.thresholds);
        var ply: usize = 0;
        const cfg = self.config;
        const random_plies = self.random_ply_count(using_book);

        while (true) : (ply += 1) {
            const movelist = pos.legal_moves();
            const in_check = if (pos.turn == types.Color.White) pos.in_check(types.Color.White) else pos.in_check(types.Color.Black);
            if (adjudicator.terminal(movelist.len, in_check, pos.turn, self.is_current_position_draw(&pos))) |ended| {
                outcome = ended;
                break;
            }

            if (ply < random_plies) {
                const move = self.pick_random_opening_move(&pos, movelist.items());
                play_move(&pos, move);
                self.note_game_position(&pos);
                continue;
            }

            const result = try self.search_position(&pos);
            const white_score = result.score;

            if (ply == random_plies and (white_score > cfg.opening_reject_threshold or white_score < -cfg.opening_reject_threshold)) {
                break;
            }

            const best_move = result.best_move;

            const min_record_ply: usize = if (using_book) 8 else 16;
            const should_record = ply > min_record_ply and !in_check and
                !best_move.is_capture() and !best_move.is_promotion() and
                white_score > -2000 and white_score < 2000;

            var pending: ?PendingRecord = null;
            if (should_record) {
                pending = pos_to_chessboard(&pos, white_score);
            }

            play_move(&pos, best_move);
            self.note_game_position(&pos);

            const gave_check = if (pos.turn == types.Color.White) pos.in_check(types.Color.White) else pos.in_check(types.Color.Black);
            if (pending != null and !gave_check) {
                try records.append(arena.allocator(), pending.?);
            }

            if (adjudication.observe(white_score, ply)) |adjudicated| {
                outcome = adjudicated;
                break;
            }

            if (ply > DRAWN_AFTER_PLY) {
                outcome = .draw;
                break;
            }
        }

        if (records.items.len == 0) return .discarded;

        const boards = try arena.allocator().alloc(ChessBoard, records.items.len);
        for (boards, records.items) |*board, record| {
            board.* = record.board;
            board.result = @backingInt(outcome.relative_to(record.mover));
        }

        try self.output.write_game(&.{std.mem.sliceAsBytes(boards)}, boards.len, outcome);
        self.count += records.items.len;
        self.game_count += 1;
        return .written;
    }

    fn run(self: *Worker) void {
        self.run_games() catch |err| {
            self.failure = err;
            self.output.stop.store(true, .release);
        };
    }

    pub fn run_games(self: *Worker) !void {
        self.timer = types.Timer.start();
        var consecutive_discards: u64 = 0;
        while (!self.output.stopped()) {
            const fate = switch (self.config.format) {
                .viri => try self.play_viri_game(),
                .bullet => try self.play_bullet_game(),
            };
            switch (fate) {
                .written => {
                    consecutive_discards = 0;
                    if (self.game_count % PROGRESS_INTERVAL_GAMES == 0) self.print_progress();
                },
                .discarded => {
                    self.output.record_discarded_game();
                    consecutive_discards += 1;
                    if (consecutive_discards == self.config.max_consecutive_discards) return error.NoUsableOpening;
                },
            }
        }
    }

    const PROGRESS_INTERVAL_GAMES = 50;

    fn print_progress(self: *const Worker) void {
        const elapsed = @as(f64, @floatFromInt(self.timer.read())) / std.time.ns_per_s;
        const pps = @as(f64, @floatFromInt(self.count)) / elapsed;
        const gps = @as(f64, @floatFromInt(self.game_count)) / elapsed;

        std.debug.print("id {}: {} games, {} pos, {d:.0} pos/s, {d:.2} games/s\n", .{ self.id, self.game_count, self.count, pps, gps });
    }
};

pub fn explain(failure: anyerror) []const u8 {
    return switch (failure) {
        error.NoUsableOpening => "too many consecutive openings were rejected by the first search or left nothing to record",
        error.NodeBudgetBelowDepthOne => "the hard node limit ended a search before depth 1 completed; raise nodes= or hardmult=",
        else => "",
    };
}

pub fn thread_seed(run_seed: u64, thread: usize) u128 {
    var state = run_seed ^ (@as(u64, thread) *% 0x9E3779B97F4A7C15);
    const low = splitmix64(&state);
    const high = splitmix64(&state);
    const seed = @as(u128, low) | (@as(u128, high) << 64);
    return if (seed == 0) 1 else seed;
}

fn splitmix64(state: *u64) u64 {
    state.* +%= 0x9E3779B97F4A7C15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

pub const DEFAULT_OUTPUT_PATH_CAPACITY = 64;

pub fn default_output_path(buf: *[DEFAULT_OUTPUT_PATH_CAPACITY]u8, seed: u64, format: Format) []const u8 {
    const pattern = "data_{x:0>16}{s}";
    comptime {
        for (std.enums.values(Format)) |any_format| {
            std.debug.assert(std.fmt.count(pattern, .{ std.math.maxInt(u64), any_format.extension() }) <= DEFAULT_OUTPUT_PATH_CAPACITY);
        }
    }
    return std.mem.print(buf, pattern, .{ seed, format.extension() }) catch unreachable;
}

pub const Datagen = struct {
    output: Output = undefined,
    seed: u64,
    workers: std.ArrayList(Worker) = .empty,
    openings: ?[]const []const u8 = null,
    config: DatagenConfig,
    timer: types.Timer = undefined,
    output_failure: ?anyerror = null,
    prints_settings: bool = false,

    pub fn new(config: DatagenConfig, seed: u64) Datagen {
        return .{ .seed = seed, .config = config };
    }

    pub fn deinit(self: *Datagen) void {
        for (self.workers.items) |*worker| worker.deinit();
        self.workers.deinit(platform.allocator);
    }

    pub fn summary(self: *const Datagen) Summary {
        var s = self.output.totals;
        s.seed = self.seed;
        s.raw_eval = self.config.raw_eval;
        if (s.raw_eval) s.network_scale = 1024;
        s.seconds = @as(f64, @floatFromInt(self.timer.read())) / std.time.ns_per_s;
        return s;
    }

    pub fn start(self: *Datagen, num_threads: usize, out_path: []const u8) !void {
        self.generate(num_threads, out_path) catch |failure| {
            switch (failure) {
                error.WorkerFailed => self.print_worker_failures(),
                error.OutputNotCreated => std.debug.print("datagen: cannot write '{s}': {s}\n", .{ out_path, @errorName(self.output_failure.?) }),
                else => std.debug.print("datagen: cannot start workers: {s}\n", .{@errorName(failure)}),
            }
            return failure;
        };
    }

    fn print_worker_failures(self: *const Datagen) void {
        for (self.workers.items) |worker| {
            const failure = worker.failure orelse continue;
            const explanation = explain(failure);
            std.debug.print("datagen: worker {} failed: {s}{s}{s}\n", .{ worker.id, @errorName(failure), if (explanation.len > 0) ": " else "", explanation });
        }
    }

    pub fn generate(self: *Datagen, num_threads: usize, out_path: []const u8) !void {
        const file = std.Io.Dir.cwd().createFile(platform.io, out_path, .{ .read = true, .exclusive = true }) catch |failure| {
            self.output_failure = failure;
            return error.OutputNotCreated;
        };
        defer file.close(platform.io);
        if (self.prints_settings) self.print_banner(num_threads, out_path);
        self.output = .{ .file = file, .positions_target = self.config.positions_target };
        self.timer = types.Timer.start();

        const contempt = search.contempt;
        defer search.contempt = contempt;
        if (self.config.raw_eval) search.contempt = 0;

        try self.workers.ensureTotalCapacity(platform.allocator, num_threads);
        for (0..num_threads) |th| {
            self.workers.appendAssumeCapacity(try Worker.new(&self.output, thread_seed(self.seed, th), th, self.openings, self.config));
        }

        try self.run_workers();
        for (self.workers.items) |worker| {
            if (worker.failure != null) return error.WorkerFailed;
        }
    }

    fn run_workers(self: *Datagen) !void {
        var threads: std.ArrayList(std.Thread) = .empty;
        defer threads.deinit(platform.allocator);
        try threads.ensureTotalCapacity(platform.allocator, self.workers.items.len);

        defer for (threads.items) |thread| thread.join();
        errdefer self.output.stop.store(true, .release);
        for (self.workers.items) |*worker| {
            threads.appendAssumeCapacity(try std.Thread.spawn(.{ .stack_size = search.SEARCH_STACK_SIZE }, Worker.run, .{worker}));
        }
    }

    /// Called once the output file exists: scripts/datagen.sh keeps this text next to the file it names.
    fn print_banner(self: *const Datagen, num_threads: usize, out_path: []const u8) void {
        const c = self.config;
        const plies_max = c.random_plies_min + c.random_plies_range -| 1;
        const book_plies_max = c.book_random_plies_min + c.book_random_plies_range -| 1;
        std.debug.print("=== Avalanche Datagen ===\n", .{});
        std.debug.print("Format:    {s}\n", .{if (c.format == .viri) "viriformat binpack" else "bulletformat"});
        std.debug.print("Nodes:     {} soft, {} hard\n", .{ c.soft_nodes, c.hard_nodes() });
        std.debug.print("Opening:   {}-{} plies, book {}-{} plies, SEE >= {}\n", .{ c.random_plies_min, plies_max, c.book_random_plies_min, book_plies_max, c.random_move_see_threshold });
        std.debug.print("Eval:      {s}\n", .{if (c.raw_eval) "raw network output (raweval=true)" else std.fmt.comptimePrint("network output scaled by {d}/1024 (raweval=false)", .{hce.DEFAULT_NETWORK_SCALE})});
        std.debug.print("TT:        {} MB per side per worker\n", .{c.datagen_tt_mb});
        std.debug.print("Threads:   {}\n", .{num_threads});
        std.debug.print("Positions: {}\n", .{c.positions_target});
        std.debug.print("Seed:      {x:0>16}\n", .{self.seed});
        std.debug.print("Output:    {s}\n", .{out_path});
        std.debug.print("=========================\n\n", .{});
    }
};
