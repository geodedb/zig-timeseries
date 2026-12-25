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
pub fn metaRecord(start_ts: i64, end_ts: i64, num_points: u32, size: u32, tag: u32) [48]u8 {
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

/// Delta-of-delta code of the encoder up to v0.1.22. Its bucket bounds
/// were the same in every version.
const LegacyCode = struct { prefix: u4, prefix_bits: u8, bits: u8, pattern: u64 };

fn legacyCode(dod: i64) LegacyCode {
    const raw: u64 = @bitCast(dod);
    if (dod == 0) return .{ .prefix = 0, .prefix_bits = 1, .bits = 0, .pattern = 0 };
    if (dod >= -63 and dod <= 64) return .{ .prefix = 0b10, .prefix_bits = 2, .bits = 7, .pattern = raw & 0x7F };
    if (dod >= -255 and dod <= 256) return .{ .prefix = 0b110, .prefix_bits = 3, .bits = 9, .pattern = raw & 0x1FF };
    if (dod >= -2047 and dod <= 2048) return .{ .prefix = 0b1110, .prefix_bits = 4, .bits = 12, .pattern = raw & 0xFFF };
    return .{ .prefix = 0b1111, .prefix_bits = 4, .bits = 32, .pattern = raw & 0xFFFFFFFF };
}

/// Payload as the encoder up to v0.1.22 wrote it. That encoder never left
/// its initial value envelope, so every changed value takes 64 bits.
pub fn legacyPayload(points: []const Point) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    var used: usize = 0;
    const put = struct {
        fn put(list: *std.ArrayListUnmanaged(u8), pos: *usize, count: u8, value: u64) !void {
            var i = count;
            while (i > 0) {
                i -= 1;
                if (pos.* % 8 == 0) try list.append(testing.allocator, 0);
                const bit: u8 = @intCast((value >> @intCast(i)) & 1);
                list.items[pos.* / 8] |= bit << @intCast(7 - pos.* % 8);
                pos.* += 1;
            }
        }
    }.put;
    var prev_delta: i64 = 0;
    for (points, 0..) |p, i| {
        if (i == 0) {
            try put(&out, &used, 64, @bitCast(p.ts));
            try put(&out, &used, 64, @bitCast(p.value));
            continue;
        }
        const delta = p.ts - points[i - 1].ts;
        const code = legacyCode(delta - prev_delta);
        prev_delta = delta;
        try put(&out, &used, code.prefix_bits, code.prefix);
        try put(&out, &used, code.bits, code.pattern);
        const xor: u64 = @bitCast(p.value ^ points[i - 1].value);
        if (xor == 0) {
            try put(&out, &used, 1, 0);
        } else {
            try put(&out, &used, 2, 0b10);
            try put(&out, &used, 64, xor);
        }
    }
    return out.toOwnedSlice(testing.allocator);
}

/// Write `points` (sorted) as a chunk of the previous format and read it.
fn decodeLegacy(dir: *const TestDir, points: []const Point) ![]Point {
    const payload = try legacyPayload(points);
    defer testing.allocator.free(payload);
    try dir.write(payload, &metaRecord(points[0].ts, points[points.len - 1].ts, @intCast(points.len), @intCast(payload.len), 1));
    var storage = try ChunkStorage.init(testing.allocator, dir.path, .{});
    defer storage.deinit();
    return storage.queryRange(1, min_i64, max_i64, testing.allocator);
}

fn expectLegacyRepaired(dir: *const TestDir, timestamps: []const i64) !void {
    var points: [16]Point = undefined;
    for (points[0..timestamps.len], timestamps) |*p, ts| p.* = .{ .ts = ts, .value = 1 };
    const decoded = try decodeLegacy(dir, points[0..timestamps.len]);
    defer testing.allocator.free(decoded);
    try expectPoints(points[0..timestamps.len], decoded);
}

/// Two 32-bit codes with 5 us of jitter: how the two lost multiples of
/// 2^32 are distributed is not determined.
const legacy_ambiguous_points = [_]Point{
    .{ .ts = 1766500000000000000, .value = 1 },
    .{ .ts = 1766500005000000000, .value = 2 },
    .{ .ts = 1766500010000005000, .value = 3 },
};

test "timestamp format: the previous encoder replica writes the recorded payloads" {
    const first = try legacyPayload(&legacy_points);
    defer testing.allocator.free(first);
    const second = try legacyPayload(&legacy_wide_points);
    defer testing.allocator.free(second);
    try testing.expectEqualSlices(u8, legacy_chunks[0..first.len], first);
    try testing.expectEqualSlices(u8, legacy_chunks[first.len..], second);
}

test "timestamp format: the previous encoder used each lowest code for the positive bound only" {
    var seen: [3]usize = @splat(0);
    var dod: i64 = -70_000;
    while (dod <= 70_000) : (dod += 1) {
        const code = legacyCode(dod);
        inline for (.{ 7, 9, 12 }, .{ 64, 256, 2048 }, 0..) |bits, bound, i| {
            if (code.bits == bits and code.pattern == bound) {
                try testing.expectEqual(@as(i64, bound), dod);
                seen[i] += 1;
            }
        }
    }
    try testing.expectEqual([3]usize{ 1, 1, 1 }, seen);
}

test "timestamp format: every short code of the previous format decodes exactly" {
    var dod: i64 = -5000;
    while (dod <= 5000) : (dod += 1) {
        const points = [_]Point{ .{ .ts = 0, .value = 1 }, .{ .ts = dod, .value = 1 }, .{ .ts = 2 * dod, .value = 2 } };
        const payload = try legacyPayload(&points);
        defer testing.allocator.free(payload);
        var dec = chunk_storage.GorillaDecoder.initFormat(payload, points.len, .legacy);
        const decoded = try dec.decodeAll(testing.allocator);
        defer testing.allocator.free(decoded);
        try expectPoints(&points, decoded);
    }
}

test "timestamp format: lost bits of the previous format are restored when unambiguous" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const day: i64 = 24 * 60 * 60 * 1000;
    // One 32-bit code: any interval, constant within the short codes.
    try expectLegacyRepaired(&dir, &.{ 0, 5_000_000_000, 10_000_000_000, 15_000_000_100 });
    try expectLegacyRepaired(&dir, &.{ 7, 7 + day * 1_000_000, 7 + 2 * day * 1_000_000 });
    // Gaps between 2^31 and 2^32, several of them, also at the end.
    try expectLegacyRepaired(&dir, &.{ 0, 1000, 2000, 30 * day, 30 * day + 1000, 30 * day + 2000, 70 * day, 70 * day + 1000, 110 * day });
    // Nanoseconds with jitter, up to 2^32 apart.
    try expectLegacyRepaired(&dir, &.{ 0, 3_000_000_000, 6_000_007_000, 9_000_001_000, 12_000_090_000 });
}

test "timestamp format: ambiguous losses of the previous format stay an error" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const result = decodeLegacy(&dir, &legacy_ambiguous_points);
    defer if (result) |p| testing.allocator.free(p) else |_| {};
    try testing.expectError(error.LegacyTimestampMismatch, result);
}

test "timestamp format: a repaired chunk of the previous format is never wrong" {
    var dir = try TestDir.init();
    defer dir.deinit();
    const seed = testing.random_seed;
    errdefer std.debug.print("seed {d}\n", .{seed});
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var repaired: usize = 0;
    for (0..1500) |_| {
        var points: [12]Point = undefined;
        const n = rng.intRangeAtMost(usize, 2, points.len);
        const step = rng.int(u40) >> rng.int(u5);
        var ts: i64 = rng.int(i48);
        for (points[0..n]) |*p| {
            p.* = .{ .ts = ts, .value = 1 };
            ts += if (rng.uintLessThan(u8, 6) == 0) rng.int(u40) >> rng.int(u5) else step;
        }
        const payload = try legacyPayload(points[0..n]);
        defer testing.allocator.free(payload);
        var dec = chunk_storage.GorillaDecoder.initFormat(payload, @intCast(n), .legacy);
        const raw = try dec.decodeAll(testing.allocator);
        defer testing.allocator.free(raw);
        // Equal ends: nothing to compare with, the chunk is not repaired.
        if (raw[n - 1].ts == points[n - 1].ts) continue;

        const decoded = decodeLegacy(&dir, points[0..n]) catch |err| {
            try testing.expectEqual(@as(anyerror, error.LegacyTimestampMismatch), @as(anyerror, err));
            continue;
        };
        defer testing.allocator.free(decoded);
        try expectPoints(points[0..n], decoded);
        repaired += 1;
    }
    try testing.expect(repaired > 50);
}

test "timestamp format: a chunk without any compression round-trips" {
    var dir = try TestDir.init();
    defer dir.deinit();
    var storage = try ChunkStorage.init(testing.allocator, dir.path, .{});
    defer storage.deinit();
    const points = try testing.allocator.alloc(Point, 65_536);
    defer testing.allocator.free(points);
    // Every delta-of-delta needs 64 bits, and every XOR (63 significant
    // bits, alternately without the lowest and the highest) an envelope.
    var value: i64 = 0;
    for (points, 0..) |*p, i| {
        p.* = .{ .ts = if (i % 2 == 0) min_i64 / 4 else max_i64 / 4, .value = value };
        value ^= @bitCast(if (i % 2 == 0) ~@as(u64, 1) else ~@as(u64, 0) >> 1);
    }
    try storage.writePoints(1, points);
    try testing.expectEqual((128 + (points.len - 1) * 146 + 7) / 8, storage.chunks.items[0].compressed_size);
    try expectSeries(&storage, 1, points);
}

test "timestamp format: a chunk that could not be loaded again is refused" {
    var dir = try TestDir.init();
    defer dir.deinit();
    var storage = try ChunkStorage.init(testing.allocator, dir.path, .{});
    defer storage.deinit();
    // Refused by its length; the points are never read.
    const points = legacy_points[0..].ptr[0 .. (1 << 26) + 1];
    try testing.expectError(error.ChunkTooLarge, storage.writePoints(1, points));
}

test "timestamp format: a recorded previous-format chunk that lost timestamp bits is repaired" {
    var dir = try TestDir.init();
    defer dir.deinit();
    try dir.write(&legacy_chunks, &legacy_meta);
    var storage = try ChunkStorage.init(testing.allocator, dir.path, .{});
    defer storage.deinit();
    try expectSeries(&storage, 2, &legacy_wide_points);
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
