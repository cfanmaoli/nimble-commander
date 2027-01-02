// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ArchiveMutation.h"
#include "Internal.h"
#include <Base/algo.h>
#include <algorithm>
#include <array>
#include <cerrno>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <filesystem>
#include <fmt/format.h>
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>
#include <thread>
#include <unistd.h>
#include <unordered_map>
#include <vector>

namespace nc::vfs::arc {

namespace {

struct timespec CurrentTimespec() noexcept
{
    struct timespec ts{};
    clock_gettime(CLOCK_REALTIME, &ts);
    return ts;
}

std::string MakeTempDirTemplate()
{
    std::error_code ec;
    std::filesystem::path base = std::filesystem::temp_directory_path(ec);
    if( ec || base.empty() )
        base = "/tmp";
    return (base / "nc-arc-stage-XXXXXX").native();
}

void ApplyStatToArchiveEntry(struct archive_entry *_dst, const struct stat &_st) noexcept
{
    archive_entry_set_mode(_dst, _st.st_mode);
    archive_entry_set_uid(_dst, _st.st_uid);
    archive_entry_set_gid(_dst, _st.st_gid);
    archive_entry_set_mtime(_dst, _st.st_mtimespec.tv_sec, _st.st_mtimespec.tv_nsec);
    archive_entry_set_atime(_dst, _st.st_atimespec.tv_sec, _st.st_atimespec.tv_nsec);
    archive_entry_set_ctime(_dst, _st.st_ctimespec.tv_sec, _st.st_ctimespec.tv_nsec);
    if( _st.st_birthtimespec.tv_sec != 0 )
        archive_entry_set_birthtime(_dst, _st.st_birthtimespec.tv_sec, _st.st_birthtimespec.tv_nsec);
}

std::string ToArchiveRelativePathname(std::string_view _norm_path, bool _is_dir)
{
    std::string rel = _norm_path.starts_with('/') ? std::string(_norm_path.substr(1)) : std::string(_norm_path);
    if( _is_dir && !rel.empty() && rel.back() != '/' )
        rel += '/';
    return rel;
}

struct WriteCallbackCtx {
    VFSFile *file = nullptr;
    const VFSCancelChecker *cancel_checker = nullptr;
    std::optional<Error> error;
};

la_ssize_t LibarchiveWriteCallback(struct archive * /*_a*/, void *_client_data, const void *_buffer, size_t _length)
{
    auto *ctx = static_cast<WriteCallbackCtx *>(_client_data);
    if( ctx->cancel_checker && *ctx->cancel_checker && (*ctx->cancel_checker)() ) {
        ctx->error = Error{Error::POSIX, ECANCELED};
        return -1;
    }

    const auto *ptr = static_cast<const char *>(_buffer);
    size_t remaining = _length;
    while( remaining > 0 ) {
        const std::expected<size_t, Error> written = ctx->file->Write(ptr, remaining);
        if( !written ) {
            ctx->error = written.error();
            return -1;
        }
        if( *written == 0 ) {
            ctx->error = Error{Error::POSIX, EIO};
            return -1;
        }
        ptr += *written;
        remaining -= *written;
    }
    return static_cast<la_ssize_t>(_length);
}

std::expected<void, Error> ConfigureArchiveWriter(struct archive *_out_arc,
                                                  const ArchiveFormatInfo &_format,
                                                  const std::optional<std::string> &_password)
{
    const int base_fmt = _format.format_code & ARCHIVE_FORMAT_BASE_MASK;
    if( base_fmt == ARCHIVE_FORMAT_ZIP ) {
        if( archive_write_set_format_zip(_out_arc) != ARCHIVE_OK )
            return std::unexpected(Error{Error::POSIX, EIO});
        if( archive_write_add_filter_none(_out_arc) != ARCHIVE_OK )
            return std::unexpected(Error{Error::POSIX, EIO});
        if( _format.has_encrypted && _password && !_password->empty() ) {
            if( archive_write_set_options(_out_arc, "zip:encryption=aes256") != ARCHIVE_OK )
                return std::unexpected(Error{Error::POSIX, ENOTSUP});
            if( archive_write_set_options(_out_arc, "zip:experimental") != ARCHIVE_OK )
                return std::unexpected(Error{Error::POSIX, ENOTSUP});
            if( archive_write_set_passphrase(_out_arc, _password->c_str()) != ARCHIVE_OK )
                return std::unexpected(Error{Error::POSIX, EINVAL});
        }
        return {};
    }

    if( base_fmt == ARCHIVE_FORMAT_7ZIP ) {
        if( archive_write_set_format_7zip(_out_arc) != ARCHIVE_OK )
            return std::unexpected(Error{Error::POSIX, EIO});
        if( archive_write_add_filter_none(_out_arc) != ARCHIVE_OK )
            return std::unexpected(Error{Error::POSIX, EIO});
        return {};
    }

    if( base_fmt == ARCHIVE_FORMAT_TAR ) {
        if( archive_write_set_format_pax(_out_arc) != ARCHIVE_OK )
            return std::unexpected(Error{Error::POSIX, EIO});
        int filter_rc = ARCHIVE_FATAL;
        switch( _format.filter_code ) {
            case ARCHIVE_FILTER_NONE:
                filter_rc = archive_write_add_filter_none(_out_arc);
                break;
            case ARCHIVE_FILTER_GZIP:
                filter_rc = archive_write_add_filter_gzip(_out_arc);
                break;
            case ARCHIVE_FILTER_BZIP2:
                filter_rc = archive_write_add_filter_bzip2(_out_arc);
                break;
            case ARCHIVE_FILTER_XZ:
                filter_rc = archive_write_add_filter_xz(_out_arc);
                if( filter_rc == ARCHIVE_OK ) {
                    const unsigned xz_threads = std::clamp(std::thread::hardware_concurrency(), 1u, 8u);
                    const std::string threads_str = std::to_string(xz_threads);
                    if( archive_write_set_filter_option(_out_arc, "xz", "threads", threads_str.c_str()) != ARCHIVE_OK )
                        archive_clear_error(_out_arc);
                }
                break;
            case ARCHIVE_FILTER_ZSTD:
                filter_rc = archive_write_add_filter_zstd(_out_arc);
                if( filter_rc == ARCHIVE_OK ) {
                    if( archive_write_set_filter_option(_out_arc, "zstd", "threads", "0") != ARCHIVE_OK )
                        archive_clear_error(_out_arc);
                }
                break;
            default:
                return std::unexpected(Error{Error::POSIX, ENOTSUP});
        }
        if( filter_rc != ARCHIVE_OK )
            return std::unexpected(Error{Error::POSIX, EIO});
        return {};
    }

    return std::unexpected(Error{Error::POSIX, ENOTSUP});
}

Error LibarchiveError(struct archive *_arc, const WriteCallbackCtx &_ctx)
{
    if( _ctx.error )
        return *_ctx.error;
    const int err = archive_errno(_arc);
    return Error{Error::POSIX, err != 0 ? err : EIO};
}

} // namespace

bool ArchiveFormatInfo::IsEditableFormat(const int _format_code,
                                         const int _filter_code,
                                         const int _filter_count,
                                         const bool _has_encrypted,
                                         const bool _has_password) noexcept
{
    if( _filter_count > 2 )
        return false;

    const int base_fmt = _format_code & ARCHIVE_FORMAT_BASE_MASK;
    if( base_fmt == ARCHIVE_FORMAT_ZIP ) {
        if( _filter_code != ARCHIVE_FILTER_NONE )
            return false;
        if( _has_encrypted && !_has_password )
            return false;
        return true;
    }

    if( base_fmt == ARCHIVE_FORMAT_7ZIP ) {
        return _filter_code == ARCHIVE_FILTER_NONE && !_has_encrypted;
    }

    if( base_fmt == ARCHIVE_FORMAT_TAR ) {
        if( _has_encrypted )
            return false;
        switch( _filter_code ) {
            case ARCHIVE_FILTER_NONE:
            case ARCHIVE_FILTER_GZIP:
            case ARCHIVE_FILTER_BZIP2:
            case ARCHIVE_FILTER_XZ:
            case ARCHIVE_FILTER_ZSTD:
                return true;
            default:
                return false;
        }
    }

    return false;
}

std::optional<std::string> NormalizeArchivePath(const std::string_view _path)
{
    if( _path.empty() || _path[0] != '/' )
        return std::nullopt;

    std::string out;
    out.reserve(_path.size());

    size_t pos = 0;
    while( pos < _path.size() ) {
        while( pos < _path.size() && _path[pos] == '/' )
            ++pos;
        if( pos == _path.size() )
            break;

        const size_t next_slash = _path.find('/', pos);
        const std::string_view comp =
            next_slash == std::string_view::npos ? _path.substr(pos) : _path.substr(pos, next_slash - pos);
        if( comp == "." || comp == ".." )
            return std::nullopt;

        out.push_back('/');
        out.append(comp);

        if( next_slash == std::string_view::npos )
            break;
        pos = next_slash + 1;
    }

    if( out.empty() )
        out = "/";
    return out;
}

std::string_view ArchiveParentDir(const std::string_view _norm_path) noexcept
{
    if( _norm_path.empty() || _norm_path == "/" )
        return {};
    const size_t slash = _norm_path.rfind('/');
    if( slash == std::string_view::npos )
        return {};
    if( slash == 0 )
        return "/";
    return _norm_path.substr(0, slash);
}

std::string_view ArchiveEntryName(const std::string_view _norm_path) noexcept
{
    if( _norm_path.empty() || _norm_path == "/" )
        return {};
    const size_t slash = _norm_path.rfind('/');
    if( slash == std::string_view::npos )
        return _norm_path;
    return _norm_path.substr(slash + 1);
}

std::string EnsureTrailingSlashPath(const std::string_view _norm_dir)
{
    if( _norm_dir.empty() || _norm_dir == "/" )
        return "/";
    std::string result(_norm_dir);
    if( result.back() != '/' )
        result.push_back('/');
    return result;
}

ArchiveOverlay::~ArchiveOverlay()
{
    Clear();
}

void ArchiveOverlay::Clear() noexcept
{
    for( const auto &[_, entry] : entries ) {
        if( entry.source == StagedEntry::Source::StagedFile && !entry.temp_path.empty() ) {
            std::error_code ec;
            std::filesystem::remove(entry.temp_path, ec);
        }
    }
    entries.clear();
    touched_dirs.clear();
    dirty = false;
    next_temp_id = 0;
    if( !staging_dir.empty() ) {
        std::error_code ec;
        std::filesystem::remove_all(staging_dir, ec);
        staging_dir.clear();
    }
}

std::expected<std::string, Error> ArchiveOverlay::AllocateStagingFilePath()
{
    if( staging_dir.empty() ) {
        std::string tmpl = MakeTempDirTemplate();
        std::vector<char> buf(tmpl.begin(), tmpl.end());
        buf.push_back('\0');
        char *created = mkdtemp(buf.data());
        if( created == nullptr )
            return std::unexpected(Error{Error::POSIX, errno});
        staging_dir = created;
    }
    return fmt::format("{}/f_{}", staging_dir, ++next_temp_id);
}

bool ArchiveOverlay::Exists(const std::string_view _norm_path) const noexcept
{
    return _norm_path == "/" || entries.contains(_norm_path);
}

bool ArchiveOverlay::IsDir(const std::string_view _norm_path) const noexcept
{
    if( _norm_path == "/" )
        return true;
    const auto it = entries.find(_norm_path);
    return it != entries.end() && S_ISDIR(it->second.st.st_mode);
}

bool ArchiveOverlay::HasChildren(const std::string_view _norm_dir) const noexcept
{
    if( _norm_dir == "/" )
        return !entries.empty();
    const std::string prefix = std::string(_norm_dir) + "/";
    const auto it = entries.lower_bound(prefix);
    return it != entries.end() && it->first.starts_with(prefix);
}

const StagedEntry *ArchiveOverlay::Find(const std::string_view _norm_path) const noexcept
{
    const auto it = entries.find(_norm_path);
    return it == entries.end() ? nullptr : &it->second;
}

StagedEntry *ArchiveOverlay::Find(const std::string_view _norm_path) noexcept
{
    const auto it = entries.find(_norm_path);
    return it == entries.end() ? nullptr : &it->second;
}

std::expected<void, Error> ArchiveOverlay::CreateDirectory(const std::string_view _norm_path, const int _mode)
{
    if( _norm_path == "/" )
        return std::unexpected(Error{Error::POSIX, EEXIST});

    const std::string_view parent = ArchiveParentDir(_norm_path);
    if( !IsDir(parent) )
        return std::unexpected(Error{Error::POSIX, Exists(parent) ? ENOTDIR : ENOENT});

    if( Exists(_norm_path) )
        return std::unexpected(Error{Error::POSIX, EEXIST});

    StagedEntry entry;
    entry.source = StagedEntry::Source::CreatedDir;
    const auto now = CurrentTimespec();
    entry.st.st_mode = static_cast<mode_t>(S_IFDIR | ((_mode & 07777) != 0 ? (_mode & 07777) : 0755));
    entry.st.st_mtimespec = now;
    entry.st.st_atimespec = now;
    entry.st.st_ctimespec = now;
    entry.st.st_birthtimespec = now;
    entry.st.st_uid = getuid();
    entry.st.st_gid = getgid();

    entries.emplace(std::string(_norm_path), std::move(entry));
    dirty = true;
    touched_dirs.insert(EnsureTrailingSlashPath(parent));
    return {};
}

std::expected<void, Error> ArchiveOverlay::CreateSymlink(const std::string_view _norm_path,
                                                         const std::string_view _target)
{
    if( _norm_path == "/" )
        return std::unexpected(Error{Error::POSIX, EEXIST});

    const std::string_view parent = ArchiveParentDir(_norm_path);
    if( !IsDir(parent) )
        return std::unexpected(Error{Error::POSIX, Exists(parent) ? ENOTDIR : ENOENT});

    if( Exists(_norm_path) )
        return std::unexpected(Error{Error::POSIX, EEXIST});

    StagedEntry entry;
    entry.source = StagedEntry::Source::CreatedSymlink;
    entry.symlink_target = std::string(_target);
    const auto now = CurrentTimespec();
    entry.st.st_mode = static_cast<mode_t>(S_IFLNK | 0777);
    entry.st.st_size = static_cast<off_t>(_target.size());
    entry.st.st_mtimespec = now;
    entry.st.st_atimespec = now;
    entry.st.st_ctimespec = now;
    entry.st.st_birthtimespec = now;
    entry.st.st_uid = getuid();
    entry.st.st_gid = getgid();

    entries.emplace(std::string(_norm_path), std::move(entry));
    dirty = true;
    touched_dirs.insert(EnsureTrailingSlashPath(parent));
    return {};
}

std::expected<void, Error> ArchiveOverlay::PutStagedFile(const std::string_view _norm_path,
                                                         std::string _temp_path,
                                                         const uint64_t _size,
                                                         const uint16_t _mode,
                                                         const bool _overwrite)
{
    if( _norm_path == "/" )
        return std::unexpected(Error{Error::POSIX, EISDIR});

    const std::string_view parent = ArchiveParentDir(_norm_path);
    if( !IsDir(parent) )
        return std::unexpected(Error{Error::POSIX, Exists(parent) ? ENOTDIR : ENOENT});

    const auto existing = entries.find(_norm_path);
    if( existing != entries.end() ) {
        if( S_ISDIR(existing->second.st.st_mode) )
            return std::unexpected(Error{Error::POSIX, EISDIR});
        if( !_overwrite )
            return std::unexpected(Error{Error::POSIX, EEXIST});
        if( existing->second.source == StagedEntry::Source::StagedFile && !existing->second.temp_path.empty() &&
            existing->second.temp_path != _temp_path ) {
            std::error_code ec;
            std::filesystem::remove(existing->second.temp_path, ec);
        }
    }

    StagedEntry entry;
    entry.source = StagedEntry::Source::StagedFile;
    entry.temp_path = std::move(_temp_path);
    const auto now = CurrentTimespec();
    const uint16_t perm = (_mode & 07777) != 0 ? (_mode & 07777) : 0644;
    entry.st.st_mode = static_cast<mode_t>(S_IFREG | perm);
    entry.st.st_size = static_cast<off_t>(_size);
    entry.st.st_mtimespec = now;
    entry.st.st_atimespec = now;
    entry.st.st_ctimespec = now;
    entry.st.st_birthtimespec = now;
    entry.st.st_uid = getuid();
    entry.st.st_gid = getgid();

    entries.insert_or_assign(std::string(_norm_path), std::move(entry));
    dirty = true;
    touched_dirs.insert(EnsureTrailingSlashPath(parent));
    return {};
}

std::expected<void, Error> ArchiveOverlay::Unlink(const std::string_view _norm_path)
{
    if( _norm_path == "/" )
        return std::unexpected(Error{Error::POSIX, EISDIR});

    const auto it = entries.find(_norm_path);
    if( it == entries.end() )
        return std::unexpected(Error{Error::POSIX, ENOENT});
    if( S_ISDIR(it->second.st.st_mode) )
        return std::unexpected(Error{Error::POSIX, EISDIR});

    if( it->second.source == StagedEntry::Source::StagedFile && !it->second.temp_path.empty() ) {
        std::error_code ec;
        std::filesystem::remove(it->second.temp_path, ec);
    }

    const std::string parent = EnsureTrailingSlashPath(ArchiveParentDir(_norm_path));
    entries.erase(it);
    dirty = true;
    touched_dirs.insert(parent);
    return {};
}

std::expected<void, Error> ArchiveOverlay::RemoveDirectory(const std::string_view _norm_path)
{
    if( _norm_path == "/" )
        return std::unexpected(Error{Error::POSIX, EBUSY});

    const auto it = entries.find(_norm_path);
    if( it == entries.end() )
        return std::unexpected(Error{Error::POSIX, ENOENT});
    if( !S_ISDIR(it->second.st.st_mode) )
        return std::unexpected(Error{Error::POSIX, ENOTDIR});
    if( HasChildren(_norm_path) )
        return std::unexpected(Error{Error::POSIX, ENOTEMPTY});

    const std::string parent = EnsureTrailingSlashPath(ArchiveParentDir(_norm_path));
    entries.erase(it);
    dirty = true;
    touched_dirs.insert(parent);
    return {};
}

std::expected<void, Error> ArchiveOverlay::Rename(const std::string_view _old_norm, const std::string_view _new_norm)
{
    if( _old_norm == "/" || _new_norm == "/" )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const auto old_it = entries.find(_old_norm);
    if( old_it == entries.end() )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    if( _old_norm == _new_norm )
        return {};

    const bool old_is_dir = S_ISDIR(old_it->second.st.st_mode);
    if( old_is_dir ) {
        const std::string old_prefix = std::string(_old_norm) + "/";
        if( _new_norm.starts_with(old_prefix) )
            return std::unexpected(Error{Error::POSIX, EINVAL});
    }

    const std::string_view new_parent = ArchiveParentDir(_new_norm);
    if( !IsDir(new_parent) )
        return std::unexpected(Error{Error::POSIX, Exists(new_parent) ? ENOTDIR : ENOENT});

    const auto dst_it = entries.find(_new_norm);
    if( dst_it != entries.end() ) {
        const bool dst_is_dir = S_ISDIR(dst_it->second.st.st_mode);
        if( old_is_dir && !dst_is_dir )
            return std::unexpected(Error{Error::POSIX, ENOTDIR});
        if( !old_is_dir && dst_is_dir )
            return std::unexpected(Error{Error::POSIX, EISDIR});
        if( dst_is_dir && HasChildren(_new_norm) )
            return std::unexpected(Error{Error::POSIX, ENOTEMPTY});
        if( dst_it->second.source == StagedEntry::Source::StagedFile && !dst_it->second.temp_path.empty() ) {
            std::error_code ec;
            std::filesystem::remove(dst_it->second.temp_path, ec);
        }
        entries.erase(dst_it);
    }

    const std::string old_parent = EnsureTrailingSlashPath(ArchiveParentDir(_old_norm));
    const std::string dst_parent = EnsureTrailingSlashPath(new_parent);

    // Move the target entry itself
    auto moved_entry = std::move(old_it->second);
    moved_entry.meta_modified = true;
    entries.erase(old_it);
    entries.emplace(std::string(_new_norm), std::move(moved_entry));

    // If renaming a directory, move all descendants with the old prefix
    if( old_is_dir ) {
        const std::string old_prefix = std::string(_old_norm) + "/";
        const std::string new_prefix = std::string(_new_norm) + "/";
        std::vector<std::pair<std::string, StagedEntry>> descendants;
        for( auto it = entries.lower_bound(old_prefix); it != entries.end() && it->first.starts_with(old_prefix); ) {
            std::string renamed_key = new_prefix + it->first.substr(old_prefix.size());
            auto val = std::move(it->second);
            val.meta_modified = true;
            descendants.emplace_back(std::move(renamed_key), std::move(val));
            it = entries.erase(it);
        }
        for( auto &[k, v] : descendants )
            entries.emplace(std::move(k), std::move(v));
    }

    dirty = true;
    touched_dirs.insert(old_parent);
    touched_dirs.insert(dst_parent);
    return {};
}

std::expected<void, Error> ArchiveOverlay::SetTimes(const std::string_view _norm_path,
                                                    const std::optional<time_t> _birth_time,
                                                    const std::optional<time_t> _mod_time,
                                                    const std::optional<time_t> _chg_time,
                                                    const std::optional<time_t> _acc_time)
{
    if( _norm_path == "/" )
        return {};

    auto *entry = Find(_norm_path);
    if( !entry )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    if( _birth_time )
        entry->st.st_birthtimespec = {.tv_sec = *_birth_time, .tv_nsec = 0};
    if( _mod_time )
        entry->st.st_mtimespec = {.tv_sec = *_mod_time, .tv_nsec = 0};
    if( _chg_time )
        entry->st.st_ctimespec = {.tv_sec = *_chg_time, .tv_nsec = 0};
    if( _acc_time )
        entry->st.st_atimespec = {.tv_sec = *_acc_time, .tv_nsec = 0};
    entry->meta_modified = true;
    dirty = true;
    touched_dirs.insert(EnsureTrailingSlashPath(ArchiveParentDir(_norm_path)));
    return {};
}

std::expected<void, Error> ArchiveOverlay::SetPermissions(const std::string_view _norm_path, const uint16_t _mode)
{
    if( _norm_path == "/" )
        return {};

    auto *entry = Find(_norm_path);
    if( !entry )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    entry->st.st_mode = static_cast<mode_t>((entry->st.st_mode & S_IFMT) | (_mode & 07777));
    entry->meta_modified = true;
    dirty = true;
    touched_dirs.insert(EnsureTrailingSlashPath(ArchiveParentDir(_norm_path)));
    return {};
}

uint64_t ArchiveOverlay::EstimatedPayloadBytes() const noexcept
{
    uint64_t total = 0;
    for( const auto &[_, entry] : entries ) {
        if( S_ISREG(entry.st.st_mode) && entry.st.st_size > 0 )
            total += static_cast<uint64_t>(entry.st.st_size);
    }
    return total;
}

std::expected<void, Error> RewriteArchiveWithLibarchive(struct ::archive *_in_arc,
                                                        const ArchiveFormatInfo &_format,
                                                        const std::optional<std::string> &_password,
                                                        const ArchiveOverlay &_overlay,
                                                        VFSFile &_out_file,
                                                        const VFSCancelChecker &_cancel_checker)
{
    struct TargetRef {
        std::string_view norm_path;
        const StagedEntry *entry = nullptr;
    };

    // Map each surviving original archive entry UID to its destination path and staged metadata.
    std::unordered_map<uint32_t, TargetRef> surviving_originals;
    surviving_originals.reserve(_overlay.entries.size());
    for( const auto &[path, entry] : _overlay.entries ) {
        if( entry.source == StagedEntry::Source::Original && entry.orig_aruid != 0 &&
            entry.orig_aruid != SyntheticArUID ) {
            surviving_originals.emplace(entry.orig_aruid, TargetRef{.norm_path = path, .entry = &entry});
        }
    }

    struct archive *out_arc = archive_write_new();
    if( out_arc == nullptr )
        return std::unexpected(Error{Error::POSIX, ENOMEM});
    auto free_out = at_scope_end([&] {
        if( out_arc != nullptr ) {
            archive_write_free(out_arc);
            out_arc = nullptr;
        }
    });

    if( const auto rc = ConfigureArchiveWriter(out_arc, _format, _password); !rc )
        return rc;

    archive_write_set_bytes_per_block(out_arc, 256 * 1024);
    archive_write_set_bytes_in_last_block(out_arc, 1);

    WriteCallbackCtx write_ctx;
    write_ctx.file = &_out_file;
    write_ctx.cancel_checker = &_cancel_checker;

    if( archive_write_open(out_arc, &write_ctx, nullptr, LibarchiveWriteCallback, nullptr) != ARCHIVE_OK )
        return std::unexpected(LibarchiveError(out_arc, write_ctx));

    constexpr size_t kChunkSize = size_t{256} * 1024;
    std::vector<char> copy_buf(kChunkSize);

    // Pass 1: Stream surviving Original entries directly from the source archive.
    if( _in_arc != nullptr && !surviving_originals.empty() ) {
        struct archive_entry *src_entry = nullptr;
        uint32_t aruid = 0;
        int ret = 0;
        while( (ret = archive_read_next_header(_in_arc, &src_entry)) == ARCHIVE_OK ) {
            if( _cancel_checker && _cancel_checker() )
                return std::unexpected(Error{Error::POSIX, ECANCELED});

            ++aruid;
            const auto target_it = surviving_originals.find(aruid);
            if( target_it == surviving_originals.end() ) {
                archive_read_data_skip(_in_arc);
                continue;
            }

            const TargetRef &target = target_it->second;
            const StagedEntry &staged = *target.entry;
            const bool is_dir = S_ISDIR(staged.st.st_mode);
            const bool is_reg = S_ISREG(staged.st.st_mode);

            struct archive_entry *dst_entry = archive_entry_clone(src_entry);
            if( dst_entry == nullptr )
                return std::unexpected(Error{Error::POSIX, ENOMEM});
            auto free_entry = at_scope_end([&] { archive_entry_free(dst_entry); });

            const std::string rel_path = ToArchiveRelativePathname(target.norm_path, is_dir);
            archive_entry_set_pathname(dst_entry, rel_path.c_str());

            if( staged.meta_modified )
                ApplyStatToArchiveEntry(dst_entry, staged.st);
            if( is_dir )
                archive_entry_set_size(dst_entry, 0);

            if( archive_write_header(out_arc, dst_entry) != ARCHIVE_OK )
                return std::unexpected(LibarchiveError(out_arc, write_ctx));

            if( is_reg && archive_entry_size(dst_entry) > 0 ) {
                while( true ) {
                    if( _cancel_checker && _cancel_checker() )
                        return std::unexpected(Error{Error::POSIX, ECANCELED});

                    const la_ssize_t n_read = archive_read_data(_in_arc, copy_buf.data(), copy_buf.size());
                    if( n_read == 0 )
                        break;
                    if( n_read < 0 ) {
                        const int err = archive_errno(_in_arc);
                        return std::unexpected(Error{Error::POSIX, err != 0 ? err : EIO});
                    }

                    size_t offset = 0;
                    while( offset < static_cast<size_t>(n_read) ) {
                        const la_ssize_t n_written =
                            archive_write_data(out_arc, copy_buf.data() + offset, static_cast<size_t>(n_read) - offset);
                        if( n_written < 0 )
                            return std::unexpected(LibarchiveError(out_arc, write_ctx));
                        if( n_written == 0 )
                            return std::unexpected(Error{Error::POSIX, EIO});
                        offset += static_cast<size_t>(n_written);
                    }
                }
            }
        }
        if( ret != ARCHIVE_EOF && ret != ARCHIVE_WARN ) {
            const int err = archive_errno(_in_arc);
            return std::unexpected(Error{Error::POSIX, err != 0 ? err : EIO});
        }
    }

    // Pass 2: Emit newly created directories, symlinks, staged files, and synthetic dirs that became
    // empty or had metadata explicitly modified.
    for( const auto &[path, staged] : _overlay.entries ) {
        if( _cancel_checker && _cancel_checker() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});

        if( staged.source == StagedEntry::Source::Original ) {
            if( staged.orig_aruid != SyntheticArUID )
                continue;
            // Only emit a synthetic directory explicitly if it has no children or its metadata changed.
            if( _overlay.HasChildren(path) && !staged.meta_modified )
                continue;
        }

        struct archive_entry *dst_entry = archive_entry_new();
        if( dst_entry == nullptr )
            return std::unexpected(Error{Error::POSIX, ENOMEM});
        auto free_entry = at_scope_end([&] { archive_entry_free(dst_entry); });

        const bool is_dir = S_ISDIR(staged.st.st_mode);
        const std::string rel_path = ToArchiveRelativePathname(path, is_dir);
        archive_entry_set_pathname(dst_entry, rel_path.c_str());
        ApplyStatToArchiveEntry(dst_entry, staged.st);

        if( is_dir ) {
            archive_entry_set_filetype(dst_entry, AE_IFDIR);
            archive_entry_set_size(dst_entry, 0);
            if( archive_write_header(out_arc, dst_entry) != ARCHIVE_OK )
                return std::unexpected(LibarchiveError(out_arc, write_ctx));
        }
        else if( S_ISLNK(staged.st.st_mode) ) {
            archive_entry_set_filetype(dst_entry, AE_IFLNK);
            archive_entry_set_symlink(dst_entry, staged.symlink_target.c_str());
            archive_entry_set_size(dst_entry, 0);
            if( archive_write_header(out_arc, dst_entry) != ARCHIVE_OK )
                return std::unexpected(LibarchiveError(out_arc, write_ctx));
        }
        else if( staged.source == StagedEntry::Source::StagedFile ) {
            const int fd = ::open(staged.temp_path.c_str(), O_RDONLY);
            if( fd < 0 )
                return std::unexpected(Error{Error::POSIX, errno});
            auto close_fd = at_scope_end([&] { ::close(fd); });

            archive_entry_set_filetype(dst_entry, AE_IFREG);
            archive_entry_set_size(dst_entry, staged.st.st_size);
            if( archive_write_header(out_arc, dst_entry) != ARCHIVE_OK )
                return std::unexpected(LibarchiveError(out_arc, write_ctx));

            while( true ) {
                if( _cancel_checker && _cancel_checker() )
                    return std::unexpected(Error{Error::POSIX, ECANCELED});

                const ssize_t n_read = ::read(fd, copy_buf.data(), copy_buf.size());
                if( n_read == 0 )
                    break;
                if( n_read < 0 ) {
                    if( errno == EINTR )
                        continue;
                    return std::unexpected(Error{Error::POSIX, errno});
                }

                size_t offset = 0;
                while( offset < static_cast<size_t>(n_read) ) {
                    const la_ssize_t n_written =
                        archive_write_data(out_arc, copy_buf.data() + offset, static_cast<size_t>(n_read) - offset);
                    if( n_written < 0 )
                        return std::unexpected(LibarchiveError(out_arc, write_ctx));
                    if( n_written == 0 )
                        return std::unexpected(Error{Error::POSIX, EIO});
                    offset += static_cast<size_t>(n_written);
                }
            }
        }
    }

    if( archive_write_close(out_arc) != ARCHIVE_OK )
        return std::unexpected(LibarchiveError(out_arc, write_ctx));

    return {};
}

} // namespace nc::vfs::arc
