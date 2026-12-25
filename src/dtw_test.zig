// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

const std = @import("std");
const dtw = @import("dtw.zig");
const types = @import("types.zig");
const expect = std.testing.expect;
const expectApprox = std.testing.expectApproxEqAbs;

// ============================================================================
// Constrained DTW
// ============================================================================

test "constrained DTW: identical series -> distance 0" {
    const a = [_]f64{ 1, 2, 3, 4, 5 };

    const result = try dtw.constrainedDTW(std.testing.allocator, &a, &a, 0);
    defer result.deinit(std.testing.allocator);
    try expectApprox(result.distance, 0.0, 1e-10);
    try expect(result.path.len == 5);
}

test "constrained DTW: different series -> positive distance" {
    const a = [_]f64{ 1, 2, 3, 4, 5 };
    const b = [_]f64{ 2, 3, 4, 5, 6 };

    const result = try dtw.constrainedDTW(std.testing.allocator, &a, &b, 2);
    defer result.deinit(std.testing.allocator);
    try expect(result.distance > 0);
    try expect(result.path.len > 0);
}

test "constrained DTW: empty series -> error" {
    const a = [_]f64{1};
    const empty: []const f64 = &.{};

    const result = dtw.constrainedDTW(std.testing.allocator, empty, &a, 0);
    try expect(result == error.InvalidInput);
}

test "constrained DTW: symmetry" {
    const a = [_]f64{ 1, 3, 5, 2, 4 };
    const b = [_]f64{ 2, 4, 1, 3, 5 };

    const result_ab = try dtw.constrainedDTW(std.testing.allocator, &a, &b, 0);
    defer result_ab.deinit(std.testing.allocator);
    const result_ba = try dtw.constrainedDTW(std.testing.allocator, &b, &a, 0);
    defer result_ba.deinit(std.testing.allocator);
    try expectApprox(result_ab.distance, result_ba.distance, 1e-10);
}

test "constrained DTW: non-negative" {
    const a = [_]f64{ 1, 3, 5, 2, 4 };
    const b = [_]f64{ 2, 4, 1, 3, 5 };

    const result = try dtw.constrainedDTW(std.testing.allocator, &a, &b, 0);
    defer result.deinit(std.testing.allocator);
    try expect(result.distance >= 0);
}

// ============================================================================
// Derivative DTW
// ============================================================================

test "derivative DTW: identical series -> distance 0" {
    const a = [_]f64{ 1, 2, 3, 4, 5 };

    const result = try dtw.derivativeDTW(std.testing.allocator, &a, &a, 0);
    defer result.deinit(std.testing.allocator);
    try expectApprox(result.distance, 0.0, 1e-10);
}

test "derivative DTW: too short -> error" {
    const a = [_]f64{1};

    const result = dtw.derivativeDTW(std.testing.allocator, &a, &a, 0);
    try expect(result == error.InvalidInput);
}

// ============================================================================
// Open-End DTW
// ============================================================================

test "open-end DTW: identical series" {
    const a = [_]f64{ 1, 2, 3, 4, 5 };

    const result = try dtw.openEndDTW(std.testing.allocator, &a, &a, 0);
    defer result.deinit(std.testing.allocator);
    try expectApprox(result.distance, 0.0, 1e-10);
}

test "open-end DTW: partial match" {
    const a = [_]f64{ 1, 2, 3, 4, 5 };
    const b = [_]f64{ 1, 2, 3, 4, 5, 100, 200 };

    const result = try dtw.openEndDTW(std.testing.allocator, &a, &b, 0);
    defer result.deinit(std.testing.allocator);
    // Should match the first 5 elements well.
    try expect(result.distance < 5.0);
}

// ============================================================================
// Shape DTW
// ============================================================================

test "shape DTW: identical series" {
    const a = [_]f64{ 1, 2, 3, 4, 5 };

    const result = try dtw.shapeDTW(std.testing.allocator, &a, &a, 0, 3);
    defer result.deinit(std.testing.allocator);
    try expectApprox(result.distance, 0.0, 1e-10);
}

// ============================================================================
// Soft DTW
// ============================================================================

test "soft DTW: identical series -> near-zero distance" {
    const a = [_]f64{ 1, 2, 3, 4, 5 };

    const dist = try dtw.softDTW(std.testing.allocator, &a, &a, 1.0);
    // Soft DTW on identical series is not exactly 0 due to smoothing, but should be small.
    try expect(dist < 1.0);
}

test "soft DTW: empty series -> error" {
    const a = [_]f64{1};
    const empty: []const f64 = &.{};

    const result = dtw.softDTW(std.testing.allocator, empty, &a, 1.0);
    try expect(result == error.InvalidInput);
}

// ============================================================================
// LB_Keogh
// ============================================================================

test "LB_Keogh: lower bound property" {
    const a = [_]f64{ 1, 3, 5, 2, 4 };
    const b = [_]f64{ 2, 4, 1, 3, 5 };

    const lb = dtw.lbKeogh(&a, &b, 1);

    const result = try dtw.constrainedDTW(std.testing.allocator, &a, &b, 1);
    defer result.deinit(std.testing.allocator);

    try expect(lb <= result.distance + 1e-10);
}

test "LB_Keogh: empty series -> 0" {
    const empty: []const f64 = &.{};
    const a = [_]f64{1};
    const lb = dtw.lbKeogh(empty, &a, 1);
    try expectApprox(lb, 0.0, 1e-10);
}

test "LB_Keogh: identical series -> 0" {
    const a = [_]f64{ 1, 2, 3 };
    const lb = dtw.lbKeogh(&a, &a, 1);
    try expectApprox(lb, 0.0, 1e-10);
}

// ============================================================================
// Security: Empty and invalid input guards (idiomatic Zig error unions)
// ============================================================================

test "constrained DTW: first slice empty -> error" {
    const a = [_]f64{ 1, 2, 3 };
    const empty: []const f64 = &.{};

    const result = dtw.constrainedDTW(std.testing.allocator, empty, &a, 0);
    try expect(result == error.InvalidInput);
}

test "constrained DTW: second slice empty -> error" {
    const a = [_]f64{ 1, 2, 3 };
    const empty: []const f64 = &.{};

    const result = dtw.constrainedDTW(std.testing.allocator, &a, empty, 0);
    try expect(result == error.InvalidInput);
}

test "derivative DTW: single-element slices -> error" {
    const a = [_]f64{ 1, 2, 3 };
    const short = [_]f64{1};

    const result = dtw.derivativeDTW(std.testing.allocator, &short, &a, 0);
    try expect(result == error.InvalidInput);
}

test "open-end DTW: empty slice -> error" {
    const a = [_]f64{ 1, 2, 3 };
    const empty: []const f64 = &.{};

    const result = dtw.openEndDTW(std.testing.allocator, empty, &a, 0);
    try expect(result == error.InvalidInput);
}

test "shape DTW: empty slice -> error" {
    const a = [_]f64{ 1, 2, 3 };
    const empty: []const f64 = &.{};

    const result = dtw.shapeDTW(std.testing.allocator, empty, &a, 0, 3);
    try expect(result == error.InvalidInput);
}

test "shape DTW: zero descriptor_len -> error" {
    const a = [_]f64{ 1, 2, 3 };

    const result = dtw.shapeDTW(std.testing.allocator, &a, &a, 0, 0);
    try expect(result == error.InvalidInput);
}

test "soft DTW: empty slice -> error" {
    const a = [_]f64{ 1, 2, 3 };
    const empty: []const f64 = &.{};

    const result = dtw.softDTW(std.testing.allocator, empty, &a, 1.0);
    try expect(result == error.InvalidInput);
}

test "soft DTW: second slice empty -> error" {
    const a = [_]f64{ 1, 2, 3 };
    const empty: []const f64 = &.{};

    const result = dtw.softDTW(std.testing.allocator, &a, empty, 1.0);
    try expect(result == error.InvalidInput);
}

// ============================================================================
// Bounds, extreme values and comparison with a reference
// ============================================================================

const inf = std.math.inf(f64);
const nan = std.math.nan(f64);
const testing = std.testing;

const Variant = enum { constrained, derivative, open_end, shape };

fn runVariant(allocator: std.mem.Allocator, variant: Variant, a: []const f64, b: []const f64, band: usize, descriptor_len: usize) !types.DtwResult {
    return switch (variant) {
        .constrained => dtw.constrainedDTW(allocator, a, b, band),
        .derivative => dtw.derivativeDTW(allocator, a, b, band),
        .open_end => dtw.openEndDTW(allocator, a, b, band),
        .shape => dtw.shapeDTW(allocator, a, b, band, descriptor_len),
    };
}

/// Straightforward reference: walks every warp path without a matrix.
const Reference = struct {
    a: []const f64,
    b: []const f64,
    band: usize,
    descriptor_len: usize,

    fn at(values: []const f64, index: usize, offset: isize) f64 {
        const i = @as(isize, @intCast(index)) + offset;
        return values[@intCast(std.math.clamp(i, 0, @as(isize, @intCast(values.len - 1))))];
    }

    fn cost(self: Reference, i: usize, j: usize) f64 {
        var sum: f64 = 0;
        const half: isize = @intCast(self.descriptor_len / 2);
        for (0..self.descriptor_len) |k| {
            const offset = @as(isize, @intCast(k)) - half;
            const d = at(self.a, i, offset) - at(self.b, j, offset);
            sum += d * d;
        }
        return sum;
    }

    fn inBand(self: Reference, i: usize, j: usize) bool {
        return self.band == 0 or @max(i, j) - @min(i, j) <= self.band;
    }

    /// Lowest cost of a path from the start to (i, j); infinite if none.
    fn lowest(self: Reference, i: usize, j: usize) f64 {
        if (!self.inBand(i, j)) return inf;
        const local = self.cost(i, j);
        if (i == 0 and j == 0) return local;
        var best = inf;
        if (i > 0 and j > 0) best = @min(best, self.lowest(i - 1, j - 1));
        if (i > 0) best = @min(best, self.lowest(i - 1, j));
        if (j > 0) best = @min(best, self.lowest(i, j - 1));
        return local + best;
    }

    /// Sum of exp(-cost / gamma) over every path from the start to (i, j).
    fn weight(self: Reference, i: usize, j: usize, gamma: f64) f64 {
        const local = @exp(-self.cost(i, j) / gamma);
        if (i == 0 and j == 0) return local;
        var sum: f64 = 0;
        if (i > 0 and j > 0) sum += self.weight(i - 1, j - 1, gamma);
        if (i > 0) sum += self.weight(i - 1, j, gamma);
        if (j > 0) sum += self.weight(i, j - 1, gamma);
        return local * sum;
    }
};

/// The path starts at the origin, moves by single steps inside the band
/// and costs what the distance says.
fn checkPath(ref: Reference, result: types.DtwResult, open_end: bool) !void {
    const path = result.path;
    try testing.expect(path.len > 0 and path.len < ref.a.len + ref.b.len);
    try testing.expectEqual(types.PathPoint{ .i = 0, .j = 0 }, path[0]);
    const last = path[path.len - 1];
    try testing.expectEqual(ref.a.len - 1, @as(usize, @intCast(last.i)));
    if (!open_end) try testing.expectEqual(ref.b.len - 1, @as(usize, @intCast(last.j)));
    var sum: f64 = 0;
    for (path, 0..) |p, k| {
        try testing.expect(ref.inBand(@intCast(p.i), @intCast(p.j)));
        sum += ref.cost(@intCast(p.i), @intCast(p.j));
        if (k == 0) continue;
        const di = p.i - path[k - 1].i;
        const dj = p.j - path[k - 1].j;
        try testing.expect(di >= 0 and di <= 1 and dj >= 0 and dj <= 1 and di + dj > 0);
    }
    try testing.expectApproxEqAbs(@sqrt(sum), result.distance, 1e-9);
}

fn differences(out: []f64, values: []const f64) []const f64 {
    for (0..values.len - 1) |i| out[i] = values[i + 1] - values[i];
    return out[0 .. values.len - 1];
}

test "DTW: every length and band agrees with the reference" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var buf_a: [6]f64 = undefined;
    var buf_b: [6]f64 = undefined;
    var diff_a: [6]f64 = undefined;
    var diff_b: [6]f64 = undefined;
    for (1..buf_a.len + 1) |n| for (1..buf_b.len + 1) |m| for (0..9) |band| {
        const a = buf_a[0..n];
        const b = buf_b[0..m];
        for (a) |*v| v.* = random.float(f64) * 20 - 10;
        for (b) |*v| v.* = random.float(f64) * 20 - 10;
        for (std.enums.values(Variant)) |variant| {
            const descriptor_len = if (variant == .shape) random.intRangeAtMost(usize, 1, 15) else 1;
            const result = runVariant(testing.allocator, variant, a, b, band, descriptor_len);
            if (variant == .derivative and (n < 2 or m < 2)) {
                try testing.expectError(error.InvalidInput, result);
                continue;
            }
            const ref: Reference = .{
                .a = if (variant == .derivative) differences(&diff_a, a) else a,
                .b = if (variant == .derivative) differences(&diff_b, b) else b,
                .band = band,
                .descriptor_len = descriptor_len,
            };
            var lowest = ref.lowest(ref.a.len - 1, ref.b.len - 1);
            if (variant == .open_end) {
                for (0..ref.b.len) |j| lowest = @min(lowest, ref.lowest(ref.a.len - 1, j));
            }
            if (lowest == inf) {
                try testing.expectError(error.InvalidInput, result);
                continue;
            }
            const ok = try result;
            defer ok.deinit(testing.allocator);
            try testing.expectApproxEqAbs(@sqrt(lowest), ok.distance, 1e-9);
            try checkPath(ref, ok, variant == .open_end);
        }
    };
}

test "DTW: a band below the length difference is refused" {
    const long: [10]f64 = @splat(1);
    const short: [3]f64 = @splat(1);
    for ([_]Variant{ .constrained, .derivative, .shape }) |variant| {
        for (1..7) |band| {
            try testing.expectError(error.InvalidInput, runVariant(testing.allocator, variant, &long, &short, band, 3));
            try testing.expectError(error.InvalidInput, runVariant(testing.allocator, variant, &short, &long, band, 3));
        }
        const result = try runVariant(testing.allocator, variant, &long, &short, 7, 3);
        result.deinit(testing.allocator);
    }
    // The second series may stay unfinished, the first may not.
    try testing.expectError(error.InvalidInput, dtw.openEndDTW(testing.allocator, &long, &short, 1));
    const result = try dtw.openEndDTW(testing.allocator, &short, &long, 1);
    result.deinit(testing.allocator);
}

test "DTW: values without a finite distance are refused" {
    const good = [_]f64{ 1, 2, 3, 4 };
    for ([_]f64{ nan, inf, -inf, 1e200, -1e200, std.math.floatMax(f64) }) |bad| {
        for (0..good.len) |position| {
            var values = good;
            values[position] = bad;
            for (std.enums.values(Variant)) |variant| {
                try testing.expectError(error.InvalidInput, runVariant(testing.allocator, variant, &values, &good, 0, 3));
                // An open end can leave out a huge value of the second series.
                if (variant == .open_end and std.math.isFinite(bad) and position > 0) continue;
                try testing.expectError(error.InvalidInput, runVariant(testing.allocator, variant, &good, &values, 0, 3));
            }
            try testing.expectError(error.InvalidInput, dtw.softDTW(testing.allocator, &values, &good, 1));
            try testing.expectError(error.InvalidInput, dtw.softDTW(testing.allocator, &good, &values, 1));
        }
    }
}

test "DTW: huge values with a finite distance are aligned" {
    const a = [_]f64{ 1e200, 1e200, -1e200 };
    const b = [_]f64{ 1e200, -1e200, -1e200 };
    for ([_]Variant{ .constrained, .open_end }) |variant| {
        const result = try runVariant(testing.allocator, variant, &a, &b, 0, 1);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(@as(f64, 0), result.distance);
    }
    try testing.expect(std.math.isFinite(try dtw.softDTW(testing.allocator, &a, &b, 1)));
}

test "DTW: huge bands and descriptors" {
    const a = [_]f64{ 1, 2, 3 };
    const b = [_]f64{ 1, 2, 5 };
    const max = std.math.maxInt(usize);
    for (std.enums.values(Variant)) |variant| {
        const wide = try runVariant(testing.allocator, variant, &a, &b, max, 3);
        defer wide.deinit(testing.allocator);
        const full = try runVariant(testing.allocator, variant, &a, &b, 0, 3);
        defer full.deinit(testing.allocator);
        try testing.expectEqual(full.distance, wide.distance);
    }
    const result = try dtw.shapeDTW(testing.allocator, &a, &b, 0, max);
    defer result.deinit(testing.allocator);
    try testing.expect(std.math.isFinite(result.distance));
    try testing.expectEqual(dtw.lbKeogh(&a, &b, 3), dtw.lbKeogh(&a, &b, max));
}

test "soft DTW: agrees with the sum over all paths" {
    var prng = std.Random.DefaultPrng.init(0x50f7);
    const random = prng.random();
    var buf_a: [5]f64 = undefined;
    var buf_b: [5]f64 = undefined;
    for (1..buf_a.len + 1) |n| for (1..buf_b.len + 1) |m| for ([_]f64{ 0.5, 1, 10 }) |gamma| {
        for (buf_a[0..n]) |*v| v.* = random.float(f64) * 2;
        for (buf_b[0..m]) |*v| v.* = random.float(f64) * 2;
        const ref: Reference = .{ .a = buf_a[0..n], .b = buf_b[0..m], .band = 0, .descriptor_len = 1 };
        const expected = -gamma * @log(ref.weight(n - 1, m - 1, gamma));
        try testing.expectApproxEqAbs(expected, try dtw.softDTW(testing.allocator, ref.a, ref.b, gamma), 1e-9);
    };
}

test "soft DTW: a gamma without a finite distance is refused" {
    const a = [_]f64{ 1, 2, 3 };
    try testing.expectError(error.InvalidInput, dtw.softDTW(testing.allocator, &a, &a, inf));
    // Not above zero, NaN included: the documented default of 1.
    const default = try dtw.softDTW(testing.allocator, &a, &a, 1);
    for ([_]f64{ nan, 0, -1, -inf }) |gamma| {
        try testing.expectEqual(default, try dtw.softDTW(testing.allocator, &a, &a, gamma));
    }
}

test "DTW: no allocation failure leaks or goes unreported" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator, variant: Variant) !void {
            const a = [_]f64{ 1, 5, 2, 4 };
            const b = [_]f64{ 2, 4, 1 };
            const result = try runVariant(allocator, variant, &a, &b, 0, 3);
            result.deinit(allocator);
        }
    };
    for (std.enums.values(Variant)) |variant| {
        try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{variant});
    }
}

test "open-end DTW: a non-finite tail of the second series is refused" {
    const a = [_]f64{ 1, 2 };
    for ([_]f64{ nan, inf, -inf }) |tail| {
        const b = [_]f64{ 1, 2, 3, tail };
        try testing.expectError(error.InvalidInput, dtw.openEndDTW(testing.allocator, &a, &b, 0));
        try testing.expectError(error.InvalidInput, dtw.openEndDTW(testing.allocator, &a, &b, 1));
    }
}

test "soft DTW: no allocation failure leaks or goes unreported" {
    const Case = struct {
        fn run(allocator: std.mem.Allocator) !void {
            _ = try dtw.softDTW(allocator, &.{ 1, 5, 2, 4 }, &.{ 2, 4, 1 }, 1);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.run, .{});
}

test "LB_Keogh: huge bands on series beyond the stack buffers" {
    const len = 8200;
    const a = try testing.allocator.alloc(f64, len);
    defer testing.allocator.free(a);
    const b = try testing.allocator.alloc(f64, len);
    defer testing.allocator.free(b);
    for (a, b, 0..) |*x, *y, i| {
        x.* = @floatFromInt(i % 7);
        y.* = @floatFromInt(i % 4);
    }
    // The envelope is 0 to 3: only the 4, 5 and 6 in `a` lie outside.
    var sum: f64 = 0;
    for (a) |x| sum += @max(x - 3, 0) * @max(x - 3, 0);
    for ([_]usize{ len, std.math.maxInt(usize) - 1, std.math.maxInt(usize) }) |band| {
        try testing.expectApproxEqAbs(@sqrt(sum), dtw.lbKeogh(a, b, band), 1e-9);
    }
}
