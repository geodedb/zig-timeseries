// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Tests for parallel batch entry points. Each test constructs a small
//! `ThreadPool`, drives a batch call, and verifies results against
//! per-pair serial calls.

const std = @import("std");

const tp = @import("thread_pool");
const ts = @import("root.zig");
const parallel = ts.parallel;

test "parallelBatchDTW constrained: serial path matches per-pair serial calls" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const query = [_]f64{ 1, 2, 3, 4, 5, 4, 3, 2, 1 };
    var cand_bufs: [4][9]f64 = .{
        .{ 1, 2, 3, 4, 5, 4, 3, 2, 1 },
        .{ 0, 1, 2, 3, 4, 3, 2, 1, 0 },
        .{ 2, 3, 4, 5, 6, 5, 4, 3, 2 },
        .{ 5, 4, 3, 2, 1, 2, 3, 4, 5 },
    };
    var candidates: [4][]const f64 = undefined;
    for (&cand_bufs, 0..) |*b, i| candidates[i] = b[0..];

    var results: [4]parallel.BatchResult(ts.DtwResult) = undefined;
    const ok = try parallel.parallelBatchDTW(
        allocator,
        null, // serial path
        &query,
        candidates[0..],
        &results,
        .{ .variant = .constrained, .band = 0 },
        .{},
    );
    defer for (&results) |*r| switch (r.*) {
        .ok => |*dr| dr.deinit(allocator),
        .err => {},
    };
    try std.testing.expectEqual(@as(usize, 4), ok);

    // Compare against serial per-pair call.
    for (candidates, 0..) |c, idx| {
        var expected = try ts.dtw.constrainedDTW(allocator, &query, c, 0);
        defer expected.deinit(allocator);
        try std.testing.expectApproxEqAbs(expected.distance, results[idx].ok.distance, 1e-9);
    }
}

test "parallelBatchDTW parallel path: 256 candidates match serial results" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var pool = try tp.ThreadPool.init(allocator, .{ .max_threads = 4 });
    defer {
        _ = pool.shutdown(.drain, 5 * std.time.ns_per_s) catch {};
        pool.deinit();
    }

    const N = 256;
    const query = try allocator.alloc(f64, 32);
    defer allocator.free(query);
    for (query, 0..) |*v, i| v.* = @sin(@as(f64, @floatFromInt(i)) * 0.1);

    const cand_bufs = try allocator.alloc([]f64, N);
    defer {
        for (cand_bufs) |b| allocator.free(b);
        allocator.free(cand_bufs);
    }
    const candidates = try allocator.alloc([]const f64, N);
    defer allocator.free(candidates);
    for (0..N) |k| {
        cand_bufs[k] = try allocator.alloc(f64, 32);
        for (cand_bufs[k], 0..) |*v, i|
            v.* = @sin((@as(f64, @floatFromInt(i)) + @as(f64, @floatFromInt(k)) * 0.05) * 0.1);
        candidates[k] = cand_bufs[k];
    }

    const results = try allocator.alloc(parallel.BatchResult(ts.DtwResult), N);
    defer {
        for (results) |*r| switch (r.*) {
            .ok => |*dr| dr.deinit(allocator),
            .err => {},
        };
        allocator.free(results);
    }
    const ok = try parallel.parallelBatchDTW(
        allocator,
        &pool,
        query,
        candidates,
        results,
        .{ .variant = .constrained, .band = 4 },
        .{ .chunk_size = 8 },
    );
    try std.testing.expectEqual(N, ok);

    // Spot-check 3 candidates against serial.
    for ([_]usize{ 0, 100, 255 }) |idx| {
        var expected = try ts.dtw.constrainedDTW(allocator, query, candidates[idx], 4);
        defer expected.deinit(allocator);
        try std.testing.expectApproxEqAbs(expected.distance, results[idx].ok.distance, 1e-9);
    }
}

test "parallelBatchLbKeogh: matches per-pair serial" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var pool = try tp.ThreadPool.init(allocator, .{ .max_threads = 2 });
    defer {
        _ = pool.shutdown(.drain, 5 * std.time.ns_per_s) catch {};
        pool.deinit();
    }

    const query = [_]f64{ 1, 2, 3, 4, 5, 4, 3, 2, 1, 0 };
    var cand_bufs: [8][10]f64 = undefined;
    for (&cand_bufs, 0..) |*b, k| {
        for (b, 0..) |*v, i| v.* = @as(f64, @floatFromInt(i)) + @as(f64, @floatFromInt(k)) * 0.25;
    }
    var candidates: [8][]const f64 = undefined;
    for (&cand_bufs, 0..) |*b, i| candidates[i] = b[0..];

    var out: [8]f64 = undefined;
    try parallel.parallelBatchLbKeogh(allocator, &pool, &query, candidates[0..], &out, 3, .{ .chunk_size = 2 });

    for (candidates, 0..) |c, idx| {
        const expected = ts.dtw.lbKeogh(&query, c, 3);
        try std.testing.expectApproxEqAbs(expected, out[idx], 1e-12);
    }
}

test "parallelBatchDistances SBD: matches per-pair serial" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var pool = try tp.ThreadPool.init(allocator, .{ .max_threads = 2 });
    defer {
        _ = pool.shutdown(.drain, 5 * std.time.ns_per_s) catch {};
        pool.deinit();
    }

    const query = [_]f64{ 1, 2, 3, 4, 5, 4, 3, 2, 1 };
    var cand_bufs: [6][9]f64 = undefined;
    for (&cand_bufs, 0..) |*b, k| {
        for (b, 0..) |*v, i|
            v.* = @as(f64, @floatFromInt(i)) + @as(f64, @floatFromInt(k)) * 0.5;
    }

    var candidates: [6][]const f64 = undefined;
    for (&cand_bufs, 0..) |*b, i| candidates[i] = b[0..];

    var out: [6]parallel.BatchResult(f64) = undefined;
    const ok = try parallel.parallelBatchDistances(
        allocator,
        &pool,
        &query,
        candidates[0..],
        &out,
        .{ .metric = .sbd },
        .{ .chunk_size = 2 },
    );
    try std.testing.expectEqual(@as(usize, 6), ok);

    for (candidates, 0..) |c, idx| {
        const expected = try ts.distances.sbd(allocator, &query, c);
        try std.testing.expectApproxEqAbs(expected, out[idx].ok, 1e-9);
    }
}

test "parallelBatchCrossCorrelate: matches per-pair serial" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var pool = try tp.ThreadPool.init(allocator, .{ .max_threads = 2 });
    defer {
        _ = pool.shutdown(.drain, 5 * std.time.ns_per_s) catch {};
        pool.deinit();
    }

    const query = [_]f64{ 1, 2, 3, 4, 5, 4, 3, 2, 1 };
    var cand_bufs: [6][9]f64 = undefined;
    for (&cand_bufs, 0..) |*b, k| {
        for (b, 0..) |*v, i|
            v.* = @as(f64, @floatFromInt(i)) + @as(f64, @floatFromInt(k)) * 0.5;
    }

    var candidates: [6][]const f64 = undefined;
    for (&cand_bufs, 0..) |*b, i| candidates[i] = b[0..];

    var out: [6]parallel.BatchResult(parallel.CorrelationResult) = undefined;
    const ok = try parallel.parallelBatchCrossCorrelate(
        allocator,
        &pool,
        &query,
        candidates[0..],
        &out,
        .{ .chunk_size = 2 },
    );
    try std.testing.expectEqual(@as(usize, 6), ok);

    for (candidates, 0..) |c, idx| {
        const expected = try ts.distances.crossCorrelate(allocator, &query, c);
        try std.testing.expectEqual(expected.lag, out[idx].ok.lag);
        try std.testing.expectApproxEqAbs(expected.correlation, out[idx].ok.correlation, 1e-9);
    }
}

test "parallelBatchCrossCorrelate: rejects mismatched output length" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const query = [_]f64{ 1, 2, 3 };
    const c0 = [_]f64{ 1, 2, 3 };
    const c1 = [_]f64{ 2, 3, 4 };
    const candidates = [_][]const f64{ &c0, &c1 };

    var out: [1]parallel.BatchResult(parallel.CorrelationResult) = undefined;
    const result = parallel.parallelBatchCrossCorrelate(
        allocator,
        null,
        &query,
        candidates[0..],
        &out,
        .{},
    );
    try std.testing.expectError(error.LengthMismatch, result);
}

test "parallelMpDistAbJoin: matches serial mpDist" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var pool = try tp.ThreadPool.init(allocator, .{ .max_threads = 4 });
    defer {
        _ = pool.shutdown(.drain, 5 * std.time.ns_per_s) catch {};
        pool.deinit();
    }

    const n: usize = 256;
    const a = try allocator.alloc(f64, n);
    defer allocator.free(a);
    const b = try allocator.alloc(f64, n);
    defer allocator.free(b);
    for (a, 0..) |*v, i| v.* = @sin(@as(f64, @floatFromInt(i)) * 0.05);
    for (b, 0..) |*v, i| v.* = @cos(@as(f64, @floatFromInt(i)) * 0.05);

    const w: usize = 16;
    const expected = try ts.matrix_profile.mpDist(allocator, a, b, w);
    const got = try parallel.parallelMpDistAbJoin(allocator, &pool, a, b, w, .{ .chunk_size = 8 });
    try std.testing.expectApproxEqAbs(expected, got, 1e-9);
}

test "parallelMpDistAbJoin: large series (n=1024) matches serial within epsilon" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var pool = try tp.ThreadPool.init(allocator, .{ .max_threads = 8 });
    defer {
        _ = pool.shutdown(.drain, 5 * std.time.ns_per_s) catch {};
        pool.deinit();
    }

    const n: usize = 1024;
    const a = try allocator.alloc(f64, n);
    defer allocator.free(a);
    const b = try allocator.alloc(f64, n);
    defer allocator.free(b);
    // Deterministic pseudo-random: linear congruential generator.
    var state: u64 = 0xdeadbeef;
    for (a) |*v| {
        state = state *% 6364136223846793005 +% 1442695040888963407;
        v.* = @as(f64, @floatFromInt(@as(i32, @truncate(@as(i64, @bitCast(state)))))) / 1e9;
    }
    for (b) |*v| {
        state = state *% 6364136223846793005 +% 1442695040888963407;
        v.* = @as(f64, @floatFromInt(@as(i32, @truncate(@as(i64, @bitCast(state)))))) / 1e9;
    }

    const w: usize = 32;
    const expected = try ts.matrix_profile.mpDist(allocator, a, b, w);
    const got = try parallel.parallelMpDistAbJoin(allocator, &pool, a, b, w, .{ .chunk_size = 32 });
    try std.testing.expectApproxEqAbs(expected, got, 1e-6);
}

test "parallelMpDistAbJoin: rejects oversized series" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Allocate a series larger than MAX_SERIES_LEN (100_000) — just barely.
    const n: usize = 100_001;
    const a = try allocator.alloc(f64, n);
    defer allocator.free(a);
    const b = try allocator.alloc(f64, n);
    defer allocator.free(b);
    @memset(a, 0);
    @memset(b, 0);

    const result = parallel.parallelMpDistAbJoin(allocator, null, a, b, 16, .{});
    try std.testing.expectError(ts.TsError.SeriesTooLong, result);
}

// F9: mismatched out/candidates slice lengths return error.LengthMismatch
// instead of asserting (which compiles out in ReleaseFast, leaving a
// silent out-of-bounds write).

test "parallelBatchDTW: mismatched out_results length -> error.LengthMismatch" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const query = [_]f64{ 1, 2, 3 };
    const cand_buf = [_]f64{ 1, 2, 3 };
    var candidates: [2][]const f64 = .{ &cand_buf, &cand_buf };

    var results: [1]parallel.BatchResult(ts.DtwResult) = undefined;
    const result = parallel.parallelBatchDTW(
        allocator,
        null,
        &query,
        candidates[0..],
        &results,
        .{},
        .{},
    );
    try std.testing.expectError(error.LengthMismatch, result);
}

test "parallelBatchLbKeogh: mismatched out_distances length -> error.LengthMismatch" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const query = [_]f64{ 1, 2, 3 };
    const cand_buf = [_]f64{ 1, 2, 3 };
    var candidates: [2][]const f64 = .{ &cand_buf, &cand_buf };

    var out_distances: [1]f64 = undefined;
    const result = parallel.parallelBatchLbKeogh(
        allocator,
        null,
        &query,
        candidates[0..],
        &out_distances,
        0,
        .{},
    );
    try std.testing.expectError(error.LengthMismatch, result);
}

test "parallelBatchDistances: mismatched out_results length -> error.LengthMismatch" {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const query = [_]f64{ 1, 2, 3 };
    const cand_buf = [_]f64{ 1, 2, 3 };
    var candidates: [2][]const f64 = .{ &cand_buf, &cand_buf };

    var results: [1]parallel.BatchResult(f64) = undefined;
    const result = parallel.parallelBatchDistances(
        allocator,
        null,
        &query,
        candidates[0..],
        &results,
        .{},
        .{},
    );
    try std.testing.expectError(error.LengthMismatch, result);
}

test "parallelBatchDTW: a refused candidate leaves the others" {
    const allocator = std.testing.allocator;
    var pool = try tp.ThreadPool.init(allocator, .{ .max_threads = 2 });
    defer pool.deinit();
    const query = [_]f64{ 1, 2, 3, 4 };
    const short = [_]f64{1};
    const candidates = [_][]const f64{ &query, &short, &query };
    for ([_]?*tp.ThreadPool{ null, &pool }) |maybe_pool| {
        var results: [3]parallel.BatchResult(ts.DtwResult) = undefined;
        const ok = try parallel.parallelBatchDTW(allocator, maybe_pool, &query, &candidates, &results, .{ .variant = .constrained, .band = 1 }, .{ .chunk_size = 1 });
        defer for (&results) |*r| switch (r.*) {
            .ok => |*dr| dr.deinit(allocator),
            .err => {},
        };
        try std.testing.expectEqual(@as(usize, 2), ok);
        try std.testing.expectEqual(@as(f64, 0), results[0].ok.distance);
        try std.testing.expectEqual(error.InvalidInput, results[1].err);
        try std.testing.expectEqual(@as(f64, 0), results[2].ok.distance);
    }
}
