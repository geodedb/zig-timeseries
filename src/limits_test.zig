// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Sizes, values and allocation failures at the limits of the numeric
//! functions (SONNY-8466).

const std = @import("std");
const testing = std.testing;
const distances = @import("distances.zig");
const dtw = @import("dtw.zig");
const invariants = @import("invariants.zig");
const matrix_profile = @import("matrix_profile.zig");
const parallel = @import("parallel.zig");
const pelt = @import("pelt.zig");
const preprocess = @import("preprocess.zig");
const spectral = @import("spectral.zig");
const tp = @import("thread_pool");

const gpa = testing.allocator;
const max = std.math.maxInt(usize);

fn ramp(n: usize) ![]f64 {
    const values = try gpa.alloc(f64, n);
    for (values, 0..) |*v, i| v.* = @floatFromInt(i % 97);
    return values;
}

test "limits: shape DTW" {
    const values = try ramp(5000);
    defer gpa.free(values);
    try testing.expectError(error.SeriesTooLong, dtw.shapeDTW(gpa, values, values, 0, max));
}

test "limits: soft DTW" {
    const values = try ramp(40_000);
    defer gpa.free(values);
    try testing.expectError(error.SeriesTooLong, dtw.softDTW(gpa, values, values, 1));
}

test "limits: DTW distance" {
    const values = try ramp(100_000);
    defer gpa.free(values);
    try testing.expectError(error.SeriesTooLong, dtw.constrainedDTWDistance(gpa, values, values, 0));
    // Too large for the matrix that a path needs.
    try testing.expectError(error.AllocationTooLarge, dtw.constrainedDTW(gpa, values, values, 5));
    try testing.expectEqual(@as(f64, 0), try dtw.constrainedDTWDistance(gpa, values, values, 5));
}

test "constrainedDTWDistance: equals the distance of constrainedDTW" {
    var prng = std.Random.DefaultPrng.init(8466);
    const random = prng.random();
    var buf_a: [40]f64 = undefined;
    var buf_b: [40]f64 = undefined;
    for (0..500) |_| {
        const a = buf_a[0..random.intRangeAtMost(usize, 1, buf_a.len)];
        const b = buf_b[0..random.intRangeAtMost(usize, 1, buf_b.len)];
        for (a) |*v| v.* = random.float(f64);
        for (b) |*v| v.* = random.float(f64);
        const band = random.uintLessThan(usize, 45);
        const full = dtw.constrainedDTW(gpa, a, b, band) catch |err| {
            try testing.expectError(err, dtw.constrainedDTWDistance(gpa, a, b, band));
            continue;
        };
        defer full.deinit(gpa);
        try testing.expectEqual(full.distance, try dtw.constrainedDTWDistance(gpa, a, b, band));
    }
}

test "limits: mpDist" {
    const values = try ramp(60_000);
    defer gpa.free(values);
    try testing.expectError(error.SeriesTooLong, matrix_profile.mpDist(gpa, values, values, 20_000));
    try testing.expectError(error.SeriesTooLong, parallel.parallelMpDistAbJoin(gpa, null, values, values, 20_000, .{}));
}

test "limits: PELT length" {
    const values = try ramp(100_001);
    defer gpa.free(values);
    try testing.expectError(error.SeriesTooLong, pelt.pelt(gpa, values, 5, 2));
}

test "limits: PELT minimum size" {
    const found = try pelt.pelt(gpa, &.{ 1, 1, 5, 5 }, 1, max);
    defer gpa.free(found);
    try testing.expectEqual(@as(usize, 0), found.len);
}

test "limits: cross-correlation of large and small values" {
    for ([_]f64{ 1e200, 1e-170 }) |scale| {
        for ([_]usize{ 10, 100 }) |n| {
            const values = try ramp(n);
            defer gpa.free(values);
            for (values) |*v| v.* *= scale;
            const result = try distances.crossCorrelate(gpa, values, values);
            try testing.expectApproxEqAbs(1, result.correlation, 1e-9);
            try testing.expectEqual(@as(i32, 0), result.lag);
            try testing.expectApproxEqAbs(0, try distances.sbd(gpa, values, values), 1e-9);
        }
    }
    const inf = std.math.inf(f64);
    for ([_]f64{ inf, -inf, std.math.nan(f64) }) |bad| {
        try testing.expectError(error.InvalidInput, distances.crossCorrelate(gpa, &.{ 1, bad }, &.{ 1, 2 }));
        try testing.expectError(error.InvalidInput, distances.crossCorrelate(gpa, &.{ 1, 2 }, &.{ bad, 1 }));
    }
}

test "limits: cross-correlation without memory" {
    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    const small = try ramp(100);
    defer gpa.free(small);
    const direct = try distances.crossCorrelate(failing.allocator(), small, small);
    try testing.expectApproxEqAbs(1, direct.correlation, 1e-9);

    const large = try ramp(300_000);
    defer gpa.free(large);
    try testing.expectError(error.OutOfMemory, distances.crossCorrelate(failing.allocator(), large, large));
}

test "limits: LB_Keogh without a band" {
    const a = [_]f64{ 0, 7, 0 };
    const b = [_]f64{ 0, 0, 0, 0, 0, 0, 7, 0 };
    const full = try dtw.constrainedDTW(gpa, &a, &b, 0);
    defer full.deinit(gpa);
    try testing.expectEqual(@as(f64, 0), full.distance);
    try testing.expectEqual(@as(f64, 0), dtw.lbKeogh(&a, &b, 0));
}

test "limits: baseline window" {
    const values = [_]f64{ 1, 5, 2, 8 };
    const smallest = try preprocess.baselineCorrectAlloc(gpa, &values, 0);
    defer gpa.free(smallest);
    for ([_]f64{ -1, -1e300, -std.math.inf(f64), std.math.nan(f64) }) |pct| {
        const result = try preprocess.baselineCorrectAlloc(gpa, &values, pct);
        defer gpa.free(result);
        try testing.expectEqualSlices(f64, smallest, result);
    }
    for ([_]f64{ 2, 9, 1e300, std.math.inf(f64) }) |pct| {
        const result = try preprocess.baselineCorrectAlloc(gpa, &values, pct);
        defer gpa.free(result);
        try testing.expectEqualSlices(f64, &.{ -3, 1, -2, 4 }, result);
    }
}

fn baseline(allocator: std.mem.Allocator) !void {
    const result = try preprocess.baselineCorrectAlloc(allocator, &.{ 1, 5, 2, 8 }, 2);
    defer allocator.free(result);
    try testing.expectEqualSlices(f64, &.{ -3, 1, -2, 4 }, result);
}

test "limits: baseline without memory" {
    try testing.checkAllAllocationFailures(gpa, baseline, .{});
}

test "limits: resample ignores values without a time" {
    const result = try preprocess.resample(gpa, &.{ 0, 1 }, &.{ 3, 4, 99 }, 1);
    defer gpa.free(result.times);
    defer gpa.free(result.values);
    try testing.expectEqualSlices(f64, &.{ 3, 4 }, result.values);
}

fn gaps(allocator: std.mem.Allocator) !void {
    var times: [64]f64 = undefined;
    for (&times, 0..) |*t, i| t.* = @floatFromInt(i + i / 2 * 10);
    const found = try preprocess.markGaps(allocator, &times, 3);
    defer allocator.free(found);
    try testing.expectEqual(@as(usize, 31), found.len);
}

test "limits: gaps without memory" {
    try testing.checkAllAllocationFailures(gpa, gaps, .{});
}

fn windows(allocator: std.mem.Allocator) !void {
    const spectra = try spectral.stft(allocator, &.{ 1, 2, 3, 4, 5, 6 }, 2, 1);
    defer allocator.free(spectra);
    defer for (spectra) |s| allocator.free(s);
    try testing.expectEqual(@as(usize, 5), spectra.len);
}

test "limits: STFT without memory" {
    try testing.checkAllAllocationFailures(gpa, windows, .{});
}

test "limits: STFT hop size" {
    const spectra = try spectral.stft(gpa, &.{ 1, 2, 3, 4, 5 }, 2, max);
    defer gpa.free(spectra);
    defer for (spectra) |s| gpa.free(s);
    try testing.expectEqual(@as(usize, 1), spectra.len);
}

test "limits: histogram of values that are not finite" {
    const inf = std.math.inf(f64);
    const nan = std.math.nan(f64);
    const some = invariants.computeInvariants(&.{}, &.{ 0, nan, 1, nan });
    try testing.expectEqual(@as(f64, 0.25), some.histogram[0]);
    try testing.expectEqual(@as(f64, 0.25), some.histogram[9]);
    _ = invariants.computeInvariants(&.{}, &.{ 0, inf, 1 });
    _ = invariants.computeInvariants(&.{}, &.{ -inf, 0, inf });
    _ = invariants.computeInvariants(&.{}, &.{ -std.math.floatMax(f64), std.math.floatMax(f64) });
}

test "limits: chunk size of a batch" {
    var pool = try tp.ThreadPool.init(gpa, .{ .max_threads = 2 });
    defer pool.deinit();
    const query = [_]f64{ 1, 2, 3 };
    const candidates = [_][]const f64{ &query, &query, &query };
    var out: [3]f64 = undefined;
    try parallel.parallelBatchLbKeogh(gpa, &pool, &query, &candidates, &out, 1, .{ .chunk_size = max });
    try testing.expectEqualSlices(f64, &.{ 0, 0, 0 }, &out);
}
