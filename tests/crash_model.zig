// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! A store compared with a model, across power losses at random moments
//! (SONNY-8466).
//!
//! Each run takes one store through several lives. A life loads it, inserts
//! points into a few series and syncs, until `disk_shim.zig` cuts the power
//! at a random change to the disk. The next life must open, and each series
//! must hold exactly what some number of its inserts made, at least those
//! that were reported durable.

const std = @import("std");
const testing = std.testing;
const lib = @import("timeseries");
const options = @import("options");
const Point = lib.Point;

extern fn disk_start(path: [*:0]const u8, count: u64, seed: u64) void;
extern fn disk_is_dead() bool;
extern fn disk_power_loss() void;

const gpa = testing.allocator;
const io = std.Io.Threaded.global_single_threaded.io();

const metrics = [_][]const u8{ "a", "", "cpu.temperature" };

const Series = struct {
    points: std.ArrayList(Point) = .empty,
    /// Length of `points` after each insert since the store was opened.
    inserts: std.ArrayList(usize) = .empty,
    durable: usize = 0,

    fn deinit(self: *Series) void {
        self.points.deinit(gpa);
        self.inserts.deinit(gpa);
    }

    fn less(_: void, a: Point, b: Point) bool {
        return if (a.ts == b.ts) a.value < b.value else a.ts < b.ts;
    }

    fn equals(points: []const Point, found: []const Point) !bool {
        if (points.len != found.len) return false;
        const sorted = try gpa.dupe(Point, points);
        defer gpa.free(sorted);
        std.sort.pdq(Point, sorted, {}, less);
        for (sorted, found) |a, b| if (a.ts != b.ts or a.value != b.value) return false;
        return true;
    }

    /// Find out how much is left, and go on from there.
    fn settle(self: *Series, found: []const Point) !void {
        const left = if (try equals(self.points.items[0..self.durable], found)) self.durable else for (self.inserts.items) |len| {
            if (len > self.durable and try equals(self.points.items[0..len], found)) break len;
        } else {
            std.debug.print("{d} points, {d} of them durable, found {d}\n", .{ self.points.items.len, self.durable, found.len });
            return error.StateNotInHistory;
        };
        self.points.shrinkRetainingCapacity(left);
        self.inserts.clearRetainingCapacity();
        self.durable = left;
    }
};

const Run = struct {
    random: std.Random,
    config: lib.StoreConfig,
    series: [metrics.len]Series = @splat(.{}),

    fn key(i: usize) lib.SeriesKey {
        return .{ .device_id = @intCast(i), .metric = metrics[i] };
    }

    fn insert(self: *Run, st: *lib.Store) !void {
        const i = self.random.uintLessThan(usize, metrics.len);
        const s = &self.series[i];
        var points: [6]Point = undefined;
        const n = self.random.intRangeAtMost(usize, 1, points.len);
        // Few different ones, so that some are equal.
        for (points[0..n]) |*p| p.* = .{ .ts = self.random.uintLessThan(u8, 50), .value = self.random.uintLessThan(u8, 3) };
        try s.points.appendSlice(gpa, points[0..n]);
        try s.inserts.append(gpa, s.points.items.len);
        try st.insertMany(key(i), points[0..n]);
        // A chunk was written, and it holds all points of the series.
        const pending = st.unflushed.get(st.hashKey(key(i))).?;
        if (pending.items.len == 0) s.durable = s.points.items.len;
    }

    fn check(self: *Run, st: *lib.Store) !void {
        for (&self.series, 0..) |*s, i| {
            const found = if (st.getSeries(key(i))) |f| f.points.items else &.{};
            if (!try Series.equals(s.points.items, found)) return error.WrongPoints;
        }
    }

    fn live(self: *Run, st: *lib.Store) !void {
        for (0..self.random.intRangeAtMost(usize, 10, 200)) |_| {
            if (self.random.uintLessThan(u8, 12) == 0) {
                try st.sync();
                for (&self.series) |*s| s.durable = s.points.items.len;
            } else try self.insert(st);
            try self.check(st);
        }
        try st.loadFromDisk();
        try self.check(st);
    }

    fn open(self: *Run) !lib.Store {
        var st = try lib.Store.initWithConfig(gpa, self.config);
        errdefer st.deinit();
        try st.loadFromDisk();
        for (&self.series, 0..) |*s, i| try s.settle(if (st.getSeries(key(i))) |f| f.points.items else &.{});
        return st;
    }
};

fn runStore(seed: u64) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    var run: Run = .{ .random = random, .config = .{
        .data_dir = path,
        .chunk_config = .{ .max_points_per_chunk = random.intRangeAtMost(usize, 1, 30) },
    } };
    defer for (&run.series) |*s| s.deinit();
    for (0..random.intRangeAtMost(usize, 3, 12)) |_| {
        disk_start(path, random.uintLessThan(u64, if (random.boolean()) 20 else 300), random.int(u64));
        defer disk_power_loss();
        var st = run.open() catch |err| {
            if (disk_is_dead() and err != error.StateNotInHistory) continue;
            return err;
        };
        defer st.deinit();
        run.live(&st) catch |err| if (!disk_is_dead() or err == error.WrongPoints) return err;
    }
    var st = try run.open();
    st.deinit();
}

test "crash model" {
    testing.log_level = .err; // every power loss makes warnings
    var seed: u64 = options.seed orelse seed: {
        var bytes: [8]u8 = undefined;
        io.random(&bytes);
        break :seed std.mem.readInt(u64, &bytes, .little);
    };
    for (0..options.runs) |_| {
        runStore(seed) catch |err| {
            std.debug.print("crash model: {s} with -Dcrash-runs=1 -Dcrash-seed={d}\n", .{ @errorName(err), seed });
            return err;
        };
        seed +%= 1;
    }
}
