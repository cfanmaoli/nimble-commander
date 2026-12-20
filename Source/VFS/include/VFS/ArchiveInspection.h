// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include "Host.h"
#include "VFSFile.h"
#include <cstddef>
#include <cstdint>
#include <ctime>
#include <string>
#include <string_view>
#include <vector>

namespace nc::vfs {

enum class ArchiveInspectionStatus : uint8_t {
    Ok = 0,
    EncryptedHeaders,
    DeferredLargeArchive,
    Cancelled,
    NotAnArchive,
    Error
};

struct ArchiveInspectionEntry {
    std::string path; // normalized relative POSIX path without leading or trailing '/'
    uint64_t uncompressed_size = 0;
    time_t mtime = 0; // Unix seconds, 0 when unknown
    bool is_dir = false;
    bool is_symlink = false;
    bool is_encrypted = false;
    std::string symlink_target;
};

struct ArchiveInspectionResult {
    ArchiveInspectionStatus status = ArchiveInspectionStatus::NotAnArchive;
    std::string format_name; // concise badge label, e.g. "ZIP", "7-Zip", "RAR", "TAR · GZIP"
    uint64_t compressed_size = 0;
    uint64_t uncompressed_size = 0;
    bool uncompressed_size_unknown = false; // true for raw single-stream files where listing skips decompression
    time_t archive_mtime = 0;
    size_t file_count = 0;
    size_t dir_count = 0;
    bool has_encrypted_entries = false;
    bool truncated = false;
    bool is_streaming_format = false;
    std::string error_detail;
    std::vector<ArchiveInspectionEntry> entries;
};

struct ArchiveInspectionOptions {
    size_t max_entries = 10'000;
    uint64_t streaming_auto_scan_limit = 50ULL * 1024ULL * 1024ULL;
    uint64_t remote_auto_scan_limit = 16ULL * 1024ULL * 1024ULL;
    bool force_scan = false;
};

// Returns true for formats whose headers require sequential decompression (e.g. .tar.gz, .tar.xz, .gz, .zst).
[[nodiscard]] bool IsStreamingArchivePath(std::string_view _path) noexcept;

// Produces a concise display badge label derived from filename extensions (e.g. "ZIP", "TAR · GZIP").
[[nodiscard]] std::string GuessArchiveFormatLabel(std::string_view _path);

// Read-only, cancellation-aware archive inspection via host path.
// Never prompts for passwords and never retains open file descriptors after returning.
[[nodiscard]] ArchiveInspectionResult InspectArchive(const VFSHostPtr &_host,
                                                     std::string_view _path,
                                                     const ArchiveInspectionOptions &_options = {},
                                                     const VFSCancelChecker &_cancel_checker = {});

// Read-only, cancellation-aware archive inspection directly from an opened (or openable) VFSFile.
// Useful for in-memory files and shared sequential-to-random wrapper cursors.
[[nodiscard]] ArchiveInspectionResult InspectArchiveFile(const VFSFilePtr &_file,
                                                         std::string_view _path_hint,
                                                         const ArchiveInspectionOptions &_options = {},
                                                         const VFSCancelChecker &_cancel_checker = {});

} // namespace nc::vfs
