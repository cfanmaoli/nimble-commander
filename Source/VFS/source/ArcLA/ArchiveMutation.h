// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Base/Error.h>
#include <VFS/VFSDeclarations.h>
#include <VFS/VFSFile.h>
#include <cstdint>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <sys/stat.h>

struct archive;

namespace nc::vfs::arc {

struct ArchiveFormatInfo {
    int format_code = 0;  // libarchive ARCHIVE_FORMAT_*
    int filter_code = 0;  // libarchive ARCHIVE_FILTER_* (outermost filter)
    int filter_count = 0; // archive_filter_count() including trailing NONE
    bool has_encrypted = false;
    bool editable = false;

    [[nodiscard]] static bool IsEditableFormat(int _format_code,
                                               int _filter_code,
                                               int _filter_count,
                                               bool _has_encrypted,
                                               bool _has_password) noexcept;
};

// Normalizes an archive path: must start with '/', collapses consecutive slashes, strips trailing
// slashes (except root "/"), and rejects "." or ".." path components.
[[nodiscard]] std::optional<std::string> NormalizeArchivePath(std::string_view _path);

// Parent directory of a normalized path without trailing slash (except root "/"). Returns "" for "/".
[[nodiscard]] std::string_view ArchiveParentDir(std::string_view _norm_path) noexcept;

// Entry filename of a normalized path. Returns "" for "/".
[[nodiscard]] std::string_view ArchiveEntryName(std::string_view _norm_path) noexcept;

// Converts a normalized directory path ("/" or "/a/b") to trailing-slash form ("/" or "/a/b/").
[[nodiscard]] std::string EnsureTrailingSlashPath(std::string_view _norm_dir);

struct StagedEntry {
    enum class Source : uint8_t {
        Original,
        StagedFile,
        CreatedDir,
        CreatedSymlink,
    };

    Source source = Source::Original;
    uint32_t orig_aruid = 0;
    std::string temp_path;
    std::string symlink_target;
    struct stat st{};
    bool meta_modified = false;
};

// Mutable canonical snapshot of an archive during a write transaction.
class ArchiveOverlay
{
public:
    ArchiveOverlay() = default;
    ArchiveOverlay(const ArchiveOverlay &) = delete;
    ArchiveOverlay(ArchiveOverlay &&) noexcept = delete;
    ~ArchiveOverlay();
    ArchiveOverlay &operator=(const ArchiveOverlay &) = delete;
    ArchiveOverlay &operator=(ArchiveOverlay &&) noexcept = delete;

    void Clear() noexcept;

    [[nodiscard]] std::expected<std::string, Error> AllocateStagingFilePath();

    [[nodiscard]] bool Exists(std::string_view _norm_path) const noexcept;
    [[nodiscard]] bool IsDir(std::string_view _norm_path) const noexcept;
    [[nodiscard]] bool HasChildren(std::string_view _norm_dir) const noexcept;
    [[nodiscard]] const StagedEntry *Find(std::string_view _norm_path) const noexcept;
    [[nodiscard]] StagedEntry *Find(std::string_view _norm_path) noexcept;

    [[nodiscard]] std::expected<void, Error> CreateDirectory(std::string_view _norm_path, int _mode);
    [[nodiscard]] std::expected<void, Error> CreateSymlink(std::string_view _norm_path, std::string_view _target);
    [[nodiscard]] std::expected<void, Error>
    PutStagedFile(std::string_view _norm_path, std::string _temp_path, uint64_t _size, uint16_t _mode, bool _overwrite);
    [[nodiscard]] std::expected<void, Error> Unlink(std::string_view _norm_path);
    [[nodiscard]] std::expected<void, Error> RemoveDirectory(std::string_view _norm_path);
    [[nodiscard]] std::expected<void, Error> Rename(std::string_view _old_norm, std::string_view _new_norm);
    [[nodiscard]] std::expected<void, Error> SetTimes(std::string_view _norm_path,
                                                      std::optional<time_t> _birth_time,
                                                      std::optional<time_t> _mod_time,
                                                      std::optional<time_t> _chg_time,
                                                      std::optional<time_t> _acc_time);
    [[nodiscard]] std::expected<void, Error> SetPermissions(std::string_view _norm_path, uint16_t _mode);

    [[nodiscard]] uint64_t EstimatedPayloadBytes() const noexcept;

    std::map<std::string, StagedEntry, std::less<>> entries;
    std::string staging_dir;
    uint64_t next_temp_id = 0;
    bool dirty = false;
    std::set<std::string> touched_dirs; // trailing-slash directory paths modified in this batch
};

// Rebuilds an archive using libarchive by streaming surviving Original entries from _in_arc
// and writing all staged creations/modifications from _overlay into _out_file.
[[nodiscard]] std::expected<void, Error> RewriteArchiveWithLibarchive(struct ::archive *_in_arc,
                                                                      const ArchiveFormatInfo &_format,
                                                                      const std::optional<std::string> &_password,
                                                                      const ArchiveOverlay &_overlay,
                                                                      VFSFile &_out_file,
                                                                      const VFSCancelChecker &_cancel_checker = {});

} // namespace nc::vfs::arc
