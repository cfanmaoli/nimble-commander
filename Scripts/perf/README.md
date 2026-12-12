# Performance benchmarks

These scripts reproduce the numbers below; [Docs/Performance.md](../../Docs/Performance.md) has the
engineering reasoning behind them. They need a built-and-installed app
(`Scripts/build_unsigned.sh`) and a big test directory.

## Preparing a test directory

```
cc -O2 -o /tmp/ncgen Scripts/perf/gen.c
mkdir -p /tmp/ncbench
/tmp/ncgen /tmp/ncbench/m1 1000000 8      # a million small files
```

Note that APFS/Spotlight will keep indexing the result for a while - wait until `mdutil`/`mds` calms
down, otherwise the enumeration timings are dominated by the indexing traffic.

## Instrumentation

The app prints its timings to stderr when `NC_PERF_LOG` is set:

```
NC_PERF_LOG=1 "/Applications/Nimble Commander-Fork.app/Contents/MacOS/Nimble Commander-Fork"
```

| line | what it measures |
|---|---|
| `[perf] preview n=... ready=...ms` | the first screenful put on screen while the rest is still being read |
| `[perf] fetch n=... enum=...ms build=...ms dir=...` | the enumeration itself (kernel-bound) and the listing build |
| `[perf] prepare n=... total=...ms` | the model preparation, done on a background queue |
| `[perf] ui n=... total=...ms` | the main-thread part of putting the data on screen |
| `[perf] incr ... patch=...ms` / `[perf] incr.ui ... total=...ms` | the response to a directory change (an incremental listing patch) |
| `[perf] stream n=... chunk=...` | one streamed chunk of a large listing; `n` reaches the entry count when the directory is complete |
| `[perf] build ... mem=...MB` | the deterministic size of the listing's own storage |

## Measuring

```
Scripts/perf/open_benchmark.sh /tmp/ncbench/m1     # first paint, load, footprint before/after
Scripts/perf/change_benchmark.sh /tmp/ncbench/m1   # response to a single change
```

**Always start the app with `-ApplePersistenceIgnoreState YES`** (the scripts do). Without it AppKit
restores the previously opened window - including a million-entry directory - and the "baseline"
already contains a listing, which makes every footprint number meaningless.

Two more caveats, both learned the hard way:

- the physical footprint is dominated by the free pages the allocator keeps after a big load, so it
  does not move when the steady-state data shrinks; use the `mem=` figure for regressions of the
  listing itself and `heap <pid>` (the `All zones` total) for the live data;
- `open -a <app> <directory>` while the app is being killed leaves a queued open event that fires on
  the next launch; the scripts wait a couple of seconds after `pkill` to avoid it.

## Finder tags and extended attributes

The listing reads Finder tags only for entries whose `getattrlistbulk` result does not carry
`EF_NO_XATTRS`, and caps bulk tag prefetching at 20,000 entries (matching the localized display
names cap) so huge directories with per-file xattrs (`com.apple.quarantine`, `com.apple.provenance`,
or `x200k` below) no longer stall on hundreds of thousands of `openat` + `flistxattr` + `close`
calls. Single-item tag queries read `listxattr`/`getxattr(..., XATTR_NOFOLLOW)` directly without
opening file descriptors.

## The flat view and the find-files engines

`Docs/VFS-Peel-Evaluation.md` has the measurements for the newer work: the flat view can enumerate
the tree in two ways, and the find-files dialog has two search engines. Both choices are visible in
the config and both log which one ran.

| setting | values | what it does |
|---|---|---|
| `filePanel.general.flatScanStrategy` | `columnar` (default) / `composed` | columnar walks the tree directly and fills one listing input; composed builds a VFS listing per directory and composes them |
| `filePanel.general.flatScanThreads` | `0` (auto) or a number | how many directories the flat scan enumerates in parallel |
| `filePanel.general.flatViewMaxSeconds` | `30` (default), `0` = no limit | wall-clock budget; cloud providers answer in seconds per directory |
| `filePanel.general.flatViewSkipCloudStorage` | `true` (default) | leaves `Library/CloudStorage` and `Library/Mobile Documents` out of the flat view |
| `filePanel.general.parallelSearch` | `true` (default) | use the parallel engines in the find-files dialog when the host, filters and options allow |

Relevant log lines (all under `NC_PERF_LOG=1`):

```
[perf] flat root=... items=... dirs=... skipped=... truncated=... took=...ms scan=...ms compose=...ms fetch=...ms fold=...ms threads=... strategy=...
[perf] flat slowdir 1874ms /Users/.../Library/CloudStorage/...   # a directory that took >200ms
[perf] findfiles engine=parallel content=0 mask=*
```

To compare the two flat strategies by hand: set `flatScanStrategy` in the config, open a directory,
toggle the flat view (`View -> Flat View`) and read the `[perf] flat` line.

## Kernel baseline

`enum_baseline.c` answers "how much of an enumeration is the kernel's": it times `readdir` and
`getattrlistbulk` on a directory with no app code involved.

```
cc -O2 -o /tmp/nc_enum_baseline Scripts/perf/enum_baseline.c
/tmp/nc_enum_baseline /tmp/ncbench/m1 full
/tmp/nc_enum_baseline /tmp/ncbench/m1 nameonly
```

Measured on an Apple M5 Ultra (96 GB, macOS 27.2.1), external APFS volume, warm cache, app 2.0.2
(build 4692), default settings. "First rows" is the first `[perf] ui n=4096` for the opened
directory; "complete" is the last `[perf] stream` line reaching the entry count. Footprints are from
`vmmap -summary` (baseline ~97-104 MB).

| dataset | entries | `readdir` | `getattrlistbulk` full | first rows | complete | footprint |
|---|---|---|---|---|---|---|
| `m1` (1M files) | 1,000,008 | 0.62 s | 1.98 s | 0.47 s | **2.73-2.76 s** | 405-407 MB |
| `p200k` (200k files) | 200,001 | 0.05 s | 0.29 s | 0.43 s | **0.75 s** | 174 MB |
| `x200k` (200k files, each with xattr) | 200,001 | 0.05 s | 0.29 s | 0.50 s | **0.84 s** | 182 MB |
| `d200k` (200k empty dirs) | 200,001 | 0.10 s | 0.32 s | 0.61 s | **0.98 s** | 173 MB |

Single-file incremental change on `m1` (1,000,008 entries, `change_benchmark.sh`): `patch = 3.5-14.1 ms`,
`incr.ui = 14.4-25.1 ms` (`view = 0.4-0.6 ms`, listing `mem = 75.3 MB`), total **~18-36 ms**.
Quick-filtering `m1` (1,000,008 entries, median of 5 runs): `Beginning` **32.9 ms**, `Fuzzy` **40.2 ms**,
`Anywhere` **42.4 ms**.

## Uncached I/O & cold-tree benchmarks (`F_NOCACHE`)

macOS does not provide a non-root `F_NOCACHE` flag for directory metadata enumeration
(`getattrlistbulk`), so the 1M-entry directory table above uses warm APFS catalog cache. For file
data I/O, compression, viewer search, and cold directory sizing, we isolate storage and algorithmic
performance explicitly by writing & reading test data with `F_NOCACHE` (+ `F_FULLFSYNC` on fixture
creation), reversing execution order (new implementation first on independent A/B trees), and
measuring an unvisited macOS SDK framework tree (`Apple M5 Ultra, 96 GB, macOS 27.2.1`, 2.0.2 build
4692):

| workload | uncached / cold (`F_NOCACHE` / 1st pass) | warm / baseline comparison |
|---|---:|---:|
| `CopyingJob` 256 MiB byte copy (`disable_system_caches = true`) | **189.4 ms** (`1,352 MiB/s`) | 25.9 ms (`9,884 MiB/s` DRAM cache) |
| `CopyingJob` 256 MiB staged atomic overwrite (`.nc.tmp.*` + `rename`) | **177.6 ms** (`1,442 MiB/s`) | 0.42 ms (same-volume APFS clone) |
| `CopyingJob` 256 MiB verified copy (`F_FULLFSYNC` + readback hash) | **369.2 ms** (`693 MiB/s`) | — |
| `CopyingJob` 2,000 × 4 KiB byte copy (`F_NOCACHE`) | **347.9 ms** (`5,749 files/s`) | 158.5 ms (`12,616 files/s` warm) |
| `CopyingJob` 2,000 × 4 KiB atomic overwrite (clone / byte + `rename`) | **304.0 ms** (`6,580/s`) / **478.3 ms** (`4,181/s`) | — |
| `SearchInFile` 256 MiB realistic source (2 MiB window, ASCII CS) | **115.8 ms** (`2,211 MiB/s`) | 92.8 ms (`2,758 MiB/s` warm) |
| `SearchInFile` 256 MiB realistic source (2 MiB window, ASCII CI) | **167.4 ms** (`1,529 MiB/s`) | 129.7 ms (`1,974 MiB/s` warm) |
| `SearchInFile` 256 MiB realistic source (Unicode UTF-16 fallback) | **359.9 ms** (`711 MiB/s`) | 312.7 ms (`819 MiB/s` warm) |
| `CompressionJob` 2,000 source files (32 MiB cold) — `TAR.ZST` (L3 MT) | **60.9 ms** (`526 MiB/s`, 2.88 MiB) | `ZIP` (L5): 471.9 ms (`68 MiB/s`, 4.06 MiB) |
| `CalculateDirectorySize` unvisited macOS SDK Frameworks (13,291 items / 2,278 dirs) | **48.2 ms** cold 1st pass | 28.8 ms warm median vs 78.8 ms serial `lstat` (2.74×) |
| `CalculateDirectorySize` independent A/B 20k-file trees (new first) | **9.78 ms** vs 50.21 ms serial (5.13×) | 9.45 ms vs 47.00 ms warm median (4.97×) |
| `Tags::ReadTags(path)` independent A/B 5,000 files (new first) | **13.89 ms** vs 46.74 ms `open+close` (3.37×) | 13.19 ms vs 49.70 ms warm median (3.77×) |

`open_benchmark.sh` still reports the baseline/loaded physical footprint; for very large streaming
listings its `tail` may not include the final `stream` line - look for the line whose `n` equals
the entry count when parsing the log by hand.

