//! Compares two commands inside each round and gives the change a 95% range.
//!
//! A round runs every command once, so a slow moment reaches both values of a ratio.
//! Changes are fractions of the first command's value: 0.02 is two percent more.
//! The center is the Hodges-Lehmann estimate of the logarithms of the ratios. The range
//! is that of the two-sided 95% signed-rank test, which needs six rounds. Its cut-offs
//! are exact up to 64 rounds; the approximation above is equal or one lower, so the range
//! is equal or a little wider.
//! The means of all pairs are too many to store. Bisection finds the ranked ones by
//! counting.

const std = @import("std");

pub const Change = struct {
    center: f64,
    range: ?Range,

    pub const Range = struct { low: f64, high: f64 };

    pub fn isClear(self: Change) bool {
        const range = self.range orelse return false;
        return range.low > 0 or range.high < 0;
    }
};

pub const min_rounds_for_range: usize = 6;
const max_exact_rounds: usize = 64;

pub fn fromLogRatios(log_ratios: []f64) Change {
    std.debug.assert(log_ratios.len > 0);
    std.mem.sort(f64, log_ratios, {}, std.sort.asc(f64));
    const n: u64 = log_ratios.len;
    const pair_count = n * (n + 1) / 2;
    const middle_low = pairMean(log_ratios, (pair_count + 1) / 2);
    const middle_high = pairMean(log_ratios, pair_count / 2 + 1);
    const center = std.math.expm1(middle_low + (middle_high - middle_low) / 2);
    const cut = rankCut(log_ratios.len) orelse return .{ .center = center, .range = null };
    return .{ .center = center, .range = .{
        .low = std.math.expm1(pairMean(log_ratios, cut + 1)),
        .high = std.math.expm1(pairMean(log_ratios, pair_count - cut)),
    } };
}

fn pairMean(sorted: []const f64, rank: u64) f64 {
    var low = sorted[0];
    var high = sorted[sorted.len - 1];
    if (countPairMeans(sorted, low) >= rank) return low;
    while (true) {
        const middle = low + (high - low) / 2;
        if (middle <= low or middle >= high) return high;
        if (countPairMeans(sorted, middle) >= rank) high = middle else low = middle;
    }
}

fn countPairMeans(sorted: []const f64, limit: f64) u64 {
    var count: u64 = 0;
    var end = sorted.len;
    for (sorted, 0..) |value, i| {
        while (end > i and value / 2 + sorted[end - 1] / 2 > limit) end -= 1;
        if (end <= i) break;
        count += end - i;
    }
    return count;
}

fn rankCut(rounds: usize) ?u64 {
    if (rounds < min_rounds_for_range) return null;
    if (rounds > max_exact_rounds) {
        const n: f64 = @floatFromInt(rounds);
        const mean = n * (n + 1) / 4;
        const deviation = @sqrt(n * (n + 1) * (2 * n + 1) / 24);
        return @trunc(mean - 1.959964 * deviation);
    }
    var chances: [max_exact_rounds * (max_exact_rounds + 1) / 2 + 1]f64 = @splat(0);
    chances[0] = 1;
    var top: usize = 0;
    for (1..rounds + 1) |rank| {
        top += rank;
        var sum = top + 1;
        while (sum > 0) {
            sum -= 1;
            const with_rank = if (sum >= rank) chances[sum - rank] else 0;
            chances[sum] = (chances[sum] + with_rank) / 2;
        }
    }
    var total: f64 = 0;
    for (chances[0 .. top + 1], 0..) |chance, sum| {
        total += chance;
        if (total > 0.025) return sum - 1;
    }
    unreachable;
}

// --- Tests ---

fn logRatiosForTest(values: []const f64, out: []f64) []f64 {
    for (values, out[0..values.len]) |value, *log_ratio| log_ratio.* = @log(value);
    return out[0..values.len];
}

test "[unit] - [change by round]: matches hand-checked ratios" {
    var buffer: [8]f64 = undefined;
    const six = fromLogRatios(logRatiosForTest(&.{ 1.01, 0.99, 1.04, 0.97, 1.08, 1.03 }, &buffer));
    try std.testing.expectApproxEqAbs(@as(f64, -0.03), six.range.?.low, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.08), six.range.?.high, 1e-12);
    try std.testing.expect(!six.isClear());

    const same = fromLogRatios(logRatiosForTest(&.{ 1.02, 1.02, 1.02, 1.02, 1.02, 1.02, 1.02 }, &buffer));
    try std.testing.expectApproxEqAbs(@as(f64, 0.02), same.center, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.02), same.range.?.low, 1e-12);
    try std.testing.expect(same.isClear());

    const five = fromLogRatios(logRatiosForTest(&.{ 0.5, 0.5, 0.5, 0.5, 0.5 }, &buffer));
    try std.testing.expectApproxEqAbs(@as(f64, -0.5), five.center, 1e-12);
    try std.testing.expectEqual(@as(?Change.Range, null), five.range);
    try std.testing.expect(!five.isClear());

    const one = fromLogRatios(logRatiosForTest(&.{2}, &buffer));
    try std.testing.expectApproxEqAbs(@as(f64, 1), one.center, 1e-12);
    const two = fromLogRatios(logRatiosForTest(&.{ 1.25, 0.8 }, &buffer));
    try std.testing.expectApproxEqAbs(@as(f64, 0), two.center, 1e-12);
}

test "[unit] - [change by round]: uses the published signed-rank cut-offs" {
    const published = [_]struct { rounds: usize, cut: ?u64 }{
        .{ .rounds = 5, .cut = null }, .{ .rounds = 6, .cut = 0 },
        .{ .rounds = 7, .cut = 2 },    .{ .rounds = 8, .cut = 3 },
        .{ .rounds = 9, .cut = 5 },    .{ .rounds = 10, .cut = 8 },
        .{ .rounds = 12, .cut = 13 },  .{ .rounds = 15, .cut = 25 },
        .{ .rounds = 20, .cut = 52 },  .{ .rounds = 25, .cut = 89 },
        .{ .rounds = 30, .cut = 137 }, .{ .rounds = 50, .cut = 434 },
    };
    for (published) |entry| try std.testing.expectEqual(entry.cut, rankCut(entry.rounds));
    var previous: u64 = 0;
    for (min_rounds_for_range..400) |rounds| {
        const cut = rankCut(rounds).?;
        try std.testing.expect(cut >= previous);
        try std.testing.expect(cut < rounds * (rounds + 1) / 4);
        previous = cut;
    }
}

test "[property] - [change by round]: agrees with every pair written out" {
    var prng = std.Random.DefaultPrng.init(0x20c4);
    const random = prng.random();
    var values: [40]f64 = undefined;
    var pairs: [820]f64 = undefined;
    for (0..300) |_| {
        const n = random.intRangeAtMost(usize, 1, values.len);
        const step = random.boolean();
        for (values[0..n]) |*value| {
            value.* = random.floatNorm(f64) * 0.1;
            if (step) value.* = @round(value.* * 20) / 20;
        }
        const change = fromLogRatios(values[0..n]);
        var count: usize = 0;
        for (0..n) |i| for (i..n) |j| {
            pairs[count] = values[i] / 2 + values[j] / 2;
            count += 1;
        };
        std.mem.sort(f64, pairs[0..count], {}, std.sort.asc(f64));
        const middle = (pairs[(count - 1) / 2] + pairs[count / 2]) / 2;
        try std.testing.expectApproxEqAbs(std.math.expm1(middle), change.center, 1e-12);
        if (rankCut(n)) |rank_cut| {
            const cut: usize = @intCast(rank_cut);
            const range = change.range.?;
            try std.testing.expectApproxEqAbs(std.math.expm1(pairs[cut]), range.low, 1e-12);
            try std.testing.expectApproxEqAbs(std.math.expm1(pairs[count - 1 - cut]), range.high, 1e-12);
            try std.testing.expect(range.low <= change.center and change.center <= range.high);
        } else try std.testing.expectEqual(@as(?Change.Range, null), change.range);
    }
}

test "[property] - [change by round]: holds the true change in about 95% of noisy runs" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var values: [80]f64 = undefined;
    for ([_]usize{ 10, 80 }) |n| {
        var held: usize = 0;
        for (0..2000) |_| {
            for (values[0..n]) |*value| value.* = random.floatNorm(f64) * 0.05 + @log(1.02);
            const range = fromLogRatios(values[0..n]).range.?;
            held += @intFromBool(range.low <= 0.02 and 0.02 <= range.high);
        }
        try std.testing.expect(held >= 1860 and held <= 1945);
    }
    const large = try std.testing.allocator.alloc(f64, 10_000);
    defer std.testing.allocator.free(large);
    for (large) |*value| value.* = random.floatNorm(f64) * 0.05 + @log(1.02);
    const range = fromLogRatios(large).range.?;
    try std.testing.expect(range.low > 0.018 and range.high < 0.022);
}
