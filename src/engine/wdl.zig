//! See docs/UCI.md.

const std = @import("std");

pub var show_wdl: bool = false;

/// The scores the coefficients below were fitted on: those of the search, or with the network's output scaled by the material as up to 5.0.0.
pub const ScoreUnits = enum { search, scaled_by_material };
pub const SCORE_UNITS: ScoreUnits = .scaled_by_material;

const AS: [4]f64 = .{ -2.00591268, 17.85678667, -16.39927385, 139.05058570 };
const BS: [4]f64 = .{ -3.42748167, 24.66685983, -50.45786995, 63.28612803 };

const SCORE_CLAMP: f64 = 2000.0;
const MAX_PLY: usize = 240;
const UNIT_SCORE_PLY: usize = 64;

pub const PAWN_VALUE: i32 = @intFromFloat(@round(cubic(AS, phase(UNIT_SCORE_PLY))));

fn phase(ply: usize) f64 {
    return @as(f64, @floatFromInt(@min(ply, MAX_PLY))) / @as(f64, @floatFromInt(UNIT_SCORE_PLY));
}

fn cubic(coefficients: [4]f64, m: f64) f64 {
    return ((coefficients[0] * m + coefficients[1]) * m + coefficients[2]) * m + coefficients[3];
}

pub fn normalized(score: i32) i32 {
    const half = @divTrunc(PAWN_VALUE, 2);
    return @divTrunc(score * 100 + (if (score >= 0) half else -half), PAWN_VALUE);
}

pub const Prediction = struct {
    win: i32,
    draw: i32,
    loss: i32,
};

pub fn predict(score: i32, ply: usize) Prediction {
    const m = phase(ply);
    const a = cubic(AS, m);
    const b = @max(1.0, cubic(BS, m));

    const x = std.math.clamp(@as(f64, @floatFromInt(score)), -SCORE_CLAMP, SCORE_CLAMP);

    const win = 1.0 / (1.0 + @exp((a - x) / b));
    const loss = 1.0 / (1.0 + @exp((a + x) / b));

    var w = permille(win);
    var l = permille(loss);
    if (w + l > 1000) {
        const excess = w + l - 1000;
        if (w >= l) {
            w -= excess;
        } else {
            l -= excess;
        }
    }

    return .{ .win = w, .draw = 1000 - w - l, .loss = l };
}

pub fn decisive(score: i32) Prediction {
    return if (score > 0)
        .{ .win = 1000, .draw = 0, .loss = 0 }
    else
        .{ .win = 0, .draw = 0, .loss = 1000 };
}

fn permille(p: f64) i32 {
    const v = @as(i32, @intFromFloat(@round(1000.0 * p)));
    return std.math.clamp(v, 0, 1000);
}

test "wdl probabilities sum to 1000 and are symmetric" {
    var ply: usize = 0;
    while (ply <= 300) : (ply += 17) {
        var score: i32 = -3000;
        while (score <= 3000) : (score += 37) {
            const p = predict(score, ply);
            try std.testing.expectEqual(@as(i32, 1000), p.win + p.draw + p.loss);
            try std.testing.expect(p.win >= 0 and p.draw >= 0 and p.loss >= 0);

            const q = predict(-score, ply);
            try std.testing.expectEqual(p.win, q.loss);
            try std.testing.expectEqual(p.loss, q.win);
        }
    }
}

test "normalized scores put a 50% win chance at 100 cp and round to nearest" {
    try std.testing.expectEqual(@as(i32, 100), normalized(PAWN_VALUE));
    try std.testing.expectEqual(@as(i32, -100), normalized(-PAWN_VALUE));
    try std.testing.expectEqual(@as(i32, 0), normalized(0));
    for ([_]i32{ 1, 37, 500, 2000 }) |score| {
        const exact = 100.0 * @as(f64, @floatFromInt(score)) / @as(f64, @floatFromInt(PAWN_VALUE));
        try std.testing.expectEqual(@as(i32, @intFromFloat(@round(exact))), normalized(score));
        try std.testing.expectEqual(normalized(score), -normalized(-score));
    }
    const p = predict(PAWN_VALUE, UNIT_SCORE_PLY);
    try std.testing.expect(p.win >= 490 and p.win <= 510);
}
