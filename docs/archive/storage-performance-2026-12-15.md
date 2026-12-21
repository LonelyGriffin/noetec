# Historical Storage Measurements (2026-12-14/15)

> Archived measurements from pre-journal-only implementations. They are retained
> for historical comparison and do not describe the current save path. Current
> instructions and measurements are in
> [Storage Measurements and Tuning](../manual-testing/cases/storage-performance-and-delivery.md).
> All values were captured on Windows 11 Home (Build 26300) in debug JIT mode.

## Baseline measured 2026-12-14, with checkpoints

One active segment grew indefinitely, and every save rebuilt and signed the
whole file. Bootstrap relied on checkpoint infrastructure that has since been
removed.

| Metric | Value |
|---|---|
| save at tx 10 / 400 / 1200 | 31 ms / 96 ms / **210 ms** |
| Total time to build 1200 saves | **151.7 s** |
| `.sync` after history | 2 files, 1,045,925 bytes |
| cold open (bind) | 480 ms |
| warm open | 533 ms |
| isolated full replay (1202 tx) | 307 ms |
| watcher scan (2 files) | 19 ms |

## Measurements from 2026-12-15, before live-page removal

| Metric | Value |
|---|---|
| save at tx 10 / 200 / 400 / 800 / 1200 | 29.7 / 74.6 / 134.2 / 207.7 / **220.3 ms** |
| save with 24 KiB rotation, tx 10 / 100 / 200 / 400 | **24.7 / 26.3 / 41.0 / 27.3 ms** |
| Total time to build 1200 saves | **182.1 s** |
| One save after warm restart (tx 1201) | 376.5 ms |
| `.sync` after history | **4 files, 1,046,973 bytes** |
| Page JSON projections (removed in journal-only) | 1 file, 446 bytes |
| Cold bootstrap of a new device | **927 ms**, 1 segment, 1201 transactions |
| Warm restart | **476 ms**, two active-head reads |
| Ordinary sync round without new data | **18 ms**, 0 fetched segments |
| Verified full replay | **706 ms**, 1202 transactions |
| Watcher scan | cold 16 ms → warm 17 ms |
| Coverage gaps | 0 |
