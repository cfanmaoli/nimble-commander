// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::slice;
use std::sync::atomic::{AtomicI32, AtomicU64, Ordering};
use std::sync::Arc;

use grep_matcher::Matcher;
use grep_regex::{RegexMatcher, RegexMatcherBuilder};
use grep_searcher::{BinaryDetection, Searcher, SearcherBuilder, Sink, SinkFinish, SinkMatch};
use ignore::{WalkBuilder, WalkState};
use memchr::memmem;

// macOS SF_DATALESS flag in stat.st_flags (sys/stat.h) — identifies iCloud dataless placeholder files.
const SF_DATALESS: u32 = 0x4000_0000;
const DEFAULT_MATCH_COUNT_LIMIT: u64 = 1000;
const MAX_SNIPPET_BYTES: usize = 180;
const MAX_BUFFER_TOTAL_MATCHES: usize = 100_000;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct NcRgMatch {
    pub offset: u64,
    pub len: u64,
}

#[repr(C)]
pub struct NcRgDirHit {
    pub full_path: *const c_char,
    pub full_path_len: usize,
    pub first_match_offset: u64,
    pub first_match_len: u64,
    pub first_match_line: u64,
    pub match_count: u64,
    pub match_count_capped: bool,
    pub snippet: *const c_char,
    pub snippet_len: usize,
    pub snippet_match_offset: usize,
    pub snippet_match_len: usize,
}

#[repr(C)]
pub struct NcRgDirStats {
    pub files_scanned: u64,
    pub files_skipped: u64,
    pub matches: u64,
}

pub type FilenameFilterFn = Option<unsafe extern "C" fn(*const c_char, usize, *mut c_void) -> bool>;
pub type DirEnterFn = Option<unsafe extern "C" fn(*const c_char, usize, *mut c_void)>;
pub type HitFn = Option<unsafe extern "C" fn(*const NcRgDirHit, *mut c_void)>;

#[repr(C)]
pub struct NcRgDirOptions {
    pub root_path: *const c_char,
    pub pattern: *const c_char,
    pub pattern_len: usize,
    pub is_regex: bool,
    pub case_sensitive: bool,
    pub whole_word: bool,
    pub not_containing: bool,
    pub respect_gitignore: bool,
    pub skip_binary: bool,
    pub go_into_subdirs: bool,
    pub has_min_file_size: bool,
    pub min_file_size: u64,
    pub has_max_file_size: bool,
    pub max_file_size: u64,
    pub threads: u32,
    pub match_count_limit: u64,
    pub cancel_flag: *const i32,
    pub filename_filter: FilenameFilterFn,
    pub filename_filter_ctx: *mut c_void,
    pub on_dir_enter: DirEnterFn,
    pub on_dir_enter_ctx: *mut c_void,
    pub on_hit: HitFn,
    pub on_hit_ctx: *mut c_void,
}

#[repr(C)]
pub struct NcRgBufferOptions {
    pub pattern: *const c_char,
    pub pattern_len: usize,
    pub is_regex: bool,
    pub case_sensitive: bool,
    pub whole_word: bool,
    pub is_hex_bytes: bool,
}

struct SendPtr<T>(*mut T);
impl<T> Clone for SendPtr<T> {
    fn clone(&self) -> Self {
        *self
    }
}
impl<T> Copy for SendPtr<T> {}
unsafe impl<T> Send for SendPtr<T> {}
unsafe impl<T> Sync for SendPtr<T> {}
impl<T> SendPtr<T> {
    fn get(self) -> *mut T {
        self.0
    }
}

struct SendConstPtr<T>(*const T);
impl<T> Clone for SendConstPtr<T> {
    fn clone(&self) -> Self {
        *self
    }
}
impl<T> Copy for SendConstPtr<T> {}
unsafe impl<T> Send for SendConstPtr<T> {}
unsafe impl<T> Sync for SendConstPtr<T> {}
impl<T> SendConstPtr<T> {
    fn get(self) -> *const T {
        self.0
    }
}

fn write_error(msg: &str, err_buf: *mut c_char, err_buf_len: usize) {
    if err_buf.is_null() || err_buf_len == 0 {
        return;
    }
    let copy_len = floor_char_boundary(msg, err_buf_len - 1);
    let bytes = msg.as_bytes();
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), err_buf as *mut u8, copy_len);
        *err_buf.add(copy_len) = 0;
    }
}

fn is_cancelled(cancel_ptr: *const i32) -> bool {
    if cancel_ptr.is_null() {
        return false;
    }
    unsafe {
        let atomic = &*(cancel_ptr as *const AtomicI32);
        atomic.load(Ordering::Relaxed) != 0
    }
}

fn build_matcher(
    pattern: &str,
    is_regex: bool,
    case_sensitive: bool,
    whole_word: bool,
) -> Result<RegexMatcher, String> {
    let mut builder = RegexMatcherBuilder::new();
    builder
        .fixed_strings(!is_regex)
        .case_insensitive(!case_sensitive)
        .word(whole_word)
        .line_terminator(Some(b'\n'));
    builder.build(pattern).map_err(|e| e.to_string())
}

fn sanitize_snippet(line: &[u8], match_start: usize, match_end: usize) -> (String, usize, usize) {
    // Strip trailing CR/LF
    let mut end = line.len();
    while end > 0 && (line[end - 1] == b'\n' || line[end - 1] == b'\r') {
        end -= 1;
    }
    let trimmed_line = &line[..end];
    let m_start = match_start.min(trimmed_line.len());
    let m_end = match_end.min(trimmed_line.len()).max(m_start);

    // Trim leading whitespace while tracking match offsets
    let mut lead = 0usize;
    while lead < m_start && (trimmed_line[lead] == b' ' || trimmed_line[lead] == b'\t') {
        lead += 1;
    }
    let base = &trimmed_line[lead..];
    let rel_start = m_start - lead;
    let rel_end = m_end - lead;

    // Decode lossily to UTF-8 while keeping match range accurate in UTF-8 bytes
    let prefix = String::from_utf8_lossy(&base[..rel_start]);
    let matched = String::from_utf8_lossy(&base[rel_start..rel_end]);
    let suffix = String::from_utf8_lossy(&base[rel_end..]);

    let clean = |s: &str| -> String {
        let mut out = String::with_capacity(s.len());
        for ch in s.chars() {
            match ch {
                '\t' => out.push(' '),
                '\r' | '\n' => out.push(' '),
                c if c.is_control() => out.push(' '),
                c => out.push(c),
            }
        }
        out
    };

    let c_prefix = clean(&prefix);
    let c_matched = clean(&matched);
    let c_suffix = clean(&suffix);

    // Center window around the match if total exceeds MAX_SNIPPET_BYTES
    let total = c_prefix.len() + c_matched.len() + c_suffix.len();
    if total <= MAX_SNIPPET_BYTES {
        let mut out = String::with_capacity(total);
        out.push_str(&c_prefix);
        let off = out.len();
        out.push_str(&c_matched);
        let mlen = out.len() - off;
        out.push_str(&c_suffix);
        return (out, off, mlen);
    }

    let match_cap = c_matched.len().min(MAX_SNIPPET_BYTES);
    let remaining = MAX_SNIPPET_BYTES.saturating_sub(match_cap);
    let prefix_budget = remaining / 3;
    let suffix_budget = remaining.saturating_sub(prefix_budget);

    let mut out = String::with_capacity(MAX_SNIPPET_BYTES + 8);
    if c_prefix.len() > prefix_budget {
        let cut = floor_char_boundary_from_end(&c_prefix, prefix_budget);
        out.push_str("…");
        out.push_str(&c_prefix[cut..]);
    } else {
        out.push_str(&c_prefix);
    }

    let off = out.len();
    if c_matched.len() > match_cap {
        let cut = floor_char_boundary(&c_matched, match_cap);
        out.push_str(&c_matched[..cut]);
    } else {
        out.push_str(&c_matched);
    }
    let mlen = out.len() - off;

    if c_suffix.len() > suffix_budget {
        let cut = floor_char_boundary(&c_suffix, suffix_budget);
        out.push_str(&c_suffix[..cut]);
        out.push_str("…");
    } else {
        out.push_str(&c_suffix);
    }

    (out, off, mlen)
}

fn floor_char_boundary(s: &str, max_bytes: usize) -> usize {
    if max_bytes >= s.len() {
        return s.len();
    }
    let mut i = max_bytes;
    while i > 0 && !s.is_char_boundary(i) {
        i -= 1;
    }
    i
}

fn floor_char_boundary_from_end(s: &str, keep_tail_bytes: usize) -> usize {
    if keep_tail_bytes >= s.len() {
        return 0;
    }
    let mut i = s.len() - keep_tail_bytes;
    while i < s.len() && !s.is_char_boundary(i) {
        i += 1;
    }
    i
}

struct FileMatchSink<'a> {
    matcher: &'a RegexMatcher,
    cancel_ptr: *const i32,
    not_containing: bool,
    match_count_limit: u64,
    first_offset: u64,
    first_len: u64,
    first_line: u64,
    match_count: u64,
    match_count_capped: bool,
    snippet: String,
    snippet_match_offset: usize,
    snippet_match_len: usize,
    saw_binary: bool,
}

impl<'a> Sink for FileMatchSink<'a> {
    type Error = io::Error;

    fn matched(&mut self, _searcher: &Searcher, mat: &SinkMatch<'_>) -> Result<bool, io::Error> {
        if is_cancelled(self.cancel_ptr) {
            return Ok(false);
        }
        let bytes = mat.bytes();
        let abs_base = mat.absolute_byte_offset();
        let line_num = mat.line_number().unwrap_or(0);

        if self.not_containing {
            self.match_count = 1;
            return Ok(false);
        }

        let mut hit_in_line = false;
        let _ = self.matcher.find_iter(bytes, |m| {
            hit_in_line = true;
            if self.match_count == 0 {
                self.first_offset = abs_base + m.start() as u64;
                self.first_len = (m.end() - m.start()) as u64;
                self.first_line = line_num;
                let (snip, off, len) = sanitize_snippet(bytes, m.start(), m.end());
                self.snippet = snip;
                self.snippet_match_offset = off;
                self.snippet_match_len = len;
            }
            self.match_count += 1;
            if self.match_count >= self.match_count_limit {
                self.match_count_capped = true;
                return false;
            }
            !is_cancelled(self.cancel_ptr)
        });

        // Fallback in case a zero-length or edge-case match occurred
        if !hit_in_line && self.match_count == 0 {
            self.first_offset = abs_base;
            self.first_len = 0;
            self.first_line = line_num;
            let (snip, off, len) = sanitize_snippet(bytes, 0, 0);
            self.snippet = snip;
            self.snippet_match_offset = off;
            self.snippet_match_len = len;
            self.match_count = 1;
        }

        Ok(!self.match_count_capped && !is_cancelled(self.cancel_ptr))
    }

    fn finish(&mut self, _searcher: &Searcher, finish: &SinkFinish) -> Result<(), io::Error> {
        self.saw_binary = finish.binary_byte_offset().is_some();
        Ok(())
    }
}

fn stat_file(path: &Path) -> Option<libc::stat> {
    let c_path = CString::new(path.as_os_str().as_bytes()).ok()?;
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::stat(c_path.as_ptr(), &mut st) };
    if rc == 0 {
        Some(st)
    } else {
        None
    }
}

#[no_mangle]
pub extern "C" fn nc_rg_validate_regex(
    pattern: *const c_char,
    pattern_len: usize,
    case_sensitive: bool,
    whole_word: bool,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> c_int {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if pattern.is_null() && pattern_len != 0 {
            write_error("pattern is null", err_buf, err_buf_len);
            return -1;
        }
        let bytes = if pattern_len == 0 {
            &[][..]
        } else {
            unsafe { slice::from_raw_parts(pattern as *const u8, pattern_len) }
        };
        let Ok(pat_str) = std::str::from_utf8(bytes) else {
            write_error("pattern is not valid UTF-8", err_buf, err_buf_len);
            return -1;
        };
        match build_matcher(pat_str, true, case_sensitive, whole_word) {
            Ok(_) => 0,
            Err(msg) => {
                write_error(&msg, err_buf, err_buf_len);
                -1
            }
        }
    }))
    .unwrap_or_else(|_| {
        write_error("internal panic in nc_rg_validate_regex", err_buf, err_buf_len);
        -1
    })
}

#[no_mangle]
pub extern "C" fn nc_rg_search_dir(
    opts: *const NcRgDirOptions,
    out_stats: *mut NcRgDirStats,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> c_int {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        nc_rg_search_dir_inner(opts, out_stats, err_buf, err_buf_len)
    }))
    .unwrap_or_else(|_| {
        write_error("internal panic in nc_rg_search_dir", err_buf, err_buf_len);
        -1
    })
}

fn nc_rg_search_dir_inner(
    opts: *const NcRgDirOptions,
    out_stats: *mut NcRgDirStats,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> c_int {
    if opts.is_null() {
        write_error("options is null", err_buf, err_buf_len);
        return -1;
    }
    let o = unsafe { &*opts };
    if o.root_path.is_null() || o.pattern.is_null() || o.pattern_len == 0 {
        write_error("invalid root_path or empty pattern", err_buf, err_buf_len);
        return -1;
    }

    let root_cstr = unsafe { CStr::from_ptr(o.root_path) };
    let Ok(root_str) = root_cstr.to_str() else {
        write_error("root_path is not valid UTF-8", err_buf, err_buf_len);
        return -1;
    };
    let pat_bytes = unsafe { slice::from_raw_parts(o.pattern as *const u8, o.pattern_len) };
    let Ok(pat_str) = std::str::from_utf8(pat_bytes) else {
        write_error("pattern is not valid UTF-8", err_buf, err_buf_len);
        return -1;
    };

    let matcher = match build_matcher(pat_str, o.is_regex, o.case_sensitive, o.whole_word) {
        Ok(m) => Arc::new(m),
        Err(msg) => {
            write_error(&msg, err_buf, err_buf_len);
            return -1;
        }
    };

    let mut walk_builder = WalkBuilder::new(root_str);
    walk_builder
        .hidden(false)
        .follow_links(false)
        .standard_filters(false);

    if o.respect_gitignore {
        walk_builder
            .ignore(true)
            .git_ignore(true)
            .git_global(true)
            .git_exclude(true)
            .parents(true)
            .require_git(false)
            .filter_entry(|entry| {
                // Skip .git directory internals when respecting .gitignore, matching ripgrep behavior.
                if entry.depth() > 0
                    && entry.file_type().is_some_and(|ft| ft.is_dir())
                    && entry.file_name() == ".git"
                {
                    return false;
                }
                true
            });
    } else {
        walk_builder
            .ignore(false)
            .git_ignore(false)
            .git_global(false)
            .git_exclude(false)
            .parents(false);
    }

    if !o.go_into_subdirs {
        walk_builder.max_depth(Some(1));
    }

    let threads = if o.threads > 0 {
        o.threads as usize
    } else {
        std::thread::available_parallelism()
            .map(|n| n.get().clamp(2, 8))
            .unwrap_or(4)
    };
    walk_builder.threads(threads);

    let files_scanned = Arc::new(AtomicU64::new(0));
    let files_skipped = Arc::new(AtomicU64::new(0));
    let matches_total = Arc::new(AtomicU64::new(0));

    let cancel_ptr = SendConstPtr(o.cancel_flag);
    let filename_filter = o.filename_filter;
    let filename_filter_ctx = SendPtr(o.filename_filter_ctx);
    let on_dir_enter = o.on_dir_enter;
    let on_dir_enter_ctx = SendPtr(o.on_dir_enter_ctx);
    let on_hit = o.on_hit;
    let on_hit_ctx = SendPtr(o.on_hit_ctx);
    let skip_binary = o.skip_binary;
    let not_containing = o.not_containing;
    let has_min_size = o.has_min_file_size;
    let min_size = o.min_file_size;
    let has_max_size = o.has_max_file_size;
    let max_size = o.max_file_size;
    let match_count_limit = if o.match_count_limit > 0 {
        o.match_count_limit
    } else {
        DEFAULT_MATCH_COUNT_LIMIT
    };

    walk_builder.build_parallel().run(|| {
        let matcher = Arc::clone(&matcher);
        let files_scanned = Arc::clone(&files_scanned);
        let files_skipped = Arc::clone(&files_skipped);
        let matches_total = Arc::clone(&matches_total);

        let mut searcher_builder = SearcherBuilder::new();
        searcher_builder
            .line_number(true)
            .multi_line(false)
            .binary_detection(if skip_binary {
                BinaryDetection::quit(b'\x00')
            } else {
                BinaryDetection::none()
            });
        let mut searcher = searcher_builder.build();

        Box::new(move |entry_res| {
            if is_cancelled(cancel_ptr.get()) {
                return WalkState::Quit;
            }
            let Ok(entry) = entry_res else {
                return WalkState::Continue;
            };
            let Some(ft) = entry.file_type() else {
                return WalkState::Continue;
            };
            let path = entry.path();
            if ft.is_dir() {
                if let Some(cb) = on_dir_enter {
                    let p_bytes = path.as_os_str().as_bytes();
                    unsafe {
                        cb(p_bytes.as_ptr() as *const c_char, p_bytes.len(), on_dir_enter_ctx.get());
                    }
                }
                return WalkState::Continue;
            }
            if !ft.is_file() {
                return WalkState::Continue;
            }

            // Filename mask filter before stat/open
            if let Some(filter_cb) = filename_filter {
                let name_bytes = entry.file_name().as_bytes();
                let keep = unsafe {
                    filter_cb(
                        name_bytes.as_ptr() as *const c_char,
                        name_bytes.len(),
                        filename_filter_ctx.get(),
                    )
                };
                if !keep {
                    return WalkState::Continue;
                }
            }

            let Some(st) = stat_file(path) else {
                return WalkState::Continue;
            };
            if (st.st_mode & libc::S_IFMT) != libc::S_IFREG {
                return WalkState::Continue;
            }
            // Never open iCloud dataless placeholder files (would trigger cloud downloads).
            if (st.st_flags & SF_DATALESS) != 0 {
                files_skipped.fetch_add(1, Ordering::Relaxed);
                return WalkState::Continue;
            }
            let fsize = st.st_size.max(0) as u64;
            if (has_min_size && fsize < min_size) || (has_max_size && fsize > max_size) {
                files_skipped.fetch_add(1, Ordering::Relaxed);
                return WalkState::Continue;
            }

            files_scanned.fetch_add(1, Ordering::Relaxed);

            let mut sink = FileMatchSink {
                matcher: &matcher,
                cancel_ptr: cancel_ptr.get(),
                not_containing,
                match_count_limit,
                first_offset: 0,
                first_len: 0,
                first_line: 0,
                match_count: 0,
                match_count_capped: false,
                snippet: String::new(),
                snippet_match_offset: 0,
                snippet_match_len: 0,
                saw_binary: false,
            };

            if searcher.search_path(&*matcher, path, &mut sink).is_err() {
                return WalkState::Continue;
            }
            if is_cancelled(cancel_ptr.get()) {
                return WalkState::Quit;
            }

            if sink.saw_binary && sink.match_count == 0 {
                files_skipped.fetch_add(1, Ordering::Relaxed);
                return WalkState::Continue;
            }

            let matched = if not_containing {
                sink.match_count == 0
            } else {
                sink.match_count > 0
            };

            if matched {
                matches_total.fetch_add(1, Ordering::Relaxed);
                if let Some(cb) = on_hit {
                    let p_bytes = path.as_os_str().as_bytes();
                    let hit = NcRgDirHit {
                        full_path: p_bytes.as_ptr() as *const c_char,
                        full_path_len: p_bytes.len(),
                        first_match_offset: sink.first_offset,
                        first_match_len: sink.first_len,
                        first_match_line: sink.first_line,
                        match_count: sink.match_count,
                        match_count_capped: sink.match_count_capped,
                        snippet: sink.snippet.as_ptr() as *const c_char,
                        snippet_len: sink.snippet.len(),
                        snippet_match_offset: sink.snippet_match_offset,
                        snippet_match_len: sink.snippet_match_len,
                    };
                    unsafe {
                        cb(&hit, on_hit_ctx.get());
                    }
                }
            }

            WalkState::Continue
        })
    });

    if !out_stats.is_null() {
        unsafe {
            (*out_stats).files_scanned = files_scanned.load(Ordering::Relaxed);
            (*out_stats).files_skipped = files_skipped.load(Ordering::Relaxed);
            (*out_stats).matches = matches_total.load(Ordering::Relaxed);
        }
    }

    0
}

#[no_mangle]
pub extern "C" fn nc_rg_find_in_buffer(
    haystack: *const u8,
    haystack_len: usize,
    start_offset: usize,
    forward: bool,
    opts: *const NcRgBufferOptions,
    out_match: *mut NcRgMatch,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> c_int {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        nc_rg_find_in_buffer_inner(
            haystack,
            haystack_len,
            start_offset,
            forward,
            opts,
            out_match,
            err_buf,
            err_buf_len,
        )
    }))
    .unwrap_or_else(|_| {
        write_error("internal panic in nc_rg_find_in_buffer", err_buf, err_buf_len);
        -1
    })
}

fn nc_rg_find_in_buffer_inner(
    haystack: *const u8,
    haystack_len: usize,
    start_offset: usize,
    forward: bool,
    opts: *const NcRgBufferOptions,
    out_match: *mut NcRgMatch,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> c_int {
    if opts.is_null() || out_match.is_null() {
        write_error("null options or out_match", err_buf, err_buf_len);
        return -1;
    }
    let o = unsafe { &*opts };
    if o.pattern.is_null() || o.pattern_len == 0 {
        return 0;
    }
    if haystack_len == 0 || haystack.is_null() {
        return 0;
    }

    let hay = unsafe { slice::from_raw_parts(haystack, haystack_len) };
    let pat_bytes = unsafe { slice::from_raw_parts(o.pattern as *const u8, o.pattern_len) };

    if o.is_hex_bytes || (!o.is_regex && o.case_sensitive && !o.whole_word) {
        if forward {
            if start_offset >= hay.len() {
                return 0;
            }
            if let Some(pos) = memmem::find(&hay[start_offset..], pat_bytes) {
                unsafe {
                    (*out_match).offset = (start_offset + pos) as u64;
                    (*out_match).len = pat_bytes.len() as u64;
                }
                return 1;
            }
            return 0;
        } else {
            let limit = start_offset.min(hay.len());
            if limit < pat_bytes.len() {
                return 0;
            }
            if let Some(pos) = memmem::rfind(&hay[..limit], pat_bytes) {
                unsafe {
                    (*out_match).offset = pos as u64;
                    (*out_match).len = pat_bytes.len() as u64;
                }
                return 1;
            }
            return 0;
        }
    }

    let Ok(pat_str) = std::str::from_utf8(pat_bytes) else {
        write_error("pattern is not valid UTF-8", err_buf, err_buf_len);
        return -1;
    };
    let matcher = match build_matcher(pat_str, o.is_regex, o.case_sensitive, o.whole_word) {
        Ok(m) => m,
        Err(msg) => {
            write_error(&msg, err_buf, err_buf_len);
            return -1;
        }
    };

    if forward {
        if start_offset >= hay.len() {
            return 0;
        }
        // Use find_at so lookbehind assertions (e.g., \b word boundaries at start_offset) see preceding bytes!
        match matcher.find_at(hay, start_offset) {
            Ok(Some(m)) => {
                unsafe {
                    (*out_match).offset = m.start() as u64;
                    (*out_match).len = (m.end() - m.start()) as u64;
                }
                1
            }
            Ok(None) => 0,
            Err(e) => {
                write_error(&e.to_string(), err_buf, err_buf_len);
                -1
            }
        }
    } else {
        let limit = start_offset.min(hay.len());
        if limit == 0 {
            return 0;
        }
        let mut last: Option<(usize, usize)> = None;
        // Iterate over the full hay slice so trailing \b sees bytes right after `limit`, stopping once start >= limit.
        let res = matcher.find_iter(hay, |m| {
            if m.start() >= limit {
                return false;
            }
            if m.end() <= limit {
                last = Some((m.start(), m.end() - m.start()));
            }
            true
        });
        match res {
            Ok(()) => {
                if let Some((off, len)) = last {
                    unsafe {
                        (*out_match).offset = off as u64;
                        (*out_match).len = len as u64;
                    }
                    1
                } else {
                    0
                }
            }
            Err(e) => {
                write_error(&e.to_string(), err_buf, err_buf_len);
                -1
            }
        }
    }
}

#[no_mangle]
pub extern "C" fn nc_rg_find_all_in_buffer(
    haystack: *const u8,
    haystack_len: usize,
    opts: *const NcRgBufferOptions,
    out_matches: *mut NcRgMatch,
    max_matches: usize,
    out_total_count: *mut usize,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i64 {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        nc_rg_find_all_in_buffer_inner(
            haystack,
            haystack_len,
            opts,
            out_matches,
            max_matches,
            out_total_count,
            err_buf,
            err_buf_len,
        )
    }))
    .unwrap_or_else(|_| {
        write_error("internal panic in nc_rg_find_all_in_buffer", err_buf, err_buf_len);
        -1
    })
}

fn nc_rg_find_all_in_buffer_inner(
    haystack: *const u8,
    haystack_len: usize,
    opts: *const NcRgBufferOptions,
    out_matches: *mut NcRgMatch,
    max_matches: usize,
    out_total_count: *mut usize,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> i64 {
    if !out_total_count.is_null() {
        unsafe {
            *out_total_count = 0;
        }
    }
    if opts.is_null() {
        write_error("null options", err_buf, err_buf_len);
        return -1;
    }
    let o = unsafe { &*opts };
    if o.pattern.is_null() || o.pattern_len == 0 || haystack.is_null() || haystack_len == 0 {
        return 0;
    }

    let hay = unsafe { slice::from_raw_parts(haystack, haystack_len) };
    let pat_bytes = unsafe { slice::from_raw_parts(o.pattern as *const u8, o.pattern_len) };

    let mut written: usize = 0;
    let mut total: usize = 0;

    if o.is_hex_bytes || (!o.is_regex && o.case_sensitive && !o.whole_word) {
        let finder = memmem::Finder::new(pat_bytes);
        let mut pos = 0usize;
        while pos <= hay.len() {
            let Some(rel) = finder.find(&hay[pos..]) else {
                break;
            };
            let start = pos + rel;
            if written < max_matches && !out_matches.is_null() {
                unsafe {
                    *out_matches.add(written) = NcRgMatch {
                        offset: start as u64,
                        len: pat_bytes.len() as u64,
                    };
                }
                written += 1;
            }
            total += 1;
            if total >= MAX_BUFFER_TOTAL_MATCHES {
                break;
            }
            pos = start + pat_bytes.len().max(1);
        }
        if !out_total_count.is_null() {
            unsafe {
                *out_total_count = total;
            }
        }
        return written as i64;
    }

    let Ok(pat_str) = std::str::from_utf8(pat_bytes) else {
        write_error("pattern is not valid UTF-8", err_buf, err_buf_len);
        return -1;
    };
    let matcher = match build_matcher(pat_str, o.is_regex, o.case_sensitive, o.whole_word) {
        Ok(m) => m,
        Err(msg) => {
            write_error(&msg, err_buf, err_buf_len);
            return -1;
        }
    };

    let res = matcher.find_iter(hay, |m| {
        if m.end() > m.start() {
            if written < max_matches && !out_matches.is_null() {
                unsafe {
                    *out_matches.add(written) = NcRgMatch {
                        offset: m.start() as u64,
                        len: (m.end() - m.start()) as u64,
                    };
                }
                written += 1;
            }
            total += 1;
        }
        total < MAX_BUFFER_TOTAL_MATCHES
    });

    match res {
        Ok(()) => {
            if !out_total_count.is_null() {
                unsafe {
                    *out_total_count = total;
                }
            }
            written as i64
        }
        Err(e) => {
            write_error(&e.to_string(), err_buf, err_buf_len);
            -1
        }
    }
}

pub struct NcRgRegex {
    matcher: RegexMatcher,
}

#[no_mangle]
pub extern "C" fn nc_rg_regex_compile_full(pattern: *const c_char, pattern_len: usize) -> *mut NcRgRegex {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if pattern.is_null() && pattern_len != 0 {
            return std::ptr::null_mut();
        }
        let pat_bytes = if pattern_len == 0 {
            &[][..]
        } else {
            unsafe { slice::from_raw_parts(pattern as *const u8, pattern_len) }
        };
        let Ok(pat_str) = std::str::from_utf8(pat_bytes) else {
            return std::ptr::null_mut();
        };
        // First validate the raw pattern directly with regex-syntax so unbalanced parens like `a)(?:b` cannot escape.
        if regex_syntax::Parser::new().parse(pat_str).is_err() {
            return std::ptr::null_mut();
        }
        let anchored = format!(r"\A(?:{})\z", pat_str);
        let build = |p: &str| {
            RegexMatcherBuilder::new()
                .multi_line(false)
                .dot_matches_new_line(false)
                .build(p)
        };
        let matcher = match build(&anchored) {
            Ok(m) => m,
            Err(_) => {
                // Retry with an actual newline before `)\z` in case a trailing `(?x)` comment swallowed it.
                let anchored_nl = format!("\\A(?:{}\n)\\z", pat_str);
                let Ok(m) = build(&anchored_nl) else {
                    return std::ptr::null_mut();
                };
                m
            }
        };
        Box::into_raw(Box::new(NcRgRegex { matcher }))
    }))
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn nc_rg_regex_compile(
    pattern: *const c_char,
    pattern_len: usize,
    case_sensitive: bool,
) -> *mut NcRgRegex {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if pattern.is_null() && pattern_len != 0 {
            return std::ptr::null_mut();
        }
        let pat_bytes = if pattern_len == 0 {
            &[][..]
        } else {
            unsafe { slice::from_raw_parts(pattern as *const u8, pattern_len) }
        };
        let Ok(pat_str) = std::str::from_utf8(pat_bytes) else {
            return std::ptr::null_mut();
        };
        let Ok(matcher) = RegexMatcherBuilder::new()
            .case_insensitive(!case_sensitive)
            .multi_line(false)
            .dot_matches_new_line(false)
            .build(pat_str)
        else {
            return std::ptr::null_mut();
        };
        Box::into_raw(Box::new(NcRgRegex { matcher }))
    }))
    .unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn nc_rg_regex_is_match(re: *const NcRgRegex, text: *const c_char, text_len: usize) -> bool {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if re.is_null() || (text.is_null() && text_len != 0) {
            return false;
        }
        let compiled = unsafe { &*re };
        let bytes = if text_len == 0 {
            &[][..]
        } else {
            unsafe { slice::from_raw_parts(text as *const u8, text_len) }
        };
        compiled.matcher.is_match(bytes).unwrap_or(false)
    }))
    .unwrap_or(false)
}

#[no_mangle]
pub extern "C" fn nc_rg_regex_find_all(
    re: *const NcRgRegex,
    text: *const c_char,
    text_len: usize,
    out_matches: *mut NcRgMatch,
    max_matches: usize,
) -> usize {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if re.is_null() || out_matches.is_null() || max_matches == 0 || (text.is_null() && text_len != 0) {
            return 0;
        }
        let compiled = unsafe { &*re };
        let bytes = if text_len == 0 {
            &[][..]
        } else {
            unsafe { slice::from_raw_parts(text as *const u8, text_len) }
        };
        let mut written = 0usize;
        let _ = compiled.matcher.find_iter(bytes, |m| {
            if m.end() > m.start() {
                unsafe {
                    *out_matches.add(written) = NcRgMatch {
                        offset: m.start() as u64,
                        len: (m.end() - m.start()) as u64,
                    };
                }
                written += 1;
            }
            written < max_matches
        });
        written
    }))
    .unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn nc_rg_regex_free(re: *mut NcRgRegex) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if !re.is_null() {
            unsafe {
                drop(Box::from_raw(re));
            }
        }
    }));
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;
    use std::fs;

    #[test]
    fn buffer_search_forward_backward_and_regex() {
        let hay = b"foo bar Foo BAZ foo_bar foo";
        let pat = b"foo";
        let opts = NcRgBufferOptions {
            pattern: pat.as_ptr() as *const c_char,
            pattern_len: pat.len(),
            is_regex: false,
            case_sensitive: false,
            whole_word: true,
            is_hex_bytes: false,
        };
        let mut m = NcRgMatch { offset: 0, len: 0 };
        assert_eq!(
            nc_rg_find_in_buffer(hay.as_ptr(), hay.len(), 0, true, &opts, &mut m, std::ptr::null_mut(), 0),
            1
        );
        assert_eq!((m.offset, m.len), (0, 3));

        // Next after 3 should find "Foo" at 8
        assert_eq!(
            nc_rg_find_in_buffer(hay.as_ptr(), hay.len(), 3, true, &opts, &mut m, std::ptr::null_mut(), 0),
            1
        );
        assert_eq!((m.offset, m.len), (8, 3));

        // Next after 11 skips "foo_bar" (not whole word) and finds final "foo" at 24
        assert_eq!(
            nc_rg_find_in_buffer(hay.as_ptr(), hay.len(), 11, true, &opts, &mut m, std::ptr::null_mut(), 0),
            1
        );
        assert_eq!((m.offset, m.len), (24, 3));

        // Backward from 24 should find "Foo" at 8 (skipping "foo_bar")
        assert_eq!(
            nc_rg_find_in_buffer(hay.as_ptr(), hay.len(), 24, false, &opts, &mut m, std::ptr::null_mut(), 0),
            1
        );
        assert_eq!((m.offset, m.len), (8, 3));

        // All matches count = 3
        let mut all = [NcRgMatch { offset: 0, len: 0 }; 8];
        let mut total = 0usize;
        let written = nc_rg_find_all_in_buffer(
            hay.as_ptr(),
            hay.len(),
            &opts,
            all.as_mut_ptr(),
            all.len(),
            &mut total,
            std::ptr::null_mut(),
            0,
        );
        assert_eq!(written, 3);
        assert_eq!(total, 3);
        assert_eq!(all[2].offset, 24);
    }

    #[test]
    fn hex_byte_search_finds_non_utf8() {
        let hay = [0x00u8, 0xFF, 0x4D, 0x5A, 0x90, 0x00, 0x4D, 0x5A, 0x90];
        let pat = [0x4Du8, 0x5A, 0x90];
        let opts = NcRgBufferOptions {
            pattern: pat.as_ptr() as *const c_char,
            pattern_len: pat.len(),
            is_regex: false,
            case_sensitive: true,
            whole_word: false,
            is_hex_bytes: true,
        };
        let mut m = NcRgMatch { offset: 0, len: 0 };
        assert_eq!(
            nc_rg_find_in_buffer(hay.as_ptr(), hay.len(), 0, true, &opts, &mut m, std::ptr::null_mut(), 0),
            1
        );
        assert_eq!((m.offset, m.len), (2, 3));
        assert_eq!(
            nc_rg_find_in_buffer(hay.as_ptr(), hay.len(), 9, false, &opts, &mut m, std::ptr::null_mut(), 0),
            1
        );
        assert_eq!((m.offset, m.len), (6, 3));
    }

    #[test]
    fn dir_search_gitignore_binary_and_snippet() {
        let tmp = std::env::temp_dir().join(format!("nc_rg_ut_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        fs::write(tmp.join(".gitignore"), "ignored.txt\n").unwrap();
        fs::write(tmp.join("ignored.txt"), "needle_here\n").unwrap();
        fs::write(tmp.join("bin.dat"), b"abc\x00needle_here\n").unwrap();
        fs::write(tmp.join("good.txt"), "line1\n  hello needle_here world\nneedle_here again\n").unwrap();

        struct Collected {
            paths: Vec<String>,
            first_line: u64,
            match_count: u64,
            snippet: String,
        }
        unsafe extern "C" fn on_hit(hit: *const NcRgDirHit, ctx: *mut c_void) {
            let h = &*hit;
            let col = &mut *(ctx as *mut Collected);
            let p = std::str::from_utf8(slice::from_raw_parts(h.full_path as *const u8, h.full_path_len)).unwrap();
            let s = std::str::from_utf8(slice::from_raw_parts(h.snippet as *const u8, h.snippet_len)).unwrap();
            col.paths.push(p.to_string());
            col.first_line = h.first_match_line;
            col.match_count = h.match_count;
            col.snippet = s.to_string();
        }

        let root_c = CString::new(tmp.to_str().unwrap()).unwrap();
        let pat = b"needle_here";
        let mut col = Collected {
            paths: Vec::new(),
            first_line: 0,
            match_count: 0,
            snippet: String::new(),
        };
        let opts = NcRgDirOptions {
            root_path: root_c.as_ptr(),
            pattern: pat.as_ptr() as *const c_char,
            pattern_len: pat.len(),
            is_regex: false,
            case_sensitive: true,
            whole_word: false,
            not_containing: false,
            respect_gitignore: true,
            skip_binary: true,
            go_into_subdirs: true,
            has_min_file_size: false,
            min_file_size: 0,
            has_max_file_size: false,
            max_file_size: 0,
            threads: 1,
            match_count_limit: 1000,
            cancel_flag: std::ptr::null(),
            filename_filter: None,
            filename_filter_ctx: std::ptr::null_mut(),
            on_dir_enter: None,
            on_dir_enter_ctx: std::ptr::null_mut(),
            on_hit: Some(on_hit),
            on_hit_ctx: &mut col as *mut Collected as *mut c_void,
        };
        let mut stats = NcRgDirStats {
            files_scanned: 0,
            files_skipped: 0,
            matches: 0,
        };
        let rc = nc_rg_search_dir(&opts, &mut stats, std::ptr::null_mut(), 0);
        assert_eq!(rc, 0);
        assert_eq!(col.paths.len(), 1);
        assert!(col.paths[0].ends_with("good.txt"));
        assert_eq!(col.first_line, 2);
        assert_eq!(col.match_count, 2);
        assert_eq!(col.snippet, "hello needle_here world");
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn full_match_regex_c_abi() {
        let pat = b"(meow|woof)\\.txt";
        let re = nc_rg_regex_compile_full(pat.as_ptr() as *const c_char, pat.len());
        assert!(!re.is_null());
        assert!(nc_rg_regex_is_match(re, b"meow.txt".as_ptr() as *const c_char, 8));
        assert!(nc_rg_regex_is_match(re, b"woof.txt".as_ptr() as *const c_char, 8));
        assert!(!nc_rg_regex_is_match(re, b"xmeow.txt".as_ptr() as *const c_char, 9));
        assert!(!nc_rg_regex_is_match(re, b"meow.txtx".as_ptr() as *const c_char, 9));
        nc_rg_regex_free(re);

        // Unbalanced parentheses must fail even with wrapper
        let bad = b"a)(?:b";
        assert!(nc_rg_regex_compile_full(bad.as_ptr() as *const c_char, bad.len()).is_null());

        // Trailing verbose-mode comment must not swallow the closing `)\z`
        let comment_pat = b"(?x)foo # bar";
        let re_comment = nc_rg_regex_compile_full(comment_pat.as_ptr() as *const c_char, comment_pat.len());
        assert!(!re_comment.is_null());
        assert!(nc_rg_regex_is_match(re_comment, b"foo".as_ptr() as *const c_char, 3));
        assert!(!nc_rg_regex_is_match(re_comment, b"foo\n".as_ptr() as *const c_char, 4));
        nc_rg_regex_free(re_comment);

        // Plain literal regex must not match trailing newline
        let plain = b"foo";
        let re_plain = nc_rg_regex_compile_full(plain.as_ptr() as *const c_char, plain.len());
        assert!(!re_plain.is_null());
        assert!(nc_rg_regex_is_match(re_plain, b"foo".as_ptr() as *const c_char, 3));
        assert!(!nc_rg_regex_is_match(re_plain, b"foo\n".as_ptr() as *const c_char, 4));
        nc_rg_regex_free(re_plain);
    }

    #[test]
    fn validate_regex_allows_null_with_zero_len() {
        let mut err = [0i8; 64];
        assert_eq!(nc_rg_validate_regex(std::ptr::null(), 0, true, false, err.as_mut_ptr(), err.len()), 0);
        assert_eq!(nc_rg_validate_regex(std::ptr::null(), 3, true, false, err.as_mut_ptr(), err.len()), -1);
    }

    #[test]
    fn write_error_truncates_on_utf8_boundary() {
        let msg = "ab中"; // bytes: [97, 98, 228, 184, 173], len 5
        // Buffer size 5 allows 4 content bytes, which would split the 3-byte '中' -> truncate to "ab" (2 bytes)
        let mut buf = [0x7Fi8; 5];
        write_error(msg, buf.as_mut_ptr(), buf.len());
        let cstr = unsafe { CStr::from_ptr(buf.as_ptr()) };
        assert_eq!(cstr.to_str().unwrap(), "ab");
    }

    #[test]
    fn unanchored_regex_compile_and_find_all() {
        // Case-sensitive compile
        let pat_cs = b"^[A-Z]+$";
        let re_cs = nc_rg_regex_compile(pat_cs.as_ptr() as *const c_char, pat_cs.len(), true);
        assert!(!re_cs.is_null());
        assert!(nc_rg_regex_is_match(re_cs, b"MAX".as_ptr() as *const c_char, 3));
        assert!(!nc_rg_regex_is_match(re_cs, b"max".as_ptr() as *const c_char, 3));
        nc_rg_regex_free(re_cs);

        // Case-insensitive compile with inline (?-i) override
        let pat_ci = b"^abc";
        let re_ci = nc_rg_regex_compile(pat_ci.as_ptr() as *const c_char, pat_ci.len(), false);
        assert!(!re_ci.is_null());
        assert!(nc_rg_regex_is_match(re_ci, b"ABC.txt".as_ptr() as *const c_char, 7));
        nc_rg_regex_free(re_ci);

        let pat_override = b"(?-i)^abc";
        let re_ov = nc_rg_regex_compile(pat_override.as_ptr() as *const c_char, pat_override.len(), false);
        assert!(!re_ov.is_null());
        assert!(!nc_rg_regex_is_match(re_ov, b"ABC.txt".as_ptr() as *const c_char, 7));
        assert!(nc_rg_regex_is_match(re_ov, b"abc.txt".as_ptr() as *const c_char, 7));
        nc_rg_regex_free(re_ov);

        // Invalid syntax returns NULL
        let bad = b"[";
        assert!(nc_rg_regex_compile(bad.as_ptr() as *const c_char, bad.len(), false).is_null());

        // Multiple non-overlapping matches & max_matches cap
        let pat_dig = b"[0-9]";
        let re_dig = nc_rg_regex_compile(pat_dig.as_ptr() as *const c_char, pat_dig.len(), false);
        assert!(!re_dig.is_null());
        let mut out = [NcRgMatch { offset: 0, len: 0 }; 2];
        let hay = b"a1b2c3";
        let n = nc_rg_regex_find_all(re_dig, hay.as_ptr() as *const c_char, hay.len(), out.as_mut_ptr(), out.len());
        assert_eq!(n, 2);
        assert_eq!((out[0].offset, out[0].len), (1, 1));
        assert_eq!((out[1].offset, out[1].len), (3, 1));
        nc_rg_regex_free(re_dig);

        // Skips zero-length matches
        let pat_star = b"a*";
        let re_star = nc_rg_regex_compile(pat_star.as_ptr() as *const c_char, pat_star.len(), false);
        assert!(!re_star.is_null());
        let mut star_out = [NcRgMatch { offset: 0, len: 0 }; 4];
        let hay_star = b"bbbbbbbbba";
        let sn = nc_rg_regex_find_all(
            re_star,
            hay_star.as_ptr() as *const c_char,
            hay_star.len(),
            star_out.as_mut_ptr(),
            star_out.len(),
        );
        assert_eq!(sn, 1);
        assert_eq!((star_out[0].offset, star_out[0].len), (9, 1));
        nc_rg_regex_free(re_star);

        // Linear-time ReDoS safety
        let pat_redos = b"(a+)+b";
        let re_redos = nc_rg_regex_compile(pat_redos.as_ptr() as *const c_char, pat_redos.len(), false);
        assert!(!re_redos.is_null());
        let hay_redos = b"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaac";
        assert!(!nc_rg_regex_is_match(re_redos, hay_redos.as_ptr() as *const c_char, hay_redos.len()));
        nc_rg_regex_free(re_redos);
    }
}
