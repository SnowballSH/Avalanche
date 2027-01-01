const std = @import("std");
const types = @import("../chess/types.zig");
const hce = @import("../engine/hce.zig");
const support = @import("support.zig");

const testing = std.testing;

test "small endings keep the values of their hand-written evaluation" {
    support.init_engine();
    const endings = [_]struct { fen: []const u8, white: i32 }{
        .{ .fen = "8/8/8/3k4/8/8/4K3/8 w - - 0 1", .white = -8 },
        .{ .fen = "8/8/8/3k4/8/8/4K2R/8 w - - 0 1", .white = 402 },
        .{ .fen = "7k/8/5K2/8/8/8/8/R7 b - - 60 80", .white = 286 },
        .{ .fen = "k7/8/1K6/8/8/8/8/2BN4 w - - 0 1", .white = 540 },
        .{ .fen = "8/8/3k4/8/2n1b3/8/8/K7 w - - 30 90", .white = -437 },
        .{ .fen = "8/8/3k4/8/8/4K3/8/1NN5 b - - 0 1", .white = 54 },
        .{ .fen = "8/8/2n5/3k4/8/4B3/4K3/8 w - - 0 1", .white = 1 },
        .{ .fen = "8/4k3/8/8/3K4/8/8/8 b - - 0 1", .white = 8 },
        .{ .fen = "8/4k2r/8/8/3K4/8/8/8 b - - 0 1", .white = -402 },
        .{ .fen = "r7/8/8/8/8/5k2/8/7K w - - 60 80", .white = -286 },
        .{ .fen = "2bn4/8/8/8/8/1k6/8/K7 b - - 0 1", .white = -540 },
        .{ .fen = "k7/8/8/2N1B3/8/3K4/8/8 b - - 30 90", .white = 437 },
        .{ .fen = "1nn5/8/4k3/8/8/3K4/8/8 w - - 0 1", .white = -54 },
        .{ .fen = "8/4k3/4b3/8/3K4/2N5/8/8 b - - 0 1", .white = -1 },
    };
    for (endings) |ending| {
        const pos = try support.position_at(ending.fen);
        defer support.destroy_position(pos);
        try testing.expect(!hce.network_evaluates(pos));
        try testing.expectEqual(ending.white, hce.evaluate_comptime(pos, types.Color.White));
        try testing.expectEqual(-ending.white, hce.evaluate_comptime(pos, types.Color.Black));
    }
}
