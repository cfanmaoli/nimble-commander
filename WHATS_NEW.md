# What's New in NC Fork

## Version 2.1.2 (2 Jan 2027)

### Features
- **Native CSV/TSV Table Viewer (`ViewMode::Table`, `⌘5`)**: Added a streaming C++23 + ARM64 NEON CSV/TSV parser and 64-row sparse checkpoint indexer paired with a native AppKit CoreText 2D virtualized grid and dual floating scrollbars. Automatically opens `.csv`, `.tsv`, and `.tab` in Table mode (respecting `viewer.quickLookPreferredExtensions`), auto-detects delimiters (`,`, `\t`, `;`, `|`), headers, and encodings (UTF-8 / BOM, GB18030/GBK, native 2-byte UTF-16LE/BE, Windows-1252, Shift-JIS, ISO-8859-1), and supports frozen header/gutter, optional Freeze Col 1, numeric-aware column sorting, column resize & double-click auto-fit, cell/range selection & TSV/CSV copy, an auto-shown bottom detail bar for truncated/multiline cells, live row filtering, `⌘F` streaming `nc-ripgrep` cell search with in-cell match highlights, and `⌘L` GoTo Row/Percentage.
- **Multi-Tab File Collector Overlay**: Added an opposite-panel File Collector shelf supporting multiple named tabs, horizontal tab scrolling with edge fades and overflow menu, panel quick-filter integration, double-click/Return to open or launch files and `.app` packages via `NSWorkspace`, open whitelisted archives as VFS in the opposite panel, or enter folders in the opposite panel (`⇧↩` to reveal), Spacebar floating preview integration, drag-out copy/move (`⌘`-drag), cross-tab dragging, undo support, and direct streaming `yyjson` + 256 KiB buffered atomic persistence (cutting peak RAM on 100 MB / 1M-item collections from 1.3 GB to ~410 MB).
- **Configurable External Terminal & "Open in Terminal"**: Added *Settings → Terminal → External Terminal* (`terminal.externalTerminalPath`) with automatic discovery of installed terminal apps (macOS Terminal, iTerm2, Ghostty, Warp, WezTerm, Kitty, Alacritty, Rio, Tabby, Hyper) plus a custom `.app` picker, and added `Open in Terminal` (`Open in <App>`) across panel context menus, path bar breadcrumbs, File Collector, `⌃⌘P` Panel Folder Palette, and `File → Open in Terminal`.
- **Inline Editable Path Bar & Overflowing Tab Bar**: Click the panel path bar to edit and jump to paths inline; upgraded the panel tab bar with horizontal scrolling, edge fades, an overflow menu, centralized hover tracking, and reliable rapid tab closing when tabs overflow.
- **Dedicated Viewer Settings & Unified Floating Preview**: Consolidated preview and mode-routing options into a dedicated *Settings → Viewer* page with improved buffer/xattr hints and polished Simplified Chinese copy; unified floating preview windows with `NCPanelQLOverlay`.
- **Scoped Hotkey Conflict Detection**: Added scope-aware hotkey conflict detection (Global, Viewer-focused, Command Palette), reserved `⌘W` in Settings, and aligned displayed shortcuts with live bindings.

### Performance & Architecture
- **Startup & First-Frame Latency Reduction**: Eliminated pre-main static initializers, deferred Sparkle, `UNUserNotificationCenter`, and `NSUpdateDynamicServices()` post-launch, constructed `ThemesManager` once with live system appearance, avoided manifest parsing for built-in language overrides, async-enriched local mounts & APFS firmlinks off the main thread, added singleflight + parallel `DisplayNamesCache` lookups, added 32/64/256 px icon pre-materialization, lazily built hidden PathBar TextKit subviews, and warmed `FileCollectorStorage` asynchronously (~284 ms median cold launch).
- **Full-Stack Performance Overhaul (Foundation, VFS, Operations, Panel, Viewer, Terminal & Build)**:
  - Switched Release builds from `-Os` to `-O2`, with `-O3` on compute modules (`Base`, `Panel`, `Term`, `Utility`, `VFS`, `Viewer`).
  - Accelerated `Base`/`Utility`/`Config` (`os_unfair_lock`, cached `CFDateFormatter` & day-bounds in `AdaptiveDateFormatting`, ASCII fast paths, NEON UTF-8); added direct random-access/streaming ZIP (Store/Deflate with LFH + CRC32 verification) and uncompressed TAR reads, faster `ZipFastRewriter`, and parallel directory sizing in `VFS`.
  - Added `getattrlistbulk` native scanning, open-FD `fgetattrlist` hints, `clonefileat` APFS volume-group guards, double-buffered SHA-256 copy verification, and safe `O_NOFOLLOW` parallel leaf `unlinkat` in `DeletionJob` (with automatic serial fallback).
  - Migrated List (`Name`, `Size`, `Tags`, `Extension`, `DateTime`) and Brief views to 120Hz CoreText `CTLine` rendering; added Schwartzian prefix-key sorting plus OS-exact CJK/Unicode `CaseSensitive`/`CaseInsensitive` comparators (4.5×–7.3× faster, 0 mismatches vs `CFStringCompare`), off-main `PreparePatch`, shared `MonospaceGlyphAtlas` (`CTFontDrawGlyphs`) across `HexModeView` & `TextModeView` with async Hex prefetch, and 60Hz partial terminal redraws.
- **Unified `nc-ripgrep` Engine & Concurrency Hardening**: Consolidated `Highlighter` and `PanelDataFilter` onto `nc-ripgrep` (with ARM64 NEON Teddy/memchr prefilters), removed dead modules and outdated single-pane documentation, hardened `ShellTask`/`SingleTask` post-fork async-signal safety, `KillAndReap`, `FSEventsFileUpdateImpl`, `IconRepositoryImpl`, `NativeFSManagerImpl` volume-identity validation, `BulkAttrCursor` bounds, and `ArchiveInspection` bomb limits with streaming RAR inspection; slimmed `clang-tidy` to bug/safety/perf checks with zero full-repo LLVM 23 warnings.

### Fixes & Packaging
- **External Drag-and-Drop & Finder Integration**: Published 1-to-1 file URL `NSDraggingItems` for external apps such as Movist, fixed Finder drags, read-only/promised drops, remote URL guards, and bypassed `NSFileViewer` redirection for in-app "Reveal in Finder".
- **Viewer, Terminal, Panel, Preview & AppKit Stability**: Fixed Hex Viewer cross-window copy truncation, continuation-byte selection assertions, EOF/partial-row scrolling, sync scroll-delta accounting, drag clamping, and viewport anchor stability; fixed `TextModeFrame` highlighting lifetime safety, `Viewer/Highlighting` cancellation dispatch order, `NCTermView` offscreen `visibleRect` clamping, Archive deferred remote scans and truncated-archive sync, `Option+Left/Right` word movement and first-prompt `cd` races in the integrated terminal; unified the live-observed archive extension whitelist across File Panels and File Collector (adding `tgz`, `tbz`, `tbz2`, `txz`, `tzst`); fixed List View trailing blank column on relaunch/resize and primary-column auto-shrinking so newly added columns appear immediately in the header bar; fixed `PanelData::InstallLoad` QuickSearch filter reset, `NativeHost` rename/trash volume cache invalidation, `QLThumbnailsCache` symlink stat hints, Find Files `^G`/Escape handling, stale secondary menu shortcut dispatch, Gallery QuickLook unmount hiding, `Highlighter.xpc`/Sparkle nested signing, Xcode build-number `inputPaths`, and achieved 100% Simplified Chinese localization coverage across all 1,671 strings.

This build is signed with an Apple Development certificate (team 359W39ZS37) and is not notarised. On the first launch allow it in System Settings → Privacy & Security ("Open Anyway"), or remove the quarantine attribute (`xattr -dr com.apple.quarantine "/Applications/NC Fork.app"`) after verifying the published SHA256. Administrator Mode works: the privileged helper is signed with the same certificate.

## Version 2.1.1a (21 Dec 2026)

A follow-up patch release to 2.1.1 with coordinated pasteboard/drop reads, sandboxed external reveal fixes, and a terminal PTY drain race fix.

### Fixes
- **Coordinated File Reads for Pasted & Dropped Files** (contributed by `@meichengg` in #20, refined in #21): Uses `NSFileCoordinator` during copy preflight so files and folders pasted or dragged from apps that publish empty placeholders (e.g. RDP clients such as Royal TSX / FreeRDP) transfer their real contents instead of 0-byte placeholders, with cancellation support, adaptive batching (up to 256 items), and zero overhead for in-app copy/paste (`NSPasteboardNameGeneral` is tracked separately from macOS Services pasteboards).
- **External `NSFileViewer` ("Show in Finder") Reveal from Sandboxed Apps** (#21): Declared `public.item` (`Viewer` / `None`) in `Info.plist` so sandboxed apps (e.g. Keka) can reveal files without `-10820` (`kLSAppDoesNotClaimTypeErr`) or polluting Open With. Added `'misc'/'mvis'` Apple Event handling, fixed cold-launch reveal drain ordering, normalized trailing slashes and excluded macOS packages in `ServicesHandler`, deminiaturized and activated windows on external reveal, and re-registered with Launch Services when enabling default file viewer.
- **Integrated Terminal PTY Exit Drain Race** (#21): Drained remaining buffered PTY master output in `ShellTask::OnShellDied()` before cancelling the read dispatch source so output from fast-exiting shells is never lost.

This build is signed with an Apple Development certificate (team 359W39ZS37) and is not notarised. On the first launch allow it in System Settings → Privacy & Security ("Open Anyway"), or remove the quarantine attribute (`xattr -dr com.apple.quarantine "/Applications/NC Fork.app"`) after verifying the published SHA256. Administrator Mode works: the privileged helper is signed with the same certificate.

## Version 2.1.1 (21 Dec 2026)

### Platform Requirement
- **Minimum macOS Raised to 14.0 Sonoma**: Dropped macOS 13 Ventura support and removed `libcxxbackport`; rebuilt bundled libraries (`z`, `lzo`, `OpenSSL`, `nc-ripgrep`, `tree-sitter`) targeting macOS 14.0 with hardened flags and enabled Release binary stripping.

### Features
- **Tree-sitter Syntax Highlighting & `nc-ripgrep` Search**: Migrated Viewer syntax highlighting to Tree-sitter (18 semantic tokens across tuned Light/Dark themes) and integrated `nc-ripgrep` into Find Files and Viewer search, replacing `lexilla`, `abseil`, `re2`, `rapidjson` (migrated to `yyjson 0.13.0`), and `googletest` (unified on Catch2).
- **Built-in Archive Contents Mode (`ViewMode::Archive`)**: Pressing Space or `F3` on supported archives now displays a theme-aware summary header and virtualized scrollable directory tree instead of raw Hex.
- **Modernized Read-Only Hex Viewer**: Refreshed Hex Viewer with semantic colors, byte-offset ruler, and a live Data Inspector.
- **Unified Opposite-Panel Preview & Pinyin Search**: Pressing Space routes through the Internal Viewer with automatic file-type mode selection; added Pinyin initials matching to both the Command Palette (`⌘P` / `⌃⌘P`) and Settings search.
- **Clickable Breadcrumb Path Bar**: Added an interactive breadcrumb path bar to the panel header.

### UI & Visual Consistency
- **100% Programmatic AppKit UI (XIB-Zero)**: Eliminated all remaining XIB files across NimbleCommander, Operations, Panel, CUI, and Viewer, and fixed half-point text blurriness, stuck hover highlights, and the default `⇧⌘G` hotkey conflict (`menu.file.find_previous` now unbound by default).
- **Unified Floating Auto-Fade Scrollbars**: Promoted `OverlayScrollView` / `NCFloatingScrollbar` to `CUI` and unified auto-fading overlay scrollbars (40pt min thumb, 15pt hit strip, 0.5pt outer halo) across panels, Settings, Command Palette, Viewer, and Terminal.
- **Drag & Chrome Polish**: Redesigned file dragging into a compact translucent floating pill anchored below-right of the cursor (displaying the clicked item and a single accent count badge for multi-item drags, suppressing duplicate system red count badges for in-app drags); upgraded tab drag snapshots to Retina `drawingHandler`; unified rounded tinted drop-target highlights and 2pt panel borders across List/Brief/Gallery; switched Left/Right GoTo toolbar buttons to native bordered `NSToolbarItem`s anchored under the buttons; modernized the Dock progress pill, Developer Log window, Batch Rename error tint, adaptive tag-dot strokes, and Viewer search bar shadow/border.

### Architecture, Safety & Stability
- Added `AppServices` DI seam, decoupled `Panel` from `Term`/`Operations`/concrete VFS hosts, promoted `NCAlert` to `CUI`, introduced atomic `CurrentTheme` snapshots, unified `BulkAttrCursor` and `NCQuickLookPreviewCoordinator`, hid raw XPC and `libghostty-vt` headers from public APIs, hardened `nc-ripgrep` panic unwinding, and resolved concurrency, QuickLook, Viewer XPC, and LLVM 23 `clang-tidy` issues.

This build is signed with an Apple Development certificate (team 359W39ZS37) and is not notarised. On the first launch allow it in System Settings → Privacy & Security ("Open Anyway"), or remove the quarantine attribute (`xattr -dr com.apple.quarantine "/Applications/NC Fork.app"`) after verifying the published SHA256. Administrator Mode works: the privileged helper is signed with the same certificate.

## Version 2.1.0 (15 Dec 2026)

### Rebranding, New Icon & Smooth Transition
- **Renamed to NC Fork**: The application is now called **NC Fork** (formerly *Nimble Commander-Fork*) with a dedicated Bundle ID (`io.github.cfanmaoli.NCFork`), keeping menus concise and allowing side-by-side installation with the original Nimble Commander.
- **New Native macOS App Icon**: Replaced the legacy `.icns` icon with a layered native Icon Composer `.icon` 3.5" floppy-disk icon supporting macOS Default (Macintosh Platinum), Dark (Obsidian Graphite), and Clear/Tinted Liquid Glass appearances without triggering macOS icon boxing.
- **Automatic Settings Migration**: On first launch, existing preferences, saved tabs, network connections, language packs, and syntax overrides under `~/Library/Application Support/Nimble Commander-Fork` are migrated automatically to `~/Library/Application Support/NC Fork`.
- **Upgrading from 2.0.x**: Because the bundle filename changed to `NC Fork.app`, drag `NC Fork.app` into `/Applications`, launch it to verify your settings migrated, then remove the old `Nimble Commander-Fork.app` and update your Dock pin. Because of the new Bundle ID, macOS will ask once to re-approve Full Disk Access or Admin Mode (`System Settings → General → Login Items & Extensions`) if you use them.

### Features
- **Synchronize Folders**: Added a Total Commander-style folder synchronization window (`Command → Synchronize Folders…`) with asymmetric sync, subdirectory recursion, optional content comparison, date-ignore, direction filters, directory/filter history, and queued background sync.
- **System Integration**: Added controls in *Settings → General* to register NC Fork as the default folder handler and/or default file viewer on macOS, with safe one-click restore.
- **Unified Command & Folder Palette**: Press `⌘P` for fuzzy command search with section navigation, `⌃⌘P` for Spotlight-powered folder jumps, and `Esc` for an asynchronous *Open With* picker.
- **`libghostty-vt` Integrated Terminal**: Replaced the legacy terminal backend with `libghostty-vt 1.0.2` running cleanly in the opposite panel (`⌥⌘O`), adding truecolor (`COLORTERM=truecolor`), CJK IME (`NSTextInputClient`), and smooth mouse/wheel handling.
- **Transactional Archive Editing & OpenSSH SFTP**: Edit local ZIP, TAR, and unencrypted 7z archives directly inside panels (with a zero-recompression ZIP fast path); SFTP now runs over the system OpenSSH client, and network shares support custom ports.
- **Panel Productivity**: Pressing Space on a folder displays instant brief info and async size calculation in the opposite panel; holding Shift while dragging shields against accidental subfolder drops; directory rename now supports *Keep Both*; external paths can open in a configurable tab or window.

### UI & Defaults
- **Modernized Settings Window**: Redesigned Preferences into a modern sidebar-driven Settings window with grouped cards and live search, and fixed first-open blank hotkeys and column layout glitches.
- **18 WCAG-Audited Themes & Titlebar Sync**: Re-tuned all 18 bundled themes for crisp Light and Dark contrast, synchronized window titlebar appearance with the active theme, and added a one-click *Revert All Themes* option.
- **Cleaner Out-of-the-Box Defaults**: Fresh installs now default to a clean 3-column List view (`Name`, `Size`, `Date Modified`), adaptive human-readable sizes (`2.5 MB` / `2.48 MB`), hidden files off, UTF-8 viewer fallback, `/bin/zsh` custom shell fallback, and a modernized toolbar operations status view (`NCOpsPoolView`). Also removed the legacy `View → Panels Position` menu and cleaned up unused config keys.

### Performance, Safety & Stability
- **Large-Directory & Selection Responsiveness**: Eliminated UI freezes on 20k+ item selections, moved FSEvents and Finder tag reading off the main thread without opening FDs, added a LIFO icon pipeline, stateless native viewer reads, a persistent XPC syntax highlighter, zero-allocation ASCII fuzzy quick-search, parallel bulk directory sizing, and a memory-aware directory cache.
- **Data Safety & Concurrency Hardening**: Added atomic staged file overwrites, cross-volume move durability, safe batch-rename rollback reporting, hardened RoutedIO XPC/helper lifecycle, and resolved dozens of deadlocks, teardown races, and AppKit background-dealloc issues verified under ASAN and LLVM 23 `clang-tidy`.

This build is signed with an Apple Development certificate (team 359W39ZS37) and is not notarised. On the first launch allow it in System Settings → Privacy & Security ("Open Anyway"), or remove the quarantine attribute (`xattr -dr com.apple.quarantine "/Applications/NC Fork.app"`) after verifying the published SHA256. Administrator Mode works: the privileged helper is signed with the same certificate.

## Version 2.0.2 (30 Nov 2026)

### Large-Directory Performance & Memory
- Stored `VFSListing` filenames in a single contiguous NUL-terminated arena with zero-copy
  `string_view` access and bulk `memcpy` patching, substantially lowering memory footprint and
  incremental patch time in million-entry directories.
- Pipelined directory enumeration and off-main-thread index merging (`StreamingMergePipeline`), added
  an ASCII fast path for natural sorting, and preserved sparse attributes (symlinks, display names,
  Finder tags, add times) on the fast patch path.
- Added an FSEvents-backed LRU listing cache for large directories (50,000+ entries) that catches up
  incrementally on revisit, including immediate tracking of VFS file writes and case-insensitive
  APFS rename deduplication.
- Added batched `getattrlistbulk` RPC to `PrivilegedIOHelperV3` (protocol v4) for Admin Mode
  directories and bounded-parallel `fstatat` streaming on non-bulk filesystems.

### Stability & Correctness
- Fixed a `SIGABRT` crash when `stderr` writes failed inside `noexcept` main-queue wrappers and
  scope guards, and closed streaming/incremental refresh races in `PanelController`.
- Fixed a teardown use-after-free race between `Job::Execute()` and `Operation::Wait()` where a
  waiter could destroy the operation while the job thread was still reading its post-execution
  callback.
- Replaced lossy 32-bit timestamp clamping in `VFSListing` with adaptive 32/64-bit time columns so
  timestamps before 1901 and after 2038 are preserved and sorted accurately without bloating normal
  directories.
- Fixed direct-first RoutedIO helper bypass on directories missing `X_OK` (e.g. `0444`), corrected
  symlink `ctime`/`atime` and `errno` reporting in `LStatByPath`, and ensured synchronous streaming
  loads install immediately on the main queue.

## Version 2.0.1 (27 Nov 2026)

### Admin Mode & Privileged Helper
- Automatically unloads (`launchctl bootout`) any leftover legacy `SMJobBless` V2 daemon once the
  `SMAppService` V3 helper activates, and validates the running helper's protocol version and bundle
  path so outdated instances are cleanly replaced.
- Fixed an `SMAppService` re-registration race with `backgroundtaskmanagementd` by trying direct
  registration first when `launchd` has not bootstrapped the job and spacing out retries after
  `unregister`.

### Trash & Documentation
- Removed the built-in Empty Trash command (`Command > Empty Trash…`); emptying the Trash is
  intentionally left to the macOS system Trash, while `Move To Trash`, `Go > Trash`, and `Put Back`
  remain available.
- Audited and updated `Docs/Help.md` for 2.0+ accuracy and added a Simplified Chinese user guide
  (`Docs/Help.zh-Hans.md`).

## Version 2.0 (27 Nov 2026)

### Platform and architecture
- The minimum supported macOS is now 13 Ventura.
- The unused x86_64 slice was removed from the bundled Sparkle framework.

### Performance and navigation
- Navigation now interrupts an in-progress streaming directory load at the next fetch batch
  (including Admin Mode `readdir` scans), instead of making you wait for a huge directory to finish
  enumerating.
- The list viewport stays anchored during append-only streaming updates, and partially streamed
  directories are marked as incomplete instead of silently dropping entries.
- Empty directories now stream cleanly when the `..` entry is hidden, and pressing Enter on `..`
  no longer bounces back to the current directory.
- Image-heavy directories decode thumbnails up to 64 MiB directly via ImageIO at their true aspect
  ratio (aspect-fitted in List, Brief and Gallery views) and populate the memory thumbnail cache.

### Modern APIs and cleanup
- Removed LetsMove and the deprecated AuthorizationExecuteWithPrivileges path used when the app
  was launched outside /Applications.
- Removed MD2/MD4/MD5; copy verification (including empty files) and temporary-file change
  detection use SHA-256, and verification mismatches now stop the operation instead of reporting
  success.
- Migrated the LaunchServices UTType C API to UniformTypeIdentifiers.
- Replaced QLThumbnailImageCreate with QuickLookThumbnailing and made thumbnail production fully
  asynchronous with bounded waits and immediate teardown cancellation so closing a panel never
  stalls the UI.
- Removed the unsupported Finder-favorites importer based on LSSharedFileListFavoriteItems.
- Removed Carbon keycode dependencies except for the isolated TIS/UCKeyTranslate translator.
- Pinned pstld and rapidjson and replaced std::regex/rand() in small utility paths.
- Replaced deprecated per-service sharing enumeration with the system sharing picker anchored to
  the selected row, and removed the keyboard shortcut from Empty Trash while highlighting
  Option-Delete Permanently in red.
- Migrated Admin Mode's privileged helper daemon from deprecated `SMJobBless` to `SMAppService`
  (`Contents/Library/LaunchDaemons/info.filesmanager.Files.PrivilegedIOHelperV3.plist`), running
  on demand from inside the application bundle with guided System Settings approval and automatic
  cleanup of legacy `SMJobBless` helper files.
- Switched the Help menu action to open the online user guide (`Docs/Help.md`) in the default
  browser instead of bundling `Help.pdf` inside the app.

### Reliability
- Promise file writes now complete exactly once and release their operation cleanly after the job
  thread exits, with no UAF or reference-cycle leak.
- Security-scoped drag-in URLs remain valid for the whole copy, and APFS clones / cancellable
  copy scans are supported.
- Directory and file FSEvents watchers keep their context alive and invalidate synchronously on
  the main thread; listing restores and panel loads are guarded by navigation epochs.
- Fixed Admin Mode `stat` access/change timestamp mapping and duplicate unlink cleanup on stopped
  compression jobs.
- Admin Mode now tries direct POSIX I/O first and escalates to the privileged helper only on
  `EACCES`/`EPERM`, keeping files in TCC-protected folders and on removable volumes (including RAR
  and other archives) accessible without requiring Full Disk Access.
- Settings import applies atomically after revalidation and handles cleanup failures cleanly.
- Nightly publishing is gated by integration tests; release builds require a clean tagged tree and
  verified team signing, and `update_appcast.py` supports two-component release tags (`v2.0`).

This build is signed with the maintainer's Apple Development identity (team 359W39ZS37), so
Administrator Mode works; it is not notarised.

## Version 1.9.3c (20 Nov 2026)

### Language export fixed
- Exporting the current language now produces complete files for the base language and for
  imported language packs. Previously an English export left 1346 of 1488 translations empty and
  wrote Interface Builder object identifiers instead of the English source for 934 entries, while
  exporting an active pack silently exported the system language under the pack's code.
- Format conversions are protected while translating and validated afterwards; the exported
  `baseLanguage` is always `en` and a pack keeps its own display name.

### Refreshed translations
- The 92 packs in [nc-language](https://github.com/cfanmaoli/nc-language) were regenerated from the
  1.9.3b English reference (1488 entries). Product names such as "Nimble Commander-Fork" are kept
  verbatim, and plural/format entries are import-safe.
- The Japanese and Russian packs were imported as a smoke test: 1419 / 1420 entries, no placeholder
  mismatches.

This build is signed with the maintainer's Apple Development identity (team 359W39ZS37), so
Administrator Mode works; it is not notarised.

## Version 1.9.3b (19 Nov 2026)

### Import settings from the original app
- **Preferences -> General -> "Import Settings:" -> "Import..."** locates the original Nimble
  Commander's data (both the normal Application Support directory and the App Store container),
  validates it, backs up the current settings and imports preferences, saved tabs, network
  connections, language packs and syntax highlighting. The app restarts and applies the staged
  import before loading its configuration, so the saved tabs come back with that launch.

### Fixes
- Compression targets are created exclusively (OF_NoExist / O_EXCL): if the name chosen before the
  source scan is taken by the time the archive is opened, the job picks the next free name instead
  of overwriting the file that appeared there. Failure cleanup only unlinks files the job created.
- Language packs: printf's dynamic width/precision ("%*d", "%.*f") is rejected instead of being
  treated as literal percent signs, so it can no longer bypass argument validation.
- update_appcast.py keys its download cache by the GitHub asset id and verifies the asset digest.
- The fake-helper test no longer leaves the helper lookup cache pointing at a removed bundle - this
  was what failed the nightly CI on machines without an installed helper.
- The Unsigned build scheme now produces the same app and executable name as the release build, so
  local, nightly and release builds share one Application Support directory.

This build is signed with the maintainer's Apple Development identity (team 359W39ZS37), so
Administrator Mode works; it is not notarised.

## Version 1.9.3a (17 Nov 2026)

A follow-up to 1.9.3 with the fixes from the code audit - same features, fewer sharp edges.

### Fixes
- Appended listings are always sorted with the display comparator, so a directory that changes
  while it is being read can no longer misplace names with non-ASCII characters or a different
  display form.
- Emptying the Trash refuses a `.Trashes`/uid chain that leads through a symlink or a mount point,
  and deletes through pinned directory descriptors - a crafted volume can't redirect the deletion
  into an ordinary folder.
- Put Back resolves the destination parent after creating it and re-checks that the real path stays
  outside the Trash.
- The volume-unmount handler and background watch registration no longer deadlock: the event stream
  is created without a synchronous hop to the main thread.
- The optional ncrar-helper is asked which protocol it speaks, gets bounded list/link/read timeouts
  and starts without the application's inherited file descriptors; a helper that fails falls back
  to the libarchive reader.
- Compression setup failures release the archive object and remove the half-written file.
- Imported language packs are validated by argument position and exact conversion type: a literal
  `%` in the text no longer makes valid translations get skipped, while `%n`, a wrong argument
  index or a type change is still refused.
- The NonMAS build is signed with the maintainer's Apple Development identity (team 359W39ZS37),
  so a locally packaged release can use Administrator Mode. Public distribution still needs a
  Developer ID certificate and notarisation.

## Version 1.9.3 (14 Nov 2026)

### Optional RAR support
- RAR archives can now be handled by a separate `ncrar-helper.app` component, distributed under the
  UnRAR license: correct listing and extraction of solid archives, encrypted headers and payloads,
  and automatic following of multi-volume sets. The application itself still contains no UnRAR code
  - it starts the helper as a separate program and falls back to libarchive when the component is
  not installed. Download it from the
  [ncrar-helper releases](https://github.com/cfanmaoli/ncrar-helper/releases) and drag it into
  Applications; see `Docs/RarSupport.md`.
- The helper is looked up inside the `ncrar-helper.app` bundle in `~/Applications` or
  `/Applications` on every archive open, so installing or removing it takes effect immediately.

### Under the hood
- The optional lazyDates/lazySizes modes are gone: listings always carry the full attributes again,
  so a million-entry directory costs ~283 MB (it was ~252 MB with the lazy mode on), but the date
  and size columns are always populated and sorting by them never triggers a reload.
- Rebuilt every third-party library with the system toolchain; zlib was updated from 1.3.2 to 1.4
  (fixes a `gzwrite()` buffer overflow, CVE-2026-85091, and several other issues).
- Raised the timeout of the parallel-shell integration test, which had made a nightly run flaky.

## Version 1.9.2 (12 Nov 2026)

### Performance with huge directories
- Opening a directory no longer waits for the whole listing: the first screen appears while the rest is still being read, and the remaining entries are streamed into the panel in batches. A 1,000,000-entry directory paints its first screen in tens of milliseconds instead of seconds.
- The incremental refresh of a huge directory applies the changes in place instead of reloading, and a streaming update no longer jumps back to the first row - the scroll position is kept in the list, brief and gallery presentations.
- The by-name order is reused when the panel is sorted by name, which cuts the per-batch sorting cost.

### Fixes
- Fixed a crash in the incremental listing refresh: after a directory change the append-only patch could pass a past-the-end iterator to `inplace_merge` - the everyday "a hidden file appears next to `..`" case - taking the app down during the FSEvents refresh.
- Fixed a heap-buffer-overflow in the content search when a match ended exactly at the edge of the decoded window; found by the ASAN nightly run.

### Updates
- `Check for Updates` now checks our GitHub releases through a Sparkle feed generated from them; the release DMGs are signed with an EdDSA key whose public half is embedded in the app. Nightly builds are published to a separate channel and are not offered by default.
- Updated third-party libraries: Catch2 3.16.1, fmt 12.2.1, lz4 1.11.1; refreshed rapidjson, pstld and the libc++ backport.

### Under the hood
- The nightly CI workflow publishes the rolling `nightly` pre-release and skips itself when `main` has not moved since the last successful scheduled build.
- Added a local clang-tidy runner (`Scripts/check_tidy_local.sh`).

## Version 1.9.1 (8 Nov 2026)

### Fork
- Forked from Nimble Commander 1.9.0, the last release made by the original author.
- The application is now called Nimble Commander-Fork and is built for Apple Silicon (arm64) only.
- Added language packs: export/import interface strings as JSON and switch languages without rebuilding.
- Added twelve bundled themes: Solarized, Nord, Dracula, Gruvbox, One Dark, Tokyo Night, Catppuccin, GitHub and Monokai.
- Added Trash support: browse the trash of every mounted volume, empty all of them and put items back.
- RAR archives are read through libarchive; no proprietary RAR code is bundled.
- Fixed cancellation of archive scans, added pinyin-initial search and a regular-expression quick filter, and made the privileged helper work with locally signed builds.

### Flat view
- New `View > Flat View` (`Option + Command + B`): lists the whole subtree of the current directory in one panel, so a deep tree can be worked with without navigating in and out.
- The tree is enumerated with a column-oriented scan: the directories of each level are read in parallel and the entries go straight into one listing, without building a listing per directory.
- The flat view is bounded: `filePanel.general.flatViewMaxItems` (default 1,000,000), `flatViewMaxDirectories`, and a wall-clock budget `flatViewMaxSeconds` (default 30). When a limit is hit the panel says so instead of silently dropping entries.
- Cloud-synced directories (`Library/CloudStorage`, `Library/Mobile Documents`) are skipped by default (`flatViewSkipCloudStorage`), because every enumeration there costs a network round trip; opening the flat view inside one of them still scans it.
- `filePanel.general.flatScanStrategy` picks the enumeration strategy (`columnar`, the default, or `composed`); anything that is not a native filesystem always uses the composed path.

### Performance with huge directories
- The first screen of a large directory now appears while the rest is still being read (a 1,000,000-entry directory paints in ~34 ms instead of ~2.2 s).
- A single change in a directory of that size is applied as an incremental listing patch driven by path-level FSEvents: ~40 ms instead of a full 2.4 s reload.
- Enumeration itself dropped from ~5.7 s of CPU to ~2.4 s, of which the kernel enumeration is ~2.2 s.
- Resident memory for a million entries went from ~650 MB to ~283 MB, or ~252 MB with the optional lazy modes (`filePanel.general.lazyDates`, `filePanel.general.lazySizes`), which skip the timestamp and size columns and fill them in for the rows as you scroll.
- The find-files dialog uses parallel search engines for local directories when the filters allow it: ~20x faster filename search and ~9x faster content search than the previous per-entry VFS walk.
- Scrolling a directory that was opened through the preview listing works again.

### Under the hood
- Removed the boost and nlohmann dependencies (56 MB and 936 KB of third-party code) in favour of the standard library, `popen`, `abi::__cxa_demangle` and the already-bundled rapidjson.
- The app no longer links the unit-test frameworks (googletest, gmock); they are linked only into the test bundles that use them.
- Added benchmark scripts in `Scripts/perf/` and the performance notes in `Docs/Performance.md` and `Docs/VFS-Peel-Evaluation.md`.

## Version 1.9.0 (1 Nov 2026)
- Updated for macOS Golden Gate.
- Added Simplified Chinese (zh-Hans) localization.
- Added TOML syntax highlighting.
- Added an option to open large files (>64 MB) directly from VFS locations.
- New action: Create Directory in Opposite Panel (Shift+F7).
- Go To Folder now accepts paths enclosed in quotes.
- Holding Option when opening the context menu now allows to copy an item as a pathname.
- Fixed an issue that caused directories on network shares to take a long time to load.
- Fixed a crash that occurred when using "Open With" on a VFS location.
- Fixed an issue that caused files extracted from ZIP archives to have invalid timestamps.
- Fixed a crash that occurred when opening multiple files at once.
- Fixed a couple of visual glitches.
- Raised the minimum supported macOS version to Monterey.
- Many other internal improvements and minor fixes.

## Version 1.8.0 (19 Dec 2025)
- Updated for macOS Tahoe.
- Added a new presentation mode: Gallery.
- Added support for up to four hotkeys per action.
- Added syntax highlighting for Dart, Diff, Rust, and Zig.
- Added configurable padding between rows in Brief and List modes.
- Added an option to dim secondary columns in List mode.
- Updated the icons in the Settings dialog.
- Improved handling of config files by allowing symlink traversal.
- Allowed external tools to use the %r / %-r placeholders when the panel has no items.
- Extended the application documentation.
- Fixed a bug causing the Go To popup to appear on the wrong screen.
- Fixed an issue in the Find Files dialog where the text search query would sometimes not apply.
- Fixed a bug causing incorrect handling of external tool icons placed on the toolbar.
- Fixed a bug that prevented correct symlink resolution in some archives.
- Fixed a bug causing symlinks to regular files to be compressed incorrectly. 
- Disabled the File Attributes dialog for VFSs that do not support it.
- Reassigned the hotkey for the internal viewer to F3.
- Raised the minimum supported macOS version to Big Sur.
- Removed the Dropbox VFS.
- Many other internal improvements and minor fixes.

## Version 1.7.0 (18 Dec 2024)
- Updated for macOS Sequoia.
- The integrated viewer now provides syntax highlighting using the Lexilla library.
- The integrated viewer no longer uses toolbars; instead, a status bar is used to save space.
- The user guide has been significantly expanded.
- Updated the application icon.
- Added an option for natural collation when sorting filenames.
- Fixed a bug causing unstable ordering of tool icons on the toolbar.
- The "Go To" popup now allows numeric keys to filter items.
- Added a new hotkey: Ctrl+Return to display a context menu.
- Fixed an issue with incomplete FTP transfers.
- Fixed an issue where an overlapped terminal caused the mouse cursor to display the wrong type.
- Fixed a broken Shift+Tilde shortcut.
- Removed the built-in checksum calculation feature.
- Cmd+B now adds the current directory of a panel instead of the path to the currently focused item.
- Fixed an issue where excessive refresh requests during file operations caused incorrect behavior in file panels.
- Numerous small UI polish improvements have been made.

## Version 1.6.1 (23 Jul 2024)
- Improved the security checks in the privileged helper.

## Version 1.6.0 (14 May 2024)
- Nimble Commander-Fork is now completely free and open source.
- Added support for file tags.
- Fixed an issue that could stop directory updates on SMB volumes.
- Fixed an issue where the mouse cursor could navigate to the wrong directory.
- You can now extract files from archives by dragging them into the ".." directory.
- Fixed an issue where file permissions might not be restored correctly after extracting from an archive.
- Fixed a crash when accessing an FTP server.
- Fixed keyboard navigation issues with F1/F2 and Quick Lists pop-ups.
- Fixed a bug preventing correct duplication of a file that's being written to.

## Version 1.5.0 (18 Dec 2023)
- Updated for macOS Sonoma.
- Added support for italic text in the terminal emulator.
- Added support for the DECSCUSR command by the terminal emulator.
- Added full support for 8-bit colours and partial support for 24-bit colours in the terminal emulator.
- Added support for escaping of square brackets in batch renaming: [[ and ]].
- Added support for fuzzy matching in Quick Search.
- Improved the cancellation of panel refreshing.
- Improved the handling of RAR archives.
- Improved the support of complex Unicode symbols by the terminal emulator.
- Improved the arguments parsing for the external tools.
- Fixed the mapping of new the functional keys on M2 laptops.
- Fixed the incorrect behaviour of the hotkey input field.
- Fixed an issue that the overlapped terminal could sometimes stop syncing the current working directory.
- Fix a crash that could happen when dragging from a temporary panel.
- Many other fixes, improvements and optimizations.

## Version 1.4.0 (25 Dec 2022)
- Updated for macOS Ventura.
- Now supports opening compressed non-archived files with these extensions: .bz2, .gz, .lz, .lz4, .lzma, .lzo, .xz, .z, .zst.
- Find Files and (De-)Select by Mask now both support masks based on regular expressions.
- Reformatted the UI of the Find Files dialog to make it more laconic.
- Themes are now following the current macOS appearance, automatically switching between the two selected themes whenever the system-wide appearance changes. That's configurable and can be disabled. By default, the built-in "Light" and "Dark" themes are selected.
- Added two new hotkeys: Shift+Cmd+Left/Right to focus the left/right panel.
- Now scrolling caused by keypresses is instantaneous by default for both Brief and List presentation modes. The "filePanel.presentation.smoothScrolling" config setting controls this behaviour.
- Batch Rename now picks a longest filename to select a range of characters from.
- Improved the robustness of in-place renaming, that fixes the situations when a filesystem change discarded the in-place editor.
- Improved the robustness of the filesystem notifications handling. Now NC tries to rely on system notifications whenever possible but also keeps a backup in case the events don't come.
- Now switching to a Single-Pane mode and then back to Dual-Pane mode preserves the proportion between the panels.
- Fixed an issue with moving items into the ".." directory.
- Fixed a performance degradation when calculating directories sizes in a massive listing.
- Fixed an issue with dragging a file into NC when a Full Disk Access was not granted, which could end up in an error.
- Fixed an issue with incorrect horizontal alignment of a scroller in the Brief presentation mode.
- Fixed the visual glitches in the Dark mode caused by transparency of the List view headers.
- Cmd-Backspace no longer moves an item to Trash when its being renamed via in-place filename editor.
- Fixed a visual glitch of wrongly truncated filenames being when they could fit entirely.
- Fixed an issue with WebDAV that the MOVE request wasn't conforming to the RFC and could fail on some servers.
- Fixed an issue that cloud-based file providers caused huge resources consumption when browsing these directories.
- Improved the consistency of the custom hotkeys handling. Now non-menu actions rely on hotkey characters instead of key codes as previously.
- Fixed an issue with the built-in terminal that is didn't support custom shells that are relative symlinks.
- Fixed a visual glitch when Brief Mode wasn’t displaying items until manually scrolled.
- Fixed a sporadic deadlock in the native VFS happened when setting up listeners to notifications of the filesystem events.
- Fixed a QuickLook crash when switching between some PDF files.
- Fixed a UI crash that could happen when filenames contain newline symbols.
- Many other fixes, improvements and optimizations.

## Version 1.3.0 (16 Oct 2021)
- List view now has the Extension and the Date Accessed columns.
- Items can now be sorted by Date Last Opened a.k.a. "atime".
- Built-in Viewer now does scrolling along a predominant axis only.
- Built-in Viewer can now update its content by Cmd+R or automatically on native filesystems.
- Brief System information now shows additional info in the CPU and the RAM boxes.
- Quick Search no longer handles the Space key by default.
- The Backspace key can now be assigned to any file panel shortcut.
- Batch Rename now supports the [P] and the [G] placeholders for parent and grandparent directory names.
- Batch Rename now supports text processing for the [A] placeholder.
- Now the toolbar tries to resolve full paths for short names of command-line tools to show their icons.
- Move to Trash can now work in Admin Mode.
- Added an option to choose which file operations should be enqueued and which should always start immediately.
- A generic error dialog shown by file operations can now implicitly mark the "Apply to All" checkbox if Shift is pressed.
- Locked items can now be unlocked by file operations.
- Stability of the WebDAV VFS was improved.
- Dropbox VFS now uses short-lived access tokens.
- Fixed a crash when an External Tool asks for a parameter value.
- Fixed a crash when in-place renaming was used in combination with Quick Search.
- Fixed an issue that Quick Search prompt was not updated when a panel was reloaded.
- Fixed an issue that in-place renaming could remove focus from a current panel.
- Fixed an issue with saving the configuration when the Users folder was placed on a non-root volume.
- Fixed an issue with the built-in terminal when a custom shell was a symbolic link.
- Fixed an issue with the inability of PSFS VFS to kill a process.
- Fixed an issue of silent failing to drag an item into an NC window when lacking permissions.
- Fixed a visual glitch with vertical separators when Classic theme was used.
- Fixed a visual glitch of blurred panels after switching between Retina and Non-Retina displays.
- Fixed a freeze in the Batch Rename dialog when renaming a large number of items.
- Many other improvements and optimizations.

## Version 1.2.9 (31 Dec 2020)
- Now contains a universal binary for ARM64 and x86-64.
- Updated for macOS Big Sur.
- Terminal emulator was significantly improved.
- Panel items are now automatically deselected after a file operation.
- Added a new action “Follow Symlink”: Cmd+Right.
- Fixed defaults paths to system applications.
- Fixed support for large directories in Dropbox VFS.
- Now a Deletion operation can be stopped during a scanning phase.
- Now file time representations are updated when a system date changes.
- Preview request now automatically expands a collapsed panel.
- SFTP VFS now supports ED25519 keys.
- FTP VFS now supports Active Mode.
- Numerous other bug fixes and improvements.

## Version 1.2.8 (18 Apr 2020, MAS only)
- Fixed an issue of slow renaming.

## Version 1.2.7 (29 Jan 2020)
- Updated to support macOS Catalina.
- Bugfixes and internal improvements.

## Version 1.2.6 (24 Aug 2019)
- Internal Viewer got a new implementation which is more performant and stable.
- Compress operation now provides an option to protect a target archive with a password.
- Find Files sheet got an option to search for files which do not contain some text.
- New action “Copy Item Directory”: Shift+Alt+Cmd+C.
- QuickLook icons are now generated only for files with extensions conforming to a whitelist of UTIs. By default, this list includes “public.image”, “public.movie” and “public.audio”.
- Popup menus (F1/F2 and quick lists: Cmd+1..5) can now switch to other menus by hitting their hotkeys.
- Dragging items to the Trash now deletes them as expected.
- The in-place renaming editor now flickers less and is more responsive.
- Fixed an issue with incompatible SSH key types.
- Fixed the built-in terminal’s issue of invalid scroll position after switching to file panels and back.
- Fixed an issue with an invalid placing of the Sharing popup.
- Lots of other bugfixes and internal improvements.

## Version 1.2.5 (27 Nov 2018)
- Updated to support macOS Mojave.
- Copy/Move operation can now keep both items when a destination already exists.
- File panels can now restore their saved states synchronously to reduce flicker on window creation.
- Field rename editor now commits an edit when its window loses focus.
- New action: “Close Other Tabs” (Alt+Cmd+W).
- The “+” button on the tab bar now reacts on the right click the same way as on the long press.
- Improved unmounting of APFS volumes. Now NC will eject an underlying physical storage too.
- Lots of bugfixes and internal improvements.
            
## Version 1.2.4 (27 Feb 2018)
- Added an ability to restore recently closed tabs via Shift+Cmd+R hotkey, or via Go->Recently Closed menu or via Plus button on the tab bar.
- Temporary panels are now stored in navigation history.
- Fixed the issue with APFS performance when copying large files.
- Fixed the issue with directories overwriting by moving.
- SFTP now supports falling back to rm+mv when a remote server refuses to perform an overwriting rename command.
- Fixed an issue of reporting an invalid size in temporary panels under certain conditions.
- Quick Search now allows arrow navigation inside matching results when it shows all items.
- Esc button can now return a window from full screen mode.

## Version 1.2.3 (12 Dec 2017)
- Improved UI for hotkeys customization.
- Now supporting Preview as a floating window.
- Selected items now have a highlighted background.
- Added support for dragging panel tabs between left and right sides.
- Sync Panels action now supports cloning of a temporary panel.
- Improved navigation with Alt+Arrows/Shift+Alt+Arrows in controls with filenames.
- Now clicking on a selected tab of a non-active pane will activate it.
- Improved the performance of SFTP operations.
- Fixed the issue with symlinks handling during the Copy operation.
- Fixed the issue with hidden symlinks being shown on certain conditions.
- Fixed the issue with QuickLook failure when the Classic theme is selected.
- Fixed the issue with wrong timestamps after copying to an SMB mount.

## Version 1.2.2 (19 Sep 2017)
- Added a new VFS: WebDAV.
- Made some enhancements for APFS and macOS High Sierra compatibility.
- SFTP now supports changing of file attributes and creation of symbolic links.
- File operations UI has got a much clearer design.
- Added notifications support.
- Made many improvements in drag & drop functionality.
- “Copy As” file operation now focuses the resulting item.
- Progress indicator in Dock is now much easier to read.
- Show Hidden Files shortcut was changed to “Shift+Cmd+.”.
- Fixed the lack of undo/redo when doing an in-place item renaming.
- Fixed the issue with invalid item icons in virtual file systems.

## Version 1.2.1 (29 May 2017)
- Added a new VFS: Dropbox.
- Added support for mounting of network shares.
- Added the network connections management window.
- Added a customizable favorite locations list.
- “Favorites” pop-up now has a section with frequently visited locations.
- Navigation pop-ups now support a quick selection by keyboard typing.
- “Duplicate” command is now accessible via the main menu or via the Cmd+D hotkey.

## Version 1.2.0 (4 Mar 2017)
- General UI overhaul: File panels presentation was rewritten from scratch.
- File panels can now be scrolled without cursor movement.
- Added customizable file panel layouts.
- File columns can now have dynamic width.
- Added a new feature: Themes.
- Added Dark Mode support.
- Sort mode indicator in the top-left corner became a button with a pop-up options list.
- Added the file icon size option: 1x, 2x, or disabled.
- Thumbnail generation now respects HiDPI displays.
- When using Quick Search, the “Show only matching items” option is now selected by default.
- Quick Search now underscores query matches in file names.
- Improved saving and restoring of window states.
- Added cascading of new windows.
- All alert windows can now be controlled with arrow keys.
- Improved drag & drop functionality.
- Fixed the issue with Ctrl+Tab processing.
- Date Added column is now shown in Full view mode.
- Added new hotkeys to scroll the file panel without moving the cursor: Alt+Home, Alt+End, Alt+PageUp, Alt+PageDown.
- Shift+Cmd+C/Alt+Cmd+C now copies file names/paths of all selected items.
- When working with FTP, Cmd+R forces the VFS to reload a directory listing.
- Fixed stability issues with SFTP connections.
- Added support for .xz archives.
- Allowed opening of partially damaged archives.
- Added automatic encoding detection when working with archives.
- Volumes are now properly ejected after being unmounted.
- OS X 10.10 is no longer supported.

## Version 1.1.5 (30 Sep 2016)
- Now the Find Files dialog can peek into archives.
- Made various UI improvements to the Find Files dialog.
- Now Internal Viewer can be shown in a separate window.
- Added support for archive handling on any VFS (that is, in other archives, on network filesystems, etc.).
- Added a startup mode setting for external tools.
- Now the terminal shell can be customized. Three shells are supported: bash, zsh, and [t]csh.
- If the shell was terminated (via exit, ^D, etc.), NC can revive it.
- Assigned “Compress Here” to F9, and “Compress to Opposite Panel” to Shift+F9.
- Now the File Already Exists dialog treats a pressed Shift key as an automatic “Apply to All”.
- Now toolbars can be customized.
- Now consequent Ctrl+F6 hits switch the selection between the filename without the extension, the file extension, and the whole filename.
- Added a new customizable hotkey: “Invert current item selection”.
- Batch Rename: Now source items can be removed via the context menu or by using the backspace key.
- Made many other improvements concerning usability, performance, and stability.

## Version 1.1.4 (30 July 2016)
- MAS-only maintenance update.

## Version 1.1.3 (27 July 2016)
- Added External Tools integration support: Quickly open any application with a variety of parameters based on the current focus/selection/path, etc.
- Added a new option to overwrite older files during a copy or move operation.
- Now External Editors can be used with any virtual file system, and changed files will be uploaded back.
- Added the new ⇧⌘P shortcut to toggle single-pane or dual-pane mode.
- Now deleting a file with process information in PSFS (Processes List) will kill that process.
- Added access to F1 … F19 buttons regardless of system settings.
- Enabled scripting with AppleScript.
- Now in case of drag & drop within NC, it will check whether the source and target filesystems are the same. Based on that information, NC will choose between moving and copying. Of course, the keyboard modifiers (Ctrl for linking, Alt for copying, Cmd for moving) will be considered, too.
- Added new shortcuts: F9 to compress items in the target panel, and ⇧F9 to compress items in the current panel.
- Fixed the issue with unmountable volumes (for example, USB flash drives that were locked by the built-in terminal and could not be ejected).
- Built-in terminal will no longer produce error messages on USB sticks with FAT32.
- Made some improvements in the handling of symbolic links inside archives.
- Fixed some visual and stability bugs.

## Version 1.1.2 (7 June 2016)
- Changed the application’s title to Nimble Commander-Fork.
- Added basic support for editing remote files.
- Added support for lightweight search with Spotlight.
- Added the new ⌥⌘V shortcut to move item here.
- Added support for remapping the main navigation keys.
- Fixed the problem of connecting to SSH-less SFTP servers.
- Fixed the issue with changing the case when renaming folders.
- Made some improvements in the FindFiles panel’s UI.
- Made lots of other minor fixes and improvements.

## Version 1.1.1 (14 March 2016)
- Added a new editable JSON-based config.
- Added ability to save and restore file panels states.
- Now extension-based sorting follows the case-sensitivity option.
- Now file search shows the current search path.
- Added basic support for encrypted Zip archives.
- Added text selection in the terminal emulator by double- and triple-clicking.
- Added different filenames trimming options.
- Added the ^F6 shortcut to rename an item in place.
- Added the ⌥⌘↩ shortcut to open an item in opposite panel tab.
- Fixed many bugs and did many other improvements.

## Version 1.1.0 (2 December 2015)
- Added ability to display search results as a temporary file panel.
- Added ability to modify the extended attributes (xattr) with the ⌥⌘X hotkey, like usual files.
- Added copy verification with MD5 checksum checking.
- Added quick selection/deselection by extension: ⌥⌘- / ⌥⌘=.
- Added ability to work as NSFileViewer.
- Now Enter opens a file as an archive only if the file has an appropriate extension.
- Fixed many bugs and did many other improvements, including huge code refactoring.
- OS X 10.9 is no longer supported.

## Version 1.0.9 (31 August 2015)
- Added the “overlapped” built-in terminal mode.
- Added the blinking cursor in the terminal.
- Added automatic version update mechanism.
- Added navigation quick lists with ⌘1-⌘5.
- Added support for archiving folders with symlinks.
- Improved drag & drop.
- Improved stability and performance.

## Version 1.0.8 (25 June 2015)
- Added the Batch Rename feature.
- Added an option to hide a scrollbar in the terminal.
- Added the ~ shortcut to go to Home directory.
- Added the / shortcut to go to Root directory.
- Fixed window size changing after switching to terminal or viewer mode.
- Did optimizations and fixed minor bugs.

## Version 1.0.7 (28 April 2015)
- Updated the look in modern presentation mode.
- Now a network connection can have an arbitrary title.
- Now recent network connections are shown in the GoTo pop-up menu.
- Added ability to edit or remove network connections in the Connect To menu by pressing the ⇧ or ⌥ key.
- Updated the Go To Folder sheet with autocomplete.
- Added empty file creation with the ⌥⌘N hotkey.
- OS X 10.8 is no longer supported.
- Fixed bugs and did other improvements.

## Version 1.0.6 (18 February 2015)
- Added support for Zip64 and WARC archives.
- Fixed connectivity issues when using the OS X built-in SFTP server.
- Fixed bugs and did minor improvements.

## Version 1.0.5 (23 January 2015)
- Added ability to save remote connections.
- Added Russian translation.
- Added checking of Trash availability in a volume.
- Now a single backspace is treated as Go to Enclosing Folder.
- Improved stability.
- OS X 10.7 is no longer supported.

## Version 1.0.4 (12 December 2014)
- Added the admin mode (requires OS X 10.10).
- Added support for key-based SFTP authentication.
- Added the “Invert selection” hotkey: ^⌘A.
- Added more tab selection hotkeys: ⇧⌘[ and ⇧⌘].
- Fixed bugs and did other improvements.

## Version 0.6.3 (21 November 2014)
- Added support for tabs.
- Added file size display options.
- Added support for symlinks in archives.
- Improved stability and performance.

## Version 0.6.2 (27 October 2014)
- Updated the application to be compatible with OS X Yosemite.
- Added file checksum calculation.
- Added history in the Find Files sheet.
- Improved drag & drop.
- Added the “New folder” hotkey: ⇧⌘N.
- Added the “New folder with items” hotkey: ^⌘N.
- Now the space key opens preview.
- Now the bundles preview works with archives/FTP/SFTP.
- Fixed bugs.

## Version 0.6.1 (6 September 2014)
- Added support for SFTP.
- Added simplified quick search and files selecting by mask.
- Improved stability and performance.

## Version 0.6.0 (7 August 2014)
- Added support for FTP.
- Added custom filenames coloring based on filters.

## Version 0.5.9 (10 July 2014)
- Improved Unicode support in classic panel presentation and terminal emulator.
- Added ability to load the file encoding setting from the com.apple.TextEncoding extended attribute.
- Added the option to show localized filenames.
- Added keyboard shortcut editing in the Preferences window.
- Changed panel sorting hotkeys to ^⌘1-^⌘5.
- Added the “Eject volume” hotkey: ⌘E.
- Now by default QuickSearch works without key modifiers.
- Fixed minor bugs.

## Version 0.5.8 (19 June 2014)
- Added in-place files renaming by mouse click.
- Added terminal settings customization.
- Added new hotkeys for panels proportion changing: ^← / ^→ and ^⌥← / ^⌥→.

## Version 0.5.7 (25 May 2014)
- Added icons and thumbnails caching for smooth navigation.
- Added virtual file system with processes list and corresponding information.
- Fixed drag & drop of multiple files in some applications.
- Added the “Open directory in opposite panel” hotkey: ⌥↩.
- Did many stability and performance improvements.

## Version 0.5.6 (22 April 2014)
- Added support for integration of external editors, both native apps and terminal ones.
- Added Volume Information bar which displays a free space.
- Added ability to cancel opening of a big file in the internal viewer.
- Improved stability and performance.

## Version 0.5.5 (28 March 2014)
- Improved RAR archives support.
- Added calculation of all subdirectories’ sizes with the ^⇧↩ hotkey.
- Now directory contents are re-sorted by size after subdirectory size calculation.
- Added a hotkey to invert selection of the current item and move to the next one: Insert (fn↩).
- Slightly changed the look of the toolbar.
- Added the ⌥⌘T hotkey to show/hide the toolbar.
- Now a progress bar is shown in the application’s dock icon during file operations.
- Now the attention dialog opens if a problem occurs when a file operation starts.
- Now the internal viewer can also be closed with the hotkey used for opening it: ⌥F3.
- Fixed invalid coloring in terminal sessions and occasional problems with some binaries.
- Fixed many bugs and did stability improvements.

## Version 0.5.4 (28 February 2014)
- Added file search with options for filename mask, size, and contained text.
- Now toolbars can be hidden.
- Added support for the editable menu’s keyboard shortcuts via ~/Library/Application Support/Files/shortcuts.plist configuration file with defaults stored in ShortcutsDefaults.plist.

## Version 0.5.3 (9 February 2014)
- Added drag & drop support.

## Version 0.5.2 (20 January 2014)
- Added quick search options for soft/hard filtering and modifier keys.
- Fixed bugs and did minor improvements.

## Version 0.5.1 (30 December 2013)
- Added the ⌘⌫ shortcut to quickly move files to Trash.
- Added the ⌥⇧↩ shortcut to calculate directories’ sizes.
- Added the ⌥⇧⌘I shortcut to show/hide invisible files.
- Now invisible files are grayed in modern presentation mode.
- Added the Go submenu offering a set of standard folders with shortcuts.
- Added the ⇧⌘G shortcut to invoke the Go To Folder sheet.
- Added history navigation with ⌘[ and ⌘].
- Now a file panel’s Go To menu is invoked with F1 / F2 instead of ⌥F1 / ⌥F2.
- Now the Go To menu shows the same items as in Finder’s Favorites.
- Now the Go To menu items have quick-access hotkeys: 1, 2, … ,9, 0, -, =.
- Improved stability and performance.

## Version 0.5.0 (17 December 2013)
- Added a built-in terminal emulator.

## Version 0.4.4 (14 November 2013)
- Added a context menu to file panel items.
- Did minor improvements.

## Version 0.4.3 (31 October 2013)
- Added compression support: ability to archive files to the Zip format.
- Improved stability and performance.

## Version 0.4.2 (19 October 2013)
- Added the “Share” button for quick sharing of files and folders.
- Now panels proportion can be changed by dragging the splitter.
- Now QuickLook is integrated into the main window.
- Added the “Brief System Overview” pane.

## Version 0.4.1 (3 October 2013)
- Added pasteboard support: using ⌘C/⌘C to copy/paste files across the system.
- Added a hotkey to copy the currently selected entry name/path.
- Added a hotkey to go to the upper directory.
- Added an option to include other windows’ paths into the GoTo menu.
- Added the internal viewer’s search options and recent searches history.
- Implemented smooth scrolling in the internal viewer.
- Improved stability and performance.

## Version 0.4.0 (19 September 2013)
- Added archive browsing support: opening, viewing (with the internal viewer or QuickLook), and copying files from archives like from regular folders.
- Added support for the following formats: zip, tar, bz2, gz, pax, cpio, lha, ar, cab, mtree, iso, rar.
- Now the application can open archives regardless of their extension, including docx, xlsx, etc.
- Did minor performance improvements.

## Version 0.3.2 (15 August 2013)
- Added a tooltip widget for fast file searching (when typing with the ⌥ button).
- Added ability to fine-tune file copying (advanced settings).
- Added an option for numeric file sorting.
- Now the GoTo buttons display icons for folders.
- Added support for file selection by mask/wildcard.
- Now the internal text/hex viewer can save selection in the file.
- Now the size of the “..” directory can be calculated with F3, like in other cases.
- Added a volume eject/unmount button in the main window.
- Added a new preferences window with many customization options.
- Improved stability and performance.

## Version 0.3.1 (6 July 2013)
- Added support for link handling: creating symlinks and hardlinks, editing existing symlinks.
- Did lots of internal viewer enhancements: history saving, per-word and per-line selection, right shift+click handling, selection in hexadecimal mode, and more.

## Version 0.3.0 (23 June 2013)
- Added a built-in file viewer with textual and hexadecimal data presentation, capable of handling even multi-gigabyte files.
- Fixed minor bugs and did minor improvements.

## Version 0.2.0 (24 May 2013)
- Added a new presentation mode.
- Added support for Mac OS X 10.7.
- Did lots of minor improvements.

## Version 0.1.0 (1 May 2013)
-  Initial release.
