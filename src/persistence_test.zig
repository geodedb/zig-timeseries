// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! What a store finds in its files after a restart, an error or a stop at
//! any moment (SONNY-8466).

const std = @import("std");
const testing = std.testing;
const chunk_storage = @import("chunk_storage.zig");
const ts_store = @import("store.zig");
const legacy = @import("timestamp_format_test.zig");
const ChunkStorage = chunk_storage.ChunkStorage;
const Store = ts_store.Store;
const Point = ts_store.Point;

const io = std.Io.Threaded.global_single_threaded.io();
const key: ts_store.SeriesKey = .{ .device_id = 1, .metric = "cpu" };
const min = std.math.minInt(i64);
const max = std.math.maxInt(i64);

const Dir = struct {
    tmp: testing.TmpDir,
    path: [:0]u8,

    fn init() !Dir {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDir(io, "timeseries", .default_dir);
        return .{ .tmp = tmp, .path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator) };
    }

    fn deinit(self: *Dir) void {
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn open(self: *Dir, threshold: usize) !Store {
        return Store.initWithConfig(testing.allocator, .{
            .data_dir = self.path,
            .chunk_config = .{ .max_points_per_chunk = threshold, .retention_days = 1 },
        });
    }

    fn load(self: *Dir, threshold: usize) !Store {
        var st = try self.open(threshold);
        errdefer st.deinit();
        try st.loadFromDisk();
        return st;
    }

    fn read(self: *Dir, comptime name: []const u8) ![]u8 {
        return self.tmp.dir.readFileAlloc(io, "timeseries/" ++ name, testing.allocator, .unlimited);
    }

    fn write(self: *Dir, comptime name: []const u8, data: []const u8) !void {
        try self.tmp.dir.writeFile(io, .{ .sub_path = "timeseries/" ++ name, .data = data });
    }

    fn append(self: *Dir, comptime name: []const u8, data: []const u8) !void {
        const old = self.read(name) catch |err| if (err == error.FileNotFound) try testing.allocator.dupe(u8, "") else return err;
        defer testing.allocator.free(old);
        const all = try std.mem.concat(testing.allocator, u8, &.{ old, data });
        defer testing.allocator.free(all);
        try self.write(name, all);
    }

    /// Add a chunk as earlier versions wrote it.
    fn legacyChunk(self: *Dir, st: *Store, points: []const Point) !void {
        const payload = try legacy.legacyPayload(points);
        defer testing.allocator.free(payload);
        const data = self.read("chunks.dat") catch |err| if (err == error.FileNotFound) try testing.allocator.dupe(u8, "") else return err;
        defer testing.allocator.free(data);
        var record = legacy.metaRecord(points[0].ts, points[points.len - 1].ts, @intCast(points.len), @intCast(payload.len), 1);
        std.mem.writeInt(u64, record[0..8], @truncate(st.hashKey(key)), .little);
        std.mem.writeInt(u64, record[40..48], data.len, .little);
        try self.append("chunks.dat", payload);
        try self.append("chunk_meta.dat", &record);
    }
};

fn expectPoints(st: *Store, expected: []const Point) !void {
    const series = st.getSeries(key) orelse return error.MissingSeries;
    try testing.expectEqualSlices(Point, expected, series.points.items);
}

/// Leave the points of `key` out of the files.
fn forget(st: *Store) void {
    const entry = st.unflushed.getPtr(st.hashKey(key)).?;
    if (@TypeOf(entry.*) == usize) entry.* = 0 else entry.clearRetainingCapacity();
}

fn numbered(comptime n: usize) [n]Point {
    var points: [n]Point = undefined;
    for (&points, 0..) |*p, i| p.* = .{ .ts = @intCast(i), .value = @intCast(i) };
    return points;
}

test "persistence: points are found once, over several restarts" {
    var dir = try Dir.init();
    defer dir.deinit();
    const all = numbered(60);
    // Two real measurements with one timestamp, and two equal ones.
    var points = all;
    points[7] = points[6];
    points[9].ts = points[8].ts;
    var written: usize = 0;
    for ([_]usize{ 20, 7, 0, 13, 20 }) |count| {
        var st = try dir.load(10);
        defer st.deinit();
        if (written > 0) try expectPoints(&st, points[0..written]);
        for (points[written..][0..count]) |p| try st.insertMany(key, &.{p});
        written += count;
        try expectPoints(&st, points[0..written]);
    }
    var st = try dir.load(10);
    defer st.deinit();
    try expectPoints(&st, &points);
    // Each of them takes up space once as well.
    var stored: usize = 0;
    for (st.chunk_store.?.chunks.items) |c| stored += c.num_points;
    try testing.expectEqual(points.len, stored);
}

test "persistence: loading writes nothing" {
    var dir = try Dir.init();
    defer dir.deinit();
    const points = numbered(200);
    {
        var st = try dir.open(10);
        defer st.deinit();
        for (points) |p| try st.insertMany(key, &.{p});
        for (0..40) |i| try st.insertMany(.{ .device_id = @intCast(i + 2), .metric = "m" }, points[0..10]);
    }
    const before = try dir.read("chunk_meta.dat");
    defer testing.allocator.free(before);
    {
        var st = try dir.load(10);
        defer st.deinit();
        try expectPoints(&st, &points);
    }
    const after = try dir.read("chunk_meta.dat");
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, before, after);
}

test "persistence: points inserted before the load, and a second load" {
    var dir = try Dir.init();
    defer dir.deinit();
    const points = numbered(9);
    {
        var st = try dir.open(100);
        defer st.deinit();
        try st.insertMany(key, points[0..5]);
    }
    var st = try dir.open(100);
    defer st.deinit();
    try st.insertMany(key, points[5..7]);
    try st.loadFromDisk();
    try expectPoints(&st, points[0..7]);
    try st.sync();
    try st.insertMany(key, points[7..]);
    try st.loadFromDisk();
    try expectPoints(&st, &points);
}

test "persistence: chunks of earlier versions repeat their predecessors" {
    const p = numbered(9);
    // 3 and 3 again: two equal measurements.
    const a = [_]Point{ p[1], p[3], p[3] };
    const b = a ++ [_]Point{ p[4], .{ .ts = 4, .value = 9 } };
    const reloaded = [_]Point{ p[1], p[1], p[3], p[3], p[3], p[3], p[4], .{ .ts = 4, .value = 9 }, p[5] };
    const Case = struct { chunks: []const []const Point, expected: []const Point };
    for ([_]Case{
        // One process.
        .{ .chunks = &.{ &a, &b }, .expected = &b },
        .{ .chunks = &.{ &a, &b, &b }, .expected = &b },
        // A restart, which read the points of both chunks into memory.
        .{ .chunks = &.{ &a, &b, &reloaded }, .expected = &(b ++ [_]Point{p[5]}) },
        // A restart without a load: the new points stand alone.
        .{ .chunks = &.{ &b, p[6..8] }, .expected = &(b ++ [_]Point{ p[6], p[7] }) },
        // An equal measurement that came later in the same process.
        .{ .chunks = &.{ a[0..2], &a }, .expected = &a },
    }) |case| {
        var dir = try Dir.init();
        defer dir.deinit();
        {
            // Its name is known to the files.
            var st = try dir.open(100);
            defer st.deinit();
            try st.insertMany(key, &.{p[0]});
            forget(&st);
            for (case.chunks) |chunk| try dir.legacyChunk(&st, chunk);
        }
        {
            var st = try dir.load(100);
            defer st.deinit();
            try expectPoints(&st, case.expected);
            // From here on only new points are written.
            try st.insertMany(key, p[8..]);
        }
        var st = try dir.load(100);
        defer st.deinit();
        const expected = try std.mem.concat(testing.allocator, Point, &.{ case.expected, p[8..] });
        defer testing.allocator.free(expected);
        try expectPoints(&st, expected);
    }
}

test "persistence: a stop during a write of the metadata" {
    const points = numbered(9);
    for (0..48) |torn| {
        var dir = try Dir.init();
        defer dir.deinit();
        {
            var st = try dir.open(3);
            defer st.deinit();
            for (points[0..6]) |p| try st.insertMany(key, &.{p});
        }
        const meta = try dir.read("chunk_meta.dat");
        defer testing.allocator.free(meta);
        try testing.expectEqual(2 * 48, meta.len);
        try dir.write("chunk_meta.dat", meta[0 .. 48 + torn]);
        {
            var st = try dir.load(3);
            defer st.deinit();
            try expectPoints(&st, points[0..3]);
            for (points[3..]) |p| try st.insertMany(key, &.{p});
        }
        var st = try dir.load(3);
        defer st.deinit();
        try expectPoints(&st, &points);
    }
}

test "persistence: a stop during a write of a series name" {
    var dir = try Dir.init();
    defer dir.deinit();
    const points = numbered(3);
    const other: ts_store.SeriesKey = .{ .device_id = 2, .metric = "memory" };
    {
        var st = try dir.open(3);
        defer st.deinit();
        try st.insertMany(other, &points);
    }
    const names = try dir.read("series_meta.dat");
    defer testing.allocator.free(names);
    for (0..names.len) |torn| {
        // Alone, after a whole record, and as zeros.
        for ([_][2][]const u8{ .{ "", names[0..torn] }, .{ names, names[0..torn] }, .{ names, @as([64]u8, @splat(0))[0..torn] } }) |parts| {
            try dir.write("chunk_meta.dat", "");
            try dir.write("chunks.dat", "");
            try dir.write("series_meta.dat", parts[0]);
            try dir.append("series_meta.dat", parts[1]);
            {
                var st = try dir.load(3);
                defer st.deinit();
                try st.insertMany(key, &points);
                try st.insertMany(other, points[0..1]);
            }
            var st = try dir.load(3);
            defer st.deinit();
            try expectPoints(&st, &points);
            try testing.expectEqualSlices(Point, points[0..1], st.getSeries(other).?.points.items);
        }
    }
    // An earlier version wrote on after the torn record.
    try dir.write("chunk_meta.dat", "");
    try dir.write("series_meta.dat", names[0..11]);
    try dir.append("series_meta.dat", names);
    {
        var st = try dir.load(3);
        defer st.deinit();
        try st.insertMany(key, &points);
        try st.insertMany(other, &points);
    }
    var st = try dir.load(3);
    defer st.deinit();
    try expectPoints(&st, &points);
    try testing.expectEqualSlices(Point, &points, st.getSeries(other).?.points.items);
}

test "persistence: a series without a name is an error, the others are loaded" {
    var dir = try Dir.init();
    defer dir.deinit();
    const points = numbered(3);
    {
        var st = try dir.open(3);
        defer st.deinit();
        try st.insertMany(.{ .device_id = 5, .metric = "lost" }, &points);
        try dir.write("series_meta.dat", "");
        try st.insertMany(key, &points);
    }
    var st = try dir.open(3);
    defer st.deinit();
    try testing.expectError(error.UnknownSeries, st.loadFromDisk());
    try expectPoints(&st, &points);
}

test "persistence: points that cannot be read are an error" {
    var dir = try Dir.init();
    defer dir.deinit();
    const points = numbered(6);
    {
        var st = try dir.open(3);
        defer st.deinit();
        for (points) |p| try st.insertMany(key, &.{p});
    }
    const data = try dir.read("chunks.dat");
    defer testing.allocator.free(data);
    try dir.write("chunks.dat", data[0 .. data.len - 1]);
    var st = try dir.open(3);
    defer st.deinit();
    try testing.expectError(error.CorruptChunk, st.loadFromDisk());
}

test "persistence: a failed write changes nothing" {
    var dir = try Dir.init();
    defer dir.deinit();
    const points = numbered(6);
    {
        var st = try dir.open(3);
        defer st.deinit();
        try st.insertMany(key, points[0..2]);
        const cs = st.chunk_store.?;
        for ([_]*?std.Io.File{ &cs.data_file, &cs.meta_file }, [_][]const u8{ "timeseries/chunks.dat", "timeseries/chunk_meta.dat" }) |file, name| {
            // A handle that cannot be written to.
            const good = file.*;
            const bad = try dir.tmp.dir.openFile(io, name, .{});
            defer bad.close(io);
            file.* = bad;
            defer file.* = good;
            for (0..2) |_| {
                try testing.expect(std.meta.isError(st.insertMany(key, points[2..4])));
                try testing.expect(std.meta.isError(st.sync()));
                try expectPoints(&st, points[0..2]);
                try testing.expectEqual(0, cs.chunks.items.len);
            }
        }
        for (points[2..]) |p| try st.insertMany(key, &.{p});
    }
    var st = try dir.load(3);
    defer st.deinit();
    try expectPoints(&st, &points);
}

test "persistence: failed allocations change nothing" {
    const Check = struct {
        fn run(gpa: std.mem.Allocator, dir: *Dir) !void {
            for ([_][]const u8{ "chunks.dat", "chunk_meta.dat", "series_meta.dat" }) |name| {
                var ts_dir = try dir.tmp.dir.openDir(io, "timeseries", .{});
                defer ts_dir.close(io);
                ts_dir.deleteFile(io, name) catch {};
            }
            const points = numbered(8);
            var st = try Store.initWithConfig(gpa, .{ .data_dir = dir.path, .chunk_config = .{ .max_points_per_chunk = 3, .retention_days = 1 } });
            defer st.deinit();
            var count: usize = 0;
            errdefer if (st.getSeries(key)) |s| std.testing.expectEqualSlices(Point, points[0..count], s.points.items) catch @panic("points");
            for (points) |p| {
                try st.insertMany(key, &.{p});
                count += 1;
            }
            try st.sync();
            try st.loadFromDisk();
            try testing.expectEqualSlices(Point, &points, st.getSeries(key).?.points.items);
            try st.runRetention(0);
        }
    };
    var dir = try Dir.init();
    defer dir.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{&dir});
}

test "persistence: expired points stay away" {
    var dir = try Dir.init();
    defer dir.deinit();
    const day = 24 * 60 * 60 * 1000;
    const points = [_]Point{ .{ .ts = 0, .value = 1 }, .{ .ts = 1, .value = 2 }, .{ .ts = 3 * day, .value = 3 }, .{ .ts = 3 * day + 1, .value = 4 } };
    {
        var st = try dir.open(2);
        defer st.deinit();
        for (points) |p| try st.insertMany(key, &.{p});
        try st.runRetention(3 * day);
        try expectPoints(&st, points[2..]);
        // The files go on after the shorter list of chunks.
        try st.insertMany(key, &.{.{ .ts = 4 * day, .value = 5 }});
        try st.runRetention(min);
    }
    var st = try dir.load(2);
    defer st.deinit();
    try expectPoints(&st, &(points[2..].* ++ [_]Point{.{ .ts = 4 * day, .value = 5 }}));
}

test "persistence: retention keeps what later chunks of earlier versions repeat" {
    var dir = try Dir.init();
    defer dir.deinit();
    const day = 24 * 60 * 60 * 1000;
    const a = [_]Point{.{ .ts = 0, .value = 1 }};
    const b = a ++ [_]Point{.{ .ts = 1, .value = 2 }};
    const c = a ++ a ++ [_]Point{ b[1], .{ .ts = 3 * day, .value = 3 } };
    {
        var st = try dir.open(100);
        defer st.deinit();
        try st.insertMany(key, &a);
        forget(&st);
        for ([_][]const Point{ &a, &b, &c }) |chunk| try dir.legacyChunk(&st, chunk);
    }
    {
        var st = try dir.open(100);
        defer st.deinit();
        try st.runRetention(3 * day);
    }
    var st = try dir.load(100);
    defer st.deinit();
    try expectPoints(&st, &(b ++ [_]Point{.{ .ts = 3 * day, .value = 3 }}));
}

test "persistence: chunks in any order" {
    var dir = try Dir.init();
    defer dir.deinit();
    var cs = try ChunkStorage.init(testing.allocator, dir.path, .{ .retention_days = 1 });
    defer cs.deinit();
    const day = 24 * 60 * 60 * 1000;
    try cs.writePoints(1, &.{ .{ .ts = 50, .value = 1 }, .{ .ts = 5 * day, .value = 2 }, .{ .ts = 0, .value = 3 }, .{ .ts = 40, .value = 4 } });
    for ([_][3]i64{ .{ 0, 0, 3 }, .{ 5 * day, max, 2 } }) |case| {
        const found = try cs.queryRange(1, case[0], case[1], testing.allocator);
        defer testing.allocator.free(found);
        try testing.expectEqual(1, found.len);
        try testing.expectEqual(case[2], found[0].value);
    }
    try cs.runRetention(5 * day);
    try testing.expectEqual(1, cs.chunks.items.len);
}

test "persistence: a legacy chunk with timestamps lost in the middle" {
    var dir = try Dir.init();
    defer dir.deinit();
    var points: [7]Point = undefined;
    points[0] = .{ .ts = 0, .value = 0 };
    for (points[1..], points[0..6], [_]i64{ 1000, 3_000_000_000, 1000, 2_000_000_000, 4_000_000_000, 1000 }) |*p, last, delta| {
        p.* = .{ .ts = last.ts + delta, .value = 0 };
    }
    const payload = try legacy.legacyPayload(&points);
    defer testing.allocator.free(payload);
    try dir.tmp.dir.writeFile(io, .{ .sub_path = "chunks.dat", .data = payload });
    try dir.tmp.dir.writeFile(io, .{ .sub_path = "chunk_meta.dat", .data = &legacy.metaRecord(points[0].ts, points[6].ts, 7, @intCast(payload.len), 1) });
    var cs = try ChunkStorage.init(testing.allocator, dir.path, .{});
    defer cs.deinit();
    const found = cs.queryRange(1, min, max, testing.allocator) catch |err|
        return testing.expectEqual(error.LegacyTimestampMismatch, err);
    defer testing.allocator.free(found);
    try testing.expectEqualSlices(Point, &points, found);
}

test "persistence: sizes in the metadata that the files do not have" {
    const payload: [18]u8 = @splat(0);
    for ([_][2]u32{ .{ 1 << 26, payload.len }, .{ 11, payload.len }, .{ 2, 1 << 30 } }) |case| {
        for ([_]u32{ 1, 4 }) |tag| {
            var dir = try Dir.init();
            defer dir.deinit();
            try dir.tmp.dir.writeFile(io, .{ .sub_path = "chunks.dat", .data = &payload });
            try dir.tmp.dir.writeFile(io, .{ .sub_path = "chunk_meta.dat", .data = &legacy.metaRecord(0, 0, case[0], case[1], tag) });
            var cs = try ChunkStorage.init(testing.allocator, dir.path, .{});
            defer cs.deinit();
            // Refused before memory of that size is asked for.
            var small: [4096]u8 = undefined;
            var fba: std.heap.FixedBufferAllocator = .init(&small);
            try testing.expectError(error.CorruptChunk, cs.queryRange(1, min, max, fba.allocator()));
        }
    }
}

test "store: two series with one chunk id" {
    var dir = try Dir.init();
    defer dir.deinit();
    var st = try dir.open(100);
    defer st.deinit();
    try st.chunk_id_to_hash.put(@truncate(st.hashKey(key)), 1);
    try testing.expectError(error.SeriesIdCollision, st.insertMany(key, &numbered(1)));
}
