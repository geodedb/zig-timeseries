// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Chunk payload format tests: every i64 timestamp round-trips in new
//! chunks, chunks of the previous format stay readable, and a chunk whose
//! timestamps contradict its metadata is an error (SONNY-8466).

const std = @import("std");
const chunk_storage = @import("chunk_storage.zig");
const Point = @import("store.zig").Point;

const ChunkStorage = chunk_storage.ChunkStorage;
const testing = std.testing;
const min_i64 = std.math.minInt(i64);
const max_i64 = std.math.maxInt(i64);

// Data directory written by v0.1.22. Series 1: `legacy_points`
// (milliseconds). Series 2: `legacy_wide_points` (nanoseconds, 5 s apart),
// whose first delta-of-delta did not fit the old 32-bit field.
// Do not regenerate them with the current writer.
const legacy_chunks = hex("0000019b4b9ae100000000000000000ae3e8bffffffffffffffde0f7ffffffffffffff8dc81883de6403ba40000000000000000001f2a05f2008000000000000000d000000000000000080");
const legacy_meta = hex("010000000000000000e19a4b9b010000b8ec9a4b9b01000004000000250000004000000001000000000000000000000002000000000000000040ba0364de83180024c65766de8318030000002600000030000000010000002500000000000000");

const legacy_points = [_]Point{
    .{ .ts = 1766500000000, .value = 10 },
    .{ .ts = 1766500001000, .value = -3 },
    .{ .ts = 1766500002007, .value = 12 },
    .{ .ts = 1766500003000, .value = 12 },
};
const legacy_wide_points = [_]Point{
    .{ .ts = 1766500000000000000, .value = 1 },
    .{ .ts = 1766500005000000000, .value = 2 },
    .{ .ts = 1766500010000000000, .value = 3 },
};

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

const TestDir = struct {
    tmp: testing.TmpDir,
    path: [:0]u8,

    fn init() !TestDir {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = std.Io.Threaded.global_single_threaded.io();
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator) };
    }

    fn deinit(self: *TestDir) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn write(self: *const TestDir, chunks: []const u8, meta: []const u8) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        try self.tmp.dir.writeFile(io, .{ .sub_path = "chunks.dat", .data = chunks });
        try self.tmp.dir.writeFile(io, .{ .sub_path = "chunk_meta.dat", .data = meta });
    }
};

fn expectPoints(expected: []const Point, actual: []const Point) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |e, a| {
        try testing.expectEqual(e.ts, a.ts);
        try testing.expectEqual(e.value, a.value);
    }
}

fn expectSeries(storage: *ChunkStorage, series_id: u64, expected: []const Point) !void {
    const got = try storage.queryRange(series_id, min_i64, max_i64, testing.allocator);
    defer testing.allocator.free(got);
    try expectPoints(expected, got);
}

fn expectCodecRoundTrip(points: []const Point) !void {
    var enc = try chunk_storage.GorillaEncoder.init(testing.allocator);
    defer enc.deinit();
    for (points) |p| try enc.encodePoint(p);
    const data = try enc.getCompressedData(testing.allocator);
    defer testing.allocator.free(data);

    var dec = chunk_storage.GorillaDecoder.init(data, @intCast(points.len));
    const decoded = try dec.decodeAll(testing.allocator);
    defer testing.allocator.free(decoded);
    try expectPoints(points, decoded);
}

/// A chunk_meta.dat record for a chunk at offset 0.
fn metaRecord(start_ts: i64, end_ts: i64, num_points: u32, size: u32, tag: u32) [48]u8 {
    var buf: [48]u8 = @splat(0);
    std.mem.writeInt(u64, buf[0..8], 1, .little);
    std.mem.writeInt(i64, buf[8..16], start_ts, .little);
    std.mem.writeInt(i64, buf[16..24], end_ts, .little);
    std.mem.writeInt(u32, buf[24..28], num_points, .little);
    std.mem.writeInt(u32, buf[28..32], size, .little);
    std.mem.writeInt(u32, buf[36..40], tag, .little);
    return buf;
}

test "timestamp format: every bucket edge round-trips" {
    const edges = [_]i64{ 0, 1, 63, 64, 65, 255, 256, 257, 2047, 2048, 2049, 1 << 31, (1 << 31) - 1, (1 << 31) + 1, 1 << 32, 1 << 62 };
    for (edges) |edge| {
        for ([_]i64{ edge, -edge }) |dod| {
            try expectCodecRoundTrip(&.{
                .{ .ts = 0, .value = 0 },
                .{ .ts = dod, .value = 1 },
                .{ .ts = dod, .value = -1 },
            });
        }
    }
}

test "timestamp format: random points over the full i64 range round-trip" {
    const special = [_]i64{ min_i64, min_i64 + 1, -1, 0, 1, max_i64 - 1, max_i64 };
    for (0..200) |seed| {
        var prng = std.Random.DefaultPrng.init(0x8466_0000 + seed);
        const rng = prng.random();
        var points: [64]Point = undefined;
        var ts: i64 = rng.int(i64);
        var value: i64 = 0;
        for (&points) |*p| {
            // Steps of every magnitude, in both directions: not sorted.
            ts = switch (rng.uintLessThan(u8, 8)) {
                0 => special[rng.uintLessThan(usize, special.len)],
                1 => rng.int(i64),
                else => ts +% (rng.int(i64) >> rng.int(u6)),
            };
            value = switch (rng.uintLessThan(u8, 8)) {
                0 => special[rng.uintLessThan(usize, special.len)],
                1 => value,
                2 => value ^ (@as(i64, 1) << rng.int(u6)),
                else => value +% (rng.int(i64) >> rng.int(u6)),
            };
            p.* = .{ .ts = ts, .value = value };
        }
        expectCodecRoundTrip(&points) catch |err| {
            std.debug.print("seed {d}\n", .{seed});
            return err;
        };
    }
}

test "timestamp format: previous-format chunks stay readable and appendable" {
    var dir = try TestDir.init();
    defer dir.deinit();
    try dir.write(&legacy_chunks, &legacy_meta);
    const later = [_]Point{ .{ .ts = 1769092000000, .value = 7 }, .{ .ts = 1769092000064, .value = 8 } };
    {
        var storage = try ChunkStorage.init(testing.allocator, dir.path, .{});
        defer storage.deinit();
        try expectSeries(&storage, 1, &legacy_points);
        try storage.writePoints(1, &later);
        try storage.writePoints(3, &legacy_wide_points);
    }
    var storage = try ChunkStorage.init(testing.allocator, dir.path, .{});
    defer storage.deinit();
    try expectSeries(&storage, 1, &(legacy_points ++ later));
    try expectSeries(&storage, 3, &legacy_wide_points);
}

test "timestamp format: a previous-format chunk that lost timestamp bits is an error" {
    var dir = try TestDir.init();
    defer dir.deinit();
    try dir.write(&legacy_chunks, &legacy_meta);
    var storage = try ChunkStorage.init(testing.allocator, dir.path, .{});
    defer storage.deinit();
    try testing.expectError(error.LegacyTimestampMismatch, expectSeries(&storage, 2, &legacy_wide_points));
}

test "timestamp format: new chunks carry a tag that earlier versions refuse" {
    var dir = try TestDir.init();
    defer dir.deinit();
    var storage = try ChunkStorage.init(testing.allocator, dir.path, .{});
    defer storage.deinit();
    try storage.writePoints(1, &legacy_points);
    const io = std.Io.Threaded.global_single_threaded.io();
    const meta = try dir.tmp.dir.readFileAlloc(io, "chunk_meta.dat", testing.allocator, .unlimited);
    defer testing.allocator.free(meta);
    // Earlier versions accept the tags 0 to 3 and fail with CorruptMeta otherwise.
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, meta[36..40], .little));
}

test "timestamp format: damaged payload is an error" {
    // All ones after the first point: a value envelope wider than 64 bits.
    const wide_envelope = [_]u8{0} ** 16 ++ [_]u8{0xFF} ** 24;
    // First timestamp maxInt(i64), then delta-of-delta +1, same value.
    const past_max = [_]u8{0x7F} ++ [_]u8{0xFF} ** 7 ++ [_]u8{0} ** 8 ++ [_]u8{ 0x80, 0x80 };
    for ([_]u32{ 1, 4 }) |tag| {
        for ([_][]const u8{ &wide_envelope, &past_max }, [_]i64{ 0, max_i64 }) |payload, first| {
            var dir = try TestDir.init();
            defer dir.deinit();
            try dir.write(payload, &metaRecord(first, first, 2, @intCast(payload.len), tag));
            var storage = try ChunkStorage.init(testing.allocator, dir.path, .{});
            defer storage.deinit();
            if (storage.queryRange(1, min_i64, max_i64, testing.allocator)) |points| {
                testing.allocator.free(points);
                return error.TestUnexpectedResult;
            } else |err| switch (@as(anyerror, err)) {
                error.CorruptChunk, error.LegacyTimestampMismatch => {},
                else => return err,
            }
        }
    }
}
