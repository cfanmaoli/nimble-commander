// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct nc_rg_match {
    uint64_t offset;
    uint64_t len;
} nc_rg_match_t;

typedef struct nc_rg_dir_hit {
    const char *full_path;
    size_t full_path_len;
    uint64_t first_match_offset;
    uint64_t first_match_len;
    uint64_t first_match_line; // 1-based; 0 when not_containing
    uint64_t match_count;      // total matches counted (capped at match_count_limit)
    bool match_count_capped;
    const char *snippet; // UTF-8 single-line excerpt around first match
    size_t snippet_len;
    size_t snippet_match_offset; // byte offset of match inside snippet
    size_t snippet_match_len;    // byte length of match inside snippet
} nc_rg_dir_hit_t;

typedef struct nc_rg_dir_stats {
    uint64_t files_scanned;
    uint64_t files_skipped;
    uint64_t matches;
} nc_rg_dir_stats_t;

typedef bool (*nc_rg_filename_filter_fn)(const char *filename, size_t filename_len, void *ctx);
typedef void (*nc_rg_dir_enter_fn)(const char *dir_path, size_t dir_path_len, void *ctx);
typedef void (*nc_rg_hit_fn)(const nc_rg_dir_hit_t *hit, void *ctx);

typedef struct nc_rg_dir_options {
    const char *root_path;
    const char *pattern;
    size_t pattern_len;
    bool is_regex;
    bool case_sensitive;
    bool whole_word;
    bool not_containing;
    bool respect_gitignore;
    bool skip_binary;
    bool go_into_subdirs;
    bool has_min_file_size;
    uint64_t min_file_size;
    bool has_max_file_size;
    uint64_t max_file_size;
    uint32_t threads;             // 0 = automatic
    uint64_t match_count_limit;   // 0 = default (1000)
    const int32_t *cancel_flag;   // optional atomic int32_t pointer; non-zero cancels search
    nc_rg_filename_filter_fn filename_filter;
    void *filename_filter_ctx;
    nc_rg_dir_enter_fn on_dir_enter;
    void *on_dir_enter_ctx;
    nc_rg_hit_fn on_hit;
    void *on_hit_ctx;
} nc_rg_dir_options_t;

typedef struct nc_rg_buffer_options {
    const char *pattern;
    size_t pattern_len;
    bool is_regex;
    bool case_sensitive;
    bool whole_word;
    bool is_hex_bytes; // raw byte search; ignores is_regex/case_sensitive/whole_word
} nc_rg_buffer_options_t;

// Validates a regex pattern with the same engine used for searching.
// Returns 0 if valid, -1 if invalid (writing a NUL-terminated error message into err_buf if provided).
int nc_rg_validate_regex(const char *pattern,
                         size_t pattern_len,
                         bool case_sensitive,
                         bool whole_word,
                         char *err_buf,
                         size_t err_buf_len);

// Parallel directory content search backed by ripgrep core crates (ignore + grep-searcher + grep-regex).
// Returns 0 on completion/cancellation, -1 on invalid arguments or invalid regex (error in err_buf).
int nc_rg_search_dir(const nc_rg_dir_options_t *opts,
                     nc_rg_dir_stats_t *out_stats,
                     char *err_buf,
                     size_t err_buf_len);

// Searches a memory buffer forward (first match with offset >= start_offset)
// or backward (last match ending at or before start_offset, i.e., match.offset + match.len <= start_offset).
// Returns 1 if found, 0 if not found, -1 on invalid arguments or invalid regex.
int nc_rg_find_in_buffer(const uint8_t *haystack,
                         size_t haystack_len,
                         size_t start_offset,
                         bool forward,
                         const nc_rg_buffer_options_t *opts,
                         nc_rg_match_t *out_match,
                         char *err_buf,
                         size_t err_buf_len);

// Finds non-overlapping matches in [0, haystack_len), writing up to max_matches into out_matches.
// If out_total_count is non-NULL, receives total matches in buffer (up to an internal cap of 100000).
// Returns number of matches written to out_matches (>= 0), or -1 on error.
int64_t nc_rg_find_all_in_buffer(const uint8_t *haystack,
                                 size_t haystack_len,
                                 const nc_rg_buffer_options_t *opts,
                                 nc_rg_match_t *out_matches,
                                 size_t max_matches,
                                 size_t *out_total_count,
                                 char *err_buf,
                                 size_t err_buf_len);

// Opaque handle for a compiled linear-time full-string regex matcher (ReDoS-safe).
typedef struct nc_rg_regex nc_rg_regex_t;

// Compiles a regex pattern anchored to match the full input string (`\A(?:<pattern>)\z`).
// Returns NULL if the pattern is invalid UTF-8 or invalid regex syntax.
nc_rg_regex_t *nc_rg_regex_compile_full(const char *pattern, size_t pattern_len);

// Compiles an unanchored linear-time regex matcher (ReDoS-safe).
// Returns NULL if the pattern is invalid UTF-8 or invalid regex syntax.
nc_rg_regex_t *nc_rg_regex_compile(const char *pattern, size_t pattern_len, bool case_sensitive);

// Returns true iff the compiled regex matches the input byte slice.
// Thread-safe for concurrent calls on the same nc_rg_regex_t handle.
bool nc_rg_regex_is_match(const nc_rg_regex_t *re, const char *text, size_t text_len);

// Finds up to max_matches non-overlapping non-empty byte-offset matches in text,
// stopping early once max_matches entries are written.
// Thread-safe for concurrent calls on the same nc_rg_regex_t handle.
size_t nc_rg_regex_find_all(const nc_rg_regex_t *re,
                            const char *text,
                            size_t text_len,
                            nc_rg_match_t *out_matches,
                            size_t max_matches);

// Frees a compiled regex handle returned by nc_rg_regex_compile_full or nc_rg_regex_compile.
// Safe to call with NULL.
void nc_rg_regex_free(nc_rg_regex_t *re);

#ifdef __cplusplus
}
#endif
