// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <VFS/FileWindow.h>
#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace nc::viewer {

struct BufferSearchQuery {
    std::string pattern; // UTF-8 pattern, or raw byte sequence when is_hex_bytes == true
    bool is_regex = false;
    bool case_sensitive = false;
    bool whole_word = false;
    bool is_hex_bytes = false;
};

struct BufferSearchResult {
    enum class Status : uint8_t {
        Found,
        NotFound,
        InvalidRegex,
        Cancelled,
        IOError,
    };

    Status status = Status::NotFound;
    CFRange range = CFRangeMake(-1, 0); // global file byte offset & length
    bool wrapped = false;
    std::string error_message;
};

struct WindowSearchMatches {
    std::vector<CFRange> ranges; // global byte ranges inside the scanned window
    size_t total_count = 0;      // total matches inside the scanned window
    bool invalid_regex = false;
    std::string error_message;
};

// Parses hex byte strings such as "4D 5A 90", "0x4d, 0x5a", or "CAFEBABE" into raw bytes.
// Returns std::nullopt if the input is empty, contains non-hex characters, or has odd nibbles.
[[nodiscard]] std::optional<std::vector<uint8_t>> ParseHexBytePattern(std::string_view _input);

// Validates a regex pattern with the ripgrep engine. Returns std::nullopt if valid,
// or an error message if invalid.
[[nodiscard]] std::optional<std::string>
ValidateSearchRegex(std::string_view _pattern, bool _case_sensitive, bool _whole_word);

// Searches an entire FileWindow forward or backward from `_start_offset`, wrapping around once if needed.
// For backward search, finds the last match ending at or before `_start_offset`.
[[nodiscard]] BufferSearchResult SearchInFileWindow(nc::vfs::FileWindow &_window,
                                                    uint64_t _start_offset,
                                                    bool _forward,
                                                    const BufferSearchQuery &_query,
                                                    const std::function<bool()> &_cancel = nullptr);

// Finds all non-overlapping matches inside a single loaded memory window for visible-window highlighting
// and match counting.
[[nodiscard]] WindowSearchMatches FindAllMatchesInWindow(const uint8_t *_data,
                                                         size_t _size,
                                                         uint64_t _window_pos,
                                                         const BufferSearchQuery &_query,
                                                         size_t _max_ranges = 4096);

} // namespace nc::viewer
