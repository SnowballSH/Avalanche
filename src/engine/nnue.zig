const std = @import("std");
const platform = @import("../platform.zig");
const large_memory = platform.large_memory;
const builtin = @import("builtin");
pub const weights = @import("weights.zig");
const arch = @import("nnue/arch.zig");
const types = @import("../chess/types.zig");
const position = @import("../chess/position.zig");
const zobrist = @import("../chess/zobrist.zig");
const relations = @import("nnue/relations.zig");
const EvalCache = @import("nnue/eval_cache.zig").EvalCache;

const HALF_BUCKET_LAYOUT: [32]usize = .{
    0,  1,  2,  3,
    4,  5,  6,  7,
    8,  8,  9,  9,
    10, 10, 11, 11,
    12, 12, 13, 13,
    12, 12, 13, 13,
    14, 14, 15, 15,
    14, 14, 15, 15,
};

const FILE_MIRROR: [8]usize = .{ 0, 1, 2, 3, 3, 2, 1, 0 };

pub const INPUT_BUCKET_LAYOUT: [64]usize = blk: {
    var layout: [64]usize = undefined;
    for (0..64) |idx| {
        layout[idx] = HALF_BUCKET_LAYOUT[(idx / 8) * 4 + FILE_MIRROR[idx % 8]];
    }
    break :blk layout;
};

inline fn king_square(pos: *const position.Position, color: types.Color) types.Square {
    const king = types.Piece.new(color, types.PieceType.King);
    const king_bb = pos.piece_bitboards[king.index()];
    const index = if (king_bb == 0) 0 else types.lsb(king_bb);
    return @as(types.Square, @fromBackingInt(@intCast(index)));
}

inline fn pov_square(sq: types.Square, comptime perspective: types.Color) usize {
    return if (perspective == types.Color.White) sq.index() else sq.index() ^ 56;
}

inline fn perspective_king_sq(pos: *const position.Position, comptime perspective: types.Color) usize {
    return pov_square(king_square(pos, perspective), perspective);
}

inline fn king_bucket_state(pos: *const position.Position, comptime perspective: types.Color) KingBucketState {
    if (comptime weights.NUM_INPUT_BUCKETS == 1) return .{};
    return KingBucketState.from_king(perspective_king_sq(pos, perspective));
}

inline fn king_mirror(king_pov: usize) bool {
    return king_pov & 7 > 3;
}

inline fn king_input_bucket(king_pov: usize) usize {
    return INPUT_BUCKET_LAYOUT[king_pov];
}

const KingBucketState = struct {
    first_row: usize = 0,
    bucket: u8 = 0,
    flip: u8 = 0,

    inline fn from_king(king_pov: usize) KingBucketState {
        const bucket = king_input_bucket(king_pov);
        return .{
            .first_row = bucket * arch.FEATURES_PER_BUCKET,
            .bucket = @intCast(bucket),
            .flip = if (king_mirror(king_pov)) 7 else 0,
        };
    }

    inline fn mirror_index(self: KingBucketState) usize {
        return @intFromBool(self.flip != 0);
    }

    inline fn same_slot(self: KingBucketState, other: KingBucketState) bool {
        return self.bucket == other.bucket and self.flip == other.flip;
    }
};

fn feature_row(
    piece: types.Piece,
    sq: types.Square,
    comptime perspective: types.Color,
    state: KingBucketState,
) usize {
    const code: usize = @backingInt(piece);
    const piece_offset = (code & 7) * arch.FEATURES_PER_PIECE;
    const color_offset = ((code >> 3) ^ @backingInt(perspective)) * arch.FEATURES_PER_COLOR;
    const oriented_sq = sq.index() ^ (if (perspective == types.Color.White) 0 else 56);
    const feature = (color_offset + piece_offset + oriented_sq) ^ state.flip;
    return state.first_row + feature;
}

const UPDATE_LANES: usize = 32;
const REFRESH_LANES: usize = 32;

const LINE_BYTES = 64;

const Perspective = [weights.HIDDEN_SIZE]i16;

const Lanes = @Vector(UPDATE_LANES, i16);
const RefreshLanes = @Vector(REFRESH_LANES, i16);

const WideRows = struct {
    const Row = *const [weights.HIDDEN_SIZE]i16;
    const LINE_LANES = LINE_BYTES / @sizeOf(i16);
    const ROW_LINES = weights.HIDDEN_SIZE / LINE_LANES;

    layer_1: *const @FieldType(weights.NNUEWeights, "layer_1"),

    inline fn at(self: WideRows, row: usize) Row {
        return self.layer_1[row * weights.HIDDEN_SIZE ..][0..weights.HIDDEN_SIZE];
    }

    inline fn row_lanes(row: Row, i: usize) RefreshLanes {
        return row[i..][0..REFRESH_LANES].*;
    }

    inline fn lanes(self: WideRows, row: usize, i: usize) Lanes {
        return self.layer_1[row * weights.HIDDEN_SIZE + i ..][0..UPDATE_LANES].*;
    }

    inline fn correct(_: WideRows, comptime _: bool, _: usize, _: *Perspective) void {}
    inline fn correct_both(_: WideRows, comptime _: bool, _: usize, _: *Perspective, _: *Perspective) void {}
};

const CompactRows = struct {
    const Row = *const [weights.HIDDEN_SIZE]i8;
    const LINE_LANES = LINE_BYTES / @sizeOf(i8);
    /// One more than the weights take: the corrections start there.
    const ROW_LINES = weights.HIDDEN_SIZE / LINE_LANES + 1;

    rows: @typeInfo(@TypeOf(weights.compact)).optional.child,

    inline fn at(self: CompactRows, row: usize) Row {
        return &self.rows[row].low;
    }

    inline fn row_lanes(row: Row, i: usize) RefreshLanes {
        return @as(@Vector(REFRESH_LANES, i8), row[i..][0..REFRESH_LANES].*);
    }

    inline fn lanes(self: CompactRows, row: usize, i: usize) Lanes {
        return @as(@Vector(UPDATE_LANES, i8), self.rows[row].low[i..][0..UPDATE_LANES].*);
    }

    inline fn correct(self: CompactRows, comptime added: bool, row: usize, accumulator: *Perspective) void {
        self.rows[row].correct(added, accumulator);
    }

    inline fn correct_both(self: CompactRows, comptime added: bool, row: usize, cached: *Perspective, copy: *Perspective) void {
        self.rows[row].correct_both(added, cached, copy);
    }
};

fn apply_rows(comptime added: usize, comptime removed: usize, dst: *align(64) Perspective, src: *align(64) const Perspective, add_rows: [added]usize, sub_rows: [removed]usize) void {
    if (weights.compact) |rows| {
        apply_rows_of(CompactRows{ .rows = rows }, added, removed, dst, src, add_rows, sub_rows);
    } else {
        apply_rows_of(WideRows{ .layer_1 = &weights.MODEL.layer_1 }, added, removed, dst, src, add_rows, sub_rows);
    }
}

inline fn apply_rows_of(source: anytype, comptime added: usize, comptime removed: usize, dst: *align(64) Perspective, src: *align(64) const Perspective, add_rows: [added]usize, sub_rows: [removed]usize) void {
    var i: usize = 0;
    while (i < weights.HIDDEN_SIZE) : (i += UPDATE_LANES) {
        var lanes: Lanes = src[i..][0..UPDATE_LANES].*;
        inline for (add_rows) |row| lanes +%= source.lanes(row, i);
        inline for (sub_rows) |row| lanes -%= source.lanes(row, i);
        dst[i..][0..UPDATE_LANES].* = lanes;
    }
    inline for (add_rows) |row| source.correct(true, row, dst);
    inline for (sub_rows) |row| source.correct(false, row, dst);
}

fn refresh_rows(cached: *align(64) Perspective, dst: *align(64) Perspective, add_rows: []const usize, sub_rows: []const usize) void {
    if (weights.compact) |rows| {
        refresh_rows_of(CompactRows{ .rows = rows }, cached, dst, add_rows, sub_rows);
    } else {
        refresh_rows_of(WideRows{ .layer_1 = &weights.MODEL.layer_1 }, cached, dst, add_rows, sub_rows);
    }
}

/// How far a rebuild fetches its rows ahead of the sums, in cache lines. See docs/NNUE.md, "Refresh loop".
const LINES_AHEAD = 4;

inline fn prefetch_line(comptime Source: type, rows: anytype, line: usize) void {
    if (line >= Source.ROW_LINES) return;
    inline for (rows) |group| {
        for (group) |row| @prefetch(@as([*]const u8, @ptrCast(row)) + line * LINE_BYTES, .{});
    }
}

inline fn refresh_rows_of(source: anytype, cached: *align(64) Perspective, dst: *align(64) Perspective, add_rows: []const usize, sub_rows: []const usize) void {
    const Source = @TypeOf(source);
    var add_pointers: [64]Source.Row = undefined;
    var sub_pointers: [64]Source.Row = undefined;
    for (add_pointers[0..add_rows.len], add_rows) |*pointer, row| pointer.* = source.at(row);
    for (sub_pointers[0..sub_rows.len], sub_rows) |*pointer, row| pointer.* = source.at(row);
    const rows = .{ add_pointers[0..add_rows.len], sub_pointers[0..sub_rows.len] };
    inline for (0..LINES_AHEAD) |line| prefetch_line(Source, rows, line);
    var i: usize = 0;
    while (i < weights.HIDDEN_SIZE) : (i += REFRESH_LANES) {
        if (i % Source.LINE_LANES == 0) prefetch_line(Source, rows, i / Source.LINE_LANES + LINES_AHEAD);
        var lanes: RefreshLanes = cached[i..][0..REFRESH_LANES].*;
        // Summed and subtracted once: LLVM miscompiles a row-by-row subtraction here (docs/NNUE.md, "Refresh loop").
        var removed: RefreshLanes = @splat(0);
        for (add_pointers[0..add_rows.len]) |row| lanes +%= Source.row_lanes(row, i);
        for (sub_pointers[0..sub_rows.len]) |row| removed +%= Source.row_lanes(row, i);
        lanes -%= removed;
        cached[i..][0..REFRESH_LANES].* = lanes;
        dst[i..][0..REFRESH_LANES].* = lanes;
    }
    for (add_rows) |row| source.correct_both(true, row, cached, dst);
    for (sub_rows) |row| source.correct_both(false, row, cached, dst);
}

pub const Accumulator = struct {
    white: Perspective align(64),
    black: Perspective align(64),

    inline fn perspective(self: anytype, comptime color: types.Color) @TypeOf(&self.white) {
        return if (color == types.Color.White) &self.white else &self.black;
    }
};

const FinnyEntry = struct {
    acc: [weights.HIDDEN_SIZE]i16 align(64) = undefined,
    pieces: [2][6]u64 = @splat(@splat(0)),

    fn clear(self: *FinnyEntry) void {
        self.acc = weights.MODEL.layer_1_bias;
        self.pieces = @splat(@splat(0));
    }
};

const FinnyTable = if (weights.NUM_INPUT_BUCKETS > 1)
    [2][2][weights.NUM_INPUT_BUCKETS]FinnyEntry
else
    void;

pub const STACK_CAP = 254;

const Feature = struct {
    piece: types.Piece,
    square: types.Square,
};

const MAX_CHANGES = 2;

const FrameState = struct {
    adds: [MAX_CHANGES]Feature = undefined,
    subs: [MAX_CHANGES]Feature = undefined,
    add_count: u8 = 0,
    sub_count: u8 = 0,
    rebuild: [2]bool = .{ false, false },
    relation_source: if (arch.relations != 0) ?u8 else void = if (arch.relations != 0) null else {},
    computed: [2]bool = .{ false, false },

    const stale: FrameState = .{ .rebuild = .{ true, true } };
    const fresh: FrameState = .{ .computed = .{ true, true } };

    fn record(self: *FrameState, comptime added: usize, comptime removed: usize, adds: [added]Feature, subs: [removed]Feature) void {
        std.debug.assert(self.add_count + added <= MAX_CHANGES and self.sub_count + removed <= MAX_CHANGES);
        inline for (adds) |feature| {
            self.adds[self.add_count] = feature;
            self.add_count += 1;
        }
        inline for (subs) |feature| {
            self.subs[self.sub_count] = feature;
            self.sub_count += 1;
        }
    }

    fn play(self: *const FrameState, board: *relations.Board) void {
        for (self.subs[0..self.sub_count]) |feature| board.take(feature.piece, feature.square);
        for (self.adds[0..self.add_count]) |feature| board.put(feature.piece, feature.square);
    }

    fn take_back(self: *const FrameState, board: *relations.Board) void {
        for (self.adds[0..self.add_count]) |feature| board.take(feature.piece, feature.square);
        for (self.subs[0..self.sub_count]) |feature| board.put(feature.piece, feature.square);
    }
};

const FrameStack = struct {
    frames: [STACK_CAP]Accumulator,
    states: [STACK_CAP]FrameState,
    network_generation: u32,
};

/// Two structs, because the compiler orders the fields of one as it likes: what every position writes has to stay together.
pub const Storage = struct {
    stack: FrameStack,
    cache: EvalCache,
    auxiliary: if (arch.relations != 0) relations.Cache(STACK_CAP) else void,
};

const MOVE_SHAPES = [_]struct { added: usize, removed: usize }{
    .{ .added = 1, .removed = 1 },
    .{ .added = 1, .removed = 2 },
    .{ .added = 2, .removed = 2 },
};

comptime {
    if (@offsetOf(Storage, "stack") != 0 or @sizeOf(FrameStack) > large_memory.HUGE_PAGE_SIZE) {
        @compileError("the accumulator frames and their records must fit the first huge page of the storage: lower STACK_CAP");
    }
}

pub const NNUE = struct {
    storage: ?*align(large_memory.ALIGNMENT) Storage = null,
    depth: u16 = 0,
    recording: bool = false,
    in_undo: bool = false,
    piece_count: u8 = 0,
    finny: FinnyTable = if (weights.NUM_INPUT_BUCKETS > 1) undefined else {},
    finny_ready: bool = false,

    pub fn new() NNUE {
        return .{};
    }

    pub fn allocate_storage(self: *NNUE) void {
        const storage = large_memory.create(Storage, "evaluator") catch platform.fatal("out of memory: evaluator", .{});
        // The new block is zeroed, which is a cleared cache.
        storage.stack.network_generation = weights.generation;
        self.adopt_storage(storage);
    }

    pub fn release_storage(self: *NNUE) void {
        if (self.storage) |storage| large_memory.destroy(Storage, storage);
        self.storage = null;
    }

    pub fn adopt_storage(self: *NNUE, storage: ?*align(large_memory.ALIGNMENT) Storage) void {
        self.storage = storage;
        self.depth = 0;
        if (storage) |s| {
            s.stack.states[0] = .stale;
            self.follow_network();
        }
    }

    fn follow_network(self: *NNUE) void {
        const storage = self.storage.?;
        if (storage.stack.network_generation == weights.generation) return;
        storage.stack.network_generation = weights.generation;
        storage.cache.clear();
        self.finny_ready = false;
    }

    inline fn current(self: *const NNUE) *Accumulator {
        return &self.storage.?.stack.frames[self.depth];
    }

    inline fn frame_state(self: *const NNUE) *FrameState {
        return &self.storage.?.stack.states[self.depth];
    }

    pub fn accumulator(self: *NNUE, pos: *const position.Position) *const Accumulator {
        self.materialize(pos);
        return self.current();
    }

    pub inline fn push(self: *NNUE, pos: *const position.Position) void {
        if (self.depth + 1 == STACK_CAP) self.rebase(pos);
        self.depth += 1;
        self.frame_state().* = .{};
        self.recording = true;
    }

    pub inline fn commit(self: *NNUE, pos: *const position.Position, comptime mover: types.Color, king_moved: bool, gives_check: bool) void {
        self.recording = false;
        if (comptime weights.NUM_INPUT_BUCKETS > 1) {
            if (king_moved) self.flag_king_bucket_change(pos, mover);
        }
        if (!gives_check and self.storage.?.cache.get(pos.hash) == null) self.materialize(pos);
    }

    pub inline fn prefetch_evaluation(self: *const NNUE, key: u64) void {
        self.storage.?.cache.prefetch(key);
    }

    pub inline fn pop(self: *NNUE) void {
        self.depth -= 1;
    }

    fn rebase(self: *NNUE, pos: *const position.Position) void {
        self.materialize(pos);
        const storage = self.storage.?;
        storage.stack.frames[0] = storage.stack.frames[self.depth];
        storage.stack.states[0] = .fresh;
        self.depth = 0;
    }

    pub fn reset_depth(self: *NNUE, pos: *const position.Position) void {
        if (self.depth != 0) self.rebase(pos);
    }

    fn flag_king_bucket_change(self: *NNUE, pos: *const position.Position, comptime mover: types.Color) void {
        const frame = self.frame_state();
        const king = types.Piece.new_comptime(mover, types.PieceType.King);
        const now = KingBucketState.from_king(perspective_king_sq(pos, mover));
        for (frame.subs[0..frame.sub_count]) |feature| {
            if (feature.piece != king) continue;
            const before = KingBucketState.from_king(pov_square(feature.square, mover));
            if (!before.same_slot(now)) frame.rebuild[@backingInt(mover)] = true;
            return;
        }
    }

    inline fn change(self: *NNUE, comptime added: usize, comptime removed: usize, adds: [added]Feature, subs: [removed]Feature) void {
        if (self.in_undo) return;
        if (self.recording) self.frame_state().record(added, removed, adds, subs) else self.frame_state().* = .stale;
    }

    pub inline fn toggle(self: *NNUE, comptime on: bool, piece: types.Piece, sq: types.Square) void {
        if (on) {
            self.piece_count += 1;
        } else {
            self.piece_count -= 1;
        }
        const feature: Feature = .{ .piece = piece, .square = sq };
        if (on) self.change(1, 0, .{feature}, .{}) else self.change(0, 1, .{}, .{feature});
    }

    pub inline fn move(self: *NNUE, pc: types.Piece, from: types.Square, to: types.Square) void {
        self.change(1, 1, .{.{ .piece = pc, .square = to }}, .{.{ .piece = pc, .square = from }});
    }

    pub inline fn capture(self: *NNUE, captured: types.Piece, pc: types.Piece, from: types.Square, to: types.Square) void {
        self.piece_count -= 1;
        self.change(1, 2, .{.{ .piece = pc, .square = to }}, .{ .{ .piece = pc, .square = from }, .{ .piece = captured, .square = to } });
    }

    fn materialize(self: *NNUE, pos: *const position.Position) void {
        inline for (.{ types.Color.White, types.Color.Black }) |perspective| self.materialize_perspective(pos, perspective);
    }

    fn materialize_perspective(self: *NNUE, pos: *const position.Position, comptime perspective: types.Color) void {
        const p = @backingInt(perspective);
        const states = &self.storage.?.stack.states;
        var base: usize = self.depth;
        // Frame 0 is always computed or marked for a rebuild, which ends the walk down.
        while (!states[base].computed[p]) : (base -= 1) {
            if (states[base].rebuild[p]) {
                self.rebuild_perspective(pos, perspective);
                states[self.depth].computed[p] = true;
                // The parent too, so that the siblings of this position are updated and not rebuilt.
                if (base < self.depth) self.apply_frame(.backward, self.depth, perspective, king_bucket_state(pos, perspective));
                return;
            }
        }
        if (base == self.depth) return;
        const king = king_bucket_state(pos, perspective);
        for (base + 1..@as(usize, self.depth) + 1) |frame| self.apply_frame(.forward, frame, perspective, king);
    }

    /// Computes `frame` from the one below it, or backward, by taking the move of `frame` back, the one below from `frame`.
    fn apply_frame(self: *NNUE, comptime direction: enum { forward, backward }, frame: usize, comptime perspective: types.Color, king: KingBucketState) void {
        const storage = self.storage.?;
        const changes = &storage.stack.states[frame];
        const before = storage.stack.frames[frame - 1].perspective(perspective);
        const after = storage.stack.frames[frame].perspective(perspective);
        inline for (MOVE_SHAPES) |shape| {
            if (changes.add_count == shape.added and changes.sub_count == shape.removed) {
                var added_rows: [shape.added]usize = undefined;
                var removed_rows: [shape.removed]usize = undefined;
                inline for (&added_rows, changes.adds[0..shape.added]) |*row, feature| row.* = feature_row(feature.piece, feature.square, perspective, king);
                inline for (&removed_rows, changes.subs[0..shape.removed]) |*row, feature| row.* = feature_row(feature.piece, feature.square, perspective, king);
                switch (direction) {
                    .forward => apply_rows(shape.added, shape.removed, after, before, added_rows, removed_rows),
                    .backward => apply_rows(shape.removed, shape.added, before, after, removed_rows, added_rows),
                }
                storage.stack.states[if (direction == .forward) frame else frame - 1].computed[@backingInt(perspective)] = true;
                return;
            }
        }
        unreachable;
    }

    fn rebuild_perspective(self: *NNUE, pos: *const position.Position, comptime perspective: types.Color) void {
        if (comptime weights.NUM_INPUT_BUCKETS > 1) return self.refresh_perspective(pos, perspective);
        const dst = self.current().perspective(perspective);
        dst.* = weights.MODEL.layer_1_bias;
        for (pos.mailbox, 0..) |pc, i| {
            if (pc == types.Piece.NO_PIECE) continue;
            const row = feature_row(pc, @as(types.Square, @fromBackingInt(@intCast(i))), perspective, .{});
            apply_rows(1, 0, dst, dst, .{row}, .{});
        }
    }

    pub fn refresh_accumulator(self: *NNUE, pos: *const position.Position) void {
        self.follow_network();
        self.recording = false;
        self.piece_count = @intCast(types.popcount_usize(pos.all_all_pieces()));
        inline for (.{ types.Color.White, types.Color.Black }) |perspective| self.rebuild_perspective(pos, perspective);
        self.frame_state().* = .fresh;
    }

    fn ensure_finny(self: *NNUE) void {
        if (self.finny_ready) return;
        for (&self.finny) |*color_tbl| {
            for (color_tbl) |*mirror_tbl| {
                for (mirror_tbl) |*entry| {
                    entry.clear();
                }
            }
        }
        self.finny_ready = true;
    }

    fn refresh_perspective(self: *NNUE, pos: *const position.Position, comptime perspective: types.Color) void {
        self.ensure_finny();

        const king_pov = perspective_king_sq(pos, perspective);
        const state = KingBucketState.from_king(king_pov);
        const entry = &self.finny[@backingInt(perspective)][state.mirror_index()][state.bucket];

        var adds: [64]usize = undefined;
        var subs: [64]usize = undefined;
        var add_n: usize = 0;
        var sub_n: usize = 0;

        inline for ([_]types.Color{ types.Color.White, types.Color.Black }) |pc_color| {
            inline for (0..6) |pt| {
                const piece = types.Piece.new(pc_color, @as(types.PieceType, @fromBackingInt(@intCast(pt))));
                const cur = pos.piece_bitboards[piece.index()];
                const cached = entry.pieces[@backingInt(pc_color)][pt];

                var added = cur & ~cached;
                while (added != 0) {
                    const sq_i: usize = @intCast(types.lsb(added));
                    added &= added - 1;
                    adds[add_n] = feature_row(piece, @as(types.Square, @fromBackingInt(@intCast(sq_i))), perspective, state);
                    add_n += 1;
                }

                var removed = cached & ~cur;
                while (removed != 0) {
                    const sq_i: usize = @intCast(types.lsb(removed));
                    removed &= removed - 1;
                    subs[sub_n] = feature_row(piece, @as(types.Square, @fromBackingInt(@intCast(sq_i))), perspective, state);
                    sub_n += 1;
                }

                entry.pieces[@backingInt(pc_color)][pt] = cur;
            }
        }

        refresh_rows(&entry.acc, self.current().perspective(perspective), adds[0..add_n], subs[0..sub_n]);
    }

    /// Computes the relation sums of this position and of every position below it back to the nearest one that has them.
    /// Check nodes and eval-cache hits leave such gaps. Without the sums in between, every later leaf would cross the gap again.
    fn relate(self: *NNUE, pos: *const position.Position) void {
        const storage = self.storage.?;
        const states = &storage.stack.states;
        const frames = &storage.auxiliary.frames;
        var board: relations.Board = .of(pos);
        var frame: usize = self.depth;
        while (frame > 0 and states[frame - 1].relation_source == null) : (frame -= 1) states[frame].take_back(&board);
        while (true) : (frame += 1) {
            const source = if (frame > 0) states[frame - 1].relation_source else null;
            const before = if (source) |index| &frames[index] else null;
            if (!arch.threats and before != null and before.?.same_pawns(&board)) {
                // A shared ancestor survives all descendants until they are popped.
                states[frame].relation_source = source;
            } else {
                frames[frame].update(&board, before, &weights.MODEL.relations);
                states[frame].relation_source = @intCast(frame);
            }
            if (frame == self.depth) return;
            states[frame + 1].play(&board);
        }
    }

    pub inline fn evaluate(self: *NNUE, turn: types.Color, pos: *const position.Position) i32 {
        return if (turn == types.Color.White) self.evaluate_comptime(types.Color.White, pos) else self.evaluate_comptime(types.Color.Black, pos);
    }

    pub inline fn evaluate_comptime(self: *NNUE, comptime turn: types.Color, pos: *const position.Position) i32 {
        const key = if (pos.turn == turn) pos.hash else pos.hash ^ zobrist.TurnHash;
        const cache = &self.storage.?.cache;
        if (cache.get(key)) |output| return output;
        const output = self.evaluate_uncached(turn, pos);
        cache.put(key, output);
        return output;
    }

    pub fn evaluate_uncached(self: *NNUE, comptime turn: types.Color, pos: *const position.Position) i32 {
        const acc = self.accumulator(pos);
        if (comptime builtin.mode == .debug) {
            std.debug.assert(self.piece_count == types.popcount_usize(pos.all_all_pieces()));
        }
        const bucket = arch.output_bucket(self.piece_count);

        const own = if (turn == types.Color.White) &acc.white else &acc.black;
        const opp = if (turn == types.Color.White) &acc.black else &acc.white;
        if (comptime arch.relations != 0) {
            const storage = self.storage.?;
            const frames = &storage.auxiliary.frames;
            const slot = &self.frame_state().relation_source;
            if (slot.* == null) self.relate(pos);
            const sums = &frames[slot.*.?].sums;
            return weights.head_multi.evaluate_with_relations(&weights.MODEL.head, &weights.prepared, own, opp, &sums[@backingInt(turn)], &sums[@backingInt(turn.invert())], bucket);
        }
        return weights.evaluate(own, opp, bucket);
    }
};
