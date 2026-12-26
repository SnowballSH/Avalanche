//! Transposition table of the search. See docs/THREADS.md ("Transposition table") and docs/MEMORY.md.
const std = @import("std");
const platform = @import("../platform.zig");
const types = @import("../chess/types.zig");
const search = @import("search.zig");
const numa = @import("numa.zig");

pub const MB: usize = 1 << 20;
const LARGEST_HASH_MB_BELOW_2_GIB: usize = 2 * 1024 - 1;
pub const MAX_HASH_MB: usize = if (@bitSizeOf(usize) <= 32) LARGEST_HASH_MB_BELOW_2_GIB else 1048576;
pub const DEFAULT_HASH_MB: usize = 16;

comptime {
    if (MAX_HASH_MB > std.math.maxInt(usize) / MB) {
        @compileError("tt.MAX_HASH_MB must be a size whose bytes a usize can count");
    }
}

pub const Bound = enum(u2) {
    None,
    Exact,
    Lower,
    Upper,
};

pub const EVAL_NONE: i16 = -32768;

pub const Item = packed struct {
    key: u32,
    score: i32,
    static_eval: i16,
    bestmove: types.Move,
    flag: Bound,
    depth: u8,
    was_pv: u1,
    age: u5,
    sequence: u15 = 0,
    locked: bool = false,
};

comptime {
    if (@bitSizeOf(Item) != 2 * @bitSizeOf(i64)) {
        @compileError("tt.Item must fill the two 64-bit words of a slot exactly");
    }
    if (@bitOffsetOf(Item, "sequence") < @bitSizeOf(i64)) {
        @compileError("tt.Item.sequence must be in the second word, the one a probe reads twice");
    }
}

const large_memory = platform.large_memory;

/// Entries that share a cache line. A position may be stored in any entry of its cluster.
pub const CLUSTER_SIZE: usize = CLUSTER_BYTES / @sizeOf(Item);
const CLUSTER_BYTES = 64;

comptime {
    if (large_memory.ALIGNMENT % CLUSTER_BYTES != 0) {
        @compileError("a cluster of the transposition table must not straddle two cache lines");
    }
}

pub const Sharing = enum {
    private,
    search_threads,
};

fn backing_thread_count() usize {
    if (comptime !platform.has_threads) return 1;
    return if (search.threads_configured) search.thread_count() else std.Thread.getCpuCount() catch 1;
}

fn place_like_search_thread(part: usize, parts: usize) void {
    const threads = search.thread_count();
    numa.place_current_thread(search_thread_of_part(part, parts, threads), threads);
}

fn search_thread_of_part(part: usize, parts: usize, threads: usize) usize {
    return part * threads / parts;
}

pub const TranspositionTable = struct {
    data: []align(large_memory.ALIGNMENT) i128 = large_memory.empty(i128),
    size: usize = 0,
    age: u5 = 0,
    sharing: Sharing = .private,

    pub fn new() TranspositionTable {
        return .{};
    }

    pub fn deinit(self: *TranspositionTable) void {
        large_memory.free(i128, self.data);
        self.data = large_memory.empty(i128);
        self.size = 0;
    }

    fn parallelism(self: *const TranspositionTable) usize {
        if (comptime !platform.has_threads) return 1;
        return switch (self.sharing) {
            .private => 1,
            .search_threads => backing_thread_count(),
        };
    }

    fn placement(self: *const TranspositionTable) ?large_memory.Placement {
        if (comptime !platform.has_threads) return null;
        if (self.sharing == .private) return null;
        numa.init();
        return if (numa.binds_threads(search.thread_count())) &place_like_search_thread else null;
    }

    pub fn reset(self: *TranspositionTable, mb: u64) void {
        const bytes = mb *% MB;
        if (mb != 0 and bytes / MB != mb) {
            return;
        }
        const clusters: usize = @intCast(@max(1, @min(bytes / CLUSTER_BYTES, std.math.maxInt(usize) / CLUSTER_BYTES)));

        const new_data = large_memory.alloc_populated(i128, clusters * CLUSTER_SIZE, "hash", self.parallelism(), self.placement()) catch return;

        self.deinit();
        self.data = new_data;
        self.size = new_data.len;
    }

    pub fn clear(self: *TranspositionTable) void {
        large_memory.zero(std.mem.sliceAsBytes(self.data), self.parallelism());
    }

    pub fn huge_page_bytes(self: *const TranspositionTable) u64 {
        return large_memory.huge_page_bytes(std.mem.sliceAsBytes(self.data));
    }

    pub inline fn do_age(self: *TranspositionTable) void {
        self.age +%= 1;
    }

    /// The first entry of the cluster of `hash`.
    pub inline fn index(self: *const TranspositionTable, hash: u64) usize {
        return CLUSTER_SIZE * scale(hash, self.size / CLUSTER_SIZE);
    }

    inline fn scale(hash: u64, clusters: usize) usize {
        if (comptime @bitSizeOf(usize) <= 32) {
            // Same result as the u128 form using only 64-bit multiplies, since
            // 128-bit products lower to a slow libcall on 32-bit targets.
            const size: u64 = clusters;
            const hi = (hash >> 32) * size;
            const lo = ((hash & 0xFFFF_FFFF) * size) >> 32;
            return @intCast((hi + lo) >> 32);
        }
        return @as(usize, @intCast(@as(u128, @intCast(hash)) * @as(u128, @intCast(clusters)) >> 64));
    }

    const LOCK_BIT: i64 = @bitCast(@as(u64, 1) << (@bitOffsetOf(Item, "locked") - @bitSizeOf(i64)));
    const REPLACEMENT_DEPTH_MARGIN: u16 = 4;
    const DEPTH_PER_AGE: i32 = 8;

    inline fn cluster(self: *TranspositionTable, hash: u64) *[CLUSTER_SIZE]i128 {
        return self.data[self.index(hash)..][0..CLUSTER_SIZE];
    }

    inline fn key_of(p: *i128) u32 {
        comptime std.debug.assert(@bitOffsetOf(Item, "key") == 0);
        return @truncate(@as(u64, @bitCast(platform.atomic_load(i64, @as(*i64, @ptrFromInt(@intFromPtr(p))), .monotonic))));
    }

    const HOLDS_THE_POSITION: i32 = std.math.minInt(i32);
    const EMPTY: i32 = HOLDS_THE_POSITION + 1;

    /// What losing an entry costs: its depth, less for every search since it was stored.
    inline fn worth(self: *const TranspositionTable, entry: Item, key: u32) i32 {
        const aged_depth = @as(i32, entry.depth) - DEPTH_PER_AGE * @as(i32, self.age -% entry.age);
        const kept = if (entry.key == key) HOLDS_THE_POSITION else aged_depth;
        return if (entry.flag == Bound.None) EMPTY else kept;
    }

    /// The entry that holds this position, or else the one worth least.
    inline fn slot_for(self: *TranspositionTable, hash: u64) *i128 {
        const slots = self.cluster(hash);
        var least: usize = 0;
        var least_worth: i32 = std.math.maxInt(i32);
        inline for (slots, 0..) |*slot, i| {
            const words = [2]i64{
                platform.atomic_load(i64, @as(*i64, @ptrFromInt(@intFromPtr(slot))), .monotonic),
                platform.atomic_load(i64, @as(*i64, @ptrFromInt(@intFromPtr(slot) + 8)), .monotonic),
            };
            const entry: Item = @bitCast(@as(i128, @bitCast(words)));
            const entry_worth = self.worth(entry, @truncate(hash));
            const is_less = entry_worth < least_worth;
            least = if (is_less) i else least;
            least_worth = if (is_less) entry_worth else least_worth;
        }
        return &slots[least];
    }

    inline fn load_snapshot(p: *i128) ?Item {
        const w1_before = platform.atomic_load(i64, @as(*i64, @ptrFromInt(@intFromPtr(p) + 8)), .acquire);
        if (w1_before & LOCK_BIT != 0) return null;

        const w0 = platform.atomic_load(i64, @as(*i64, @ptrFromInt(@intFromPtr(p))), .acquire);
        const w1_after = platform.atomic_load(i64, @as(*i64, @ptrFromInt(@intFromPtr(p) + 8)), .acquire);
        if (w1_before != w1_after or w1_after & LOCK_BIT != 0) return null;

        const combined: i128 = @as(i128, @bitCast([2]i64{ w0, w1_after }));
        return @as(Item, @bitCast(combined));
    }

    pub inline fn set(self: *TranspositionTable, hash: u64, entry: Item) void {
        if (self.size == 0) return;
        const p = self.slot_for(hash);

        const w1_ptr = @as(*i64, @ptrFromInt(@intFromPtr(p) + 8));
        const old_w1 = platform.atomic_rmw(i64, w1_ptr, .Or, LOCK_BIT, .acquire);
        if (old_w1 & LOCK_BIT != 0) return;

        const w0_ptr = @as(*i64, @ptrFromInt(@intFromPtr(p)));
        const old_w0 = platform.atomic_load(i64, w0_ptr, .acquire);
        const existing_combined: i128 = @as(i128, @bitCast([2]i64{ old_w0, old_w1 }));
        const previous: Item = @as(Item, @bitCast(existing_combined));

        if ((old_w0 == 0 and old_w1 == 0) or entry.flag == Bound.Exact or previous.age != self.age or previous.key != entry.key or @as(u16, previous.depth) <= @as(u16, entry.depth) + REPLACEMENT_DEPTH_MARGIN) {
            var stored_entry = entry;
            stored_entry.sequence = previous.sequence +% 1;
            stored_entry.locked = false;
            const entry_as_i128: i128 = @as(i128, @bitCast(stored_entry));
            const words: [2]i64 = @as([2]i64, @bitCast(entry_as_i128));
            platform.atomic_store(i64, w0_ptr, words[0], .monotonic);
            platform.atomic_store(i64, w1_ptr, words[1], .release);
        } else {
            platform.atomic_store(i64, w1_ptr, old_w1, .release);
        }
    }

    pub inline fn prefetch(self: *TranspositionTable, hash: u64) void {
        if (self.size == 0) return;
        @prefetch(&self.data[self.index(hash)], .{
            .rw = .read,
            .locality = 3,
            .cache = .data,
        });
    }

    pub fn hashfull(self: *TranspositionTable) u64 {
        const sample = @min(@as(usize, 1000), self.size);
        if (sample == 0) return 0;
        var count: u64 = 0;
        for (self.data[0..sample]) |*slot| {
            const entry = load_snapshot(slot) orelse continue;
            if (entry.flag != .None and entry.age == self.age) count += 1;
        }
        return count * 1000 / @as(u64, sample);
    }

    pub inline fn get(self: *TranspositionTable, hash: u64) ?Item {
        if (self.size == 0) return null;
        const key: u32 = @truncate(hash);
        const slots = self.cluster(hash);
        // Which entry matches is unpredictable, so it is selected, not branched on. The first match wins, as in `slot_for`.
        var match: usize = CLUSTER_SIZE;
        inline for (0..CLUSTER_SIZE) |matches_after| {
            const i = CLUSTER_SIZE - 1 - matches_after;
            match = if (key_of(&slots[i]) == key) i else match;
        }
        if (match == CLUSTER_SIZE) return null;
        const entry = load_snapshot(&slots[match]) orelse return null;
        return if (entry.flag != Bound.None and entry.key == key) entry else null;
    }
};

pub var GlobalTT: TranspositionTable = .{ .sharing = .search_threads };

const testing = std.testing;

fn test_item(hash: u64, age: u5) Item {
    return .{
        .key = @truncate(hash),
        .score = 17,
        .static_eval = 3,
        .bestmove = types.Move.empty(),
        .flag = .Exact,
        .depth = 5,
        .was_pv = 0,
        .age = age,
    };
}

const TEST_HASHES = [_]u64{ 0x0123_4567_89ab_cdef, 0x7000_0000_0000_0001, 0xf00d_f00d_f00d_f00d, 0xffff_ffff_ffff_fff0 };

fn expect_only_table_live(table: *const TranspositionTable, live_before: usize) !void {
    const mapped = std.mem.alignForward(usize, table.size * @sizeOf(Item), large_memory.ALIGNMENT);
    try testing.expectEqual(live_before + mapped, large_memory.live_bytes());
}

test "tt: a table shrinks and grows to the size asked for and frees the one it replaces" {
    const live_before = large_memory.live_bytes();
    var table = TranspositionTable.new();

    table.reset(4);
    try testing.expectEqual(4 * MB / @sizeOf(Item), table.size);
    try expect_only_table_live(&table, live_before);
    table.set(TEST_HASHES[0], test_item(TEST_HASHES[0], table.age));
    try testing.expect(table.get(TEST_HASHES[0]) != null);

    table.reset(1);
    try testing.expectEqual(MB / @sizeOf(Item), table.size);
    try expect_only_table_live(&table, live_before);
    try testing.expect(table.get(TEST_HASHES[0]) == null);

    table.reset(8);
    try testing.expectEqual(8 * MB / @sizeOf(Item), table.size);
    try expect_only_table_live(&table, live_before);
    table.set(TEST_HASHES[3], test_item(TEST_HASHES[3], table.age));
    try testing.expectEqual(@as(i32, 17), table.get(TEST_HASHES[3]).?.score);

    table.deinit();
    try testing.expectEqual(@as(usize, 0), table.size);
    try testing.expectEqual(live_before, large_memory.live_bytes());
}

test "tt: a resize that cannot be allocated keeps the old table" {
    if (@bitSizeOf(usize) < 64) return error.SkipZigTest;
    const live_before = large_memory.live_bytes();
    var table = TranspositionTable.new();
    defer table.deinit();
    table.reset(2);
    table.set(TEST_HASHES[1], test_item(TEST_HASHES[1], table.age));

    table.reset(1 << 43);
    try testing.expectEqual(2 * MB / @sizeOf(Item), table.size);
    try testing.expect(table.get(TEST_HASHES[1]) != null);
    try expect_only_table_live(&table, live_before);
}

test "tt: clear empties the table" {
    var table = TranspositionTable.new();
    defer table.deinit();
    table.reset(2);
    for (TEST_HASHES) |hash| table.set(hash, test_item(hash, table.age));
    for (TEST_HASHES) |hash| try testing.expect(table.get(hash) != null);

    table.clear();
    for (TEST_HASHES) |hash| try testing.expect(table.get(hash) == null);
    try testing.expect(std.mem.allEqual(i128, table.data, 0));
}

test "tt: a position whose key is 0 is told apart from the empty entries of its cluster" {
    var table = TranspositionTable.new();
    defer table.deinit();
    table.reset(1);
    const hash: u64 = 0x7000_0000_0000_0000;
    try testing.expect(table.get(hash) == null);
    table.set(hash, test_item(hash, table.age));
    try testing.expect(table.get(hash) != null);
}

test "tt: where a race left a position in two entries, a probe returns the one that stores update" {
    var table = TranspositionTable.new();
    defer table.deinit();
    table.reset(1);
    const hash = TEST_HASHES[0];
    const slots = table.cluster(hash);
    slots[1] = @bitCast(test_item(hash, table.age));
    slots[3] = @bitCast(test_item(hash, table.age));

    var update = test_item(hash, table.age);
    update.score = 18;
    table.set(hash, update);
    try testing.expectEqual(update.score, table.get(hash).?.score);
}

test "tt: the search threads' table is backed and cleared in one part per thread" {
    if (comptime !platform.has_threads) return error.SkipZigTest;
    platform.io = testing.io;
    const configured = search.threads_configured;
    const helpers = search.active_helpers;
    defer {
        search.threads_configured = configured;
        search.active_helpers = helpers;
    }
    search.threads_configured = true;
    search.active_helpers = 1;

    var table: TranspositionTable = .{ .sharing = .search_threads };
    defer table.deinit();
    try testing.expectEqual(@as(usize, 2), table.parallelism());
    table.reset(64);
    try testing.expectEqual(64 * MB / @sizeOf(Item), table.size);
    try testing.expect(std.mem.allEqual(i128, table.data, 0));

    for (TEST_HASHES) |hash| table.set(hash, test_item(hash, table.age));
    for (TEST_HASHES) |hash| try testing.expect(table.get(hash) != null);
    table.clear();
    try testing.expect(std.mem.allEqual(i128, table.data, 0));
}

test "tt: the parts of a table smaller than one part per thread are spread over all search threads" {
    try std.testing.expectEqual(@as(usize, 0), search_thread_of_part(0, 32, 128));
    try std.testing.expectEqual(@as(usize, 64), search_thread_of_part(16, 32, 128));
    try std.testing.expectEqual(@as(usize, 124), search_thread_of_part(31, 32, 128));
    for (0..8) |part| try std.testing.expectEqual(part, search_thread_of_part(part, 8, 8));
}
