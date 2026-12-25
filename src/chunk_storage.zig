// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Chunk storage with Gorilla compression for time-series data.
//! Ported from Geode's chunk_storage.zig with Zig 0.16.0 API fixes.

const std = @import("std");
const store = @import("store.zig");

/// Helper to obtain a global single-threaded I/O context for file operations.
inline fn gio() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Restrictive file permissions for persisted data (POSIX 0o600; default elsewhere).
pub fn securePermissions() std.Io.File.Permissions {
    return if (@import("builtin").os.tag == .windows) .default_file else @enumFromInt(0o600);
}

/// Open an existing persistence file for read-write without following a
/// symlink planted at `name`, creating it exclusively if it does not
/// already exist. `name` is opened RELATIVE to `dir` (a bare filename, no
/// directory separators expected) so that no directory-component symlink
/// can be smuggled in — see `openDataDirNoFollow` for why `dir` itself is
/// guaranteed symlink-free (NEW-4).
///
/// NEW-3: `std.Io.Dir.CreateFileOptions` has no `follow_symlinks` field, and
/// its `.resolve_beneath` option is a silent no-op on Linux (RESOLVE_BENEATH
/// only exists in Darwin/FreeBSD's `posix.O`; Linux's has no such field). A
/// bare `createFile` therefore happily follows a pre-planted symlink at
/// `name` and writes serialized data straight through to whatever file the
/// symlink targets.
///
/// Strategy: try to `openFile` the existing name with `.follow_symlinks =
/// false` first.
///   * If it succeeds, the path was a real (non-symlink) file — use that
///     handle. `openFile` never truncates, so append/no-truncate semantics
///     are preserved exactly as before.
///   * If it fails with `error.FileNotFound`, the name doesn't exist yet —
///     create it with `.exclusive = true` (`O_CREAT | O_EXCL`), which fails
///     loudly (`error.PathAlreadyExists`) if the name already exists as
///     anything, including a symlink, instead of following it.
///   * If the exclusive create loses a concurrent-create race (another process
///     created the file between our `openFile` and `createFile`), it returns
///     `error.PathAlreadyExists`; we retry the no-follow `openFile`, which
///     succeeds on a real file created by the winner, or fails closed
///     (`error.SymLinkLoop`) if the winner planted a symlink.
///   * Any other error (e.g. `error.SymLinkLoop` when the name *is* a
///     symlink) is propagated so the caller fails closed rather than
///     silently writing through an attacker-controlled redirect.
pub fn openOrCreateNoFollow(io: std.Io, dir: std.Io.Dir, name: []const u8) std.Io.File.OpenError!std.Io.File {
    const existing = dir.openFile(io, name, .{
        .mode = .read_write,
        .follow_symlinks = false,
    });
    if (existing) |file| {
        return file;
    } else |err| {
        if (err != error.FileNotFound) return err;
    }

    return dir.createFile(io, name, .{
        .read = true,
        .exclusive = true,
        .permissions = securePermissions(),
    }) catch |err| switch (err) {
        // Lost a concurrent-create race between the openFile above and this
        // createFile. Reopen no-follow: succeeds on the real file the winner
        // created, or fails closed (SymLinkLoop) if the winner planted a symlink.
        error.PathAlreadyExists => dir.openFile(io, name, .{
            .mode = .read_write,
            .follow_symlinks = false,
        }),
        else => err,
    };
}

/// Resolve `data_dir` to an open, symlink-safe `Dir` handle by walking each
/// path component and opening it with `.follow_symlinks = false`, creating
/// any missing intermediate directories along the way.
///
/// NEW-4: `openOrCreateNoFollow`'s `follow_symlinks = false` (and plain
/// `O_NOFOLLOW` generally) only ever guards the FINAL component of a path
/// passed to `openat`. Every prior slash-separated directory component in a
/// concatenated path string like `"{data_dir}/chunks.dat"` is still
/// transparently dereferenced by the kernel during path resolution. That
/// means:
///   * a symlink planted AT `data_dir` itself (its own leaf component), or
///   * a symlink planted at any ANCESTOR directory of `data_dir`,
/// silently redirects every persistence file into an attacker-chosen
/// directory, even though the leaf filename (`chunks.dat`, etc.) is opened
/// with `follow_symlinks = false`.
///
/// There is no portable `openat2(RESOLVE_NO_SYMLINKS)` exposed by `std.Io`,
/// and `OpenFileOptions.resolve_beneath` is a documented no-op on Linux, so
/// the only way to close this gap is to resolve the directory ourselves,
/// one component at a time: each component is opened with
/// `.follow_symlinks = false` relative to the previous component's
/// already-open (and therefore already-verified-non-symlink) handle. Any
/// component that turns out to be a symlink makes that `openDir` call fail
/// (typically `error.SymLinkLoop`), which is propagated so the caller fails
/// closed instead of following it — this closes both the leaf case and the
/// ancestor case, since every component on the path is individually
/// verified.
///
/// Absolute paths are resolved from the filesystem root; relative paths
/// from the process's current working directory. Callers are expected to
/// have already rejected `..` components (see `ChunkStorage.init`).
fn openDataDirNoFollow(io: std.Io, data_dir: []const u8) !std.Io.Dir {
    const no_follow: std.Io.Dir.OpenOptions = .{ .follow_symlinks = false };
    const is_absolute = std.fs.path.isAbsolute(data_dir);

    var current: std.Io.Dir = if (is_absolute)
        try std.Io.Dir.cwd().openDir(io, "/", no_follow)
    else
        std.Io.Dir.cwd();
    var owns_current = is_absolute;
    errdefer if (owns_current) current.close(io);

    var it = std.mem.tokenizeScalar(u8, data_dir, '/');
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, ".")) continue;

        const next_dir = current.openDir(io, component, no_follow) catch |err| blk: {
            if (err != error.FileNotFound) return err;
            // Component doesn't exist yet: create it, then open it the same
            // NOFOLLOW way (guards a TOCTOU race where something other than
            // a plain directory appears between the two calls).
            current.createDir(io, component, .default_dir) catch |create_err| switch (create_err) {
                // Benign concurrent-create race (e.g. two processes/threads
                // standing up the same data_dir tree at once): someone else
                // won the create, fall through to the no-follow reopen
                // below. That reopen still fails closed (SymLinkLoop) if
                // what appeared is a planted symlink rather than a real dir.
                error.PathAlreadyExists => {},
                else => return create_err,
            };
            break :blk try current.openDir(io, component, no_follow);
        };

        if (owns_current) current.close(io);
        current = next_dir;
        owns_current = true;
    }

    // Degenerate case (empty/"."-only data_dir): fall back to opening "."
    // explicitly so the returned handle is always a real, closeable fd —
    // never the bare `cwd()` sentinel (AT_FDCWD on POSIX), which must not
    // be passed to `Dir.close`.
    if (!owns_current) {
        current = try std.Io.Dir.cwd().openDir(io, ".", no_follow);
        owns_current = true;
    }

    return current;
}

/// Make the names of files created or renamed in `dir` durable.
pub fn syncDir(io: std.Io, dir: std.Io.Dir) !void {
    if (@import("builtin").os.tag == .windows) return;
    // The handle in `dir` may be one that cannot be synced (O_PATH).
    const opened = try dir.openDir(io, ".", .{ .iterate = true });
    defer opened.close(io);
    const file: std.Io.File = .{ .handle = opened.handle, .flags = .{ .nonblocking = false } };
    try file.sync(io);
}

/// Gorilla-inspired compression for time-series data.
pub const ChunkConfig = struct {
    max_points_per_chunk: usize = 4096,
    compression_algorithm: CompressionAlgorithm = .gorilla,
    retention_days: u32 = 30,
};

pub const CompressionAlgorithm = enum {
    none,
    gorilla,
    delta_of_delta,
    zstd,
    /// Tag of every chunk written since SONNY-8466, whatever
    /// `ChunkConfig.compression_algorithm` says (`PayloadFormat.wide`).
    /// The tags above all mean `PayloadFormat.legacy`. Earlier versions
    /// refuse this tag with `error.CorruptMeta`.
    gorilla_wide,
};

/// Bitstream layout of a chunk, selected by `ChunkMeta.compression`.
pub const PayloadFormat = enum {
    /// Read only. Its writer kept 32 bits of the delta-of-delta, so a
    /// chunk can hold wrong timestamps. It wrote +64, +256 and +2048 with
    /// the code of the negative value, which the decoder undoes.
    legacy,
    /// Represents every i64 timestamp and value.
    wide,
};

/// `prev_leading` before the first envelope of a `.wide` chunk. No XOR
/// has 64 leading zeros, so the first change always writes an envelope.
const NO_ENVELOPE: u8 = 64;

/// Upper bounds for values read from on-disk metadata (corruption/DoS guard).
const MAX_CHUNK_POINTS: u32 = 1 << 26; // 67M points/chunk ceiling
const MAX_CHUNK_BYTES: u32 = 1 << 30; // 1 GiB compressed/uncompressed ceiling

/// Compressed chunk metadata.
pub const ChunkMeta = struct {
    series_id: u64,
    /// The lowest and the highest timestamp. In a chunk of the legacy
    /// format these are those of the first and the last point.
    start_ts: i64,
    end_ts: i64,
    num_points: u32,
    compressed_size: u32,
    uncompressed_size: u32,
    compression: CompressionAlgorithm,
    page_offset: u64,
};

/// Gorilla compression context. Writes `PayloadFormat.wide`.
pub const GorillaEncoder = struct {
    bits: std.DynamicBitSet,
    bit_pos: usize,
    point_count: usize,
    prev_ts: i64,
    prev_delta: i64,
    prev_value: i64,
    prev_xor: u64,
    prev_leading: u8,
    prev_trailing: u8,

    pub fn init(allocator: std.mem.Allocator) !GorillaEncoder {
        return .{
            .bits = try std.DynamicBitSet.initEmpty(allocator, 65536),
            .bit_pos = 0,
            .point_count = 0,
            .prev_ts = 0,
            .prev_delta = 0,
            .prev_value = 0,
            .prev_xor = 0,
            .prev_leading = NO_ENVELOPE,
            .prev_trailing = 0,
        };
    }

    pub fn deinit(self: *GorillaEncoder) void {
        self.bits.deinit();
    }

    /// Encode a time-series point using Gorilla compression.
    pub fn encodePoint(self: *GorillaEncoder, point: store.Point) !void {
        if (self.point_count == 0) {
            try self.writeRaw(64, @bitCast(point.ts));
            try self.writeRaw(64, @bitCast(point.value));
            self.prev_ts = point.ts;
            self.prev_value = point.value;
            self.point_count = 1;
            return;
        }

        self.point_count += 1;

        // Encode timestamp using delta-of-delta. The arithmetic wraps on
        // purpose, here and in the decoder: any two i64 timestamps then
        // round-trip, however far apart.
        const delta = point.ts -% self.prev_ts;
        const delta_of_delta = delta -% self.prev_delta;

        if (delta_of_delta == 0) {
            try self.writeBit(0);
        } else if (delta_of_delta >= -64 and delta_of_delta <= 63) {
            try self.writeBits(2, 0b10);
            const v: u64 = @as(u64, @bitCast(@as(i64, delta_of_delta))) & 0x7F;
            try self.writeBits(7, v);
        } else if (delta_of_delta >= -256 and delta_of_delta <= 255) {
            try self.writeBits(3, 0b110);
            const v: u64 = @as(u64, @bitCast(@as(i64, delta_of_delta))) & 0x1FF;
            try self.writeBits(9, v);
        } else if (delta_of_delta >= -2048 and delta_of_delta <= 2047) {
            try self.writeBits(4, 0b1110);
            const v: u64 = @as(u64, @bitCast(@as(i64, delta_of_delta))) & 0xFFF;
            try self.writeBits(12, v);
        } else if (delta_of_delta >= std.math.minInt(i32) and delta_of_delta <= std.math.maxInt(i32)) {
            try self.writeBits(5, 0b11110);
            const v: u64 = @as(u64, @bitCast(@as(i64, delta_of_delta))) & 0xFFFFFFFF;
            try self.writeBits(32, v);
        } else {
            try self.writeBits(5, 0b11111);
            try self.writeBits(64, @bitCast(delta_of_delta));
        }

        self.prev_delta = delta;
        self.prev_ts = point.ts;

        // Encode value using XOR compression.
        const xor: u64 = @bitCast(point.value ^ self.prev_value);

        if (xor == 0) {
            try self.writeBit(0);
        } else {
            try self.writeBit(1);

            const leading = @clz(xor);
            const trailing = @ctz(xor);

            if (leading >= self.prev_leading and trailing >= self.prev_trailing) {
                try self.writeBit(0);
                const significant_bits = 64 - self.prev_leading - self.prev_trailing;
                const shifted = xor >> @intCast(self.prev_trailing);
                try self.writeBits(@intCast(significant_bits), shifted);
            } else {
                try self.writeBit(1);
                try self.writeBits(6, leading);
                const significant_bits = 64 - @as(u8, leading) - trailing;
                try self.writeBits(6, significant_bits - 1);
                const shifted = xor >> @intCast(trailing);
                try self.writeBits(@intCast(significant_bits), shifted);

                self.prev_leading = leading;
                self.prev_trailing = trailing;
            }
        }

        self.prev_value = point.value;
        self.prev_xor = xor;
    }

    fn writeBit(self: *GorillaEncoder, bit: u1) !void {
        if (self.bit_pos >= self.bits.capacity()) {
            try self.bits.resize(self.bits.capacity() * 2, false);
        }
        self.bits.setValue(self.bit_pos, bit == 1);
        self.bit_pos += 1;
    }

    /// Write up to 64 bits at once using direct mask manipulation.
    /// Bits are written MSB-first: the highest bit of `value` (bit num_bits-1)
    /// is placed at the current bit_pos, and the lowest bit (bit 0) at
    /// bit_pos + num_bits - 1.
    ///
    /// Performance: Single capacity check for all bits instead of per-bit,
    /// and direct mask pointer writes without per-bit bounds checking or
    /// function call overhead.
    fn writeBits(self: *GorillaEncoder, num_bits: u8, value: u64) !void {
        if (num_bits == 0) return;

        // Ensure capacity for all bits in one check instead of per-bit.
        const required = self.bit_pos + num_bits;
        if (required > self.bits.capacity()) {
            var new_cap = self.bits.capacity();
            while (new_cap < required) new_cap *= 2;
            try self.bits.resize(new_cap, false);
        }

        const masks = self.bits.unmanaged.masks;
        const mask_bits: u8 = @bitSizeOf(std.DynamicBitSetUnmanaged.MaskInt);
        const ShiftInt = std.DynamicBitSetUnmanaged.ShiftInt;

        // Write bits directly into the mask words without per-bit capacity
        // checks. Each bit at position `p` maps to masks[p / mask_bits] at
        // bit (p % mask_bits). We write MSB-first: bit (num_bits-1) of
        // value goes to bit_pos, bit 0 goes to bit_pos + num_bits - 1.
        var bit_idx: u8 = num_bits;
        var pos = self.bit_pos;
        while (bit_idx > 0) {
            const word_idx = pos / mask_bits;
            const dst_bit: ShiftInt = @intCast(pos % mask_bits);
            const src_bit: u6 = @intCast(bit_idx - 1);
            const b: usize = @intCast((value >> src_bit) & 1);
            masks[word_idx] = (masks[word_idx] & ~(@as(usize, 1) << dst_bit)) | (b << dst_bit);
            bit_idx -= 1;
            pos += 1;
        }

        self.bit_pos = pos;
    }

    fn writeRaw(self: *GorillaEncoder, num_bits: u8, value: u64) !void {
        try self.writeBits(num_bits, value);
    }

    /// Extract compressed data as a byte array.
    ///
    /// Performance: Reads full words from the internal mask array and
    /// extracts bytes with bit-reversal, avoiding per-bit isSet() calls
    /// and their associated bounds checks.
    pub fn getCompressedData(self: *GorillaEncoder, allocator: std.mem.Allocator) ![]u8 {
        const byte_count = (self.bit_pos + 7) / 8;
        const result = try allocator.alloc(u8, byte_count);

        const masks = self.bits.unmanaged.masks;
        const mask_bits = @bitSizeOf(std.DynamicBitSetUnmanaged.MaskInt);
        const bytes_per_word = mask_bits / 8;

        // Process full words: extract bytes directly from each mask word.
        // Within each word, bits are stored LSB-first (bit 0 = least significant).
        // Output bytes need MSB-first ordering (bitset position i*8+0 -> byte bit 7).
        // So each byte is @bitReverse of the corresponding 8 bits in the word.
        const full_words = byte_count / bytes_per_word;
        for (0..full_words) |word_idx| {
            const word = masks[word_idx];
            const base = word_idx * bytes_per_word;
            inline for (0..bytes_per_word) |b| {
                const raw: u8 = @truncate(word >> (b * 8));
                result[base + b] = @bitReverse(raw);
            }
        }

        // Process remaining bytes that don't fill a complete word.
        const remaining_start = full_words * bytes_per_word;
        if (remaining_start < byte_count) {
            const word = masks[full_words];
            for (remaining_start..byte_count) |i| {
                const byte_in_word = i - remaining_start;
                var raw: u8 = @truncate(word >> @intCast(byte_in_word * 8));
                // Mask off bits beyond bit_pos for the final byte.
                if (i == byte_count - 1 and self.bit_pos % 8 != 0) {
                    const valid_bits: u3 = @intCast(self.bit_pos % 8);
                    // Only the first `valid_bits` bits of this byte are valid.
                    // In the raw byte (LSB-first from the word), those are
                    // the lowest `valid_bits` bits.
                    const keep_mask: u8 = (@as(u8, 1) << valid_bits) - 1;
                    raw &= keep_mask;
                }
                result[i] = @bitReverse(raw);
            }
        }

        return result;
    }
};

/// Restore the timestamps of a `.legacy` chunk whose decoded `points`
/// contradict its metadata. Returns false, with `points` unchanged, unless
/// exactly one solution exists.
///
/// Only the 32-bit codes are inexact: each lost a multiple of 2^32. So in
/// the run of points from one such code to the next, every delta is short
/// by the same unknown multiple. `Store.insertMany` writes sorted chunks,
/// hence every delta is at least 0, which gives each run a lower bound,
/// and the last timestamp is `end_ts`, which fixes the sum over all runs.
/// The solution is unique if the lower bounds already add up to that sum
/// (all deltas below 2^32), or if there is only one run. Everything else,
/// such as jittered timestamps more than 2^32 apart, stays unrepaired.
pub fn repairLegacyTimestamps(
    allocator: std.mem.Allocator,
    payload: []const u8,
    points: []store.Point,
    start_ts: i64,
    end_ts: i64,
) !bool {
    const lost: i128 = 1 << 32;
    const Run = struct { start: usize, multiple: i128 };
    if (points.len == 0 or points[0].ts != start_ts) return false;

    var runs: std.ArrayListUnmanaged(Run) = .empty;
    defer runs.deinit(allocator);
    var decoder = GorillaDecoder.initFormat(payload, @intCast(points.len), .legacy);
    for (0..points.len) |i| {
        _ = try decoder.decodePoint();
        if (decoder.wide_code) {
            try runs.append(allocator, .{ .start = i, .multiple = 0 });
        } else if (runs.items.len == 0 and i > 0 and points[i].ts < points[i - 1].ts) {
            return false;
        }
    }
    if (runs.items.len == 0) return false;

    const missing = @as(i128, end_ts) - points[points.len - 1].ts;
    if (@mod(missing, lost) != 0) return false;
    var rest = @divExact(missing, lost);
    for (runs.items, 0..) |*run, r| {
        const end = if (r + 1 < runs.items.len) runs.items[r + 1].start else points.len;
        var min_delta: i128 = std.math.maxInt(i128);
        for (run.start..end) |i| min_delta = @min(min_delta, @as(i128, points[i].ts) - points[i - 1].ts);
        run.multiple = -@divFloor(min_delta, lost);
        rest -= run.multiple * @as(i128, end - run.start);
    }
    if (rest < 0) return false;
    if (rest > 0) {
        const len = points.len - runs.items[0].start;
        if (runs.items.len > 1 or @mod(rest, @as(i128, len)) != 0) return false;
        runs.items[0].multiple += @divExact(rest, @as(i128, len));
    }

    // Sorted from start_ts to end_ts now, so every sum fits an i64.
    var shift: i128 = 0;
    var r: usize = 0;
    for (points[runs.items[0].start..], runs.items[0].start..) |*p, i| {
        if (r + 1 < runs.items.len and runs.items[r + 1].start == i) r += 1;
        shift += runs.items[r].multiple * lost;
        p.ts = @intCast(p.ts + shift);
    }
    return true;
}

/// Gorilla decompression context -- reverses GorillaEncoder.
pub const GorillaDecoder = struct {
    data: []const u8,
    bit_pos: usize,
    total_bits: usize,
    prev_ts: i64,
    prev_delta: i64,
    prev_value: i64,
    prev_leading: u8,
    prev_trailing: u8,
    point_count: usize,
    num_points: u32,
    format: PayloadFormat,
    /// The last point's timestamp came from a 32-bit code.
    wide_code: bool = false,
    /// That of any point so far did.
    any_wide_code: bool = false,

    /// Decoder for what `GorillaEncoder` writes (`PayloadFormat.wide`).
    pub fn init(data: []const u8, num_points: u32) GorillaDecoder {
        return initFormat(data, num_points, .wide);
    }

    pub fn initFormat(data: []const u8, num_points: u32, format: PayloadFormat) GorillaDecoder {
        return .{
            .data = data,
            .bit_pos = 0,
            .total_bits = data.len * 8,
            .prev_ts = 0,
            .prev_delta = 0,
            .prev_value = 0,
            .prev_leading = if (format == .legacy) 0 else NO_ENVELOPE,
            .prev_trailing = 0,
            .point_count = 0,
            .num_points = num_points,
            .format = format,
        };
    }

    fn readBit(self: *GorillaDecoder) !u1 {
        if (self.bit_pos >= self.total_bits) return error.EndOfStream;
        const byte_idx = self.bit_pos / 8;
        const bit_idx: u3 = @intCast(7 - (self.bit_pos % 8));
        const bit: u1 = @intCast((self.data[byte_idx] >> bit_idx) & 1);
        self.bit_pos += 1;
        return bit;
    }

    fn readBits(self: *GorillaDecoder, num_bits: u8) !u64 {
        var value: u64 = 0;
        for (0..num_bits) |_| {
            value = (value << 1) | @as(u64, try self.readBit());
        }
        return value;
    }

    /// Sign-extend a value from `bits`-wide to i64.
    fn signExtend(value: u64, bits: u8) i64 {
        if (bits == 0 or bits >= 64) return @bitCast(value);
        const sign_bit: u64 = @as(u64, 1) << @intCast(bits - 1);
        if (value & sign_bit != 0) {
            // Negative: fill upper bits with 1s.
            const mask = @as(u64, std.math.maxInt(u64)) << @intCast(bits);
            return @bitCast(value | mask);
        }
        return @bitCast(value);
    }

    /// Value of a 7-, 9- or 12-bit code. The legacy writer used each
    /// lowest pattern (-64, -256, -2048) for the positive bound only; the
    /// negative one always went to the next larger code.
    fn shortCode(self: *const GorillaDecoder, raw: u64, bits: u8) i64 {
        const value = signExtend(raw, bits);
        const lowest = @as(i64, -1) << @intCast(bits - 1);
        return if (self.format == .legacy and value == lowest) -lowest else value;
    }

    /// Decode the next point from the compressed bitstream.
    pub fn decodePoint(self: *GorillaDecoder) !store.Point {
        if (self.point_count >= self.num_points) return error.EndOfStream;

        if (self.point_count == 0) {
            // First point: raw 64-bit timestamp + raw 64-bit value.
            const ts_raw = try self.readBits(64);
            const val_raw = try self.readBits(64);
            self.prev_ts = @bitCast(ts_raw);
            self.prev_value = @bitCast(val_raw);
            self.point_count = 1;
            return .{ .ts = self.prev_ts, .value = self.prev_value };
        }

        self.point_count += 1;

        // Decode timestamp delta-of-delta.
        var delta_of_delta: i64 = 0;
        self.wide_code = false;
        const first_bit = try self.readBit();
        if (first_bit == 0) {
            delta_of_delta = 0;
        } else {
            const second_bit = try self.readBit();
            if (second_bit == 0) {
                // Prefix 10: 7-bit value.
                const raw = try self.readBits(7);
                delta_of_delta = self.shortCode(raw, 7);
            } else {
                const third_bit = try self.readBit();
                if (third_bit == 0) {
                    // Prefix 110: 9-bit value.
                    const raw = try self.readBits(9);
                    delta_of_delta = self.shortCode(raw, 9);
                } else {
                    const fourth_bit = try self.readBit();
                    if (fourth_bit == 0) {
                        // Prefix 1110: 12-bit value.
                        const raw = try self.readBits(12);
                        delta_of_delta = self.shortCode(raw, 12);
                    } else if (self.format == .wide and try self.readBit() == 1) {
                        // Prefix 11111: 64-bit value.
                        delta_of_delta = @bitCast(try self.readBits(64));
                    } else {
                        // Prefix 11110 (legacy: 1111): 32-bit value.
                        const raw = try self.readBits(32);
                        delta_of_delta = signExtend(raw, 32);
                        self.wide_code = true;
                        self.any_wide_code = true;
                    }
                }
            }
        }

        const delta = self.prev_delta +% delta_of_delta;
        const ts = self.prev_ts +% delta;
        self.prev_delta = delta;
        self.prev_ts = ts;

        // Decode value using XOR compression.
        const xor_control = try self.readBit();
        var value: i64 = undefined;
        if (xor_control == 0) {
            // XOR is 0: same value as previous.
            value = self.prev_value;
        } else {
            const xor_type = try self.readBit();
            var xor: u64 = undefined;
            if (xor_type == 0) {
                // Reuse previous leading/trailing: read significant bits.
                const significant_bits = 64 - @as(u8, self.prev_leading) - @as(u8, self.prev_trailing);
                // Reuse before any envelope was written.
                if (significant_bits == 0) return error.CorruptChunk;
                const shifted = try self.readBits(significant_bits);
                xor = shifted << @intCast(self.prev_trailing);
            } else {
                // New leading/trailing.
                const leading: u8 = @intCast(try self.readBits(if (self.format == .legacy) 5 else 6));
                var significant_bits: u8 = @intCast(try self.readBits(6));
                if (self.format == .wide) significant_bits += 1;
                if (significant_bits == 0 or @as(u16, leading) + @as(u16, significant_bits) > 64) return error.CorruptChunk;
                const trailing: u8 = 64 - leading - significant_bits;
                const shifted = try self.readBits(significant_bits);
                xor = shifted << @intCast(trailing);
                self.prev_leading = leading;
                self.prev_trailing = trailing;
            }
            value = self.prev_value ^ @as(i64, @bitCast(xor));
        }

        self.prev_value = value;
        return .{ .ts = ts, .value = value };
    }

    /// Decode all points from the compressed bitstream.
    pub fn decodeAll(self: *GorillaDecoder, allocator: std.mem.Allocator) ![]store.Point {
        var points: std.ArrayList(store.Point) = .empty;
        errdefer points.deinit(allocator);
        // The first point takes 128 bits, and every other one at least two.
        // Checked before the number is used as a size.
        const bits = self.total_bits;
        if (self.num_points > 0 and (bits < 128 or self.num_points - 1 > (bits - 128) / 2)) return error.CorruptChunk;
        try points.ensureTotalCapacity(allocator, self.num_points);

        while (self.point_count < self.num_points) {
            const point = try self.decodePoint();
            try points.append(allocator, point);
        }

        return try points.toOwnedSlice(allocator);
    }
};

/// Chunk storage manager with filesystem persistence.
pub const ChunkStorage = struct {
    allocator: std.mem.Allocator,
    config: ChunkConfig,
    chunks: std.ArrayList(ChunkMeta),
    index: Index,
    data_file: ?std.Io.File,
    data_offset: u64,
    /// Held open across the storage's lifetime so writeBatches doesn't
    /// have to open/write/close chunk_meta.dat on every writePoints call.
    meta_file: ?std.Io.File,
    /// End of the last whole record in chunk_meta.dat.
    meta_offset: u64,
    data_dir: []const u8,
    /// Symlink-safe handle on `data_dir` itself, resolved component-by-
    /// component by `openDataDirNoFollow` (NEW-4). All persistence files
    /// are opened RELATIVE to this handle by bare filename, so no
    /// directory-component symlink (in `data_dir`'s leaf or any ancestor)
    /// can redirect them elsewhere. Held open and closed in `deinit`.
    dir: std.Io.Dir,

    pub const InitError = error{InvalidPath};

    pub fn init(allocator: std.mem.Allocator, data_dir: []const u8, config: ChunkConfig) !ChunkStorage {
        // Reject path traversal attempts.
        if (std.mem.indexOf(u8, data_dir, "..") != null) return error.InvalidPath;

        const io = gio();

        var self: ChunkStorage = undefined;
        {
            // NEW-4: resolve data_dir into a symlink-safe Dir handle before
            // anything else. A single `createDirPath` + concatenated-path
            // open (the prior NEW-3 fix) only guards the leaf filename —
            // see `openDataDirNoFollow`'s doc comment for why a component-
            // wise walk is required to also close the directory-component
            // escape.
            var resolved_dir = try openDataDirNoFollow(io, data_dir);
            errdefer resolved_dir.close(io);

            // Own the data_dir string too: constructing `self` here (with
            // both file fields null) gives errdefer a single, always-safe
            // point to take ownership from — zero leak windows for the fds
            // below, and no double-close since deinit() is the only closer
            // on every error path from here on.
            const dir_str = try allocator.dupe(u8, data_dir);

            self = ChunkStorage{
                .allocator = allocator,
                .config = config,
                .chunks = .empty,
                .index = Index.init(allocator),
                .data_file = null,
                .data_offset = 0,
                .meta_file = null,
                .meta_offset = 0,
                .data_dir = dir_str,
                .dir = resolved_dir,
            };
        }
        errdefer self.deinit();

        self.data_file = try openOrCreateNoFollow(io, self.dir, "chunks.dat");

        // Determine current file length so new writes append after existing data.
        self.data_offset = try (self.data_file.?).length(io);

        self.meta_file = try openOrCreateNoFollow(io, self.dir, "chunk_meta.dat");

        // The names of the two files, before anything relies on them.
        try syncDir(io, self.dir);

        // Load persisted chunk metadata if available.
        try self.loadChunkMeta();

        return self;
    }

    pub fn deinit(self: *ChunkStorage) void {
        self.freeIndex(&self.index);
        self.chunks.deinit(self.allocator);
        if (self.data_file) |file| {
            file.close(gio());
        }
        if (self.meta_file) |file| {
            file.close(gio());
        }
        self.dir.close(gio());
        self.allocator.free(self.data_dir);
    }

    /// Points to write to one chunk.
    pub const Batch = struct { series_id: u64, points: []const store.Point };

    /// Write a batch of points to a chunk, in any order. Fails with
    /// `error.ChunkTooLarge` for a chunk that `init` would refuse to load.
    /// See `writeBatches`.
    pub fn writePoints(self: *ChunkStorage, series_id: u64, points: []const store.Point) !void {
        try self.writeBatches(&.{.{ .series_id = series_id, .points = points }});
    }

    /// Write a chunk for each batch. They are durable when this returns.
    /// After an error none of them is there, except that the files may name
    /// them if that could not be undone either.
    pub fn writeBatches(self: *ChunkStorage, batches: []const Batch) !void {
        const data_file = self.data_file orelse return error.StorageClosed;
        const meta_file = self.meta_file orelse return error.StorageClosed;

        var metas: std.ArrayList(ChunkMeta) = .empty;
        defer metas.deinit(self.allocator);
        try metas.ensureTotalCapacity(self.allocator, batches.len);
        try self.chunks.ensureUnusedCapacity(self.allocator, batches.len);

        for (batches) |batch| {
            if (batch.points.len == 0) continue;
            metas.appendAssumeCapacity(try self.writeChunk(data_file, batch));
        }
        if (metas.items.len == 0) return;

        const records = try self.allocator.alloc([chunk_meta_size]u8, metas.items.len);
        defer self.allocator.free(records);
        for (records, metas.items) |*record, meta| serializeChunkMeta(record, meta);

        const first = self.chunks.items.len;
        self.chunks.appendSliceAssumeCapacity(metas.items);
        errdefer self.dropChunksFrom(first);
        for (metas.items, first..) |meta, idx| try self.indexChunk(&self.index, meta.series_id, idx);

        // The data first: a record never names bytes that may be lost.
        try data_file.sync(gio());
        errdefer meta_file.setLength(gio(), self.meta_offset) catch {};
        const bytes = std.mem.sliceAsBytes(records);
        try meta_file.writePositionalAll(gio(), bytes, self.meta_offset);
        try meta_file.sync(gio());
        self.meta_offset += bytes.len;
    }

    /// Append the payload of one chunk to the data file. If the chunk does
    /// not come into being, the bytes stay there unused.
    fn writeChunk(self: *ChunkStorage, data_file: std.Io.File, batch: Batch) !ChunkMeta {
        const points = batch.points;
        if (points.len > MAX_CHUNK_POINTS) return error.ChunkTooLarge;

        var encoder = try GorillaEncoder.init(self.allocator);
        defer encoder.deinit();
        var start_ts = points[0].ts;
        var end_ts = points[0].ts;
        for (points) |point| {
            try encoder.encodePoint(point);
            start_ts = @min(start_ts, point.ts);
            end_ts = @max(end_ts, point.ts);
        }

        const compressed = try encoder.getCompressedData(self.allocator);
        defer self.allocator.free(compressed);
        if (compressed.len > MAX_CHUNK_BYTES) return error.ChunkTooLarge;

        const offset = self.data_offset;
        try data_file.writePositionalAll(gio(), compressed, offset);
        self.data_offset += compressed.len;
        return .{
            .series_id = batch.series_id,
            .start_ts = start_ts,
            .end_ts = end_ts,
            .num_points = @intCast(points.len),
            .compressed_size = @intCast(compressed.len),
            .uncompressed_size = @intCast(points.len * @sizeOf(store.Point)),
            .compression = .gorilla_wide,
            .page_offset = offset,
        };
    }

    const Index = std.AutoHashMap(u64, std.ArrayList(usize));

    fn indexChunk(self: *ChunkStorage, index: *Index, series_id: u64, idx: usize) !void {
        const gop = try index.getOrPut(series_id);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(self.allocator, idx);
    }

    fn freeIndex(self: *ChunkStorage, index: *Index) void {
        var it = index.valueIterator();
        while (it.next()) |list| list.deinit(self.allocator);
        index.deinit();
    }

    /// Forget the chunks from number `first` on.
    fn dropChunksFrom(self: *ChunkStorage, first: usize) void {
        self.chunks.shrinkRetainingCapacity(first);
        var it = self.index.valueIterator();
        while (it.next()) |list| {
            while (list.items.len > 0 and list.items[list.items.len - 1] >= first) _ = list.pop();
        }
    }

    /// Query chunks for a time range.
    ///
    /// Fails with `error.LegacyTimestampMismatch` when the first or last
    /// timestamp decoded from a chunk of the legacy format differs from
    /// the chunk metadata, or when they are out of order after a code that
    /// can lose bits: the version that wrote it lost timestamp bits,
    /// and `repairLegacyTimestamps` cannot restore them.
    /// Losses that leave the order and both ends right are not detected.
    /// Any chunk that cannot be read is an error as well.
    pub fn queryRange(
        self: *ChunkStorage,
        series_id: u64,
        start_ts: i64,
        end_ts: i64,
        allocator: std.mem.Allocator,
    ) ![]store.Point {
        const list = self.index.get(series_id) orelse return &.{};

        var results: std.ArrayList(store.Point) = .empty;
        errdefer results.deinit(allocator);

        for (list.items) |idx| {
            const chunk = self.chunks.items[idx];
            if (chunk.end_ts < start_ts or chunk.start_ts > end_ts) continue;

            const points = try self.readChunk(chunk, allocator);
            defer allocator.free(points);

            for (points) |point| {
                if (point.ts >= start_ts and point.ts <= end_ts) {
                    try results.append(allocator, point);
                }
            }
        }

        return try results.toOwnedSlice(allocator);
    }

    /// Read and decode one chunk.
    pub fn readChunk(self: *ChunkStorage, chunk: ChunkMeta, allocator: std.mem.Allocator) ![]store.Point {
        const file = self.data_file orelse return error.StorageClosed;
        if (chunk.page_offset > self.data_offset or chunk.compressed_size > self.data_offset - chunk.page_offset)
            return error.CorruptChunk;
        const compressed = try allocator.alloc(u8, chunk.compressed_size);
        defer allocator.free(compressed);
        if (try file.readPositionalAll(gio(), compressed, chunk.page_offset) != compressed.len) return error.CorruptChunk;

        const format: PayloadFormat = if (chunk.compression == .gorilla_wide) .wide else .legacy;
        var decoder = GorillaDecoder.initFormat(compressed, chunk.num_points, format);
        const points = try decoder.decodeAll(allocator);
        errdefer allocator.free(points);
        if (points.len == 0) return points;

        var lowest = points[0].ts;
        var highest = points[0].ts;
        var sorted = true;
        for (points[1..], points[0 .. points.len - 1]) |point, before| {
            lowest = @min(lowest, point.ts);
            highest = @max(highest, point.ts);
            if (point.ts < before.ts) sorted = false;
        }
        if (format == .wide) {
            if (lowest != chunk.start_ts or highest != chunk.end_ts) return error.CorruptChunk;
        } else if (points[0].ts != chunk.start_ts or points[points.len - 1].ts != chunk.end_ts or
            (!sorted and decoder.any_wide_code))
        {
            if (!try repairLegacyTimestamps(allocator, compressed, points, chunk.start_ts, chunk.end_ts))
                return error.LegacyTimestampMismatch;
        }
        return points;
    }

    /// Remove the chunks whose points are all older than `retention_days`,
    /// from the files too. The space in chunks.dat is not reclaimed.
    ///
    /// The legacy chunks of a series only go together: each of them can
    /// repeat points of the ones before, and `Store.loadFromDisk` needs
    /// those to tell.
    pub fn runRetention(self: *ChunkStorage, current_time: i64) !void {
        const retention_ms = @as(i64, self.config.retention_days) * 24 * 60 * 60 * 1000;
        const cutoff_time = current_time -| retention_ms;

        // Series with a legacy chunk that has not expired.
        var kept_legacy = std.AutoHashMap(u64, void).init(self.allocator);
        defer kept_legacy.deinit();
        for (self.chunks.items) |chunk| {
            if (chunk.compression != .gorilla_wide and chunk.end_ts >= cutoff_time) try kept_legacy.put(chunk.series_id, {});
        }

        var new_chunks: std.ArrayList(ChunkMeta) = .empty;
        defer new_chunks.deinit(self.allocator);
        var new_index = Index.init(self.allocator);
        defer self.freeIndex(&new_index);
        for (self.chunks.items) |chunk| {
            const kept = chunk.end_ts >= cutoff_time or
                (chunk.compression != .gorilla_wide and kept_legacy.contains(chunk.series_id));
            if (!kept) continue;
            try new_chunks.append(self.allocator, chunk);
            try self.indexChunk(&new_index, chunk.series_id, new_chunks.items.len - 1);
        }
        if (new_chunks.items.len == self.chunks.items.len) return;

        try self.replaceChunkMeta(new_chunks.items);
        std.mem.swap(std.ArrayList(ChunkMeta), &self.chunks, &new_chunks);
        std.mem.swap(Index, &self.index, &new_index);
        // Until this has worked the chunks can come back after a power loss.
        try syncDir(gio(), self.dir);
    }

    /// Put a chunk_meta.dat with exactly `chunks` in place of the old one.
    fn replaceChunkMeta(self: *ChunkStorage, chunks: []const ChunkMeta) !void {
        const io = gio();
        const name = "chunk_meta.dat.tmp";
        const records = try self.allocator.alloc([chunk_meta_size]u8, chunks.len);
        defer self.allocator.free(records);
        for (records, chunks) |*record, chunk| serializeChunkMeta(record, chunk);
        const bytes = std.mem.sliceAsBytes(records);

        self.dir.deleteFile(io, name) catch |err| if (err != error.FileNotFound) return err;
        const file = try self.dir.createFile(io, name, .{ .read = true, .exclusive = true, .permissions = securePermissions() });
        errdefer file.close(io);
        errdefer self.dir.deleteFile(io, name) catch {};
        try file.writePositionalAll(io, bytes, 0);
        try file.sync(io);
        try self.dir.rename(name, self.dir, "chunk_meta.dat", io);

        if (self.meta_file) |old| old.close(io);
        self.meta_file = file;
        self.meta_offset = bytes.len;
    }

    /// Get compression ratio statistics.
    pub fn getCompressionStats(self: *ChunkStorage) struct {
        total_compressed: u64,
        total_uncompressed: u64,
        ratio: f64,
        avg_chunk_size: f64,
        total_chunks: usize,
    } {
        var total_compressed: u64 = 0;
        var total_uncompressed: u64 = 0;

        for (self.chunks.items) |chunk| {
            total_compressed += chunk.compressed_size;
            total_uncompressed += chunk.uncompressed_size;
        }

        const ratio = if (total_uncompressed > 0)
            @as(f64, @floatFromInt(total_compressed)) / @as(f64, @floatFromInt(total_uncompressed))
        else
            0.0;

        const avg_size = if (self.chunks.items.len > 0)
            @as(f64, @floatFromInt(total_compressed)) / @as(f64, @floatFromInt(self.chunks.items.len))
        else
            0.0;

        return .{
            .total_compressed = total_compressed,
            .total_uncompressed = total_uncompressed,
            .ratio = ratio,
            .avg_chunk_size = avg_size,
            .total_chunks = self.chunks.items.len,
        };
    }

    // ====================================================================
    // Chunk metadata persistence
    // ====================================================================

    /// ChunkMeta is fixed-size when serialized: 8+8+8+4+4+4+4+8 = 48 bytes.
    const chunk_meta_size: usize = 48;

    /// Load all ChunkMeta records from chunk_meta.dat and rebuild the
    /// in-memory index, using the handle held open for this ChunkStorage.
    /// Leaves `meta_offset` behind the last whole record.
    fn loadChunkMeta(self: *ChunkStorage) !void {
        const file = self.meta_file orelse return;

        const length = try file.length(gio());
        var pos: u64 = 0;
        while (length - pos >= chunk_meta_size) {
            var buf: [chunk_meta_size]u8 = undefined;
            if (try file.readPositionalAll(gio(), &buf, pos) < chunk_meta_size) return error.CorruptMeta;
            pos += chunk_meta_size;
            // Room that a write got but did not fill before a power loss.
            if (std.mem.allEqual(u8, &buf, 0)) continue;

            const meta = try deserializeChunkMeta(&buf);
            const chunk_idx = self.chunks.items.len;
            try self.chunks.append(self.allocator, meta);
            try self.indexChunk(&self.index, meta.series_id, chunk_idx);
            self.meta_offset = pos;
        }
        // What is left belongs to a write that did not complete. Cut it off:
        // the next record may be the shorter one.
        if (length > self.meta_offset) try file.setLength(gio(), self.meta_offset);
    }

    fn serializeChunkMeta(buf: *[chunk_meta_size]u8, m: ChunkMeta) void {
        var off: usize = 0;
        std.mem.writeInt(u64, buf[off..][0..8], m.series_id, .little);
        off += 8;
        std.mem.writeInt(i64, buf[off..][0..8], m.start_ts, .little);
        off += 8;
        std.mem.writeInt(i64, buf[off..][0..8], m.end_ts, .little);
        off += 8;
        std.mem.writeInt(u32, buf[off..][0..4], m.num_points, .little);
        off += 4;
        std.mem.writeInt(u32, buf[off..][0..4], m.compressed_size, .little);
        off += 4;
        std.mem.writeInt(u32, buf[off..][0..4], m.uncompressed_size, .little);
        off += 4;
        std.mem.writeInt(u32, buf[off..][0..4], @intFromEnum(m.compression), .little);
        off += 4;
        std.mem.writeInt(u64, buf[off..][0..8], m.page_offset, .little);
    }

    fn deserializeChunkMeta(buf: *const [chunk_meta_size]u8) error{CorruptMeta}!ChunkMeta {
        var off: usize = 0;
        const series_id = std.mem.readInt(u64, buf[off..][0..8], .little);
        off += 8;
        const start_ts = std.mem.readInt(i64, buf[off..][0..8], .little);
        off += 8;
        const end_ts = std.mem.readInt(i64, buf[off..][0..8], .little);
        off += 8;
        const num_points = std.mem.readInt(u32, buf[off..][0..4], .little);
        off += 4;
        const compressed_size = std.mem.readInt(u32, buf[off..][0..4], .little);
        off += 4;
        const uncompressed_size = std.mem.readInt(u32, buf[off..][0..4], .little);
        off += 4;
        const compression_raw = std.mem.readInt(u32, buf[off..][0..4], .little);
        off += 4;
        const page_offset = std.mem.readInt(u64, buf[off..][0..8], .little);

        if (compression_raw >= @typeInfo(CompressionAlgorithm).@"enum".fields.len) return error.CorruptMeta;
        const compression: CompressionAlgorithm = @enumFromInt(compression_raw);

        if (num_points > MAX_CHUNK_POINTS) return error.CorruptMeta;
        if (compressed_size > MAX_CHUNK_BYTES or uncompressed_size > MAX_CHUNK_BYTES) return error.CorruptMeta;

        return .{
            .series_id = series_id,
            .start_ts = start_ts,
            .end_ts = end_ts,
            .num_points = num_points,
            .compressed_size = compressed_size,
            .uncompressed_size = uncompressed_size,
            .compression = compression,
            .page_offset = page_offset,
        };
    }
};

// ============================================================================
// Tests
// ============================================================================

test "chunk_storage: compression and stats" {
    const ally = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_test_chunks_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    var storage = try ChunkStorage.init(ally, test_dir, .{});
    defer storage.deinit();

    var points: std.ArrayList(store.Point) = .empty;
    defer points.deinit(ally);

    var i: i64 = 0;
    while (i < 100) : (i += 1) {
        try points.append(ally, .{
            .ts = 1000 + i * 1000,
            .value = 100 + @rem(i, 10),
        });
    }

    try storage.writePoints(42, points.items);

    const stats = storage.getCompressionStats();
    try std.testing.expect(stats.total_chunks == 1);
    try std.testing.expect(stats.ratio < 1.0);
    try std.testing.expect(stats.total_compressed < stats.total_uncompressed);
}

test "chunk_storage: retention" {
    const ally = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_test_retention_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    var storage = try ChunkStorage.init(ally, test_dir, .{ .retention_days = 1 });
    defer storage.deinit();

    const current_time: i64 = 1000000000;
    const day_ms: i64 = 24 * 60 * 60 * 1000;

    try storage.writePoints(1, &[_]store.Point{
        .{ .ts = current_time - 2 * day_ms, .value = 1 },
    });

    try storage.writePoints(2, &[_]store.Point{
        .{ .ts = current_time - 1000, .value = 2 },
    });

    try std.testing.expect(storage.chunks.items.len == 2);

    try storage.runRetention(current_time);

    try std.testing.expect(storage.chunks.items.len == 1);
    try std.testing.expect(storage.chunks.items[0].series_id == 2);
}

test "gorilla: encode-decode round-trip" {
    const ally = std.testing.allocator;

    var encoder = try GorillaEncoder.init(ally);
    defer encoder.deinit();

    const input_points = [_]store.Point{
        .{ .ts = 1000, .value = 100 },
        .{ .ts = 2000, .value = 200 },
        .{ .ts = 3000, .value = 150 },
        .{ .ts = 4000, .value = 300 },
        .{ .ts = 5000, .value = -50 },
    };

    for (input_points[0..]) |p| {
        try encoder.encodePoint(p);
    }

    const compressed = try encoder.getCompressedData(ally);
    defer ally.free(compressed);

    var decoder = GorillaDecoder.init(compressed, @intCast(input_points.len));
    const decoded = try decoder.decodeAll(ally);
    defer ally.free(decoded);

    try std.testing.expect(decoded.len == input_points.len);
    for (0..input_points.len) |i| {
        try std.testing.expect(decoded[i].ts == input_points[i].ts);
        try std.testing.expect(decoded[i].value == input_points[i].value);
    }
}

test "gorilla: encode-decode epoch-zero timestamp" {
    const ally = std.testing.allocator;

    var encoder = try GorillaEncoder.init(ally);
    defer encoder.deinit();

    // First point has timestamp=0 (Unix epoch).
    const input_points = [_]store.Point{
        .{ .ts = 0, .value = 42 },
        .{ .ts = 1000, .value = 84 },
        .{ .ts = 2000, .value = 126 },
    };

    for (input_points[0..]) |p| {
        try encoder.encodePoint(p);
    }

    const compressed = try encoder.getCompressedData(ally);
    defer ally.free(compressed);

    var decoder = GorillaDecoder.init(compressed, @intCast(input_points.len));
    const decoded = try decoder.decodeAll(ally);
    defer ally.free(decoded);

    try std.testing.expect(decoded.len == input_points.len);
    for (0..input_points.len) |i| {
        try std.testing.expect(decoded[i].ts == input_points[i].ts);
        try std.testing.expect(decoded[i].value == input_points[i].value);
    }
}

test "chunk_storage: queryRange round-trip" {
    const ally = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_test_query_rt_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    var storage = try ChunkStorage.init(ally, test_dir, .{});
    defer storage.deinit();

    // Write 100 points.
    var points: std.ArrayList(store.Point) = .empty;
    defer points.deinit(ally);

    var i: i64 = 0;
    while (i < 100) : (i += 1) {
        try points.append(ally, .{
            .ts = 1000 + i * 1000,
            .value = 100 + @rem(i, 10),
        });
    }

    try storage.writePoints(42, points.items);

    // Query for entire range.
    const result = try storage.queryRange(42, 1000, 100000, ally);
    defer ally.free(result);

    try std.testing.expect(result.len == 100);
    for (0..100) |j| {
        try std.testing.expect(result[j].ts == points.items[j].ts);
        try std.testing.expect(result[j].value == points.items[j].value);
    }
}

test "chunk_storage: queryRange partial range" {
    const ally = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_test_query_pr_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    var storage = try ChunkStorage.init(ally, test_dir, .{});
    defer storage.deinit();

    try storage.writePoints(1, &[_]store.Point{
        .{ .ts = 1000, .value = 10 },
        .{ .ts = 2000, .value = 20 },
        .{ .ts = 3000, .value = 30 },
        .{ .ts = 4000, .value = 40 },
        .{ .ts = 5000, .value = 50 },
    });

    // Query only the middle range [2000, 4000].
    const result = try storage.queryRange(1, 2000, 4000, ally);
    defer ally.free(result);

    try std.testing.expect(result.len == 3);
    try std.testing.expect(result[0].ts == 2000);
    try std.testing.expect(result[1].ts == 3000);
    try std.testing.expect(result[2].ts == 4000);
}

test "chunk_storage: queryRange nonexistent series" {
    const ally = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_test_query_ne_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    var storage = try ChunkStorage.init(ally, test_dir, .{});
    defer storage.deinit();

    const result = try storage.queryRange(999, 0, 100000, ally);
    try std.testing.expect(result.len == 0);
}

test "gorilla: encode-decode large delta values" {
    const ally = std.testing.allocator;

    var encoder = try GorillaEncoder.init(ally);
    defer encoder.deinit();

    // Use varying deltas to exercise all delta-of-delta encoding paths.
    const input_points = [_]store.Point{
        .{ .ts = 0, .value = 0 },
        .{ .ts = 1000, .value = 100 }, // delta=1000, dod=1000 (32-bit path)
        .{ .ts = 2000, .value = 200 }, // delta=1000, dod=0 (zero path)
        .{ .ts = 2050, .value = 250 }, // delta=50, dod=-950 (32-bit path)
        .{ .ts = 2100, .value = 300 }, // delta=50, dod=0 (zero path)
        .{ .ts = 2200, .value = 350 }, // delta=100, dod=50 (7-bit path)
        .{ .ts = 2500, .value = 400 }, // delta=300, dod=200 (9-bit path)
        .{ .ts = 4500, .value = 450 }, // delta=2000, dod=1700 (12-bit path)
    };

    for (input_points[0..]) |p| {
        try encoder.encodePoint(p);
    }

    const compressed = try encoder.getCompressedData(ally);
    defer ally.free(compressed);

    var decoder = GorillaDecoder.init(compressed, @intCast(input_points.len));
    const decoded = try decoder.decodeAll(ally);
    defer ally.free(decoded);

    try std.testing.expect(decoded.len == input_points.len);
    for (0..input_points.len) |j| {
        try std.testing.expect(decoded[j].ts == input_points[j].ts);
        try std.testing.expect(decoded[j].value == input_points[j].value);
    }
}

test "gorilla: encode-decode single point" {
    const ally = std.testing.allocator;

    var encoder = try GorillaEncoder.init(ally);
    defer encoder.deinit();

    try encoder.encodePoint(.{ .ts = 42, .value = -1 });

    const compressed = try encoder.getCompressedData(ally);
    defer ally.free(compressed);

    var decoder = GorillaDecoder.init(compressed, 1);
    const decoded = try decoder.decodeAll(ally);
    defer ally.free(decoded);

    try std.testing.expect(decoded.len == 1);
    try std.testing.expect(decoded[0].ts == 42);
    try std.testing.expect(decoded[0].value == -1);
}

// ============================================================================
// Security: Path traversal rejection (S8/S9/S10)
// ============================================================================

test "gorilla: malformed new leading/trailing widths rejected" {
    const ally = std.testing.allocator;

    // Hand-crafted bitstream: point 1 is the raw 64+64 header (values
    // don't matter). Point 2 sets first_bit=0 (delta_of_delta=0),
    // xor_control=1, xor_type=1 (new leading/trailing), leading=0 (5 bits),
    // significant_bits=0 (6 bits) -- which would force trailing=64 and
    // panic on the subsequent shift if unguarded.
    var buf = [_]u8{0} ** 18;
    buf[16] = 0x60; // bits: 0 1 1 0 0 0 0 0
    buf[17] = 0x00; // bits: 0 0 0 0 0 0 0 0

    var decoder = GorillaDecoder.initFormat(&buf, 2, .legacy);
    const result = decoder.decodeAll(ally);
    try std.testing.expectError(error.CorruptChunk, result);
}

test "chunk_storage: deserializeChunkMeta rejects invalid compression tag" {
    var buf: [ChunkStorage.chunk_meta_size]u8 = undefined;
    var off: usize = 0;
    std.mem.writeInt(u64, buf[off..][0..8], 1, .little); // series_id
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
    std.mem.writeInt(u32, buf[off..][0..4], 99, .little); // compression (invalid)
    off += 4;
    std.mem.writeInt(u64, buf[off..][0..8], 0, .little); // page_offset

    const result = ChunkStorage.deserializeChunkMeta(&buf);
    try std.testing.expectError(error.CorruptMeta, result);
}

test "chunk_storage: deserializeChunkMeta rejects oversized num_points" {
    var buf: [ChunkStorage.chunk_meta_size]u8 = undefined;
    var off: usize = 0;
    std.mem.writeInt(u64, buf[off..][0..8], 1, .little); // series_id
    off += 8;
    std.mem.writeInt(i64, buf[off..][0..8], 0, .little); // start_ts
    off += 8;
    std.mem.writeInt(i64, buf[off..][0..8], 0, .little); // end_ts
    off += 8;
    std.mem.writeInt(u32, buf[off..][0..4], 0xFFFFFFFF, .little); // num_points (bogus)
    off += 4;
    std.mem.writeInt(u32, buf[off..][0..4], 0, .little); // compressed_size
    off += 4;
    std.mem.writeInt(u32, buf[off..][0..4], 0, .little); // uncompressed_size
    off += 4;
    std.mem.writeInt(u32, buf[off..][0..4], @intFromEnum(CompressionAlgorithm.gorilla), .little); // compression (valid)
    off += 4;
    std.mem.writeInt(u64, buf[off..][0..8], 0, .little); // page_offset

    const result = ChunkStorage.deserializeChunkMeta(&buf);
    try std.testing.expectError(error.CorruptMeta, result);
}

test "chunk_storage: init leak-free when loadChunkMeta returns error.CorruptMeta" {
    const ally = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_test_init_corrupt_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};

    // Phase 1: write one valid chunk normally.
    {
        var storage = try ChunkStorage.init(ally, test_dir, .{});
        defer storage.deinit();
        try storage.writePoints(1, &[_]store.Point{.{ .ts = 1000, .value = 1 }});
    }

    // Phase 2: append a corrupt trailing record directly to chunk_meta.dat
    // (invalid compression tag), simulating on-disk corruption after the
    // valid record.
    {
        var meta_path_buf: [160]u8 = undefined;
        const meta_path = std.fmt.bufPrint(&meta_path_buf, "{s}/chunk_meta.dat", .{test_dir}) catch unreachable;
        const file = try std.Io.Dir.cwd().openFile(io, meta_path, .{ .mode = .read_write });
        defer file.close(io);
        const end_pos = file.length(io) catch 0;

        var buf: [ChunkStorage.chunk_meta_size]u8 = undefined;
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
    // ChunkStorage.init's internal chunks/index/data_dir must all be freed
    // on this error path. This also exercises fd-leak window (a) from the
    // fd-leak fix: by this point both data_file and meta_file are open and
    // errdefer self.deinit() is registered, so loadChunkMeta's failure must
    // close both fds via self.deinit() with no leaks (verified by
    // std.testing.allocator's leak detector) and without crashing on the
    // (fully populated) intermediate state.
    const result = ChunkStorage.init(ally, test_dir, .{});
    try std.testing.expectError(error.CorruptMeta, result);
}

test "chunk_storage: init leak-free when the data_dir allocation fails (fd-leak window b)" {
    // Regression test for the fd-leak fix: ChunkStorage.init now dupes
    // data_dir and constructs `self` (with data_file/meta_file both null)
    // *before* opening either file, so a failure at (or before) that first
    // allocation can never leak an fd — there simply isn't one open yet.
    // Failing allocation index 0 targets exactly that `allocator.dupe(u8,
    // data_dir)` call, the first allocation performed by init.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const ally = failing.allocator();

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_test_init_oom_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    const result = ChunkStorage.init(ally, test_dir, .{});
    try std.testing.expectError(error.OutOfMemory, result);

    // No file handles were ever opened on this path, so there is nothing
    // for the underlying (non-failing) allocator to have leaked either.
    try std.testing.expectEqual(@as(usize, 0), failing.allocated_bytes - failing.freed_bytes);
}

test "chunk_storage: path traversal with .. rejected" {
    const ally = std.testing.allocator;

    const result = ChunkStorage.init(ally, "/tmp/../../../etc/evil", .{});
    try std.testing.expect(result == error.InvalidPath);
}

test "chunk_storage: path traversal with embedded .. rejected" {
    const ally = std.testing.allocator;

    const result = ChunkStorage.init(ally, "/tmp/safe/../../../etc/evil", .{});
    try std.testing.expect(result == error.InvalidPath);
}

test "chunk_storage: valid path accepted" {
    const ally = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_test_valid_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), test_dir) catch {};

    var storage = try ChunkStorage.init(ally, test_dir, .{});
    defer storage.deinit();

    // If we got here, the valid path was accepted.
    try std.testing.expect(storage.data_file != null);
}

test "chunk_storage: persisted chunks.dat has restrictive 0o600 permissions" {
    // POSIX-only: Windows does not have POSIX mode bits.
    if (@import("builtin").os.tag == .windows) return;

    const ally = std.testing.allocator;

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_test_perms_{d}", .{pid}) catch unreachable;
    const io = std.Io.Threaded.global_single_threaded.io();
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};

    var storage = try ChunkStorage.init(ally, test_dir, .{});
    defer storage.deinit();

    var chunks_path_buf: [160]u8 = undefined;
    const chunks_path = std.fmt.bufPrint(&chunks_path_buf, "{s}/chunks.dat", .{test_dir}) catch unreachable;

    const stat = try std.Io.Dir.cwd().statFile(io, chunks_path, .{});
    const mode: u32 = @intFromEnum(stat.permissions);

    // Group/other bits must be clear regardless of umask.
    try std.testing.expect(mode & 0o077 == 0);
    // Owner must retain read/write access.
    try std.testing.expect(mode & 0o600 == 0o600);
}

test "chunk_storage: init does not follow a symlinked chunks.dat (NEW-3)" {
    // POSIX-only: relies on O_NOFOLLOW / O_EXCL semantics for symlinks.
    if (@import("builtin").os.tag == .windows) return;

    const ally = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_test_symlink_chunks_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};

    var victim_path_buf: [160]u8 = undefined;
    const victim_path = std.fmt.bufPrint(&victim_path_buf, "/tmp/ts_test_symlink_chunks_victim_{d}.dat", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteFile(io, victim_path) catch {};

    // Plant a victim file *outside* the data dir with a known marker, then
    // pre-plant a symlink at the would-be chunks.dat path pointing at it —
    // simulating an attacker who controls a low-entropy, /tmp-based
    // data_dir before ChunkStorage.init ever runs.
    {
        const victim = try std.Io.Dir.cwd().createFile(io, victim_path, .{ .read = true, .truncate = true });
        defer victim.close(io);
        try victim.writePositionalAll(io, "MARKER", 0);
    }

    try std.Io.Dir.cwd().createDirPath(io, test_dir);
    var chunks_path_buf: [160]u8 = undefined;
    const chunks_path = std.fmt.bufPrint(&chunks_path_buf, "{s}/chunks.dat", .{test_dir}) catch unreachable;
    try std.Io.Dir.symLinkAbsolute(io, victim_path, chunks_path, .{});

    // init must fail closed (not silently follow the symlink and write
    // through to the victim file) — and must not leak the ChunkStorage's
    // internal allocations on this error path.
    const result = ChunkStorage.init(ally, test_dir, .{});
    try std.testing.expect(std.meta.isError(result));

    // The victim file's content must be completely unchanged.
    const victim = try std.Io.Dir.cwd().openFile(io, victim_path, .{});
    defer victim.close(io);
    var read_buf: [64]u8 = undefined;
    const n = try victim.readPositionalAll(io, &read_buf, 0);
    try std.testing.expectEqualStrings("MARKER", read_buf[0..n]);
}

test "chunk_storage: init does not follow a symlinked chunk_meta.dat (NEW-3)" {
    // POSIX-only: relies on O_NOFOLLOW / O_EXCL semantics for symlinks.
    if (@import("builtin").os.tag == .windows) return;

    const ally = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var path_buf: [128]u8 = undefined;
    const test_dir = std.fmt.bufPrint(&path_buf, "/tmp/ts_test_symlink_meta_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, test_dir) catch {};

    var victim_path_buf: [160]u8 = undefined;
    const victim_path = std.fmt.bufPrint(&victim_path_buf, "/tmp/ts_test_symlink_meta_victim_{d}.dat", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteFile(io, victim_path) catch {};

    // Plant a victim file *outside* the data dir with a known marker, then
    // pre-plant a symlink at the would-be chunk_meta.dat path pointing at
    // it. chunks.dat itself is left untouched so it opens/creates normally,
    // isolating the regression to the chunk_meta.dat write path.
    {
        const victim = try std.Io.Dir.cwd().createFile(io, victim_path, .{ .read = true, .truncate = true });
        defer victim.close(io);
        try victim.writePositionalAll(io, "MARKER", 0);
    }

    try std.Io.Dir.cwd().createDirPath(io, test_dir);
    var meta_path_buf: [160]u8 = undefined;
    const meta_path = std.fmt.bufPrint(&meta_path_buf, "{s}/chunk_meta.dat", .{test_dir}) catch unreachable;
    try std.Io.Dir.symLinkAbsolute(io, victim_path, meta_path, .{});

    // init must fail closed and must not leak the ChunkStorage's internal
    // allocations (including the already-opened chunks.dat fd) on this
    // error path.
    const result = ChunkStorage.init(ally, test_dir, .{});
    try std.testing.expect(std.meta.isError(result));

    // The victim file's content must be completely unchanged.
    const victim = try std.Io.Dir.cwd().openFile(io, victim_path, .{});
    defer victim.close(io);
    var read_buf: [64]u8 = undefined;
    const n = try victim.readPositionalAll(io, &read_buf, 0);
    try std.testing.expectEqualStrings("MARKER", read_buf[0..n]);
}

test "chunk_storage: init does not follow a symlinked data_dir leaf directory (NEW-4 PoC1)" {
    // POSIX-only: relies on O_NOFOLLOW semantics for symlinked directories.
    if (@import("builtin").os.tag == .windows) return;

    const ally = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var victim_buf: [128]u8 = undefined;
    const victim_dir = std.fmt.bufPrint(&victim_buf, "/tmp/ts_test_new4_poc1_victim_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, victim_dir) catch {};

    var data_dir_buf: [128]u8 = undefined;
    const data_dir = std.fmt.bufPrint(&data_dir_buf, "/tmp/ts_test_new4_poc1_link_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteFile(io, data_dir) catch {};

    // Plant a real victim directory *outside* the would-be data_dir, with a
    // marker file inside it, then make `data_dir` itself a symlink pointing
    // at the victim — simulating an attacker who controls a low-entropy,
    // /tmp-based data_dir path (its own leaf component) before
    // ChunkStorage.init ever runs.
    try std.Io.Dir.cwd().createDirPath(io, victim_dir);
    var marker_path_buf: [160]u8 = undefined;
    const marker_path = std.fmt.bufPrint(&marker_path_buf, "{s}/marker.txt", .{victim_dir}) catch unreachable;
    {
        const marker = try std.Io.Dir.cwd().createFile(io, marker_path, .{ .read = true, .truncate = true });
        defer marker.close(io);
        try marker.writePositionalAll(io, "MARKER", 0);
    }

    try std.Io.Dir.symLinkAbsolute(io, victim_dir, data_dir, .{ .is_directory = true });

    // init must fail closed (not silently follow the symlinked data_dir and
    // write chunks.dat/chunk_meta.dat through to the victim directory) —
    // and must not leak the ChunkStorage's internal allocations on this
    // error path.
    const result = ChunkStorage.init(ally, data_dir, .{});
    try std.testing.expect(std.meta.isError(result));

    // The victim directory must not have gained either persistence file.
    var chunks_victim_buf: [192]u8 = undefined;
    const chunks_in_victim = std.fmt.bufPrint(&chunks_victim_buf, "{s}/chunks.dat", .{victim_dir}) catch unreachable;
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, chunks_in_victim, .{}));

    var meta_victim_buf: [192]u8 = undefined;
    const meta_in_victim = std.fmt.bufPrint(&meta_victim_buf, "{s}/chunk_meta.dat", .{victim_dir}) catch unreachable;
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, meta_in_victim, .{}));

    // The marker file's content must be completely unchanged.
    const marker = try std.Io.Dir.cwd().openFile(io, marker_path, .{});
    defer marker.close(io);
    var read_buf: [64]u8 = undefined;
    const n = try marker.readPositionalAll(io, &read_buf, 0);
    try std.testing.expectEqualStrings("MARKER", read_buf[0..n]);
}

test "chunk_storage: init does not follow a symlinked ancestor directory component (NEW-4 PoC2)" {
    // POSIX-only: relies on O_NOFOLLOW semantics for symlinked directories.
    if (@import("builtin").os.tag == .windows) return;

    const ally = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var victim_buf: [128]u8 = undefined;
    const victim_dir = std.fmt.bufPrint(&victim_buf, "/tmp/ts_test_new4_poc2_victim_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, victim_dir) catch {};

    var attacker_link_buf: [128]u8 = undefined;
    const attacker_link = std.fmt.bufPrint(&attacker_link_buf, "/tmp/ts_test_new4_poc2_attacker_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteFile(io, attacker_link) catch {};

    // Plant a real victim directory with a marker file inside it, then make
    // an ANCESTOR path component of `data_dir` (not the leaf) a symlink
    // pointing at the victim. `data_dir` = "<attacker_link>/sub" — the
    // ancestor "attacker_link" component is the symlink; "sub" itself never
    // exists anywhere real.
    try std.Io.Dir.cwd().createDirPath(io, victim_dir);
    var marker_path_buf: [160]u8 = undefined;
    const marker_path = std.fmt.bufPrint(&marker_path_buf, "{s}/marker.txt", .{victim_dir}) catch unreachable;
    {
        const marker = try std.Io.Dir.cwd().createFile(io, marker_path, .{ .read = true, .truncate = true });
        defer marker.close(io);
        try marker.writePositionalAll(io, "MARKER", 0);
    }

    try std.Io.Dir.symLinkAbsolute(io, victim_dir, attacker_link, .{ .is_directory = true });

    var data_dir_buf: [160]u8 = undefined;
    const data_dir = std.fmt.bufPrint(&data_dir_buf, "{s}/sub", .{attacker_link}) catch unreachable;

    // init must fail closed — the component walk must reject the
    // symlinked ancestor before ever reaching "sub", so no persistence
    // files (nor a "sub" subdirectory) should appear anywhere under the
    // victim directory.
    const result = ChunkStorage.init(ally, data_dir, .{});
    try std.testing.expect(std.meta.isError(result));

    var sub_victim_buf: [192]u8 = undefined;
    const sub_in_victim = std.fmt.bufPrint(&sub_victim_buf, "{s}/sub", .{victim_dir}) catch unreachable;
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, sub_in_victim, .{}));

    var chunks_victim_buf: [192]u8 = undefined;
    const chunks_in_victim = std.fmt.bufPrint(&chunks_victim_buf, "{s}/chunks.dat", .{victim_dir}) catch unreachable;
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, chunks_in_victim, .{}));

    // The marker file's content must be completely unchanged.
    const marker = try std.Io.Dir.cwd().openFile(io, marker_path, .{});
    defer marker.close(io);
    var read_buf: [64]u8 = undefined;
    const n = try marker.readPositionalAll(io, &read_buf, 0);
    try std.testing.expectEqualStrings("MARKER", read_buf[0..n]);
}

test "chunk_storage: init creates nested missing directory components and round-trips across restart (NEW-4 regression)" {
    // Exercises the multi-component walk in openDataDirNoFollow (nested
    // makeDir) end-to-end, with NO symlinks involved: `data_dir` has two
    // levels that do not exist yet ("<root>/nested/sub"), matching how
    // Store.initWithConfig always appends "/timeseries" onto the caller's
    // data_dir. Also verifies that a second `init` against the
    // already-created directory (the process-restart case) still succeeds
    // and finds the previously written data.
    const ally = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var root_buf: [96]u8 = undefined;
    const root_dir = std.fmt.bufPrint(&root_buf, "/tmp/ts_test_new4_nested_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, root_dir) catch {};

    var data_dir_buf: [128]u8 = undefined;
    const data_dir = std.fmt.bufPrint(&data_dir_buf, "{s}/nested/sub", .{root_dir}) catch unreachable;

    var points: std.ArrayList(store.Point) = .empty;
    defer points.deinit(ally);
    var i: i64 = 0;
    while (i < 10) : (i += 1) {
        try points.append(ally, .{ .ts = 1000 + i * 1000, .value = 10 + i });
    }

    {
        var storage = try ChunkStorage.init(ally, data_dir, .{});
        defer storage.deinit();

        try std.testing.expect(storage.data_file != null);
        try std.testing.expect(storage.meta_file != null);

        try storage.writePoints(7, points.items);
    }

    // Re-init against the now-existing (real, non-symlinked) nested
    // directory must succeed and must still see the persisted data.
    {
        var storage = try ChunkStorage.init(ally, data_dir, .{});
        defer storage.deinit();

        const result = try storage.queryRange(7, 1000, 100000, ally);
        defer ally.free(result);

        try std.testing.expectEqual(@as(usize, 10), result.len);
        for (0..10) |j| {
            try std.testing.expectEqual(points.items[j].ts, result[j].ts);
            try std.testing.expectEqual(points.items[j].value, result[j].value);
        }
    }
}

test "chunk_storage: init succeeds against a fully pre-existing data_dir tree" {
    // Every component of data_dir is created ahead of time (simulating the
    // "someone else already created it" outcome of a concurrent-create
    // race), so openDataDirNoFollow's walk finds every component via a
    // plain openDir and never needs to create anything. Proves the
    // already-exists path works end to end through ChunkStorage.init.
    const ally = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var root_buf: [96]u8 = undefined;
    const root_dir = std.fmt.bufPrint(&root_buf, "/tmp/ts_test_concurrent_predug_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, root_dir) catch {};

    var data_dir_buf: [128]u8 = undefined;
    const data_dir = std.fmt.bufPrint(&data_dir_buf, "{s}/nested/sub", .{root_dir}) catch unreachable;

    // Pre-create every path component before init ever runs.
    try std.Io.Dir.cwd().createDirPath(io, data_dir);

    var storage = try ChunkStorage.init(ally, data_dir, .{});
    defer storage.deinit();

    try std.testing.expect(storage.data_file != null);
    try std.testing.expect(storage.meta_file != null);
}

test "chunk_storage: openOrCreateNoFollow reopens an existing real file (fast path)" {
    // Smoke test for the plain "already exists" fast path: a second call for a
    // name that is now a real file returns via the initial no-follow openFile
    // (NOT the concurrent-create catch branch). Kept as a basic behavioral
    // check; the actual race branch is covered by the two-thread test below.
    if (@import("builtin").os.tag == .windows) return;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var root_buf: [96]u8 = undefined;
    const root_dir = std.fmt.bufPrint(&root_buf, "/tmp/ts_test_reopen_fast_{d}", .{pid}) catch unreachable;
    try std.Io.Dir.cwd().createDirPath(io, root_dir);
    defer std.Io.Dir.cwd().deleteTree(io, root_dir) catch {};

    var dir = try std.Io.Dir.cwd().openDir(io, root_dir, .{ .follow_symlinks = false });
    defer dir.close(io);

    var f1 = try openOrCreateNoFollow(io, dir, "race.dat");
    const payload = "concurrent-reopen-marker";
    try f1.writePositionalAll(io, payload, 0);
    f1.close(io);

    var f2 = try openOrCreateNoFollow(io, dir, "race.dat");
    defer f2.close(io);
    var read_buf: [64]u8 = undefined;
    const n = try f2.readPositionalAll(io, read_buf[0..payload.len], 0);
    try std.testing.expectEqual(payload.len, n);
    try std.testing.expectEqualStrings(payload, read_buf[0..payload.len]);
}

test "chunk_storage: openOrCreateNoFollow tolerates a concurrent file-create race (exercises the PathAlreadyExists branch)" {
    // Races two real OS threads into openOrCreateNoFollow on the SAME
    // not-yet-existing filename. Both observe FileNotFound from the initial
    // no-follow openFile, so both fall through to createFile(.exclusive=true);
    // exactly one wins (O_CREAT|O_EXCL), and the loser observes
    // error.PathAlreadyExists and MUST recover via the no-follow reopen branch
    // rather than failing. With the fix reverted (bare `try createFile`), the
    // loser propagates PathAlreadyExists and this test fails -- so it provides
    // genuine regression coverage for the 107fefd fix. Repeated across trials
    // on fresh files to reliably hit the race window.
    if (@import("builtin").os.tag == .windows) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const pid = std.os.linux.getpid();

    const Ctx = struct {
        io: std.Io,
        dir: std.Io.Dir,
        name: []const u8,
        ready: *std.atomic.Value(u32),
        go: *std.atomic.Value(bool),
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            _ = self.ready.fetchAdd(1, .release);
            while (!self.go.load(.acquire)) {
                std.atomic.spinLoopHint();
            }
            var file = openOrCreateNoFollow(self.io, self.dir, self.name) catch |e| {
                self.err = e;
                return;
            };
            file.close(self.io);
        }
    };

    var trial: usize = 0;
    while (trial < 20) : (trial += 1) {
        var root_buf: [96]u8 = undefined;
        const root_dir = std.fmt.bufPrint(&root_buf, "/tmp/ts_test_file_race_{d}_{d}", .{ pid, trial }) catch unreachable;
        try std.Io.Dir.cwd().createDirPath(io, root_dir);
        defer std.Io.Dir.cwd().deleteTree(io, root_dir) catch {};

        var dir = try std.Io.Dir.cwd().openDir(io, root_dir, .{ .follow_symlinks = false });
        defer dir.close(io);

        var ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
        var go: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

        var ctx_a: Ctx = .{ .io = io, .dir = dir, .name = "race.dat", .ready = &ready, .go = &go };
        var ctx_b: Ctx = .{ .io = io, .dir = dir, .name = "race.dat", .ready = &ready, .go = &go };

        const t_a = try std.Thread.spawn(.{}, Ctx.run, .{&ctx_a});
        const t_b = try std.Thread.spawn(.{}, Ctx.run, .{&ctx_b});

        while (ready.load(.acquire) < 2) {
            std.atomic.spinLoopHint();
        }
        go.store(true, .release);

        t_a.join();
        t_b.join();

        if (ctx_a.err) |e| {
            std.debug.print("trial {d}: thread A failed: {s}\n", .{ trial, @errorName(e) });
            return e;
        }
        if (ctx_b.err) |e| {
            std.debug.print("trial {d}: thread B failed: {s}\n", .{ trial, @errorName(e) });
            return e;
        }
    }
}

test "chunk_storage: init succeeds when an intermediate data_dir component pre-exists" {
    // Only the FIRST intermediate component ("nested") is pre-created by a
    // separate actor before init runs; the second ("sub") still needs to be
    // created by openDataDirNoFollow's own walk. Proves partial concurrent
    // creation (a plausible real-world interleaving) doesn't trip up the
    // walk either.
    const ally = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();

    const pid = std.os.linux.getpid();
    var root_buf: [96]u8 = undefined;
    const root_dir = std.fmt.bufPrint(&root_buf, "/tmp/ts_test_concurrent_partial_{d}", .{pid}) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, root_dir) catch {};

    var nested_buf: [128]u8 = undefined;
    const nested_dir = std.fmt.bufPrint(&nested_buf, "{s}/nested", .{root_dir}) catch unreachable;
    // Create the intermediate component "out-of-band", as a real directory,
    // before init ever sees the path.
    try std.Io.Dir.cwd().createDirPath(io, nested_dir);

    var data_dir_buf: [128]u8 = undefined;
    const data_dir = std.fmt.bufPrint(&data_dir_buf, "{s}/sub", .{nested_dir}) catch unreachable;

    var storage = try ChunkStorage.init(ally, data_dir, .{});
    defer storage.deinit();

    try std.testing.expect(storage.data_file != null);
    try std.testing.expect(storage.meta_file != null);
}

test "chunk_storage: openDataDirNoFollow tolerates concurrent creation of the same directory component (concurrent-createDir robustness)" {
    // Directly races two real OS threads against openDataDirNoFollow (the
    // function actually fixed) on a freshly-created path, isolated from
    // ChunkStorage.init's separate chunks.dat/chunk_meta.dat creation (a
    // different code path with its own, out-of-scope race handling). Both
    // threads target the exact same not-yet-existing nested component, so
    // one of them is expected to observe the other's createDir having won
    // (error.PathAlreadyExists) and must recover by reopening no-follow
    // instead of failing init spuriously. Repeated over several trials
    // against fresh directories to make the race window likely to be hit.
    const io = std.Io.Threaded.global_single_threaded.io();
    const pid = std.os.linux.getpid();

    // A tiny spin-barrier so both threads enter openDataDirNoFollow as close
    // to simultaneously as possible, maximizing the odds of both observing
    // the final ("sub") component as FileNotFound before either wins the
    // create -- the exact TOCTOU window the fix targets.
    const Ctx = struct {
        io: std.Io,
        data_dir: []const u8,
        ready: *std.atomic.Value(u32),
        go: *std.atomic.Value(bool),
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            _ = self.ready.fetchAdd(1, .release);
            while (!self.go.load(.acquire)) {
                std.atomic.spinLoopHint();
            }
            var dir = openDataDirNoFollow(self.io, self.data_dir) catch |e| {
                self.err = e;
                return;
            };
            dir.close(self.io);
        }
    };

    var trial: usize = 0;
    while (trial < 20) : (trial += 1) {
        var root_buf: [96]u8 = undefined;
        const root_dir = std.fmt.bufPrint(&root_buf, "/tmp/ts_test_concurrent_race_{d}_{d}", .{ pid, trial }) catch unreachable;
        defer std.Io.Dir.cwd().deleteTree(io, root_dir) catch {};

        var nested_buf: [128]u8 = undefined;
        const nested_dir = std.fmt.bufPrint(&nested_buf, "{s}/nested", .{root_dir}) catch unreachable;
        // Pre-create every component except the final one, so both threads
        // race on creating exactly the same (final) missing component
        // rather than potentially desyncing across multiple levels.
        try std.Io.Dir.cwd().createDirPath(io, nested_dir);

        var data_dir_buf: [128]u8 = undefined;
        const data_dir = std.fmt.bufPrint(&data_dir_buf, "{s}/sub", .{nested_dir}) catch unreachable;

        var ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
        var go: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

        var ctx_a: Ctx = .{ .io = io, .data_dir = data_dir, .ready = &ready, .go = &go };
        var ctx_b: Ctx = .{ .io = io, .data_dir = data_dir, .ready = &ready, .go = &go };

        const t_a = try std.Thread.spawn(.{}, Ctx.run, .{&ctx_a});
        const t_b = try std.Thread.spawn(.{}, Ctx.run, .{&ctx_b});

        while (ready.load(.acquire) < 2) {
            std.atomic.spinLoopHint();
        }
        go.store(true, .release);

        t_a.join();
        t_b.join();

        if (ctx_a.err) |e| {
            std.debug.print("trial {d}: thread A failed: {s}\n", .{ trial, @errorName(e) });
            return e;
        }
        if (ctx_b.err) |e| {
            std.debug.print("trial {d}: thread B failed: {s}\n", .{ trial, @errorName(e) });
            return e;
        }
    }
}
