//! Time allocation between completed iterations. Search still enforces the hard limit.

const std = @import("std");
const parameters = @import("parameters.zig");
const hce = @import("hce.zig");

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

pub fn time_factors(iteration: IterationResult) TimeFactors {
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

pub inline fn reserve_next_iteration(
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
