# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- New chunks use the compression tag `gorilla_wide`, an encoding that represents every 64-bit timestamp. Existing chunks stay readable; earlier versions refuse a data directory with new chunks. Chunks whose timestamps contradict their metadata return `LegacyTimestampMismatch` or `CorruptChunk` (SONNY-8466).
- Timestamps in existing chunks are restored where only one solution exists. `ChunkStorage.writePoints` returns `ChunkTooLarge` for a chunk that could not be loaded again (SONNY-8466).
- `preprocess.resample` returns an error for non-finite input, for fewer values than times, and for grids that cannot fit in memory (SONNY-8466).
- The DTW functions return `InvalidInput` for non-finite values, for a band below the difference of the lengths and when no finite distance exists. Bands and descriptor lengths may take any size (SONNY-8466).
- `Store.sampleBy` and `timeBucketAvg` return `TooManyBuckets` instead of no rows when the buckets do not fit into 64 MiB, and `sampleBy` returns `Overflow` for a sum outside of an i64. Buckets may reach the ends of the timestamp range (SONNY-8466).
- `Store` writes each point to the files once. `loadFromDisk` writes nothing, and takes points that earlier versions wrote repeatedly once; points with equal timestamps stay separate (SONNY-8466).
- `Store.sync` and `ChunkStorage.writePoints` return when the points are durable. After an error `insertMany` leaves the store as it was, and the call can be repeated. An interrupted write is passed over when the store is opened (SONNY-8466).
- `Store.loadFromDisk` and `ChunkStorage.queryRange` return an error for files or chunks that cannot be read, and `UnknownSeries` for chunks without a series key after loading all others. `insertMany` returns `SeriesIdCollision` for two series with one id (SONNY-8466).
- `runRetention` removes expired chunks from the files and expired points from memory (SONNY-8466).
- `ChunkStorage.writePoints` accepts points in any order. Sizes in the metadata are checked before memory is allocated (SONNY-8466).
- Shape DTW, soft DTW, `mpDist` and `parallelMpDistAbJoin` return `SeriesTooLong` when the computation would take more than a fixed number of steps, and PELT for more than 100,000 values (SONNY-8466).
- `crossCorrelate` and `sbd` give the same result at every scale of the values, and return `InvalidInput` for non-finite ones and an error for long series when there is no memory for the FFT (SONNY-8466).
- `lbKeogh` with a band of 0 is a lower bound also for series of different lengths. `baselineCorrect`, `computeInvariants`, `stft`, `pelt` and the batch functions accept every size and value of their parameters, and `baselineCorrectAlloc` returns `OutOfMemory` (SONNY-8466).

### Added

- `dtw.constrainedDTWDistance`, the distance of `constrainedDTW` without the path, for the memory of two rows (SONNY-8466).
## [0.1.23] - 2026-12-24

### Changed

- The DTW functions return `InvalidInput` for non-finite values, for a band below the difference of the lengths and when no finite distance exists (SONNY-8466).
- `openEndDTW` checks the whole second series for non-finite values, including a tail that the alignment leaves out. It accepts a band below the difference of the lengths when the second series is the longer one (SONNY-8466).
- Bands and descriptor lengths can be arbitrarily large (SONNY-8466).

## [0.1.22] - 2026-12-21

### Changed

- Align thread-pool v0.2.12, otel v0.1.32 for Geode (SONNY-6477).

### Added

- Initial project structure
- Core library implementation
- Unit and integration tests
- CI/CD pipeline
- Documentation

## [0.1.21] - 2026-12-14

### Changed

- Converge the OTel dependency on v0.1.31 for SONNY-6477.

## [0.1.20] - 2026-11-17

### Changed

- otel v0.1.28 -> v0.1.30, whose tree (slog, json, config, yaml, metrics, tls, grpc-zig v0.1.16) is on thread-pool v0.2.11, so this library and its consumers resolve a single otel and thread-pool (SONNY-6630).

## [0.1.14] - 2026-09-15

### Changed

- Converge grpc_zig v0.1.10 (GAP-0838 diamond sync).

## [0.1.13] - 2026-09-12

### Changed

- Converge thread_pool v0.2.7, fips v0.1.1, protobuf v0.1.5, config v0.1.13 (GAP-0838 diamond sync).

## [0.1.12] - 2026-09-12

### Changed

- Converge thread_pool v0.2.7, fips v0.1.1, protobuf v0.1.5 (GAP-0838 diamond sync).

## [0.1.0] - YYYY-MM-DD

### Added

- Initial release
- Basic functionality
- Documentation and examples

[Unreleased]: https://gitlab.com/devnw/zig/timeseries/-/compare/v0.1.0...HEAD
[0.1.0]: https://gitlab.com/devnw/zig/timeseries/-/releases/v0.1.0
