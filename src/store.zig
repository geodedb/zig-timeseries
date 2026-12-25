// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Core time-series store: Point, Series, and Store with aggregation.
//! Ported from Geode's timeseries.zig with Zig 0.15 API fixes.

const std = @import("std");
const chunk_storage = @import("chunk_storage.zig");
const observability = @import("observability");

const log = std.log.scoped(.timeseries);

/// Time-series data point.
pub const Point = struct {
    ts: i64, // Unix timestamp in milliseconds
    value: i64,
};

/// Floating-point time-series point for advanced analytics.
pub const PointF64 = struct { ts: i64, value: f64 };

/// Series identifier key.
pub const SeriesKey = struct { device_id: i64, metric: []const u8 };

/// Time-series data structure.
pub const Series = struct {
    key: SeriesKey,
    points: std.ArrayListUnmanaged(Point) = .empty,

    /// Returns the number of points in the series.
    pub fn len(self: *const Series) usize {
        return self.points.items.len;
    }

    /// Returns true if the series has no points.
    pub fn empty(self: *const Series) bool {
        return self.points.items.len == 0;
    }

    /// Returns a sub-slice of points [start..end].
    pub fn slice(self: *const Series, start: usize, end: usize) []const Point {
        const items = self.points.items;
        const s = @min(start, items.len);
        const e = @min(end, items.len);
        return items[s..e];
    }

    /// Get the last value in the series.
    pub fn lastValue(self: *const Series) ?Point {
        if (self.points.items.len == 0) return null;
        return self.points.items[self.points.items.len - 1];
    }

    /// Get value at specific timestamp (exact or closest before).
    pub fn valueAt(self: *const Series, ts: i64) ?Point {
        const items = self.points.items;
        if (items.len == 0) return null;

        var left: usize = 0;
        var right: usize = items.len;

        while (left < right) {
            const mid = left + (right - left) / 2;
            if (items[mid].ts == ts) {
                return items[mid];
            } else if (items[mid].ts < ts) {
                left = mid + 1;
            } else {
                right = mid;
            }
        }

        if (left > 0) return items[left - 1];
        return null;
    }
};

/// Aggregation type for sampleBy queries.
pub const Aggregation = enum { avg, sum, min, max, count, first, last };

/// Output row from sampleBy.
pub const SampleRow = struct { ts: i64, value: ?i64 };

/// Output row from timeBucketAvg.
pub const BucketAvgRow = struct { ts: i64, avg: ?i64 };

/// Max length of a persisted metric name (corruption/DoS guard).
const MAX_METRIC_LEN: u32 = 4096;

/// Upper bound on the number of buckets sampleBy/timeBucketAvg will
/// allocate for a single query (overflow/DoS guard on caller-supplied
/// time ranges).
const MAX_BUCKETS: u64 = 1 << 26;

/// Byte budget for the per-bucket scratch allocation in sampleBy and
/// timeBucketAvg. MAX_BUCKETS alone bounds the *element* count, but each
/// bucket struct is far larger than 1 byte, so a caller-supplied
/// interval_ms=1 over a wide-but-legal window can still request tens of
/// GiB. This caps the actual allocation size, consistent with
/// distances.zig's MAX_ALLOC_* byte-budget pattern.
const MAX_BUCKET_ALLOC_BYTES: u64 = 64 * 1024 * 1024;

/// Configuration for optional disk persistence.
pub const StoreConfig = struct {
    data_dir: ?[]const u8 = null,
    chunk_config: chunk_storage.ChunkConfig = .{},
};

/// Main time-series store.
pub const Store = struct {
    allocator: std.mem.Allocator,
    by_key: std.AutoHashMap(u128, *Series),
    chunk_store: ?*chunk_storage.ChunkStorage = null,
    config: StoreConfig = .{},
    /// Tracks unflushed point counts per series for flush-threshold logic.
    /// The points of each series that are not in the files yet. They are
    /// in `Series.points` as well.
    unflushed: std.AutoHashMap(u128, std.ArrayListUnmanaged(Point)),
    /// Maps the lower-64 chunk series_id back to the full u128 hash for loadFromDisk.
    chunk_id_to_hash: std.AutoHashMap(u64, u128),

    /// Initialize an in-memory-only store (backward compatible).
    pub fn init(allocator: std.mem.Allocator) Store {
        return .{
            .allocator = allocator,
            .by_key = std.AutoHashMap(u128, *Series).init(allocator),
            .unflushed = .init(allocator),
            .chunk_id_to_hash = std.AutoHashMap(u64, u128).init(allocator),
        };
    }

    /// Initialize a store with optional persistence via StoreConfig.
    pub fn initWithConfig(allocator: std.mem.Allocator, config: StoreConfig) !Store {
        var self = Store{
            .allocator = allocator,
            .by_key = std.AutoHashMap(u128, *Series).init(allocator),
            .config = config,
            .unflushed = .init(allocator),
            .chunk_id_to_hash = std.AutoHashMap(u64, u128).init(allocator),
        };

        if (config.data_dir) |dir| {
            const ts_dir = try std.fmt.allocPrint(allocator, "{s}/timeseries", .{dir});
            defer allocator.free(ts_dir);

            const cs = try allocator.create(chunk_storage.ChunkStorage);
            errdefer allocator.destroy(cs);
            cs.* = try chunk_storage.ChunkStorage.init(allocator, ts_dir, config.chunk_config);
            self.chunk_store = cs;
        }

        return self;
    }

    pub fn deinit(self: *Store) void {
        // Flush any unflushed data before shutdown. Call `sync` first to
        // handle the error.
        self.sync() catch |err| log.warn("the last points could not be written: {s}", .{@errorName(err)});

        var it = self.by_key.valueIterator();
        while (it.next()) |sp| {
            const s = sp.*;
            s.points.deinit(self.allocator);
            self.allocator.free(s.key.metric);
            self.allocator.destroy(s);
        }
        self.by_key.deinit();
        var pending = self.unflushed.valueIterator();
        while (pending.next()) |list| list.deinit(self.allocator);
        self.unflushed.deinit();
        self.chunk_id_to_hash.deinit();

        if (self.chunk_store) |cs| {
            cs.deinit();
            self.allocator.destroy(cs);
            self.chunk_store = null;
        }
    }

    pub fn hashKey(_: *Store, k: SeriesKey) u128 {
        return hashKeyStatic(k);
    }

    pub fn getSeries(self: *Store, key: SeriesKey) ?*Series {
        const hk = self.hashKey(key);
        return self.by_key.get(hk);
    }

    fn getOrCreateSeries(self: *Store, key: SeriesKey) !*Series {
        const hk = self.hashKey(key);
        if (self.by_key.get(hk)) |sp| {
            // Two names with one hash would share their points.
            if (sp.key.device_id != key.device_id or !std.mem.eql(u8, sp.key.metric, key.metric)) return error.SeriesIdCollision;
            return sp;
        }
        const s = try self.allocator.create(Series);
        errdefer self.allocator.destroy(s);
        const metric_dup = try self.allocator.dupe(u8, key.metric);
        errdefer self.allocator.free(metric_dup);
        s.* = .{
            .key = .{
                .device_id = key.device_id,
                .metric = metric_dup,
            },
            .points = .empty,
        };
        try self.by_key.put(hk, s);
        return s;
    }

    /// Batch-insert points into a series, maintaining sorted order.
    /// Optimized: if the batch is already sorted and all timestamps are >=
    /// the last existing timestamp, avoids re-sorting the entire array.
    /// When persistence is enabled, flushes to ChunkStorage when the
    /// unflushed count reaches the chunk_config.max_points_per_chunk threshold.
    pub fn insertMany(self: *Store, key: SeriesKey, pts: []const Point) !void {
        var __obs_span = observability.startTimeseriesSpan("insert", key.metric);
        defer __obs_span.end(null);
        errdefer observability.endTimeseriesSpan(__obs_span, false, @intCast(pts.len));

        const s = try self.getOrCreateSeries(key);
        if (pts.len == 0) {
            observability.endTimeseriesSpan(__obs_span, true, 0);
            return;
        }

        // Check if the incoming batch can be fast-path appended:
        // 1. The batch must be sorted.
        // 2. The first element of the batch must be >= the last existing element.
        const existing_len = s.points.items.len;
        var batch_sorted = true;
        for (1..pts.len) |i| {
            if (lessThan({}, pts[i], pts[i - 1])) {
                batch_sorted = false;
                break;
            }
        }

        const can_append = batch_sorted and (existing_len == 0 or
            !lessThan({}, pts[0], s.points.items[existing_len - 1]));

        // Everything that can fail comes before the first change.
        try s.points.ensureUnusedCapacity(self.allocator, pts.len);
        if (self.chunk_store) |cs| try self.persist(cs, key, pts);
        s.points.appendSliceAssumeCapacity(pts);

        if (!can_append) {
            // Fallback: full sort when batch is unordered or overlaps existing data.
            std.sort.pdq(Point, s.points.items, {}, lessThan);
        }

        observability.endTimeseriesSpan(__obs_span, true, @intCast(pts.len));
    }

    /// Add `pts` to the unflushed points of the series, and write all of
    /// those to a chunk when they reach `max_points_per_chunk`. After an
    /// error the unflushed points are what they were before.
    fn persist(self: *Store, cs: *chunk_storage.ChunkStorage, key: SeriesKey, pts: []const Point) !void {
        const hk = self.hashKey(key);
        const chunk_id = chunkSeriesId(hk);

        // Register the reverse mapping for loadFromDisk.
        const id_gop = try self.chunk_id_to_hash.getOrPut(chunk_id);
        if (!id_gop.found_existing) {
            // SEC-3: don't commit the mapping until saveSeriesKeyMeta
            // succeeds. If it fails (e.g. error.MetricNameTooLong), roll
            // back the just-added entry so a retried insertMany with the
            // same key sees found_existing == false again and re-runs
            // the guard — otherwise chunk data could be persisted with
            // no corresponding series_meta.dat record.
            errdefer _ = self.chunk_id_to_hash.remove(chunk_id);

            // Save series key metadata for loadFromDisk recovery. Only
            // needed the first time we see this chunk_id in this
            // process — either brand new (not yet on disk) or just
            // hydrated from series_meta.dat by loadFromDisk (already
            // persisted). Gating avoids an O(existing-series)
            // file rescan on every insertMany call.
            try self.saveSeriesKeyMeta(key, chunk_id);

            id_gop.value_ptr.* = hk;
        } else if (id_gop.value_ptr.* != hk) {
            // The files know a series by half of its hash only.
            return error.SeriesIdCollision;
        }

        const gop = try self.unflushed.getOrPut(hk);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        const pending = gop.value_ptr;
        const before = pending.items.len;
        try pending.appendSlice(self.allocator, pts);
        if (pending.items.len < cs.config.max_points_per_chunk) return;

        errdefer pending.shrinkRetainingCapacity(before);
        try cs.writePoints(chunk_id, pending.items);
        pending.clearRetainingCapacity();
    }

    /// Get the last point in a series.
    pub fn last(self: *Store, key: SeriesKey) ?Point {
        const hk = self.hashKey(key);
        if (self.by_key.get(hk)) |sp| {
            const s = sp;
            if (s.points.items.len == 0) return null;
            return s.points.items[s.points.items.len - 1];
        }
        return null;
    }

    /// Get the last point at or before the given timestamp.
    pub fn valueBefore(self: *Store, key: SeriesKey, ts: i64) ?Point {
        const hk = self.hashKey(key);
        const sp = self.by_key.get(hk) orelse return null;
        const arr = sp.points.items;
        if (arr.len == 0) return null;
        var lo: usize = 0;
        var hi: usize = arr.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (arr[mid].ts <= ts) lo = mid + 1 else hi = mid;
        }
        if (lo == 0) return null;
        return arr[lo - 1];
    }

    pub const Bucket = struct { start_ts: i64, end_ts: i64, count: i64, sum: i128 };

    /// Per-bucket aggregation scratch struct used by sampleBy. Named (rather
    /// than anonymous) so its size can be checked against
    /// MAX_BUCKET_ALLOC_BYTES before allocating.
    pub const SampleBucket = struct {
        start_ts: i64,
        end_ts: i64,
        cnt: i64,
        sum_val: i128,
        min_val: ?i64,
        max_val: ?i64,
        first_pt: ?Point,
        last_pt: ?Point,
    };

    /// Number of buckets of `width` from `start` up to `end`, which lies
    /// behind it.
    fn bucketCount(comptime T: type, start: i64, end: i64, width: i64) error{TooManyBuckets}!usize {
        const count = @divTrunc(@as(i128, end) - start + width - 1, width);
        if (count > @min(MAX_BUCKETS, MAX_BUCKET_ALLOC_BYTES / @sizeOf(T))) return error.TooManyBuckets;
        return @intCast(count);
    }

    /// In range, because every bucket starts before the end of the query.
    fn bucketStart(start: i64, i: usize, width: i64) i64 {
        return @intCast(start + @as(i128, @intCast(i)) * width);
    }

    /// Sample time-series by interval with aggregation. Returns
    /// `error.TooManyBuckets` for more buckets than fit into 64 MiB, and
    /// `error.Overflow` for a sum that is not an i64.
    pub fn sampleBy(
        self: *Store,
        key: SeriesKey,
        interval_ms: i64,
        start_ts: i64,
        end_ts: i64,
        aggregation: Aggregation,
        allocator: std.mem.Allocator,
    ) ![]const SampleRow {
        // sampleBy is the timeseries query/aggregation entrypoint —
        // span name `"ts.query"`. We span the OUTER call and never the
        // per-bucket inner loop (per the rollout constraint:
        // "Don't span individual data points inside batch/query").
        var __obs_span = observability.startTimeseriesSpan("query", key.metric);
        defer __obs_span.end(null);
        errdefer observability.endTimeseriesSpan(__obs_span, false, 0);

        if (interval_ms <= 0 or end_ts <= start_ts) {
            observability.endTimeseriesSpan(__obs_span, true, 0);
            return &.{};
        }

        const hk = self.hashKey(key);
        const sp = self.by_key.get(hk) orelse {
            observability.endTimeseriesSpan(__obs_span, true, 0);
            return &.{};
        };
        const n_buckets = try bucketCount(SampleBucket, start_ts, end_ts, interval_ms);

        var buckets = try allocator.alloc(SampleBucket, n_buckets);
        defer allocator.free(buckets);

        for (0..n_buckets) |i| {
            const s_ts = bucketStart(start_ts, i, interval_ms);
            buckets[i] = .{
                .start_ts = s_ts,
                .end_ts = s_ts +| interval_ms,
                .cnt = 0,
                .sum_val = 0,
                .min_val = null,
                .max_val = null,
                .first_pt = null,
                .last_pt = null,
            };
        }

        for (sp.points.items) |p| {
            if (p.ts < start_ts or p.ts >= end_ts) continue;
            const idx: usize = @intCast(@divTrunc(@as(i128, p.ts) - start_ts, interval_ms));

            buckets[idx].cnt += 1;
            buckets[idx].sum_val += @as(i128, p.value);

            if (buckets[idx].min_val == null or p.value < buckets[idx].min_val.?) {
                buckets[idx].min_val = p.value;
            }
            if (buckets[idx].max_val == null or p.value > buckets[idx].max_val.?) {
                buckets[idx].max_val = p.value;
            }
            if (buckets[idx].first_pt == null) {
                buckets[idx].first_pt = p;
            }
            buckets[idx].last_pt = p;
        }

        const out = try allocator.alloc(SampleRow, n_buckets);
        errdefer allocator.free(out);
        for (0..n_buckets) |i| {
            const b = buckets[i];
            const value: ?i64 = switch (aggregation) {
                .avg => if (b.cnt == 0) null else @intCast(@divTrunc(b.sum_val, @as(i128, b.cnt))),
                .sum => if (b.cnt == 0) null else std.math.cast(i64, b.sum_val) orelse return error.Overflow,
                .min => b.min_val,
                .max => b.max_val,
                .count => b.cnt,
                .first => if (b.first_pt) |f| f.value else null,
                .last => if (b.last_pt) |l| l.value else null,
            };
            out[i] = .{ .ts = b.start_ts, .value = value };
        }

        observability.endTimeseriesSpan(__obs_span, true, @intCast(out.len));
        return out;
    }

    /// Time-bucket averaging. Returns `error.TooManyBuckets` as `sampleBy`.
    pub fn timeBucketAvg(
        self: *Store,
        key: SeriesKey,
        bucket_seconds: i64,
        t0: i64,
        t1: i64,
        allocator: std.mem.Allocator,
    ) ![]const BucketAvgRow {
        // Downsample-shaped operation — span name `"ts.downsample"`.
        // We span the OUTER call only.
        var __obs_span = observability.startTimeseriesSpan("downsample", key.metric);
        defer __obs_span.end(null);
        errdefer observability.endTimeseriesSpan(__obs_span, false, 0);

        if (bucket_seconds <= 0 or t1 <= t0) {
            observability.endTimeseriesSpan(__obs_span, true, 0);
            return &.{};
        }
        const hk = self.hashKey(key);
        const sp = self.by_key.get(hk) orelse {
            observability.endTimeseriesSpan(__obs_span, true, 0);
            return &.{};
        };
        const n_buckets = try bucketCount(Bucket, t0, t1, bucket_seconds);
        var buckets = try allocator.alloc(Bucket, n_buckets);
        defer allocator.free(buckets);

        for (0..n_buckets) |i| {
            const s_ts = bucketStart(t0, i, bucket_seconds);
            buckets[i] = .{ .start_ts = s_ts, .end_ts = s_ts +| bucket_seconds, .count = 0, .sum = 0 };
        }
        for (sp.points.items) |p| {
            if (p.ts < t0 or p.ts >= t1) continue;
            const idx: usize = @intCast(@divTrunc(@as(i128, p.ts) - t0, bucket_seconds));
            buckets[idx].count += 1;
            buckets[idx].sum += @as(i128, p.value);
        }
        var out = try allocator.alloc(BucketAvgRow, n_buckets);
        for (0..n_buckets) |i| {
            const b = buckets[i];
            if (b.count == 0) {
                out[i] = .{ .ts = b.start_ts, .avg = null };
            } else {
                const q = @divTrunc(b.sum, @as(i128, b.count));
                const v: i64 = @intCast(q);
                out[i] = .{ .ts = b.start_ts, .avg = v };
            }
        }
        observability.endTimeseriesSpan(__obs_span, true, @intCast(out.len));
        return out;
    }

    // ========================================================================
    // Persistence helpers
    // ========================================================================

    /// Flush all unflushed in-memory points to ChunkStorage. They are
    /// durable when this returns; after an error they stay unflushed.
    /// Called from deinit and can be called explicitly.
    ///
    /// `sync` is the timeseries compact/flush operation — it forces
    /// every unflushed in-memory point out to the on-disk chunk store.
    /// We span this as `"ts.compact"` (per the rollout spec). The
    /// `ts.metric` attribute is "" because `sync` operates across all
    /// series at once, not a single metric — there is no useful single
    /// metric name to attach.
    pub fn sync(self: *Store) !void {
        var __obs_span = observability.startTimeseriesSpan("compact", "");
        defer __obs_span.end(null);
        errdefer observability.endTimeseriesSpan(__obs_span, false, 0);

        const cs = self.chunk_store orelse {
            observability.endTimeseriesSpan(__obs_span, true, 0);
            return;
        };

        var batches: std.ArrayListUnmanaged(chunk_storage.ChunkStorage.Batch) = .empty;
        defer batches.deinit(self.allocator);
        var flushed_total: u64 = 0;
        var ufit = self.unflushed.iterator();
        while (ufit.next()) |entry| {
            const pending = entry.value_ptr.items;
            if (pending.len == 0) continue;
            try batches.append(self.allocator, .{ .series_id = chunkSeriesId(entry.key_ptr.*), .points = pending });
            flushed_total += pending.len;
        }
        try cs.writeBatches(batches.items);
        var written = self.unflushed.valueIterator();
        while (written.next()) |list| list.clearRetainingCapacity();

        observability.endTimeseriesSpan(__obs_span, true, flushed_total);
    }

    /// Load all persisted data from ChunkStorage into memory.
    /// Call after initWithConfig to hydrate the store on startup.
    ///
    /// Writes nothing. Each series then has the points in the files and
    /// those not flushed yet. Points that an earlier version wrote
    /// repeatedly are taken once, see `mergeChunks`.
    ///
    /// Any chunk that cannot be read is an error. So is a series whose key
    /// is not in series_meta.dat (`error.UnknownSeries`), but only after all
    /// others have been loaded.
    pub fn loadFromDisk(self: *Store) !void {
        const cs = self.chunk_store orelse return;

        var names = try self.readSeriesNames(cs);
        defer names.deinit(self.allocator);
        var keys = std.AutoHashMap(u64, SeriesKey).init(self.allocator);
        defer keys.deinit();
        var it: SeriesNames.Iterator = .{ .bytes = names.items };
        while (try it.next()) |entry| {
            try keys.put(entry.chunk_id, entry.key);
            try self.chunk_id_to_hash.put(entry.chunk_id, hashKeyStatic(entry.key));
        }

        var unknown: usize = 0;
        var series = cs.index.iterator();
        while (series.next()) |entry| {
            if (entry.value_ptr.items.len == 0) continue;
            const key = keys.get(entry.key_ptr.*) orelse {
                unknown += 1;
                continue;
            };
            try self.loadSeries(cs, key, entry.value_ptr.items);
        }
        if (unknown > 0) {
            log.warn("{d} series without a key in series_meta.dat were not loaded", .{unknown});
            return error.UnknownSeries;
        }
    }

    fn loadSeries(self: *Store, cs: *chunk_storage.ChunkStorage, key: SeriesKey, chunks: []const usize) !void {
        const s = try self.getOrCreateSeries(key);
        var points = try mergeChunks(self.allocator, cs, chunks);
        errdefer points.deinit(self.allocator);
        if (self.unflushed.get(self.hashKey(key))) |pending| try points.appendSlice(self.allocator, pending.items);
        std.sort.pdq(Point, points.items, {}, lessThan);
        s.points.deinit(self.allocator);
        s.points = points;
    }

    /// Run retention policy on the underlying ChunkStorage, and drop the
    /// points older than `retention_days` from memory. (An old point in a
    /// chunk with newer ones comes back with the next load.)
    ///
    /// Span name `"ts.retention"`. Like `sync`, retention is global —
    /// no single metric — so `ts.metric` is "".
    pub fn runRetention(self: *Store, current_time: i64) !void {
        var __obs_span = observability.startTimeseriesSpan("retention", "");
        defer __obs_span.end(null);
        errdefer observability.endTimeseriesSpan(__obs_span, false, 0);

        const cs = self.chunk_store orelse {
            observability.endTimeseriesSpan(__obs_span, true, 0);
            return;
        };
        try cs.runRetention(current_time);

        const cutoff = current_time -| @as(i64, cs.config.retention_days) * 24 * 60 * 60 * 1000;
        var series = self.by_key.valueIterator();
        while (series.next()) |s| dropBefore(&s.*.points, cutoff);
        var pending = self.unflushed.valueIterator();
        while (pending.next()) |list| dropBefore(list, cutoff);
        observability.endTimeseriesSpan(__obs_span, true, 0);
    }

    /// Persist series key metadata (device_id, metric) to a file so that
    /// loadFromDisk can reconstruct SeriesKey from a chunk series_id.
    fn saveSeriesKeyMeta(self: *Store, key: SeriesKey, chunk_id: u64) !void {
        // SEC-3: the load path hard-rejects metric_len > MAX_METRIC_LEN with
        // error.CorruptMeta. Reject over-long metric names here, at the
        // write boundary, so one can never be persisted in the first place
        // — otherwise a >4KiB metric name would brick loadFromDisk (and
        // thus the whole store) on the next restart.
        if (key.metric.len > @as(usize, MAX_METRIC_LEN)) return error.MetricNameTooLong;

        const cs = self.chunk_store orelse return;
        const io = std.Io.Threaded.global_single_threaded.io();

        // Append-only: open for appending, create if needed. NEW-3: use the
        // open-or-exclusive-create helper so a pre-planted symlink at
        // series_meta.dat causes a loud failure instead of a followed
        // write. NEW-4: open it RELATIVE to `cs.dir` (a handle already
        // resolved component-by-component with no-follow semantics) rather
        // than via a concatenated `"{data_dir}/series_meta.dat"` string, so
        // a symlink in a directory component of data_dir can't smuggle the
        // write path out from under us either.
        const file = try chunk_storage.openOrCreateNoFollow(io, cs.dir, "series_meta.dat");
        defer file.close(io);

        // Check if this chunk_id is already in the file to avoid duplicates.
        const names = try self.allocator.alloc(u8, std.math.cast(usize, try file.length(io)) orelse return error.CorruptMeta);
        defer self.allocator.free(names);
        if (try file.readPositionalAll(io, names, 0) != names.len) return error.CorruptMeta;
        var it: SeriesNames.Iterator = .{ .bytes = names };
        while (try it.next()) |entry| {
            if (entry.chunk_id == chunk_id) return; // Already stored.
        }

        // Append behind the last whole record: chunk_id (8) | device_id (8)
        // | metric_len (4) | metric (N).
        const record = try self.allocator.alloc(u8, SeriesNames.header_size + key.metric.len);
        defer self.allocator.free(record);
        std.mem.writeInt(u64, record[0..8], chunk_id, .little);
        std.mem.writeInt(i64, record[8..16], key.device_id, .little);
        std.mem.writeInt(u32, record[16..20], @intCast(key.metric.len), .little);
        @memcpy(record[SeriesNames.header_size..], key.metric);
        if (names.len > it.end) try file.setLength(io, it.end);
        errdefer file.setLength(io, it.end) catch {};
        try file.writePositionalAll(io, record, it.end);
        try file.sync(io);
        if (it.end == 0) try chunk_storage.syncDir(io, cs.dir);
    }

    /// The content of series_meta.dat, empty if there is none.
    fn readSeriesNames(self: *Store, cs: *chunk_storage.ChunkStorage) !std.ArrayListUnmanaged(u8) {
        const io = std.Io.Threaded.global_single_threaded.io();
        // SEC-1: never follow a symlink at this path — a planted symlink
        // pointing elsewhere could otherwise cause an attacker-controlled
        // file's bytes to be read and parsed as trusted series metadata.
        // NEW-4: open RELATIVE to `cs.dir` (already resolved component-by-
        // component with no-follow semantics) instead of via a
        // concatenated path string, so a directory-component symlink in
        // data_dir can't redirect this read either.
        const file = cs.dir.openFile(io, "series_meta.dat", .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return .empty,
            else => return err,
        };
        defer file.close(io);
        var bytes: std.ArrayListUnmanaged(u8) = .empty;
        errdefer bytes.deinit(self.allocator);
        try bytes.resize(self.allocator, std.math.cast(usize, try file.length(io)) orelse return error.CorruptMeta);
        if (try file.readPositionalAll(io, bytes.items, 0) != bytes.items.len) return error.CorruptMeta;
        return bytes;
    }
};

/// Records of series_meta.dat. The chunk id is half of the hash of the key,
/// which tells a whole record from the rest of an interrupted write.
const SeriesNames = struct {
    const header_size = 20;
    const Entry = struct { chunk_id: u64, key: SeriesKey };

    const Iterator = struct {
        bytes: []const u8,
        /// End of the last whole record.
        end: usize = 0,

        /// The next whole record; its metric points into `bytes`. An
        /// interrupted write is passed over: earlier versions wrote on
        /// behind it. Anything else is `error.CorruptMeta`.
        fn next(self: *Iterator) !?Entry {
            for (self.end..self.bytes.len) |start| {
                const entry = parse(self.bytes[start..]) orelse continue;
                self.end = start + header_size + entry.key.metric.len;
                return entry;
            }
            const rest = self.bytes[self.end..];
            if (rest.len < header_size or std.mem.allEqual(u8, rest, 0)) return null;
            const metric_len = std.mem.readInt(u32, rest[16..20], .little);
            if (metric_len > MAX_METRIC_LEN or rest.len >= header_size + metric_len) return error.CorruptMeta;
            return null;
        }

        fn parse(bytes: []const u8) ?Entry {
            if (bytes.len < header_size) return null;
            const metric_len = std.mem.readInt(u32, bytes[16..20], .little);
            if (metric_len > MAX_METRIC_LEN or bytes.len - header_size < metric_len) return null;
            const entry: Entry = .{
                .chunk_id = std.mem.readInt(u64, bytes[0..8], .little),
                .key = .{
                    .device_id = std.mem.readInt(i64, bytes[8..16], .little),
                    .metric = bytes[header_size..][0..metric_len],
                },
            };
            return if (chunkSeriesId(hashKeyStatic(entry.key)) == entry.chunk_id) entry else null;
        }
    };
};

fn lessThan(_: void, a: Point, b: Point) bool {
    return if (a.ts == b.ts) a.value < b.value else a.ts < b.ts;
}

fn dropBefore(points: *std.ArrayListUnmanaged(Point), cutoff: i64) void {
    var kept: usize = 0;
    for (points.items) |p| {
        if (p.ts < cutoff) continue;
        points.items[kept] = p;
        kept += 1;
    }
    points.shrinkRetainingCapacity(kept);
}

/// The points in `chunks` of one series, each as often as it was inserted.
///
/// A chunk of the current format (`gorilla_wide`) holds points that are in no
/// other. The versions that wrote the legacy format wrote all points in
/// memory to every chunk instead. So a chunk of theirs holds either
///
///   - everything of all chunks before it, if the process had loaded them
///     (repeats included, because it took over all of them),
///   - everything of the chunk just before it, if the same process wrote
///     that, or
///   - only points of its own, if the process had not loaded the others.
///
/// The first of these that is true says what is new in the chunk. Two
/// measurements with the same time and value count as two: a chunk with
/// both has the pair once more than what it repeats. Only a producer that
/// itself sent every single earlier point a second time looks like the first
/// case, and those points are then taken once.
fn mergeChunks(allocator: std.mem.Allocator, cs: *chunk_storage.ChunkStorage, chunks: []const usize) !std.ArrayListUnmanaged(Point) {
    var result: std.ArrayListUnmanaged(Point) = .empty;
    errdefer result.deinit(allocator);
    // Of the chunks of earlier versions so far, both sorted: all points, and
    // those of the last chunk.
    var all: std.ArrayListUnmanaged(Point) = .empty;
    defer all.deinit(allocator);
    var last: []Point = &.{};
    defer allocator.free(last);

    for (chunks) |idx| {
        const chunk = cs.chunks.items[idx];
        const points = try cs.readChunk(chunk, allocator);
        if (chunk.compression == .gorilla_wide) {
            defer allocator.free(points);
            try result.appendSlice(allocator, points);
            continue;
        }
        {
            errdefer allocator.free(points);
            if (!std.sort.isSorted(Point, points, {}, lessThan)) std.sort.pdq(Point, points, {}, lessThan);
            const repeated = if (containsAll(points, all.items)) all.items else if (containsAll(points, last)) last else &.{};
            try appendNew(allocator, &result, points, repeated);
            try all.appendSlice(allocator, points);
        }
        std.sort.pdq(Point, all.items, {}, lessThan);
        allocator.free(last);
        last = points;
    }
    return result;
}

/// Whether `points` has every point of `part`, as many times. Both sorted.
fn containsAll(points: []const Point, part: []const Point) bool {
    if (part.len > points.len) return false;
    var i: usize = 0;
    for (part) |p| {
        while (i < points.len and lessThan({}, points[i], p)) i += 1;
        if (i == points.len or lessThan({}, p, points[i])) return false;
        i += 1;
    }
    return true;
}

/// Append `points` without `repeated`, which it contains. Both sorted.
fn appendNew(allocator: std.mem.Allocator, result: *std.ArrayListUnmanaged(Point), points: []const Point, repeated: []const Point) !void {
    try result.ensureUnusedCapacity(allocator, points.len - repeated.len);
    var i: usize = 0;
    for (points) |p| {
        if (i < repeated.len and !lessThan({}, p, repeated[i])) {
            i += 1;
        } else result.appendAssumeCapacity(p);
    }
}

/// Extract the lower 64 bits of a u128 hash for use as ChunkStorage series_id.
fn chunkSeriesId(hk: u128) u64 {
    return @intCast(hk & 0xFFFFFFFFFFFFFFFF);
}

/// Static version of hashKey that does not require a Store instance.
fn hashKeyStatic(k: SeriesKey) u128 {
    // fips-exempt: non-security — series-key hashmap hashing (device_id + metric)
    // into a 128-bit index key via two Wyhash seeds; distribution/lookup only,
    // not a secret.
    var h1 = std.hash.Wyhash.init(0);
    h1.update(std.mem.asBytes(&k.device_id));
    h1.update(k.metric);
    const x1 = h1.final();
    // fips-exempt: non-security — second half of the 128-bit series-key hash (see above).
    var h2 = std.hash.Wyhash.init(0x517cc1b727220a95);
    h2.update(std.mem.asBytes(&k.device_id));
    h2.update(k.metric);
    const x2 = h2.final();
    return (@as(u128, x1) << 64) | @as(u128, x2);
}

// ============================================================================
// Tests
// ============================================================================

test "store: insert/order/last/asof" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();
    const key = SeriesKey{ .device_id = 1, .metric = "temp" };
    try st.insertMany(key, &.{ .{ .ts = 100, .value = 10 }, .{ .ts = 90, .value = 9 }, .{ .ts = 110, .value = 11 } });
    const l = st.last(key).?;
    try std.testing.expect(l.ts == 110 and l.value == 11);
    const p = st.valueBefore(key, 105).?;
    try std.testing.expect(p.ts == 100 and p.value == 10);
}

test "store: timeBucketAvg basic" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();
    const key = SeriesKey{ .device_id = 1, .metric = "temp" };
    try st.insertMany(key, &.{ .{ .ts = 0, .value = 10 }, .{ .ts = 5, .value = 20 }, .{ .ts = 10, .value = 30 } });
    const out = try st.timeBucketAvg(key, 10, 0, 20, allocator);
    defer allocator.free(out);
    try std.testing.expect(out.len == 2);
    try std.testing.expect(out[0].ts == 0 and out[0].avg.? == 15);
    try std.testing.expect(out[1].ts == 10 and out[1].avg.? == 30);
}

test "store: sampleBy aggregations" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 1, .metric = "cpu" };
    try st.insertMany(key, &.{
        .{ .ts = 1000, .value = 10 },
        .{ .ts = 2000, .value = 20 },
        .{ .ts = 3000, .value = 30 },
        .{ .ts = 11000, .value = 40 },
        .{ .ts = 12000, .value = 50 },
    });

    const avg_result = try st.sampleBy(key, 10000, 0, 20000, .avg, allocator);
    defer allocator.free(avg_result);
    try std.testing.expect(avg_result.len == 2);
    try std.testing.expect(avg_result[0].value.? == 20);
    try std.testing.expect(avg_result[1].value.? == 45);

    const min_result = try st.sampleBy(key, 10000, 0, 20000, .min, allocator);
    defer allocator.free(min_result);
    try std.testing.expect(min_result[0].value.? == 10);
    try std.testing.expect(min_result[1].value.? == 40);

    const max_result = try st.sampleBy(key, 10000, 0, 20000, .max, allocator);
    defer allocator.free(max_result);
    try std.testing.expect(max_result[0].value.? == 30);
    try std.testing.expect(max_result[1].value.? == 50);

    const count_result = try st.sampleBy(key, 10000, 0, 20000, .count, allocator);
    defer allocator.free(count_result);
    try std.testing.expect(count_result[0].value.? == 3);
    try std.testing.expect(count_result[1].value.? == 2);
}

test "store: sampleBy overflow-safe span (F7)" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();
    const key = SeriesKey{ .device_id = 1, .metric = "overflow" };
    try st.insertMany(key, &.{.{ .ts = 0, .value = 10 }});

    try std.testing.expectError(error.TooManyBuckets, st.sampleBy(
        key,
        1,
        std.math.minInt(i64),
        std.math.maxInt(i64),
        .avg,
        allocator,
    ));
}

test "store: timeBucketAvg overflow-safe span (F7)" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();
    const key = SeriesKey{ .device_id = 1, .metric = "overflow" };
    try st.insertMany(key, &.{.{ .ts = 0, .value = 10 }});

    try std.testing.expectError(error.TooManyBuckets, st.timeBucketAvg(
        key,
        1,
        std.math.minInt(i64),
        std.math.maxInt(i64),
        allocator,
    ));
}

// ============================================================================
// NEW-2: bucket allocation byte-cap (element-count cap alone still allows
// multi-GiB allocations since each bucket struct is far larger than 1 byte).
// ============================================================================

test "store: sampleBy bucket byte-cap rejects request exceeding MAX_BUCKET_ALLOC_BYTES" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();
    const key = SeriesKey{ .device_id = 1, .metric = "byte_cap" };
    try st.insertMany(key, &.{.{ .ts = 0, .value = 10 }});

    // interval_ms=1 over a 20,000,000ms window requests 20,000,000 buckets
    // — well under MAX_BUCKETS (67,108,864) but the per-bucket struct size
    // pushes the total allocation well past the 64MiB byte budget.
    try std.testing.expectError(error.TooManyBuckets, st.sampleBy(key, 1, 0, 20_000_000, .avg, allocator));
}

test "store: sampleBy bucket byte-cap allows a request just under the budget" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();
    const key = SeriesKey{ .device_id = 1, .metric = "byte_cap_ok" };
    try st.insertMany(key, &.{.{ .ts = 0, .value = 10 }});

    const result = try st.sampleBy(key, 1, 0, 100_000, .avg, allocator);
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 100_000), result.len);
}

test "store: timeBucketAvg bucket byte-cap rejects request exceeding MAX_BUCKET_ALLOC_BYTES" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();
    const key = SeriesKey{ .device_id = 1, .metric = "byte_cap" };
    try st.insertMany(key, &.{.{ .ts = 0, .value = 10 }});

    // bucket_seconds=1 over a 5,000,000-unit window requests 5,000,000
    // buckets — well under MAX_BUCKETS but past the 64MiB byte budget.
    try std.testing.expectError(error.TooManyBuckets, st.timeBucketAvg(key, 1, 0, 5_000_000, allocator));
}

test "store: timeBucketAvg bucket byte-cap allows a request just under the budget" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();
    const key = SeriesKey{ .device_id = 1, .metric = "byte_cap_ok" };
    try st.insertMany(key, &.{.{ .ts = 0, .value = 10 }});

    const result = try st.timeBucketAvg(key, 1, 0, 100_000, allocator);
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 100_000), result.len);
}

test "store: buckets at the ends of the range" {
    const min = std.math.minInt(i64);
    const max = std.math.maxInt(i64);
    const key = SeriesKey{ .device_id = 1, .metric = "ends" };
    var st = Store.init(std.testing.allocator);
    defer st.deinit();
    try st.insertMany(key, &.{ .{ .ts = min, .value = max }, .{ .ts = 1, .value = max }, .{ .ts = max - 1, .value = max } });
    {
        const rows = try st.sampleBy(key, max, 1, 2, .sum, std.testing.allocator);
        defer std.testing.allocator.free(rows);
        try std.testing.expectEqualSlices(SampleRow, &.{.{ .ts = 1, .value = max }}, rows);
    }
    {
        const rows = try st.sampleBy(key, max, min, max, .count, std.testing.allocator);
        defer std.testing.allocator.free(rows);
        try std.testing.expectEqualSlices(SampleRow, &.{ .{ .ts = min, .value = 1 }, .{ .ts = -1, .value = 1 }, .{ .ts = max - 1, .value = 1 } }, rows);
    }
    {
        const rows = try st.timeBucketAvg(key, max, min, max, std.testing.allocator);
        defer std.testing.allocator.free(rows);
        try std.testing.expectEqual(3, rows.len);
        try std.testing.expectEqual(max, rows[1].avg.?);
    }
    {
        const rows = try st.timeBucketAvg(key, max, 1, 2, std.testing.allocator);
        defer std.testing.allocator.free(rows);
        try std.testing.expectEqual(1, rows.len);
    }
    try std.testing.expectError(error.Overflow, st.sampleBy(key, max, 0, max, .sum, std.testing.allocator));
    try std.testing.expectError(error.TooManyBuckets, st.sampleBy(key, 1, min, max, .avg, std.testing.allocator));
    try std.testing.expectError(error.TooManyBuckets, st.timeBucketAvg(key, 1, min, max, std.testing.allocator));
}

test "store: valueAt and lastValue" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 1, .metric = "memory" };
    try st.insertMany(key, &.{
        .{ .ts = 1000, .value = 100 },
        .{ .ts = 2000, .value = 200 },
        .{ .ts = 3000, .value = 300 },
    });

    const l = st.last(key).?;
    try std.testing.expect(l.ts == 3000 and l.value == 300);

    const hk = st.hashKey(key);
    const series = st.by_key.get(hk).?;
    const exact = series.valueAt(2000).?;
    try std.testing.expect(exact.ts == 2000 and exact.value == 200);

    const closest = series.valueAt(2500).?;
    try std.testing.expect(closest.ts == 2000 and closest.value == 200);
}

test "store: hashKey uses independent seeds for full 128-bit entropy" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 42, .metric = "test" };
    const h = st.hashKey(key);

    // Upper and lower 64 bits should NOT be derivable from each other via XOR
    // with a constant (the old bug). Verify they are genuinely independent.
    const upper: u64 = @intCast(h >> 64);
    const lower: u64 = @intCast(h & 0xFFFFFFFFFFFFFFFF);

    // With two independent seeds, upper XOR lower should NOT equal the
    // golden ratio constant 0x9e3779b97f4a7c15 (the old derivation).
    try std.testing.expect((upper ^ lower) != 0x9e3779b97f4a7c15);

    // Verify that different keys produce different hashes.
    const key2 = SeriesKey{ .device_id = 42, .metric = "test2" };
    const h2 = st.hashKey(key2);
    try std.testing.expect(h != h2);

    // Verify same key produces same hash (deterministic).
    const h_again = st.hashKey(key);
    try std.testing.expect(h == h_again);
}

// ============================================================================
// Persistence Tests (GAP-0292)
// ============================================================================

test "store: initWithConfig backward compat — no data_dir" {
    const allocator = std.testing.allocator;
    var st = try Store.initWithConfig(allocator, .{});
    defer st.deinit();

    const key = SeriesKey{ .device_id = 1, .metric = "temp" };
    try st.insertMany(key, &.{.{ .ts = 100, .value = 10 }});
    const l = st.last(key).?;
    try std.testing.expectEqual(@as(i64, 100), l.ts);
    try std.testing.expectEqual(@as(i64, 10), l.value);
    try std.testing.expect(st.chunk_store == null);
}

test "store: persist-restart-query round-trip" {
    const allocator = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_store_persist_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    const key = SeriesKey{ .device_id = 42, .metric = "cpu_temp" };

    // Phase 1: Create store, insert data, deinit (flushes to disk).
    {
        var st = try Store.initWithConfig(allocator, .{
            .data_dir = test_dir,
            .chunk_config = .{ .max_points_per_chunk = 10 },
        });
        defer st.deinit();

        try st.insertMany(key, &.{
            .{ .ts = 1000, .value = 10 },
            .{ .ts = 2000, .value = 20 },
            .{ .ts = 3000, .value = 30 },
            .{ .ts = 4000, .value = 40 },
            .{ .ts = 5000, .value = 50 },
        });
    }

    // Phase 2: Re-create store from same data_dir, loadFromDisk, query.
    {
        var st2 = try Store.initWithConfig(allocator, .{
            .data_dir = test_dir,
            .chunk_config = .{ .max_points_per_chunk = 10 },
        });
        defer st2.deinit();

        try st2.loadFromDisk();

        // Verify data is present and queryable.
        const l = st2.last(key);
        try std.testing.expect(l != null);
        try std.testing.expectEqual(@as(i64, 5000), l.?.ts);
        try std.testing.expectEqual(@as(i64, 50), l.?.value);

        // Verify all points loaded.
        const series = st2.getSeries(key);
        try std.testing.expect(series != null);
        try std.testing.expectEqual(@as(usize, 5), series.?.points.items.len);

        // Verify ordering preserved.
        try std.testing.expectEqual(@as(i64, 1000), series.?.points.items[0].ts);
        try std.testing.expectEqual(@as(i64, 10), series.?.points.items[0].value);
    }
}

test "store: series key persisted exactly once across many inserts, recovered once after reload" {
    const allocator = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_store_persist_many_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    const key = SeriesKey{ .device_id = 7, .metric = "many_inserts" };
    const n_inserts: i64 = 50;

    // Phase 1: Insert the same series across many separate insertMany calls
    // (exercises the saveSeriesKeyMeta gate on every call, not just once),
    // then deinit (flushes to disk).
    {
        var st = try Store.initWithConfig(allocator, .{
            .data_dir = test_dir,
            .chunk_config = .{ .max_points_per_chunk = 1000 },
        });
        defer st.deinit();

        var i: i64 = 0;
        while (i < n_inserts) : (i += 1) {
            try st.insertMany(key, &.{.{ .ts = 1000 + i, .value = i }});
        }
    }

    // The series_meta.dat file should contain exactly one record for this
    // series, even though insertMany was called n_inserts times.
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        var meta_path_buf: [160]u8 = undefined;
        const meta_path = std.fmt.bufPrint(&meta_path_buf, "{s}/timeseries/series_meta.dat", .{test_dir}) catch unreachable;
        const file = try std.Io.Dir.cwd().openFile(io, meta_path, .{});
        defer file.close(io);

        var record_count: usize = 0;
        var pos: u64 = 0;
        while (true) {
            var id_buf: [8]u8 = undefined;
            const id_read = file.readPositionalAll(io, &id_buf, pos) catch break;
            if (id_read < 8) break;
            pos += id_read;

            var dev_buf: [8]u8 = undefined;
            const dev_read = file.readPositionalAll(io, &dev_buf, pos) catch break;
            if (dev_read < 8) break;
            pos += dev_read;

            var len_buf: [4]u8 = undefined;
            const len_read = file.readPositionalAll(io, &len_buf, pos) catch break;
            if (len_read < 4) break;
            pos += len_read;
            const metric_len = std.mem.readInt(u32, &len_buf, .little);

            pos += metric_len;
            record_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), record_count);
    }

    // Phase 2: Re-create store from same data_dir, loadFromDisk, query.
    {
        var st2 = try Store.initWithConfig(allocator, .{
            .data_dir = test_dir,
            .chunk_config = .{ .max_points_per_chunk = 1000 },
        });
        defer st2.deinit();

        try st2.loadFromDisk();

        // Verify the series key was recovered exactly once (single Series
        // entry, all points present, no duplication).
        const series = st2.getSeries(key);
        try std.testing.expect(series != null);
        try std.testing.expectEqual(@as(usize, @intCast(n_inserts)), series.?.points.items.len);

        const l = st2.last(key);
        try std.testing.expect(l != null);
        try std.testing.expectEqual(@as(i64, 1000 + n_inserts - 1), l.?.ts);
    }
}

test "store: retention integration with persistence" {
    const allocator = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_store_retention_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    var st = try Store.initWithConfig(allocator, .{
        .data_dir = test_dir,
        .chunk_config = .{ .retention_days = 1, .max_points_per_chunk = 5 },
    });
    defer st.deinit();

    const current_time: i64 = 1_000_000_000;
    const day_ms: i64 = 24 * 60 * 60 * 1000;

    // Insert old data (2 days ago) and recent data.
    const key = SeriesKey{ .device_id = 1, .metric = "disk" };
    try st.insertMany(key, &.{
        .{ .ts = current_time - 2 * day_ms, .value = 1 },
        .{ .ts = current_time - 1000, .value = 2 },
    });

    // Force flush.
    try st.sync();

    // Run retention.
    try st.runRetention(current_time);

    // After retention, querying from chunk storage should only find the recent chunk.
    const cs = st.chunk_store.?;
    try std.testing.expectEqual(@as(usize, 1), cs.chunks.items.len);
}

test "store: sync flushes unflushed data" {
    const allocator = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_store_sync_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    var st = try Store.initWithConfig(allocator, .{
        .data_dir = test_dir,
        .chunk_config = .{ .max_points_per_chunk = 100000 },
    });
    defer st.deinit();

    const key = SeriesKey{ .device_id = 1, .metric = "mem" };
    try st.insertMany(key, &.{
        .{ .ts = 1000, .value = 100 },
        .{ .ts = 2000, .value = 200 },
    });

    // Before sync, ChunkStorage should have no chunks (threshold not reached).
    try std.testing.expectEqual(@as(usize, 0), st.chunk_store.?.chunks.items.len);

    // After sync, data should be persisted.
    try st.sync();
    try std.testing.expectEqual(@as(usize, 1), st.chunk_store.?.chunks.items.len);
}

test "store: init backward compat — in-memory only" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 99, .metric = "test" };
    try st.insertMany(key, &.{
        .{ .ts = 500, .value = 5 },
        .{ .ts = 600, .value = 6 },
    });

    const l = st.last(key).?;
    try std.testing.expectEqual(@as(i64, 600), l.ts);
    try std.testing.expect(st.chunk_store == null);
}

test "store: loadFromDisk does not follow a symlinked series_meta.dat (SEC-1)" {
    // POSIX-only: relies on O_NOFOLLOW semantics for symlinks.
    if (@import("builtin").os.tag == .windows) return;

    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_store_symlink_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};

    // Create the store directory structure (and a real series_meta.dat)
    // first, then tear the store down.
    {
        var st = try Store.initWithConfig(allocator, .{ .data_dir = test_dir });
        defer st.deinit();
        try st.insertMany(.{ .device_id = 1, .metric = "cpu_temp" }, &.{.{ .ts = 1000, .value = 1 }});
    }

    var meta_path_buf: [160]u8 = undefined;
    const meta_path = std.fmt.bufPrint(&meta_path_buf, "{s}/timeseries/series_meta.dat", .{test_dir}) catch unreachable;

    // Remove the real metadata file and plant a well-formed record
    // elsewhere, then replace series_meta.dat with a symlink to the
    // planted file. If the read path followed the symlink, this planted
    // (attacker-controlled) record would be ingested as if it were
    // legitimate series metadata — an information-disclosure primitive.
    try std.Io.Dir.cwd().deleteFile(io, meta_path);

    var planted_path_buf: [160]u8 = undefined;
    const planted_path = std.fmt.bufPrint(&planted_path_buf, "{s}/planted.dat", .{test_dir}) catch unreachable;
    {
        const planted_metric = "pwned";
        const planted_file = try std.Io.Dir.cwd().createFile(io, planted_path, .{ .read = true, .truncate = true });
        defer planted_file.close(io);

        var buf: [20]u8 = undefined;
        std.mem.writeInt(u64, buf[0..8], 0xdeadbeef, .little); // chunk_id
        std.mem.writeInt(i64, buf[8..16], 1234, .little); // device_id
        std.mem.writeInt(u32, buf[16..20], @intCast(planted_metric.len), .little); // metric_len
        try planted_file.writePositionalAll(io, &buf, 0);
        try planted_file.writePositionalAll(io, planted_metric, 20);
    }

    try std.Io.Dir.symLinkAbsolute(io, planted_path, meta_path, .{});

    // Re-open the store and attempt to hydrate series-key metadata. The
    // symlink must not be followed: that is an error, and the planted
    // record is not ingested.
    var st2 = try Store.initWithConfig(allocator, .{ .data_dir = test_dir });
    defer st2.deinit();

    try std.testing.expectError(error.SymLinkLoop, st2.loadFromDisk());
    try std.testing.expectEqual(@as(usize, 0), st2.chunk_id_to_hash.count());
}

test "store: saveSeriesKeyMeta does not follow a symlinked series_meta.dat write path (NEW-3)" {
    // POSIX-only: relies on O_NOFOLLOW / O_EXCL semantics for symlinks.
    if (@import("builtin").os.tag == .windows) return;

    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_store_symlink_write_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};

    var victim_path_buf: [160]u8 = undefined;
    const victim_path = std.fmt.bufPrint(&victim_path_buf, "/tmp/ts_store_symlink_write_victim_{d}.dat", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteFile(io, victim_path) catch {};

    // Plant a victim file *outside* the data dir with a known marker.
    {
        const victim = try std.Io.Dir.cwd().createFile(io, victim_path, .{ .read = true, .truncate = true });
        defer victim.close(io);
        try victim.writePositionalAll(io, "MARKER", 0);
    }

    // Create the store directory structure (real chunks.dat/chunk_meta.dat)
    // without ever writing series_meta.dat, then tear the store down.
    {
        var st = try Store.initWithConfig(allocator, .{ .data_dir = test_dir });
        defer st.deinit();
    }

    // Pre-plant a symlink at the would-be series_meta.dat path, pointing at
    // the victim file — simulating an attacker who controls the
    // low-entropy, /tmp-based data_dir before any series is ever inserted.
    var meta_path_buf: [160]u8 = undefined;
    const meta_path = std.fmt.bufPrint(&meta_path_buf, "{s}/timeseries/series_meta.dat", .{test_dir}) catch unreachable;
    try std.Io.Dir.symLinkAbsolute(io, victim_path, meta_path, .{});

    // Re-open the store and insert a new series. This is the first insert
    // for this series_id in-process, so it triggers saveSeriesKeyMeta,
    // which must fail closed against the planted symlink rather than
    // writing serialized metadata through to the victim file.
    var st2 = try Store.initWithConfig(allocator, .{ .data_dir = test_dir });
    defer st2.deinit();

    const key = SeriesKey{ .device_id = 1, .metric = "cpu_temp" };
    const result = st2.insertMany(key, &.{.{ .ts = 1000, .value = 1 }});
    try std.testing.expect(std.meta.isError(result));

    // SEC-3's rollback must have fired: the chunk_id_to_hash registration
    // must not remain committed after the failed write, so a retry would
    // re-run the guard rather than silently skipping persistence forever.
    try std.testing.expectEqual(@as(usize, 0), st2.chunk_id_to_hash.count());

    // The victim file's content must be completely unchanged.
    const victim = try std.Io.Dir.cwd().openFile(io, victim_path, .{});
    defer victim.close(io);
    var read_buf: [64]u8 = undefined;
    const n = try victim.readPositionalAll(io, &read_buf, 0);
    try std.testing.expectEqualStrings("MARKER", read_buf[0..n]);
}

test "store: insertMany rejects metric names over MAX_METRIC_LEN at the write boundary (SEC-3)" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_store_long_metric_write_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};

    var st = try Store.initWithConfig(allocator, .{ .data_dir = test_dir });
    defer st.deinit();

    const long_metric = try allocator.alloc(u8, MAX_METRIC_LEN + 1);
    defer allocator.free(long_metric);
    @memset(long_metric, 'a');

    const key = SeriesKey{ .device_id = 1, .metric = long_metric };
    const result = st.insertMany(key, &.{.{ .ts = 1000, .value = 1 }});
    try std.testing.expectError(error.MetricNameTooLong, result);

    // Nothing should have been persisted: series_meta.dat must not exist
    // (saveSeriesKeyMeta must reject before creating/appending to it).
    const cs = st.chunk_store.?;
    const meta_path = try std.fmt.allocPrint(allocator, "{s}/series_meta.dat", .{cs.data_dir});
    defer allocator.free(meta_path);

    const open_result = std.Io.Dir.cwd().openFile(io, meta_path, .{});
    try std.testing.expectError(error.FileNotFound, open_result);
}

test "store: insertMany rolls back chunk_id_to_hash registration when saveSeriesKeyMeta fails, so a retry re-triggers the guard (SEC-3 retry)" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_store_long_metric_retry_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};

    var st = try Store.initWithConfig(allocator, .{ .data_dir = test_dir });
    defer st.deinit();

    const long_metric = try allocator.alloc(u8, MAX_METRIC_LEN + 1);
    defer allocator.free(long_metric);
    @memset(long_metric, 'a');

    const key = SeriesKey{ .device_id = 1, .metric = long_metric };

    // First call: saveSeriesKeyMeta fails with error.MetricNameTooLong. If
    // the chunk_id_to_hash registration were not rolled back, the entry
    // would remain committed and a retry would see found_existing == true,
    // skip the guard, and silently persist chunk data with no
    // series_meta.dat record (orphaned/unrecoverable series data).
    const result1 = st.insertMany(key, &.{.{ .ts = 1000, .value = 1 }});
    try std.testing.expectError(error.MetricNameTooLong, result1);

    // Second call with the SAME key must ALSO fail with the same error —
    // proving the guard is still active (the rollback worked).
    const result2 = st.insertMany(key, &.{.{ .ts = 2000, .value = 2 }});
    try std.testing.expectError(error.MetricNameTooLong, result2);

    // No series_meta.dat should have been created across either attempt.
    const cs = st.chunk_store.?;
    const meta_path = try std.fmt.allocPrint(allocator, "{s}/series_meta.dat", .{cs.data_dir});
    defer allocator.free(meta_path);
    const open_result = std.Io.Dir.cwd().openFile(io, meta_path, .{});
    try std.testing.expectError(error.FileNotFound, open_result);

    // The in-memory registration must not be left dangling either.
    const hk = st.hashKey(key);
    const chunk_id = chunkSeriesId(hk);
    try std.testing.expect(st.chunk_id_to_hash.get(chunk_id) == null);
}

test "store: loadFromDisk rejects oversized metric_len in series_meta.dat" {
    const allocator = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_store_bad_metric_len_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    var st = try Store.initWithConfig(allocator, .{ .data_dir = test_dir });
    defer st.deinit();

    const cs = st.chunk_store.?;
    const io = std.Io.Threaded.global_single_threaded.io();

    const meta_path = try std.fmt.allocPrint(allocator, "{s}/series_meta.dat", .{cs.data_dir});
    defer allocator.free(meta_path);

    const file = try std.Io.Dir.cwd().createFile(io, meta_path, .{ .read = true, .truncate = true });
    defer file.close(io);

    // Single record: chunk_id (8) | device_id (8) | metric_len (4) = 0xFFFFFFFF, no metric bytes.
    var buf: [20]u8 = undefined;
    std.mem.writeInt(u64, buf[0..8], 1, .little);
    std.mem.writeInt(i64, buf[8..16], 1, .little);
    std.mem.writeInt(u32, buf[16..20], 0xFFFFFFFF, .little);
    try file.writePositionalAll(io, &buf, 0);

    const result = st.loadFromDisk();
    try std.testing.expectError(error.CorruptMeta, result);
}

test "store: initWithConfig leak-free when ChunkStorage.init returns error.CorruptMeta" {
    const allocator = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_store_init_corrupt_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};

    // Phase 1: create a store, write one valid chunk, and let deinit flush
    // + close cleanly.
    {
        var st = try Store.initWithConfig(allocator, .{
            .data_dir = test_dir,
            .chunk_config = .{ .max_points_per_chunk = 1 },
        });
        defer st.deinit();
        try st.insertMany(.{ .device_id = 1, .metric = "cpu" }, &.{.{ .ts = 1000, .value = 1 }});
    }

    // Phase 2: append a corrupt trailing record directly to chunk_meta.dat
    // so the next ChunkStorage.init (invoked transitively by
    // Store.initWithConfig) fails with error.CorruptMeta.
    {
        var meta_path_buf: [160]u8 = undefined;
        const meta_path = std.fmt.bufPrint(&meta_path_buf, "{s}/timeseries/chunk_meta.dat", .{test_dir}) catch unreachable;
        const file = try std.Io.Dir.cwd().openFile(io, meta_path, .{ .mode = .read_write });
        defer file.close(io);
        const end_pos = file.length(io) catch 0;

        // ChunkMeta is fixed-size when serialized: 8+8+8+4+4+4+4+8 = 48 bytes
        // (see chunk_storage.zig's chunk_meta_size).
        var buf: [48]u8 = undefined;
        var off: usize = 0;
        std.mem.writeInt(u64, buf[off..][0..8], 2, .little); // series_id
        off += 8;
        std.mem.writeInt(i64, buf[off..][0..8], 0, .little); // start_ts
        off += 8;
        std.mem.writeInt(i64, buf[off..][0..8], 0, .little); // end_ts
        off += 8;
        std.mem.writeInt(u32, buf[off..][0..4], 1, .little); // num_points
        off += 4;
        std.mem.writeInt(u32, buf[off..][0..4], 0, .little); // compressed_size
        off += 4;
        std.mem.writeInt(u32, buf[off..][0..4], 0, .little); // uncompressed_size
        off += 4;
        std.mem.writeInt(u32, buf[off..][0..4], 99, .little); // invalid compression tag
        off += 4;
        std.mem.writeInt(u64, buf[off..][0..8], 0, .little); // page_offset
        try file.writePositionalAll(io, &buf, end_pos);
    }

    // Phase 3: re-init should surface error.CorruptMeta with zero leaks —
    // both the heap-allocated ChunkStorage (`cs`) and its internal
    // chunks/index/data_dir must be freed on this error path.
    const result = Store.initWithConfig(allocator, .{
        .data_dir = test_dir,
        .chunk_config = .{ .max_points_per_chunk = 1 },
    });
    try std.testing.expectError(error.CorruptMeta, result);
}

test "store: getOrCreateSeries frees the Series on metric-dupe OOM (no leak)" {
    // Regression test: getOrCreateSeries allocates a new Series via
    // allocator.create, then dupes key.metric onto it. If the dupe fails,
    // the just-created Series must not leak. fail_index=1 targets exactly
    // the second allocation (the metric dupe) -- allocation 0 is the
    // `allocator.create(Series)` call itself, which must succeed so the
    // dupe failure path is actually exercised.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const ally = failing.allocator();

    var st = Store.init(ally);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 1, .metric = "cpu" };
    const result = st.insertMany(key, &.{.{ .ts = 1000, .value = 1 }});
    try std.testing.expectError(error.OutOfMemory, result);

    try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes - failing.freed_bytes);
}

test "store: getOrCreateSeries frees the Series when by_key.put OOMs (no leak)" {
    // Regression test: if the hashmap put() itself fails (its first
    // internal allocation), the Series created just before it must still
    // not leak. fail_index=2 lands on the map's first bucket-array
    // allocation: 0 = create(Series), 1 = metric dupe, 2 = by_key.put.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
    const ally = failing.allocator();

    var st = Store.init(ally);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 1, .metric = "cpu" };
    const result = st.insertMany(key, &.{.{ .ts = 1000, .value = 1 }});
    try std.testing.expectError(error.OutOfMemory, result);

    try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes - failing.freed_bytes);
}

test "fips-exempt annotation present on series-key Wyhash site" {
    const src = @embedFile("store.zig");
    try std.testing.expect(std.mem.indexOf(u8, src, "fips-exempt: non-security — series-key hashmap") != null);
}
