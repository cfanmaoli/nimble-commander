[![Build and Test](https://github.com/cfanmaoli/nimble-commander/actions/workflows/build.yml/badge.svg)](https://github.com/cfanmaoli/nimble-commander/actions/workflows/build.yml)

# NC Fork

[**English**](README.md) | [简体中文](README.zh-Hans.md)

NC Fork is a community-maintained fork of
[Nimble Commander](https://github.com/mikekazakov/nimble-commander) — a free dual-pane file manager
for macOS focused on speed, keyboard-driven navigation and flexibility.

Upstream development stopped after the 1.9.0 release, so this fork continues from that point.
Starting with **2.1.0**, the project was renamed from **Nimble Commander-Fork** to **NC Fork** (with
a new Bundle ID `io.github.cfanmaoli.NCFork` and a redesigned native macOS app icon) so it is easier
to read in menus and can coexist side by side with the original app. Existing settings under
`~/Library/Application Support/Nimble Commander-Fork` are migrated automatically on first launch.

The project website, with downloads and release notes, is
[cfanmaoli.github.io/nc-website](https://cfanmaoli.github.io/nc-website/).

![](Docs/nc.png)

## What this fork changes

- **Synchronize Folders** — `Command > Synchronize Folders…` provides a Total Commander-style
  dual-pane folder sync dialog with asymmetric mode, subdirectory traversal, optional content
  comparison, date-ignore, direction filters, directory/filter history, and queued background sync.
- **System Integration** — set NC Fork as macOS's default folder handler and/or default file viewer
  directly from *Settings → General*, with safe one-click restore.
- **Unified Command & Folder Palette** — press `⌘P` for fuzzy command search, `⌃⌘P` for Spotlight
  folder jumps, and `Esc` for a fast asynchronous *Open With* picker.
- **Modern `libghostty-vt` Terminal** — opposite-panel overlay terminal powered by `libghostty-vt`
  with truecolor (`COLORTERM=truecolor`), CJK IME (`NSTextInputClient`), and smooth mouse/wheel
  support.
- **Transactional Archive Editing & OpenSSH SFTP** — edit local ZIP, TAR, and unencrypted 7z
  archives directly inside panels (with zero-recompression ZIP updates), and connect over SFTP using
  the system OpenSSH client.
- **Modernized Settings & 18 Audited Themes** — sidebar Settings window with grouped cards and live
  search, plus 18 WCAG-audited themes (Light, Dark, Classic, Solarized, Nord, Dracula, Gruvbox, One
  Dark, Tokyo Night, Catppuccin, GitHub, Rosé Pine, Monokai) with synchronized titlebar appearance
  and one-click reset.
- **Apple Silicon only** — the app and its bundled Sparkle framework are built for arm64 only;
  Intel support was dropped (requires macOS 13 Ventura or later).
- **Language packs** — the app ships English and Simplified Chinese only; translations for other
  languages are collected in [nc-language](https://github.com/cfanmaoli/nc-language) and can be
  imported at any time. *Settings → Language* switches between the built-in languages and imported
  packs, and can export the current strings as JSON — no Xcode, rebuild or re-sign needed.
  See [Tools/language-packs.md](Tools/language-packs.md).
- **Flat view** — `View > Flat View` (`Option + Command + B`) lists the entire subtree of the
  current directory in one panel, so a deep folder tree can be worked with without navigating in
  and out.
- **Trash browsing & Put Back** — browse `~/.Trash` and per-volume trashes
  (`/Volumes/*/.Trashes/<uid>`) and put items back to their original locations.
- **Optional RAR support** — RAR archives are read through libarchive out of the box. If you need
  full RAR support (solid archives, encrypted headers and payloads, multi-volume sets), install the
  separate [ncrar-helper.app](https://github.com/cfanmaoli/ncrar-helper/releases) component: it is
  an independent program whose own code is MIT-licensed, while the UnRAR sources it bundles remain
  under the UnRAR license — the application itself still contains no proprietary code. Enable it in
  *Settings → Compression*, which also shows whether it is installed and which version it is.
  See [Docs/RarSupport.md](Docs/RarSupport.md).
- **Compression preferences** — the archive format (zip, 7z, tar), the algorithm and the level used
  by the compress dialog are configurable in *Settings → Compression*.
- **QuickLook folder brief info & quality-of-life fixes** — Space on a folder displays instant
  summary info and async size calculation; Shift-drag shields against accidental subfolder drops;
  cancellable archive scans, pinyin-initial & regex quick filtering, mouse back/forward navigation,
  and a privileged helper that works with locally signed builds.


## Performance with huge directories

The fork also carries a set of changes aimed at directories with hundreds of thousands of entries
(a million-entry directory is the benchmark). [Docs/Performance.md](Docs/Performance.md) has the
engineering reasoning; [Scripts/perf/README.md](Scripts/perf/README.md) has the current
measurements. The short version:

| | before | now |
|---|---|---|
| first paint of a 1M-entry directory | ~2.2 s | **~0.47 s** (4,096 rows on screen, `ui` ~3–4 ms; the rest streams in) |
| a single change in a 1M-entry directory | 2.4 s (a full reload with the default view options) | **~18–36 ms** (off-main path-level FSEvents + incremental listing patch, `view` ~0.5 ms) |
| opening a 1M-entry directory completely | ~5.7 s of CPU | **~2.75 s wall**, of which 1.98 s is the kernel enumeration |
| quick filtering a 1M-entry directory (ASCII / Fuzzy) | multi-second `NSString` scan | **~33–42 ms** (zero-allocation UTF-8 arena fast path) |
| physical footprint, 1M entries | ~650 MB | **~406 MB** (the listing itself is 75.3 MB) |

These numbers were re-measured on 2.0.2 (build 4692) with an Apple M5 Ultra, 96 GB, macOS 27.2.1, a
1M-file directory on an external APFS volume and a warm file cache. Bulk Finder-tag prefetching is
capped at 20,000 entries (like localized display names), so a 200k-file directory whose files all
carry an extended attribute now opens in **0.84 s** (compared with **0.75 s** without xattrs);
[Scripts/perf/README.md](Scripts/perf/README.md) has the details and the other test datasets.

### Uncached I/O & cold-tree measurements (`F_NOCACHE`)

Because macOS caches recently touched files in RAM, the operations below were also measured with
`F_NOCACHE` enabled on both source creation and benchmark I/O (bypassing the OS page cache to hit
NVMe storage directly), alongside a cold first-pass walk of an unvisited macOS SDK tree:

| workload (uncached / cold) | measured (2.0.2, build 4692) |
|---|---|
| 256 MiB file byte copy (`F_NOCACHE` read & write) | **189 ms** (**1,352 MiB/s**) |
| 256 MiB atomic staged overwrite (`.nc.tmp.*` + `rename`, `F_NOCACHE`) | **178 ms** (**1,442 MiB/s**) |
| 256 MiB verified copy (`F_FULLFSYNC` + full readback hash, `F_NOCACHE`) | **369 ms** (**693 MiB/s**) |
| 2,000 × 4 KiB small files (`F_NOCACHE`) — byte copy / atomic clone overwrite | **348 ms** (`5,749/s`) / **304 ms** (`6,580/s`) |
| 256 MiB F3 viewer search (`F_NOCACHE`, 2 MiB window) — ASCII CS / CI vs UTF-16 | **116 ms** (`2,211 MiB/s`) / **167 ms** (`1,529 MiB/s`) vs 360 ms (`711 MiB/s`) |
| 2,000 source files (32 MiB cold) compression — `TAR.ZST` (MT) vs `ZIP` (L5) | **61 ms** (`526 MiB/s`, 2.88 MiB) vs 472 ms (`68 MiB/s`, 4.06 MiB) |
| Cold first-pass `CalculateDirectorySize` (macOS SDK Frameworks, 13,291 items / 2,278 dirs) | **48.2 ms** cold (28.8 ms warm vs 78.8 ms serial `lstat`) |

The flat view and the find-files dialog have their own fast paths (a column-oriented tree scan and
parallel filename/content searches); they are described, with measurements, in
[Docs/VFS-Peel-Evaluation.md](Docs/VFS-Peel-Evaluation.md).
## Building from source

See [Docs/Building.md](Docs/Building.md). The bundled libraries are precompiled; the app links
their arm64 slices. Run `3rd_Party/bootstrap.sh` to rebuild them from their sources.

## Documentation

The user guide lives in [Docs/Help.md](Docs/Help.md) ([简体中文版](Docs/Help.zh-Hans.md)).

## Changelog

Details about each released version can be found in [WHATS_NEW.md](WHATS_NEW.md).

## Contributing

Contributions, bug reports and translations are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).
The fork itself is written by DeepSeek under continuous human supervision and review.

## License

NC Fork is distributed under the GNU General Public License version 3.
Copyright (C) 2013-2026 Michael Kazakov, and the NC Fork contributors for their changes.

The optional RAR support component (`ncrar-helper.app`) is a separate program: its own code is
MIT-licensed and the UnRAR sources it bundles are distributed under the UnRAR license by RARLAB. It
is not part of this application and is not covered by the GPLv3.
