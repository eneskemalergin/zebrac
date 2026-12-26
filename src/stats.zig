//! All statistics of zebrac, on plain numbers.
//!
//! A summary has the mean, the sample standard deviation, and order statistics without
//! interpolation. The quartiles mirror each other, and the median of an even count is
//! the midpoint of the two middle values, rounded down. Outliers lie more than 1.5
//! times the quartile distance outside the quartiles; they are counted, never removed.
//! A change compares two commands inside each round, so a slow moment reaches both. It
//! is a fraction: 0.02 is two percent more. Its center is the Hodges-Lehmann estimate
//! of the logarithms of the ratios, and its range is that of the two-sided 95%
//! signed-rank test: exact up to 64 rounds, equal or one rank wider above.

const std = @import("std");

// --- Summary of one metric ---

pub const high_outlier_percent: f64 = 10;
const min_outliers: u64 = 2;

pub const Measurement = struct {
    q1: u64,
    median: u64,
    q3: u64,
    min: u64,
    max: u64,
    mean: f64,
    std_dev: f64,
    outlier_count: u64,
    sample_count: u64,
    unit: Unit,

    pub const Unit = enum { nanoseconds, bytes, count };

    pub fn outlierPercent(self: Measurement) f64 {
        return @as(f64, @floatFromInt(self.outlier_count)) / @as(f64, @floatFromInt(self.sample_count)) * 100;
    }

    pub fn hasManyOutliers(self: Measurement) bool {
        return self.outlier_count >= min_outliers and self.outlierPercent() >= high_outlier_percent;
    }
};

pub fn summarize(values: []u64, unit: Measurement.Unit) Measurement {
    std.debug.assert(values.len > 0);
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    const count: f64 = @floatFromInt(values.len);
    var total: f64 = 0;
    for (values) |value| total += @floatFromInt(value);
    const mean = total / count;
    var squares: f64 = 0;
    for (values) |value| {
        const deviation = @as(f64, @floatFromInt(value)) - mean;
        squares += deviation * deviation;
    }

    const last = values.len - 1;
    const q1 = values[values.len / 4];
    const q3 = values[last - values.len / 4];
    const middle_low = values[last / 2];
    const middle_high = values[values.len / 2];
    const reach = 1.5 * @as(f64, @floatFromInt(q3 - q1));
    const low_fence = @as(f64, @floatFromInt(q1)) - reach;
    const high_fence = @as(f64, @floatFromInt(q3)) + reach;
    var outlier_count: u64 = 0;
    for (values) |value| {
        const v: f64 = @floatFromInt(value);
        if (v < low_fence or v > high_fence) outlier_count += 1;
    }
    return .{
        .q1 = q1,
        .median = middle_low + (middle_high - middle_low) / 2,
        .q3 = q3,
        .min = values[0],
        .max = values[last],
        .mean = mean,
        .std_dev = if (values.len < 2) 0 else @sqrt(squares / (count - 1)),
        .outlier_count = outlier_count,
        .sample_count = values.len,
        .unit = unit,
    };
}

pub fn ratioOfTotals(above: ?Measurement, below: ?Measurement) ?f64 {
    const over = above orelse return null;
    const under = below orelse return null;
    return if (under.mean > 0) over.mean / under.mean else null;
}

// --- Change by round ---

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

pub fn logRatio(before: u64, after: u64) ?f64 {
    if (before == 0 or after == 0) return null;
    return @log(@as(f64, @floatFromInt(after)) / @as(f64, @floatFromInt(before)));
}

pub fn changeFromLogRatios(log_ratios: []f64) Change {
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

test "[unit] - [metric summary]: matches hand-checked values" {
    const max = std.math.maxInt(u64);
    const cases = [_]struct {
        values: []const u64,
        q1: u64,
        median: u64,
        q3: u64,
        mean: f64,
        std_dev: f64,
        outliers: u64 = 0,
    }{
        .{ .values = &.{42}, .q1 = 42, .median = 42, .q3 = 42, .mean = 42, .std_dev = 0 },
        .{ .values = &.{ 200, 100 }, .q1 = 100, .median = 150, .q3 = 200, .mean = 150, .std_dev = @sqrt(5000.0) },
        .{ .values = &.{ 300, 100, 200 }, .q1 = 100, .median = 200, .q3 = 300, .mean = 200, .std_dev = 100 },
        .{ .values = &.{ 30, 10, 20, 40 }, .q1 = 20, .median = 25, .q3 = 30, .mean = 25, .std_dev = @sqrt(500.0 / 3.0) },
        .{ .values = &.{ 100, 100, 100 }, .q1 = 100, .median = 100, .q3 = 100, .mean = 100, .std_dev = 0 },
        .{ .values = &.{ 12, 1, 100, 6, 3, 9, 4, 11, 2, 8, 5, 10, 7 }, .q1 = 4, .median = 7, .q3 = 10, .mean = 178.0 / 13.0, .std_dev = @sqrt((10650.0 - 178.0 * 178.0 / 13.0) / 12.0), .outliers = 1 },
        .{ .values = &.{ 1, 100, 1, 1, 1 }, .q1 = 1, .median = 1, .q3 = 1, .mean = 20.8, .std_dev = @sqrt(7840.8 / 4.0), .outliers = 1 },
        .{ .values = &.{ 1, 90, 100, 100, 101, 102 }, .q1 = 90, .median = 100, .q3 = 101, .mean = 494.0 / 6.0, .std_dev = @sqrt((48706.0 - 494.0 * 494.0 / 6.0) / 5.0), .outliers = 1 },
        .{ .values = &.{ 4, 1 }, .q1 = 1, .median = 2, .q3 = 4, .mean = 2.5, .std_dev = @sqrt(4.5) },
        .{ .values = &.{ max, max - 3 }, .q1 = max - 3, .median = max - 2, .q3 = max, .mean = @floatFromInt(max), .std_dev = 0 },
    };
    for (cases) |c| {
        var buffer: [16]u64 = undefined;
        const values = buffer[0..c.values.len];
        @memcpy(values, c.values);
        const m = summarize(values, .count);
        try std.testing.expectEqual(c.q1, m.q1);
        try std.testing.expectEqual(c.median, m.median);
        try std.testing.expectEqual(c.q3, m.q3);
        try std.testing.expectEqual(std.mem.min(u64, c.values), m.min);
        try std.testing.expectEqual(std.mem.max(u64, c.values), m.max);
        try std.testing.expectApproxEqRel(c.mean, m.mean, 1e-14);
        try std.testing.expectApproxEqRel(c.std_dev, m.std_dev, 1e-12);
        try std.testing.expectEqual(c.outliers, m.outlier_count);
        try std.testing.expectEqual(c.values.len, m.sample_count);
    }
}

test "[edge] - [ratio of totals]: weighs every sample by its size and needs a denominator" {
    var above = [_]u64{ 4000, 100 };
    var below = [_]u64{ 1000, 200 };
    var none = [_]u64{ 0, 0 };
    const cycles = summarize(&below, .count);
    try std.testing.expectEqual(@as(?f64, 4100.0 / 1200.0), ratioOfTotals(summarize(&above, .count), cycles));
    try std.testing.expectEqual(@as(?f64, 0), ratioOfTotals(summarize(&none, .count), cycles));
    try std.testing.expectEqual(@as(?f64, null), ratioOfTotals(cycles, summarize(&none, .count)));
}

test "[fuzz] - [metric summary]: keeps bounds and counts valid" {
    try std.testing.fuzz({}, struct {
        fn check(_: void, smith: *std.testing.Smith) !void {
            @disableInstrumentation();
            var buffer: [32]u64 = undefined;
            const values = buffer[0..smith.valueRangeAtMost(u8, 1, 32)];
            for (values) |*value| value.* = smith.valueRangeAtMost(u64, 0, std.math.maxInt(u32));
            const m = summarize(values, .count);
            try std.testing.expectEqual(values.len, m.sample_count);
            try std.testing.expect(m.min <= m.q1 and m.q1 <= m.median and m.median <= m.q3 and m.q3 <= m.max);
            try std.testing.expect(m.outlier_count < values.len);
        }
    }.check, .{});
}

fn logRatiosForTest(values: []const f64, out: []f64) []f64 {
    for (values, out[0..values.len]) |value, *log_ratio| log_ratio.* = @log(value);
    return out[0..values.len];
}

test "[unit] - [change by round]: matches hand-checked ratios" {
    var buffer: [8]f64 = undefined;
    const six = changeFromLogRatios(logRatiosForTest(&.{ 1.01, 0.99, 1.04, 0.97, 1.08, 1.03 }, &buffer));
    try std.testing.expectApproxEqAbs(@as(f64, -0.03), six.range.?.low, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.08), six.range.?.high, 1e-12);
    try std.testing.expect(!six.isClear());

    const same = changeFromLogRatios(logRatiosForTest(&.{ 1.02, 1.02, 1.02, 1.02, 1.02, 1.02, 1.02 }, &buffer));
    try std.testing.expectApproxEqAbs(@as(f64, 0.02), same.center, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.02), same.range.?.low, 1e-12);
    try std.testing.expect(same.isClear());

    const five = changeFromLogRatios(logRatiosForTest(&.{ 0.5, 0.5, 0.5, 0.5, 0.5 }, &buffer));
    try std.testing.expectApproxEqAbs(@as(f64, -0.5), five.center, 1e-12);
    try std.testing.expectEqual(@as(?Change.Range, null), five.range);
    try std.testing.expect(!five.isClear());

    const one = changeFromLogRatios(logRatiosForTest(&.{2}, &buffer));
    try std.testing.expectApproxEqAbs(@as(f64, 1), one.center, 1e-12);
    const two = changeFromLogRatios(logRatiosForTest(&.{ 1.25, 0.8 }, &buffer));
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
        const change = changeFromLogRatios(values[0..n]);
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
            const range = changeFromLogRatios(values[0..n]).range.?;
            held += @intFromBool(range.low <= 0.02 and 0.02 <= range.high);
        }
        try std.testing.expect(held >= 1860 and held <= 1945);
    }
    const large = try std.testing.allocator.alloc(f64, 10_000);
    defer std.testing.allocator.free(large);
    for (large) |*value| value.* = random.floatNorm(f64) * 0.05 + @log(1.02);
    const range = changeFromLogRatios(large).range.?;
    try std.testing.expect(range.low > 0.018 and range.high < 0.022);
}
