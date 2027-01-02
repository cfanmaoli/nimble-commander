// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "CompressionJob.h"
#include "ParallelZipWriter.h"
#include "../NativeBulkScan.h"
#include <Base/StackAllocator.h>
#include <Base/UnorderedUtil.h>
#include <Base/algo.h>
#include <RoutedIO/RoutedIO.h>
#include <VFS/Native.h>
#include <ankerl/unordered_dense.h>
#include <algorithm>
#include <cerrno>
#include <fcntl.h>
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>
#include <thread>
#include <Utility/PathManip.h>
#include <VFS/AppleDoubleEA.h>
#include <sys/param.h>
#include <sys/xattr.h>
#include <typeinfo>
#include <unistd.h>
#include <fmt/format.h>

namespace nc::ops {

namespace {

// The option strings below were verified against libarchive 3.8.11 (the version this project
// links): archive_write_set_options() accepts them, and the archives written with them are read
// back with the matching compression method. A rejected option leaves the writer's default in
// place, hence the return value can be ignored.
void SetWriteOptions(struct archive *_archive, const std::string &_options) noexcept
{
    if( archive_write_set_options(_archive, _options.c_str()) != ARCHIVE_OK )
        archive_clear_error(_archive);
}

unsigned BoundedLzmaThreads(const int _level) noexcept
{
    const unsigned hw = std::max(1u, std::thread::hardware_concurrency());
    // liblzma MT blocks are 3 * dict_size (24 MiB at L6, 192 MiB at L9). Cap workers so
    // high-core Macs don't allocate multi-GiB encoder queues and hit ENOMEM.
    const unsigned cap = (_level >= 7) ? 4u : 8u;
    return std::min(hw, cap);
}

const char *ZipCompressionName(CompressionMethod _method) noexcept
{
    switch( _method ) {
        case CompressionMethod::store:
            return "store";
        case CompressionMethod::deflate:
            return "deflate";
        case CompressionMethod::bzip2:
            return "bzip2";
        case CompressionMethod::lzma:
            return "lzma";
        case CompressionMethod::zstd:
            return "zstd";
        default:
            return "deflate";
    }
}

const char *SevenZipCompressionName(CompressionMethod _method) noexcept
{
    switch( _method ) {
        case CompressionMethod::store:
            return "store";
        case CompressionMethod::deflate:
            return "deflate";
        case CompressionMethod::bzip2:
            return "bzip2";
        case CompressionMethod::lzma:
            return "lzma2"; // 7-Zip's LZMA implementation, libarchive doesn't accept "lzma" here
        case CompressionMethod::zstd:
            return "zstd";
        default:
            return "lzma2";
    }
}

const char *TarFilterOptionName(CompressionMethod _method) noexcept
{
    switch( _method ) {
        case CompressionMethod::gzip:
            return "gzip";
        case CompressionMethod::bzip2:
            return "bzip2";
        case CompressionMethod::xz:
            return "xz";
        case CompressionMethod::zstd:
            return "zstd";
        default:
            return nullptr;
    }
}

// Non-owning VFSFile adapter exposing extended attributes directly from an already-open native FD
// so BuildAppleDoubleFromEA() can read xattrs without re-opening the path.
class OpenFDXAttrFile final : public VFSFile
{
public:
    OpenFDXAttrFile(std::string_view _path, const VFSHostPtr &_host, int _fd) : VFSFile(_path, _host), m_FD(_fd) {}

    void XAttrIterateNames(const XAttrIterateNamesCallback &_handler) const override
    {
        if( m_FD < 0 || !_handler )
            return;
        char stack_buf[4096];
        std::vector<char> heap_buf;
        const char *data = stack_buf;
        ssize_t ret = ::flistxattr(m_FD, stack_buf, sizeof(stack_buf), 0);
        if( ret < 0 && errno == ERANGE ) {
            for( int attempt = 0; attempt < 4; ++attempt ) {
                const ssize_t needed = ::flistxattr(m_FD, nullptr, 0, 0);
                if( needed <= 0 )
                    return;
                heap_buf.resize(static_cast<size_t>(needed));
                ret = ::flistxattr(m_FD, heap_buf.data(), heap_buf.size(), 0);
                if( ret >= 0 ) {
                    data = heap_buf.data();
                    break;
                }
                if( errno != ERANGE )
                    return;
            }
        }
        if( ret <= 0 )
            return;
        for( const char *s = data, *const e = data + ret; s < e; ) {
            const std::string_view name{s};
            if( !_handler(name) )
                break;
            s += name.size() + 1;
        }
    }

    std::expected<size_t, Error>
    XAttrGet(const std::string_view _xattr_name, void *_buffer, const size_t _buf_size) const override
    {
        if( m_FD < 0 )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        StackAllocator alloc;
        const std::pmr::string name(_xattr_name, &alloc);
        const ssize_t ret = ::fgetxattr(m_FD, name.c_str(), _buffer, _buf_size, 0, 0);
        if( ret < 0 )
            return std::unexpected(Error{Error::POSIX, errno});
        return static_cast<size_t>(ret);
    }

private:
    int m_FD = -1;
};

} // namespace

// General TODO list for Compression:
// 1. there's no need to call stat() twice per element.
//    it's better to cache results gathered on scanning stage

struct CompressionJob::Source {
    enum class ItemFlags : uint8_t {
        none = 0 << 0,
        is_dir = 1 << 0,
        symlink = 1 << 1
    };

    struct ItemMeta {
        unsigned base_path_indx = 0; // m_BasePaths index
        uint16_t base_vfs_indx = 0;  // m_SourceHosts index
        ItemFlags flags = ItemFlags::none;
    };

    base::chained_strings filenames;
    std::vector<ItemMeta> metas;
    std::vector<VFSHostPtr> base_hosts;
    std::vector<std::string> base_paths;
    ankerl::unordered_dense::map<std::string, unsigned, UnorderedStringHashEqual, UnorderedStringHashEqual>
        base_path_to_index;

    uint16_t FindOrInsertHost(const VFSHostPtr &_h)
    {
        return static_cast<uint16_t>(linear_find_or_insert(base_hosts, _h));
    }

    unsigned FindOrInsertBasePath(const std::string &_path)
    {
        if( const auto it = base_path_to_index.find(_path); it != base_path_to_index.end() )
            return it->second;
        const auto idx = static_cast<unsigned>(base_paths.size());
        base_paths.push_back(_path);
        base_path_to_index.emplace(base_paths.back(), idx);
        return idx;
    }

    friend constexpr ItemFlags operator&(const ItemFlags &_lhs, const ItemFlags &_rhs)
    {
        return static_cast<ItemFlags>(static_cast<int>(_lhs) & static_cast<int>(_rhs));
    }

    friend constexpr ItemFlags operator|(const ItemFlags &_lhs, const ItemFlags &_rhs)
    {
        return static_cast<ItemFlags>(static_cast<int>(_lhs) | static_cast<int>(_rhs));
    }
};

CompressionJob::CompressionJob(std::vector<VFSListingItem> _src_files,
                               std::string _dst_root,
                               VFSHostPtr _dst_vfs,
                               std::string _password,
                               CompressionOptions _options)
    : m_InitialListingItems{std::move(_src_files)}, m_DstRoot{std::move(_dst_root)}, m_DstVFS{std::move(_dst_vfs)},
      m_Password{std::move(_password)}, m_Options{_options}
{
    m_Options.level = std::clamp(m_Options.level, 1, 9);
    // Only the zip container can encrypt its payload. The dialog already disables the password
    // controls for the other formats; this is the safety net for other callers.
    if( m_Options.format != CompressionFormat::zip )
        m_Password.clear();

    if( m_DstRoot.empty() || m_DstRoot.back() != '/' )
        m_DstRoot += '/';
}

CompressionJob::~CompressionJob()
{
    if( m_ArchiveEntry != nullptr ) {
        archive_entry_free(m_ArchiveEntry);
        m_ArchiveEntry = nullptr;
    }
    if( m_Archive != nullptr ) {
        archive_write_free(m_Archive);
        m_Archive = nullptr;
    }
    if( m_TargetFile ) {
        try {
            std::ignore = m_TargetFile->Close();
        } catch( ... ) {
        }
        m_TargetFile.reset();
    }
    if( m_TargetCreated && !m_TargetCommitted && IsStopped() && m_DstVFS )
        std::ignore = m_DstVFS->Unlink(m_TargetArchivePath);
}

struct archive_entry *CompressionJob::PrepareArchiveEntry()
{
    if( m_ArchiveEntry == nullptr )
        m_ArchiveEntry = archive_entry_new();
    else
        archive_entry_clear(m_ArchiveEntry);
    return m_ArchiveEntry;
}

void CompressionJob::Perform()
{
    using namespace std::literals;
    const std::string proposed_arcname = m_InitialListingItems.size() == 1
                                             ? std::string{m_InitialListingItems.front().Filename()}
                                             : "Archive"s; // Localize!

    m_TargetArchivePath = FindSuitableFilename(proposed_arcname);
    if( m_TargetArchivePath.empty() ) {
        Stop();
        return;
    }

    m_TargetPathDefined();

    if( auto source = ScanItems() )
        m_Source = std::make_unique<Source>(std::move(*source));
    else
        return;

    if( BlockIfPaused(); IsStopped() )
        return;

    BuildArchive(proposed_arcname);
}

bool CompressionJob::BuildArchive(const std::string &_proposed_arcname)
{
    if( BlockIfPaused(); IsStopped() )
        return false;

    // FindSuitableFilename() looked at the directory before the source scan, so the name it picked
    // can be taken by now. Claim it atomically (OF_NoExist is O_EXCL on the native host) and pick
    // another free name when that fails, instead of silently opening and overwriting whatever now
    // sits there. Without O_EXCL the old code would also have corrupted an existing file - the
    // open does not truncate and libarchive starts writing at offset zero.
    const auto flags = VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_NoExist | VFSFlags::OF_IRUsr |
                       VFSFlags::OF_IWUsr | VFSFlags::OF_IRGrp;
    const auto target_exists = [&] {
        return static_cast<bool>(m_DstVFS->Stat(m_TargetArchivePath, VFSFlags::F_NoFollow));
    };
    const auto advance_target = [&]() -> bool {
        m_TargetFile.reset();
        const std::string next_path = FindSuitableFilename(_proposed_arcname);
        if( next_path.empty() || next_path == m_TargetArchivePath )
            return false;
        m_TargetArchivePath = next_path;
        m_TargetPathDefined();
        return true;
    };

    std::expected<void, Error> open_rc = std::unexpected(Error{Error::POSIX, EIO});
    for( int attempt = 0; attempt != 16; ++attempt ) {
        const std::expected<std::shared_ptr<VFSFile>, Error> exp_file = m_DstVFS->CreateFile(m_TargetArchivePath);
        if( !exp_file ) {
            open_rc = std::unexpected(exp_file.error());
            // FTP/SFTP/WebDAV can report "already exists" with a host-specific error instead of
            // EEXIST. Ask the VFS whether the name is occupied before treating it as a hard error.
            if( target_exists() && advance_target() )
                continue;
            m_TargetWriteError(exp_file.error(), m_TargetArchivePath, *m_DstVFS);
            Stop();
            return false;
        }
        m_TargetFile = *exp_file;
        open_rc = m_TargetFile->Open(flags);
        if( open_rc ) {
            m_TargetCreated = true;
            break;
        }
        // Do not rely on the exact EEXIST code: remote hosts use their own error domains and
        // codes. A successful Stat after a failed exclusive open means the chosen name is busy.
        if( target_exists() && advance_target() )
            continue;
        m_TargetWriteError(open_rc.error(), m_TargetArchivePath, *m_DstVFS);
        Stop();
        return false;
    }
    if( !open_rc ) {
        m_TargetWriteError(open_rc.error(), m_TargetArchivePath, *m_DstVFS);
        Stop();
        return false;
    }

    if( CanUseParallelZipWriter() )
        return BuildParallelZipArchive();

    // Every setup failure below has to release the archive object and the half-created target file,
    // otherwise each attempt leaks libarchive state and leaves an unreadable file behind.
    const auto cleanup_failed_archive = [&] {
        if( m_Archive != nullptr ) {
            archive_write_free(m_Archive);
            m_Archive = nullptr;
        }
        std::ignore = m_TargetFile->Close();
        if( m_TargetCreated ) {
            std::ignore = m_DstVFS->Unlink(m_TargetArchivePath);
            m_TargetCreated = false; // the destructor must not unlink the path a second time
        }
    };
    m_Archive = archive_write_new();
    if( m_Archive == nullptr ) {
        m_TargetWriteError(Error{Error::POSIX, ENOMEM}, m_TargetArchivePath, *m_DstVFS);
        cleanup_failed_archive();
        Stop();
        return false;
    }
    const int effective_level = EffectiveArchiveCompressionLevel(m_Options.format, m_Options.method, m_Options.level);
    switch( m_Options.format ) {
        case CompressionFormat::zip:
            archive_write_set_format_zip(m_Archive);
            archive_write_add_filter_none(m_Archive);
            SetWriteOptions(m_Archive, fmt::format("zip:compression={}", ZipCompressionName(m_Options.method)));
            if( m_Options.method != CompressionMethod::store )
                SetWriteOptions(m_Archive, fmt::format("zip:compression-level={}", effective_level));
            // Do NOT set zip:threads=0 on libarchive 3.8.11: its zip:zstd writer spawns/joins a
            // fresh ZSTDMT thread pool per regular file (even tiny ones) and leaks those threads
            // if a write error transitions the archive into ARCHIVE_STATE_FATAL.
            break;
        case CompressionFormat::sevenzip:
            archive_write_set_format_7zip(m_Archive);
            archive_write_add_filter_none(m_Archive);
            SetWriteOptions(m_Archive, fmt::format("7zip:compression={}", SevenZipCompressionName(m_Options.method)));
            if( m_Options.method != CompressionMethod::store ) {
                SetWriteOptions(m_Archive, fmt::format("7zip:compression-level={}", effective_level));
                if( m_Options.method == CompressionMethod::lzma )
                    SetWriteOptions(m_Archive, fmt::format("7zip:threads={}", BoundedLzmaThreads(effective_level)));
                else
                    SetWriteOptions(m_Archive, "7zip:threads=0");
            }
            break;
        case CompressionFormat::tar: {
            archive_write_set_format_pax(m_Archive);
            switch( m_Options.method ) {
                case CompressionMethod::gzip:
                    archive_write_add_filter_gzip(m_Archive);
                    break;
                case CompressionMethod::bzip2:
                    archive_write_add_filter_bzip2(m_Archive);
                    break;
                case CompressionMethod::xz:
                    archive_write_add_filter_xz(m_Archive);
                    SetWriteOptions(m_Archive, fmt::format("xz:threads={}", BoundedLzmaThreads(effective_level)));
                    break;
                case CompressionMethod::zstd:
                    archive_write_add_filter_zstd(m_Archive);
                    SetWriteOptions(m_Archive, "zstd:threads=0");
                    break;
                default:
                    archive_write_add_filter_none(m_Archive);
                    break;
            }
            if( const char *filter = TarFilterOptionName(m_Options.method) )
                SetWriteOptions(m_Archive, fmt::format("{}:compression-level={}", filter, effective_level));
            break;
        }
    }

    if( !m_Password.empty() ) {
        if( archive_write_set_options(m_Archive, "zip:encryption=aes256") != ARCHIVE_OK ) {
            cleanup_failed_archive();
            Stop();
            return false;
        }
        if( archive_write_set_options(m_Archive, "zip:experimental") != ARCHIVE_OK ) {
            cleanup_failed_archive();
            Stop();
            return false;
        }
        if( archive_write_set_passphrase(m_Archive, m_Password.c_str()) != ARCHIVE_OK ) {
            cleanup_failed_archive();
            Stop();
            return false;
        }
    }

    m_WriteBuffer.clear();
    m_WriteBuffer.reserve(m_WriteBufferCapacity);

    if( archive_write_open(m_Archive, this, nullptr, WriteCallback, CloseCallback) != ARCHIVE_OK ) {
        m_TargetWriteError(m_TargetFileLastError.value_or(Error{Error::POSIX, EIO}), m_TargetArchivePath, *m_DstVFS);
        cleanup_failed_archive();
        Stop();
        return false;
    }
    archive_write_set_bytes_in_last_block(m_Archive, 1);

    ProcessItems();

    if( IsStopped() ) {
        // Already cancelled or failed during ProcessItems(): tear down immediately without
        // flushing/finalizing the archive or showing a duplicate m_TargetWriteError dialog.
        archive_write_free(m_Archive);
        m_Archive = nullptr;
        m_TargetFile.reset();
        if( m_TargetCreated ) {
            std::ignore = m_DstVFS->Unlink(m_TargetArchivePath);
            m_TargetCreated = false;
        }
        return true;
    }

    const int close_rc = archive_write_close(m_Archive);
    const bool flushed_ok = FlushWriteBuffer();
    archive_write_free(m_Archive);
    m_Archive = nullptr;

    const std::expected<void, Error> target_close_rc = m_TargetFile->Close();

    // A failed close leaves an incomplete archive behind - a full disk or a central directory
    // that couldn't be written must not be reported as a successful operation.
    if( close_rc != ARCHIVE_OK || !flushed_ok || !target_close_rc ) {
        const Error err =
            !target_close_rc ? target_close_rc.error() : m_TargetFileLastError.value_or(Error{Error::POSIX, EIO});
        m_TargetWriteError(err, m_TargetArchivePath, *m_DstVFS);
        Stop();
    }

    if( IsStopped() ) {
        if( m_TargetCreated ) {
            std::ignore = m_DstVFS->Unlink(m_TargetArchivePath);
            m_TargetCreated = false;
        }
    }
    else {
        m_TargetCommitted = true;
    }

    return true;
}

bool CompressionJob::CanUseParallelZipWriter() const noexcept
{
    if( m_Options.format != CompressionFormat::zip || IsEncrypted() )
        return false;
    return m_Options.method == CompressionMethod::store || m_Options.method == CompressionMethod::deflate ||
           m_Options.method == CompressionMethod::zstd;
}

bool CompressionJob::BuildParallelZipArchive()
{
    using IF = Source::ItemFlags;

    size_t reg_files = 0;
    for( const auto &meta : m_Source->metas ) {
        if( (meta.flags & IF::is_dir) != IF::is_dir && (meta.flags & IF::symlink) != IF::symlink )
            ++reg_files;
    }
    const uint64_t total_est_bytes = Statistics().VolumeTotal(Statistics::SourceType::Bytes);
    unsigned worker_count = 0;
    if( reg_files > 1 || total_est_bytes > ParallelZipWriter::kInMemoryThreshold ) {
        const unsigned hw = std::clamp(std::thread::hardware_concurrency(), 2u, 12u);
        if( m_Options.method == CompressionMethod::store )
            worker_count = std::min(hw, 4u);
        else if( total_est_bytes <= ParallelZipWriter::kInMemoryThreshold )
            worker_count = std::min<unsigned>(hw, static_cast<unsigned>(reg_files));
        else
            worker_count = hw;
    }

    ParallelZipWriter writer(
        *m_TargetFile,
        m_Options.method,
        m_Options.level,
        worker_count,
        [this] { return IsStopped(); },
        [this](const uint64_t _bytes) { Statistics().CommitProcessed(Statistics::SourceType::Bytes, _bytes); });

    const auto report_writer_error = [&](const Error &_err) {
        if( !IsStopped() && _err != Error{Error::POSIX, ECANCELED} )
            m_TargetWriteError(_err, m_TargetArchivePath, *m_DstVFS);
        Stop();
    };

    const auto submit_ea_bytes =
        [&](const std::span<const std::byte> _md, const std::string_view _source_fn, const time_t _mtime) -> bool {
        if( _md.empty() )
            return true;
        const std::string_view item_name = utility::PathManip::Filename(_source_fn);
        if( item_name.empty() ) {
            report_writer_error(Error{Error::POSIX, EINVAL});
            return false;
        }
        const std::string_view parent_path = utility::PathManip::Parent(_source_fn);
        ParallelZipWriter::EntryMetadata ea_meta{
            .zip_path = fmt::format("__MACOSX/{}._{}", parent_path, item_name),
            .mode = S_IFREG | 0644,
            .mtime = _mtime,
            .is_dir = false,
            .is_symlink = false,
        };
        std::vector<uint8_t> ea_payload(_md.size());
        std::memcpy(ea_payload.data(), _md.data(), _md.size());
        // libarchive 3.8.11's zip_read_mac_metadata() only decodes STORE (0) and DEFLATE (8) for
        // __MACOSX/._* AppleDouble entries and fails with "Unsupported ZIP compression method" on
        // Method 93 (zstd). Keep AppleDouble entries on DEFLATE (when zip+deflate) or STORE.
        const bool compress_ea = (m_Options.method == CompressionMethod::deflate);
        if( const auto rc = writer.AddInMemoryEntry(
                std::move(ea_meta), std::move(ea_payload), compress_ea, /*_report_bytes=*/false);
            !rc ) {
            report_writer_error(rc.error());
            return false;
        }
        return true;
    };

    const auto submit_eas_if_any = [&](VFSFile &_src, const std::string_view _source_fn, const time_t _mtime) -> bool {
        assert(!utility::PathManip::HasTrailingSlash(_source_fn));
        const std::vector<std::byte> md = vfs::BuildAppleDoubleFromEA(_src);
        return submit_ea_bytes(md, _source_fn, _mtime);
    };

    int index = 0;
    for( const auto &node : m_Source->filenames ) {
        if( BlockIfPaused(); IsStopped() )
            break;

        const auto meta = m_Source->metas[index++];
        const std::string rel_path = node.to_str_with_pref();
        const std::string full_path = EnsureNoTrailingSlash(m_Source->base_paths[meta.base_path_indx] + rel_path);
        auto &vfs = *m_Source->base_hosts[meta.base_vfs_indx];

        StepResult result = StepResult::Stopped;

        if( (meta.flags & IF::is_dir) == IF::is_dir ) {
            bool known_no_xattrs = false;
            mode_t dir_mode = S_IFDIR | 0755;
            time_t dir_mtime = 0;
            bool ok = false;

            if( CanUseNativeBulkScan(vfs) ) {
                struct ::stat native_stat{};
                while( true ) {
                    if( LStatNativePathWithXAttrHint(full_path.c_str(), native_stat, known_no_xattrs) == 0 ) {
                        dir_mode = native_stat.st_mode;
                        dir_mtime = native_stat.st_mtimespec.tv_sec;
                        ok = true;
                        break;
                    }
                    switch( m_SourceAccessError(Error{Error::POSIX, errno}, full_path, vfs) ) {
                        case SourceAccessErrorResolution::Stop:
                            Stop();
                            break;
                        case SourceAccessErrorResolution::Skip:
                            result = StepResult::Skipped;
                            break;
                        case SourceAccessErrorResolution::Retry:
                            continue;
                    }
                    break;
                }
            }
            else {
                while( true ) {
                    const std::expected<VFSStat, Error> exp_stat = vfs.Stat(full_path, VFSFlags::F_NoFollow);
                    if( exp_stat ) {
                        dir_mode = exp_stat->mode;
                        dir_mtime = exp_stat->mtime.tv_sec;
                        ok = true;
                        break;
                    }
                    switch( m_SourceAccessError(exp_stat.error(), full_path, vfs) ) {
                        case SourceAccessErrorResolution::Stop:
                            Stop();
                            break;
                        case SourceAccessErrorResolution::Skip:
                            result = StepResult::Skipped;
                            break;
                        case SourceAccessErrorResolution::Retry:
                            continue;
                    }
                    break;
                }
            }

            if( ok ) {
                ParallelZipWriter::EntryMetadata entry_meta{
                    .zip_path = rel_path,
                    .mode = dir_mode,
                    .mtime = dir_mtime,
                    .is_dir = true,
                    .is_symlink = false,
                };
                if( const auto rc = writer.AddInMemoryEntry(
                        std::move(entry_meta), {}, /*_allow_compress=*/false, /*_report_bytes=*/false);
                    !rc ) {
                    report_writer_error(rc.error());
                    break;
                }
                if( !known_no_xattrs && rel_path.size() > 1 ) {
                    const std::expected<std::shared_ptr<VFSFile>, Error> src_file = vfs.CreateFile(full_path);
                    if( src_file && (*src_file)->Open(VFSFlags::OF_Read | VFSFlags::OF_Directory) ) {
                        const std::string name_wo_slash{rel_path.begin(), rel_path.end() - 1};
                        if( !submit_eas_if_any(**src_file, name_wo_slash, dir_mtime) )
                            break;
                    }
                }
                result = StepResult::Done;
            }
        }
        else if( (meta.flags & IF::symlink) == IF::symlink ) {
            VFSStat stat;
            bool ok = false;
            while( true ) {
                const std::expected<VFSStat, Error> exp_stat = vfs.Stat(full_path, VFSFlags::F_NoFollow);
                if( exp_stat ) {
                    stat = *exp_stat;
                    ok = true;
                    break;
                }
                switch( m_SourceAccessError(exp_stat.error(), full_path, vfs) ) {
                    case SourceAccessErrorResolution::Stop:
                        Stop();
                        break;
                    case SourceAccessErrorResolution::Skip:
                        result = StepResult::Skipped;
                        break;
                    case SourceAccessErrorResolution::Retry:
                        continue;
                }
                break;
            }

            std::string symlink;
            if( ok ) {
                ok = false;
                while( true ) {
                    std::expected<std::string, Error> rc = vfs.ReadSymlink(full_path);
                    if( rc ) {
                        symlink = std::move(*rc);
                        ok = true;
                        break;
                    }
                    switch( m_SourceAccessError(rc.error(), full_path, vfs) ) {
                        case SourceAccessErrorResolution::Stop:
                            Stop();
                            break;
                        case SourceAccessErrorResolution::Skip:
                            result = StepResult::Skipped;
                            break;
                        case SourceAccessErrorResolution::Retry:
                            continue;
                    }
                    break;
                }
            }

            if( ok ) {
                ParallelZipWriter::EntryMetadata entry_meta{
                    .zip_path = rel_path,
                    .mode = stat.mode,
                    .mtime = stat.mtime.tv_sec,
                    .is_dir = false,
                    .is_symlink = true,
                };
                std::vector<uint8_t> target_bytes(symlink.begin(), symlink.end());
                if( const auto rc = writer.AddInMemoryEntry(
                        std::move(entry_meta), std::move(target_bytes), /*_allow_compress=*/false, false);
                    !rc ) {
                    report_writer_error(rc.error());
                    break;
                }
                result = StepResult::Done;
            }
        }
        else if( vfs.IsNativeFS() && typeid(vfs) == typeid(vfs::NativeHost) ) {
            auto &io = routedio::RoutedIO::Default;
            int fd = -1;
            NativeFDStatWithHints fd_hints{};
            bool opened = false;

            while( true ) {
                int open_flags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC | O_SHLOCK;
                fd = io.open(full_path.c_str(), open_flags);
                if( fd < 0 ) {
                    open_flags &= ~O_SHLOCK;
                    fd = io.open(full_path.c_str(), open_flags);
                }
                if( fd >= 0 ) {
                    int stat_err = 0;
                    bool stat_ok = (FStatNativeFDWithHints(fd, fd_hints) == 0);
                    if( !stat_ok )
                        stat_err = errno;
                    if( stat_ok && (fd_hints.st.st_flags & SF_DATALESS) != 0 ) {
                        ::close(fd);
                        fd = io.open(full_path.c_str(), open_flags & ~(O_NONBLOCK | O_SHLOCK));
                        if( fd >= 0 ) {
                            stat_ok = (FStatNativeFDWithHints(fd, fd_hints) == 0);
                            if( !stat_ok ) {
                                stat_err = errno;
                            }
                            else if( (fd_hints.st.st_flags & SF_DATALESS) != 0 && fd_hints.st.st_size == 0 ) {
                                stat_ok = false;
                                stat_err = EIO;
                            }
                        }
                        else {
                            stat_ok = false;
                            stat_err = errno;
                        }
                    }
                    else if( stat_ok ) {
                        const int fl = ::fcntl(fd, F_GETFL);
                        if( fl >= 0 )
                            std::ignore = ::fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
                    }

                    if( stat_ok && S_ISREG(fd_hints.st.st_mode) ) {
                        opened = true;
                        break;
                    }

                    const int err = stat_ok ? (S_ISDIR(fd_hints.st.st_mode) ? EISDIR : EINVAL) : stat_err;
                    if( fd >= 0 ) {
                        ::close(fd);
                        fd = -1;
                    }
                    errno = err;
                }
                switch( m_SourceAccessError(Error{Error::POSIX, errno}, full_path, vfs) ) {
                    case SourceAccessErrorResolution::Stop:
                        Stop();
                        break;
                    case SourceAccessErrorResolution::Skip:
                        result = StepResult::Skipped;
                        break;
                    case SourceAccessErrorResolution::Retry:
                        continue;
                }
                break;
            }

            if( opened ) {
                const auto close_fd = at_scope_end([&] {
                    if( fd >= 0 )
                        ::close(fd);
                });

                const uint64_t file_size = static_cast<uint64_t>(std::max<off_t>(fd_hints.st.st_size, 0));
                ParallelZipWriter::EntryMetadata entry_meta{
                    .zip_path = rel_path,
                    .mode = fd_hints.st.st_mode,
                    .mtime = fd_hints.st.st_mtimespec.tv_sec,
                    .is_dir = false,
                    .is_symlink = false,
                };

                if( file_size <= ParallelZipWriter::kInMemoryThreshold ) {
                    std::vector<uint8_t> payload(static_cast<size_t>(file_size));
                    uint64_t remaining = file_size;
                    size_t offset = 0;
                    bool read_ok = true;
                    while( remaining > 0 ) {
                        if( BlockIfPaused(); IsStopped() ) {
                            read_ok = false;
                            break;
                        }
                        const size_t to_read = static_cast<size_t>(std::min<uint64_t>(remaining, m_ReadBufferCapacity));
                        const ssize_t n_read = ::read(fd, payload.data() + offset, to_read);
                        if( n_read < 0 ) {
                            if( errno == EINTR )
                                continue;
                            read_ok = false;
                            switch( m_SourceReadError(Error{Error::POSIX, errno}, full_path, vfs) ) {
                                case SourceReadErrorResolution::Stop:
                                    Stop();
                                    break;
                                case SourceReadErrorResolution::Skip:
                                    result = StepResult::Skipped;
                                    break;
                            }
                            break;
                        }
                        if( n_read == 0 ) {
                            // Source shrunk mid-read: abort cleanly rather than archiving a truncated file.
                            read_ok = false;
                            std::ignore = m_SourceReadError(Error{Error::POSIX, EIO}, full_path, vfs);
                            Stop();
                            break;
                        }
                        offset += static_cast<size_t>(n_read);
                        remaining -= static_cast<uint64_t>(n_read);
                    }

                    if( read_ok ) {
                        std::vector<std::byte> ea_md;
                        if( !fd_hints.known_no_xattrs ) {
                            OpenFDXAttrFile fd_xattrs{full_path, vfs.shared_from_this(), fd};
                            ea_md = vfs::BuildAppleDoubleFromEA(fd_xattrs);
                        }

                        if( const auto rc = writer.AddInMemoryEntry(
                                std::move(entry_meta), std::move(payload), /*_allow_compress=*/true, true);
                            !rc ) {
                            report_writer_error(rc.error());
                            break;
                        }

                        if( !submit_ea_bytes(ea_md, rel_path, fd_hints.st.st_mtimespec.tv_sec) )
                            break;
                        result = StepResult::Done;
                    }
                }
                else {
                    uint64_t remaining = file_size;
                    bool source_read_failed = false;
                    const auto chunk_reader = [&](uint8_t *_dst,
                                                  const size_t _max_len) -> std::expected<size_t, Error> {
                        if( BlockIfPaused(); IsStopped() )
                            return std::unexpected(Error{Error::POSIX, ECANCELED});
                        if( remaining == 0 )
                            return 0;
                        const size_t to_read = static_cast<size_t>(std::min<uint64_t>(remaining, _max_len));
                        while( true ) {
                            const ssize_t n_read = ::read(fd, _dst, to_read);
                            if( n_read < 0 ) {
                                if( errno == EINTR )
                                    continue;
                                const int err = errno;
                                source_read_failed = true;
                                std::ignore = m_SourceReadError(Error{Error::POSIX, err}, full_path, vfs);
                                Stop();
                                return std::unexpected(Error{Error::POSIX, err});
                            }
                            if( n_read == 0 ) {
                                // File shrank after fstat(); abort rather than emitting a corrupt/truncated entry.
                                source_read_failed = true;
                                std::ignore = m_SourceReadError(Error{Error::POSIX, EIO}, full_path, vfs);
                                Stop();
                                return std::unexpected(Error{Error::POSIX, EIO});
                            }
                            remaining -= static_cast<uint64_t>(n_read);
                            return static_cast<size_t>(n_read);
                        }
                    };

                    if( const auto rc = writer.AddStreamedFile(
                            std::move(entry_meta), file_size, /*_exact_size=*/file_size, chunk_reader);
                        !rc ) {
                        if( !source_read_failed )
                            report_writer_error(rc.error());
                        else
                            Stop();
                        break;
                    }

                    if( !fd_hints.known_no_xattrs ) {
                        OpenFDXAttrFile fd_xattrs{full_path, vfs.shared_from_this(), fd};
                        if( !submit_eas_if_any(fd_xattrs, rel_path, fd_hints.st.st_mtimespec.tv_sec) )
                            break;
                    }
                    result = StepResult::Done;
                }
            }
        }
        else {
            VFSStat stat;
            bool ok = false;
            while( true ) {
                const std::expected<VFSStat, Error> exp_stat = vfs.Stat(full_path, VFSFlags::F_NoFollow);
                if( exp_stat ) {
                    stat = *exp_stat;
                    ok = true;
                    break;
                }
                switch( m_SourceAccessError(exp_stat.error(), full_path, vfs) ) {
                    case SourceAccessErrorResolution::Stop:
                        Stop();
                        break;
                    case SourceAccessErrorResolution::Skip:
                        result = StepResult::Skipped;
                        break;
                    case SourceAccessErrorResolution::Retry:
                        continue;
                }
                break;
            }

            std::shared_ptr<VFSFile> src_file_ptr;
            if( ok ) {
                const std::expected<std::shared_ptr<VFSFile>, Error> exp_src = vfs.CreateFile(full_path);
                if( !exp_src ) {
                    Stop();
                    ok = false;
                }
                else {
                    src_file_ptr = *exp_src;
                    ok = false;
                    while( true ) {
                        const std::expected<void, Error> rc =
                            src_file_ptr->Open(VFSFlags::OF_Read | VFSFlags::OF_ShLock);
                        if( rc ) {
                            ok = true;
                            break;
                        }
                        switch( m_SourceAccessError(rc.error(), full_path, vfs) ) {
                            case SourceAccessErrorResolution::Stop:
                                Stop();
                                break;
                            case SourceAccessErrorResolution::Skip:
                                result = StepResult::Skipped;
                                break;
                            case SourceAccessErrorResolution::Retry:
                                continue;
                        }
                        break;
                    }
                }
            }

            if( ok ) {
                VFSFile &src_file = *src_file_ptr;
                ParallelZipWriter::EntryMetadata entry_meta{
                    .zip_path = rel_path,
                    .mode = stat.mode,
                    .mtime = stat.mtime.tv_sec,
                    .is_dir = false,
                    .is_symlink = false,
                };

                if( stat.size <= ParallelZipWriter::kInMemoryThreshold ) {
                    std::vector<uint8_t> buf;
                    buf.reserve(static_cast<size_t>(stat.size));
                    std::vector<uint8_t> chunk(std::min<size_t>(m_ReadBufferCapacity, size_t{256} * 1024));
                    bool read_ok = true;
                    bool overflowed_to_stream = false;

                    while( true ) {
                        if( BlockIfPaused(); IsStopped() ) {
                            read_ok = false;
                            break;
                        }
                        const auto rc = src_file.Read(chunk.data(), chunk.size());
                        if( !rc ) {
                            read_ok = false;
                            switch( m_SourceReadError(rc.error(), full_path, vfs) ) {
                                case SourceReadErrorResolution::Stop:
                                    Stop();
                                    break;
                                case SourceReadErrorResolution::Skip:
                                    result = StepResult::Skipped;
                                    break;
                            }
                            break;
                        }
                        if( *rc == 0 )
                            break;
                        buf.insert(buf.end(), chunk.data(), chunk.data() + *rc);
                        if( buf.size() > ParallelZipWriter::kInMemoryThreshold ) {
                            overflowed_to_stream = true;
                            break;
                        }
                    }

                    if( read_ok && !overflowed_to_stream ) {
                        if( const auto rc = writer.AddInMemoryEntry(
                                std::move(entry_meta), std::move(buf), /*_allow_compress=*/true, true);
                            !rc ) {
                            report_writer_error(rc.error());
                            break;
                        }
                        if( !submit_eas_if_any(src_file, rel_path, stat.mtime.tv_sec) )
                            break;
                        result = StepResult::Done;
                    }
                    else if( read_ok && overflowed_to_stream ) {
                        size_t prefix_pos = 0;
                        bool source_read_failed = false;
                        const auto chunk_reader = [&](uint8_t *_dst,
                                                      const size_t _max_len) -> std::expected<size_t, Error> {
                            if( BlockIfPaused(); IsStopped() )
                                return std::unexpected(Error{Error::POSIX, ECANCELED});
                            if( prefix_pos < buf.size() ) {
                                const size_t take = std::min(_max_len, buf.size() - prefix_pos);
                                std::memcpy(_dst, buf.data() + prefix_pos, take);
                                prefix_pos += take;
                                return take;
                            }
                            const auto rc = src_file.Read(_dst, _max_len);
                            if( !rc ) {
                                source_read_failed = true;
                                std::ignore = m_SourceReadError(rc.error(), full_path, vfs);
                                Stop();
                                return std::unexpected(rc.error());
                            }
                            return *rc;
                        };
                        if( const auto rc =
                                writer.AddStreamedFile(std::move(entry_meta), buf.size(), std::nullopt, chunk_reader);
                            !rc ) {
                            if( !source_read_failed )
                                report_writer_error(rc.error());
                            else
                                Stop();
                            break;
                        }
                        if( !submit_eas_if_any(src_file, rel_path, stat.mtime.tv_sec) )
                            break;
                        result = StepResult::Done;
                    }
                }
                else {
                    bool source_read_failed = false;
                    const auto chunk_reader = [&](uint8_t *_dst,
                                                  const size_t _max_len) -> std::expected<size_t, Error> {
                        if( BlockIfPaused(); IsStopped() )
                            return std::unexpected(Error{Error::POSIX, ECANCELED});
                        const auto rc = src_file.Read(_dst, _max_len);
                        if( !rc ) {
                            source_read_failed = true;
                            std::ignore = m_SourceReadError(rc.error(), full_path, vfs);
                            Stop();
                            return std::unexpected(rc.error());
                        }
                        return *rc;
                    };
                    if( const auto rc =
                            writer.AddStreamedFile(std::move(entry_meta), stat.size, std::nullopt, chunk_reader);
                        !rc ) {
                        if( !source_read_failed )
                            report_writer_error(rc.error());
                        else
                            Stop();
                        break;
                    }
                    if( !submit_eas_if_any(src_file, rel_path, stat.mtime.tv_sec) )
                        break;
                    result = StepResult::Done;
                }
            }
        }

        if( result == StepResult::Done || result == StepResult::Skipped ) {
            const ItemStateReport report{
                .host = vfs,
                .path = std::string_view(full_path),
                .status = (result == StepResult::Done ? ItemStatus::Processed : ItemStatus::Skipped)};
            TellItemReport(report);
        }
        Statistics().CommitProcessed(Statistics::SourceType::Items, 1);

        if( IsStopped() )
            break;
    }

    if( IsStopped() ) {
        writer.Abort();
        std::ignore = m_TargetFile->Close();
        m_TargetFile.reset();
        if( m_TargetCreated ) {
            std::ignore = m_DstVFS->Unlink(m_TargetArchivePath);
            m_TargetCreated = false;
        }
        return true;
    }

    const std::expected<void, Error> finish_rc = writer.Finish();
    const std::expected<void, Error> target_close_rc = m_TargetFile->Close();
    if( !finish_rc || !target_close_rc ) {
        if( !IsStopped() ) {
            const Error err = !finish_rc ? finish_rc.error() : target_close_rc.error();
            if( err != Error{Error::POSIX, ECANCELED} )
                m_TargetWriteError(err, m_TargetArchivePath, *m_DstVFS);
            Stop();
        }
    }

    if( IsStopped() ) {
        if( m_TargetCreated ) {
            std::ignore = m_DstVFS->Unlink(m_TargetArchivePath);
            m_TargetCreated = false;
        }
    }
    else {
        m_TargetCommitted = true;
    }

    return true;
}

void CompressionJob::ProcessItems()
{
    int n = 0;
    for( const auto &item : m_Source->filenames ) {

        ProcessItem(item, n++);
        Statistics().CommitProcessed(Statistics::SourceType::Items, 1);

        if( BlockIfPaused(); IsStopped() )
            return;
    }
}

void CompressionJob::ProcessItem(const base::chained_strings::node &_node, int _index)
{
    using IF = Source::ItemFlags;
    const auto meta = m_Source->metas[_index];
    const auto rel_path = _node.to_str_with_pref();
    const auto full_path = EnsureNoTrailingSlash(m_Source->base_paths[meta.base_path_indx] + rel_path);

    StepResult result = StepResult::Stopped;
    if( (meta.flags & IF::is_dir) == IF::is_dir )
        result = ProcessDirectoryItem(_index, rel_path, full_path);
    else if( (meta.flags & IF::symlink) == IF::symlink )
        result = ProcessSymlinkItem(_index, rel_path, full_path);
    else
        result = ProcessRegularItem(_index, rel_path, full_path);

    if( result == StepResult::Done || result == StepResult::Skipped ) {
        const ItemStateReport report{.host = *m_Source->base_hosts[meta.base_vfs_indx],
                                     .path = std::string_view(full_path),
                                     .status =
                                         (result == StepResult::Done ? ItemStatus::Processed : ItemStatus::Skipped)};
        TellItemReport(report);
    }
}

CompressionJob::StepResult
CompressionJob::ProcessSymlinkItem(int _index, const std::string &_relative_path, const std::string &_full_path)
{
    const auto meta = m_Source->metas[_index];
    auto &vfs = *m_Source->base_hosts[meta.base_vfs_indx];

    VFSStat stat;
    while( true ) {
        const std::expected<VFSStat, Error> exp_stat = vfs.Stat(_full_path, VFSFlags::F_NoFollow);
        if( exp_stat ) {
            stat = *exp_stat;
            break;
        }
        switch( m_SourceAccessError(exp_stat.error(), _full_path, vfs) ) {
            case SourceAccessErrorResolution::Stop:
                Stop();
                return StepResult::Stopped;
            case SourceAccessErrorResolution::Skip:
                return StepResult::Skipped;
            case SourceAccessErrorResolution::Retry:
                continue;
        }
    }

    std::string symlink;
    while( true ) {
        std::expected<std::string, Error> rc = vfs.ReadSymlink(_full_path);
        if( rc ) {
            symlink = std::move(*rc);
            break;
        }
        switch( m_SourceAccessError(rc.error(), _full_path, vfs) ) {
            case SourceAccessErrorResolution::Stop:
                Stop();
                return StepResult::Stopped;
            case SourceAccessErrorResolution::Skip:
                return StepResult::Skipped;
            case SourceAccessErrorResolution::Retry:
                continue;
        }
    }

    const auto entry = PrepareArchiveEntry();
    archive_entry_set_pathname(entry, _relative_path.c_str());
    archive_entry_copy_stat(entry, stat);
    archive_entry_set_symlink(entry, symlink.c_str());
    const auto head_write_rc = archive_write_header(m_Archive, entry);
    if( head_write_rc < 0 ) {
        m_TargetWriteError(m_TargetFileLastError.value_or(Error{Error::POSIX, EINVAL}), m_TargetArchivePath, *m_DstVFS);
        Stop();
        return StepResult::Stopped;
    }

    return StepResult::Done;
}

CompressionJob::StepResult
CompressionJob::ProcessDirectoryItem(int _index, const std::string &_relative_path, const std::string &_full_path)
{
    const auto meta = m_Source->metas[_index];
    auto &vfs = *m_Source->base_hosts[meta.base_vfs_indx];

    bool known_no_xattrs = false;
    struct ::stat native_stat{};
    bool have_native_stat = false;
    VFSStat vfs_stat;

    if( CanUseNativeBulkScan(vfs) ) {
        while( true ) {
            if( LStatNativePathWithXAttrHint(_full_path.c_str(), native_stat, known_no_xattrs) == 0 ) {
                have_native_stat = true;
                break;
            }
            switch( m_SourceAccessError(Error{Error::POSIX, errno}, _full_path, vfs) ) {
                case SourceAccessErrorResolution::Stop:
                    Stop();
                    return StepResult::Stopped;
                case SourceAccessErrorResolution::Skip:
                    return StepResult::Skipped;
                case SourceAccessErrorResolution::Retry:
                    continue;
            }
        }
    }
    else {
        while( true ) {
            const std::expected<VFSStat, Error> exp_stat = vfs.Stat(_full_path, VFSFlags::F_NoFollow);
            if( exp_stat ) {
                vfs_stat = *exp_stat;
                break;
            }
            switch( m_SourceAccessError(exp_stat.error(), _full_path, vfs) ) {
                case SourceAccessErrorResolution::Stop:
                    Stop();
                    return StepResult::Stopped;
                case SourceAccessErrorResolution::Skip:
                    return StepResult::Skipped;
                case SourceAccessErrorResolution::Retry:
                    continue;
            }
        }
    }

    const auto entry = PrepareArchiveEntry();
    archive_entry_set_pathname(entry, _relative_path.c_str());
    if( have_native_stat )
        ::archive_entry_copy_stat(entry, &native_stat);
    else
        archive_entry_copy_stat(entry, vfs_stat);
    const auto head_write_rc = archive_write_header(m_Archive, entry);
    if( head_write_rc < 0 ) {
        m_TargetWriteError(m_TargetFileLastError.value_or(Error{Error::POSIX, EINVAL}), m_TargetArchivePath, *m_DstVFS);
        Stop();
        return StepResult::Stopped;
    }

    if( !IsEncrypted() && !known_no_xattrs ) {
        // we can't support encrypted EAs due to lack of read support in LA
        const std::expected<std::shared_ptr<VFSFile>, Error> src_file = vfs.CreateFile(_full_path);
        if( src_file && (*src_file)->Open(VFSFlags::OF_Read | VFSFlags::OF_Directory) ) {
            const std::string name_wo_slash = {std::begin(_relative_path), std::end(_relative_path) - 1};
            if( !WriteEAsIfAny(**src_file, m_Archive, name_wo_slash) ) {
                m_TargetWriteError(
                    m_TargetFileLastError.value_or(Error{Error::POSIX, EIO}), m_TargetArchivePath, *m_DstVFS);
                Stop();
                return StepResult::Stopped;
            }
        }
    }

    return StepResult::Done;
}

CompressionJob::StepResult
CompressionJob::ProcessRegularItem(int _index, const std::string &_relative_path, const std::string &_full_path)
{
    const auto meta = m_Source->metas[_index];
    auto &vfs = *m_Source->base_hosts[meta.base_vfs_indx];

    if( vfs.IsNativeFS() && typeid(vfs) == typeid(vfs::NativeHost) ) {
        auto &io = routedio::RoutedIO::Default;
        int fd = -1;
        NativeFDStatWithHints fd_hints{};

        while( true ) {
            int open_flags = O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC | O_SHLOCK;
            fd = io.open(_full_path.c_str(), open_flags);
            if( fd < 0 ) {
                open_flags &= ~O_SHLOCK;
                fd = io.open(_full_path.c_str(), open_flags);
            }
            if( fd >= 0 ) {
                int stat_err = 0;
                bool stat_ok = (FStatNativeFDWithHints(fd, fd_hints) == 0);
                if( !stat_ok )
                    stat_err = errno;
                if( stat_ok && (fd_hints.st.st_flags & SF_DATALESS) != 0 ) {
                    // Reopen without O_NONBLOCK or O_SHLOCK to materialize cloud-only FileProvider files.
                    ::close(fd);
                    fd = io.open(_full_path.c_str(), open_flags & ~(O_NONBLOCK | O_SHLOCK));
                    if( fd >= 0 ) {
                        stat_ok = (FStatNativeFDWithHints(fd, fd_hints) == 0);
                        if( !stat_ok ) {
                            stat_err = errno;
                        }
                        else if( (fd_hints.st.st_flags & SF_DATALESS) != 0 && fd_hints.st.st_size == 0 ) {
                            // Materialization failed to hydrate the dataless stub.
                            stat_ok = false;
                            stat_err = EIO;
                        }
                    }
                    else {
                        stat_ok = false;
                        stat_err = errno;
                    }
                }
                else if( stat_ok ) {
                    const int fl = ::fcntl(fd, F_GETFL);
                    if( fl >= 0 )
                        std::ignore = ::fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
                }

                if( stat_ok && S_ISREG(fd_hints.st.st_mode) )
                    break;

                const int err = stat_ok ? (S_ISDIR(fd_hints.st.st_mode) ? EISDIR : EINVAL) : stat_err;
                if( fd >= 0 ) {
                    ::close(fd);
                    fd = -1;
                }
                errno = err;
            }
            switch( m_SourceAccessError(Error{Error::POSIX, errno}, _full_path, vfs) ) {
                case SourceAccessErrorResolution::Stop:
                    Stop();
                    return StepResult::Stopped;
                case SourceAccessErrorResolution::Skip:
                    return StepResult::Skipped;
                case SourceAccessErrorResolution::Retry:
                    continue;
            }
        }
        const auto close_fd = at_scope_end([&] {
            if( fd >= 0 )
                ::close(fd);
        });

        const auto entry = PrepareArchiveEntry();
        archive_entry_set_pathname(entry, _relative_path.c_str());
        ::archive_entry_copy_stat(entry, &fd_hints.st);
        const auto head_write_rc = archive_write_header(m_Archive, entry);
        if( head_write_rc < 0 ) {
            m_TargetWriteError(
                m_TargetFileLastError.value_or(Error{Error::POSIX, EINVAL}), m_TargetArchivePath, *m_DstVFS);
            Stop();
            return StepResult::Stopped;
        }

        if( !m_ReadBuffer )
            m_ReadBuffer = std::make_unique<char[]>(m_ReadBufferCapacity);

        uint64_t remaining = static_cast<uint64_t>(std::max<off_t>(fd_hints.st.st_size, 0));
        while( remaining > 0 ) {
            if( BlockIfPaused(); IsStopped() )
                return StepResult::Stopped;

            const size_t to_read = static_cast<size_t>(std::min<uint64_t>(remaining, m_ReadBufferCapacity));
            const ssize_t n_read = ::read(fd, m_ReadBuffer.get(), to_read);
            if( n_read < 0 ) {
                if( errno == EINTR )
                    continue;
                switch( m_SourceReadError(Error{Error::POSIX, errno}, _full_path, vfs) ) {
                    case SourceReadErrorResolution::Stop:
                        Stop();
                        return StepResult::Stopped;
                    case SourceReadErrorResolution::Skip:
                        return StepResult::Skipped;
                }
            }
            if( n_read == 0 )
                break;

            remaining -= static_cast<uint64_t>(n_read);
            ssize_t to_write = n_read;
            const char *write_ptr = m_ReadBuffer.get();
            ssize_t la_rc = 0;
            do {
                la_rc = archive_write_data(m_Archive, write_ptr, static_cast<size_t>(to_write));
                if( la_rc > 0 ) {
                    to_write -= la_rc;
                    write_ptr += la_rc;
                }
                else {
                    la_rc = -1;
                    break;
                }
            } while( to_write > 0 );

            if( la_rc < 0 ) {
                m_TargetWriteError(
                    m_TargetFileLastError.value_or(Error{Error::POSIX, EINVAL}), m_TargetArchivePath, *m_DstVFS);
                Stop();
                return StepResult::Stopped;
            }

            Statistics().CommitProcessed(Statistics::SourceType::Bytes, static_cast<uint64_t>(n_read));
        }

        if( remaining > 0 ) {
            // Source shrunk or hit early EOF after archive_write_header() already declared the full
            // size; abort cleanly rather than letting libarchive zero-pad TAR or emit a truncated entry.
            std::ignore = m_SourceReadError(Error{Error::POSIX, EIO}, _full_path, vfs);
            Stop();
            return StepResult::Stopped;
        }

        if( !IsEncrypted() && !fd_hints.known_no_xattrs ) {
            // Read xattrs directly from the already-open FD without re-opening the path.
            OpenFDXAttrFile fd_xattrs{_full_path, vfs.shared_from_this(), fd};
            if( !WriteEAsIfAny(fd_xattrs, m_Archive, _relative_path) ) {
                m_TargetWriteError(
                    m_TargetFileLastError.value_or(Error{Error::POSIX, EIO}), m_TargetArchivePath, *m_DstVFS);
                Stop();
                return StepResult::Stopped;
            }
        }

        return StepResult::Done;
    }

    VFSStat stat;
    while( true ) {
        const std::expected<VFSStat, Error> exp_stat = vfs.Stat(_full_path, VFSFlags::F_NoFollow);
        if( exp_stat ) {
            stat = *exp_stat;
            break;
        }
        switch( m_SourceAccessError(exp_stat.error(), _full_path, vfs) ) {
            case SourceAccessErrorResolution::Stop:
                Stop();
                return StepResult::Stopped;
            case SourceAccessErrorResolution::Skip:
                return StepResult::Skipped;
            case SourceAccessErrorResolution::Retry:
                continue;
        }
    }

    const std::expected<std::shared_ptr<VFSFile>, Error> exp_src_file = vfs.CreateFile(_full_path);
    if( !exp_src_file ) {
        // TODO: show an error message?
        Stop();
        return StepResult::Stopped;
    }

    VFSFile &src_file = **exp_src_file;
    while( true ) {
        const auto flags = VFSFlags::OF_Read | VFSFlags::OF_ShLock;
        const std::expected<void, Error> rc = src_file.Open(flags);
        if( rc )
            break;
        switch( m_SourceAccessError(rc.error(), _full_path, vfs) ) {
            case SourceAccessErrorResolution::Stop:
                Stop();
                return StepResult::Stopped;
            case SourceAccessErrorResolution::Skip:
                return StepResult::Skipped;
            case SourceAccessErrorResolution::Retry:
                continue;
        }
    }

    const auto entry = PrepareArchiveEntry();
    archive_entry_set_pathname(entry, _relative_path.c_str());
    archive_entry_copy_stat(entry, stat);
    const auto head_write_rc = archive_write_header(m_Archive, entry);
    if( head_write_rc < 0 ) {
        m_TargetWriteError(m_TargetFileLastError.value_or(Error{Error::POSIX, EINVAL}), m_TargetArchivePath, *m_DstVFS);
        Stop();
        return StepResult::Stopped;
    }

    if( !m_ReadBuffer )
        m_ReadBuffer = std::make_unique<char[]>(m_ReadBufferCapacity);
    std::expected<size_t, Error> source_read_rc;
    while( (source_read_rc = src_file.Read(m_ReadBuffer.get(), m_ReadBufferCapacity)).value_or(0) >
           0 ) { // reading and compressing itself
        if( BlockIfPaused(); IsStopped() )
            return StepResult::Stopped;

        ssize_t to_write = static_cast<ssize_t>(*source_read_rc);
        const char *write_ptr = m_ReadBuffer.get();
        ssize_t la_rc = 0;
        do {
            la_rc = archive_write_data(m_Archive, write_ptr, static_cast<size_t>(to_write));
            if( la_rc > 0 ) {
                to_write -= la_rc;
                write_ptr += la_rc;
            }
            else {
                la_rc = -1;
                break;
            }
        } while( to_write > 0 );

        if( la_rc < 0 ) {
            m_TargetWriteError(
                m_TargetFileLastError.value_or(Error{Error::POSIX, EINVAL}), m_TargetArchivePath, *m_DstVFS);
            Stop();
            return StepResult::Stopped;
        }

        Statistics().CommitProcessed(Statistics::SourceType::Bytes, *source_read_rc);
    }

    if( !source_read_rc )
        switch( m_SourceReadError(source_read_rc.error(), _full_path, vfs) ) {
            case SourceReadErrorResolution::Stop:
                Stop();
                return StepResult::Stopped;
            case SourceReadErrorResolution::Skip:
                return StepResult::Skipped;
        }

    if( !IsEncrypted() ) {
        // we can't support encrypted EAs due to lack of read support in LA
        if( !WriteEAsIfAny(src_file, m_Archive, _relative_path) ) {
            m_TargetWriteError(
                m_TargetFileLastError.value_or(Error{Error::POSIX, EIO}), m_TargetArchivePath, *m_DstVFS);
            Stop();
            return StepResult::Stopped;
        }
    }

    return StepResult::Done;
}

std::string CompressionJob::FindSuitableFilename(const std::string &_proposed_arcname) const
{
    const std::string extension{CompressionExtension(m_Options)};
    std::string fn = fmt::format("{}{}{}", m_DstRoot, _proposed_arcname, extension);
    if( !m_DstVFS->Stat(fn, VFSFlags::F_NoFollow) )
        return fn;

    for( int i = 2; i < 100; ++i ) {
        fn = fmt::format("{}{} {}{}", m_DstRoot, _proposed_arcname, i, extension);
        if( !m_DstVFS->Stat(fn, VFSFlags::F_NoFollow) )
            return fn;
    }
    return {};
}

const std::string &CompressionJob::TargetArchivePath() const
{
    return m_TargetArchivePath;
}

std::optional<CompressionJob::Source> CompressionJob::ScanItems()
{
    Source source;
    std::vector<char> bulk_scratch;
    for( const auto &item : m_InitialListingItems )
        if( !ScanItem(item, source, bulk_scratch) )
            return std::nullopt;

    return std::move(source);
}

bool CompressionJob::ScanDirectoryContents(const std::string &_dir_path,
                                           unsigned _vfs_no,
                                           unsigned _basepath_no,
                                           const base::chained_strings::node *_dir_node,
                                           Source &_ctx,
                                           std::vector<char> &_bulk_scratch)
{
    auto &vfs = *_ctx.base_hosts[_vfs_no];
    if( CanUseNativeBulkScan(vfs) ) {
        while( true ) {
            auto bulk =
                ReadNativeDirBulk(_dir_path, BulkScanAttrs::Basic, /*_follow_symlinks=*/false, _bulk_scratch, [this] {
                    if( BlockIfPaused(); IsStopped() )
                        return true;
                    return false;
                });
            if( bulk.status == BulkScanStatus::Cancelled || IsStopped() )
                return false;
            if( bulk.status == BulkScanStatus::Unsupported )
                break; // fall back to IterateDirectoryListing + Stat
            if( bulk.status == BulkScanStatus::AccessError ) {
                switch( m_SourceScanError(Error{Error::POSIX, bulk.error_code}, _dir_path, vfs) ) {
                    case SourceScanErrorResolution::Stop:
                        Stop();
                        return false;
                    case SourceScanErrorResolution::Skip:
                        return true;
                    case SourceScanErrorResolution::Retry:
                        continue;
                }
            }

            for( const auto &entry : bulk.entries ) {
                if( BlockIfPaused(); IsStopped() )
                    return false;

                const std::string child_full = fmt::format("{}/{}", _dir_path, entry.name);
                if( entry.error != 0 ) {
                    switch( m_SourceScanError(Error{Error::POSIX, entry.error}, child_full, vfs) ) {
                        case SourceScanErrorResolution::Stop:
                            Stop();
                            return false;
                        case SourceScanErrorResolution::Skip:
                            continue;
                        case SourceScanErrorResolution::Retry:
                            if( !ScanItem(
                                    child_full, entry.name, _vfs_no, _basepath_no, _dir_node, _ctx, _bulk_scratch) )
                                return false;
                            continue;
                    }
                }

                Statistics().CommitEstimated(Statistics::SourceType::Items, 1);

                if( S_ISREG(entry.stat.mode) ) {
                    Source::ItemMeta meta;
                    meta.base_vfs_indx = static_cast<uint16_t>(_vfs_no);
                    meta.base_path_indx = _basepath_no;
                    _ctx.metas.emplace_back(meta);
                    _ctx.filenames.push_back(entry.name, _dir_node);
                    Statistics().CommitEstimated(Statistics::SourceType::Bytes, entry.stat.size);
                }
                else if( S_ISLNK(entry.stat.mode) ) {
                    Source::ItemMeta meta;
                    meta.base_vfs_indx = static_cast<uint16_t>(_vfs_no);
                    meta.base_path_indx = _basepath_no;
                    meta.flags = Source::ItemFlags::symlink;
                    _ctx.metas.emplace_back(meta);
                    _ctx.filenames.push_back(entry.name, _dir_node);
                }
                else if( S_ISDIR(entry.stat.mode) ) {
                    Source::ItemMeta meta;
                    meta.base_vfs_indx = static_cast<uint16_t>(_vfs_no);
                    meta.base_path_indx = _basepath_no;
                    meta.flags = Source::ItemFlags::is_dir;
                    _ctx.metas.emplace_back(meta);
                    _ctx.filenames.push_back(entry.name + "/", _dir_node);
                    const auto subdir_node = &_ctx.filenames.back();
                    if( !ScanDirectoryContents(child_full, _vfs_no, _basepath_no, subdir_node, _ctx, _bulk_scratch) )
                        return false;
                }
            }
            return true;
        }
    }

    std::vector<std::string> directory_entries;
    while( true ) {
        const auto callback = [&](const VFSDirEnt &_dirent) {
            if( BlockIfPaused(); IsStopped() )
                return false;
            directory_entries.emplace_back(_dirent.name);
            return true;
        };
        const std::expected<void, Error> rc = vfs.IterateDirectoryListing(_dir_path, callback);
        if( IsStopped() )
            return false;
        if( rc )
            break;
        switch( m_SourceScanError(rc.error(), _dir_path, vfs) ) {
            case SourceScanErrorResolution::Stop:
                Stop();
                return false;
            case SourceScanErrorResolution::Skip:
                return true;
            case SourceScanErrorResolution::Retry:
                continue;
        }
    }

    for( const std::string &filename : directory_entries )
        if( !ScanItem(fmt::format("{}/{}", _dir_path, filename),
                      filename,
                      _vfs_no,
                      _basepath_no,
                      _dir_node,
                      _ctx,
                      _bulk_scratch) )
            return false;

    return true;
}

bool CompressionJob::ScanItem(const VFSListingItem &_item, Source &_ctx, std::vector<char> &_bulk_scratch)
{
    if( BlockIfPaused(); IsStopped() )
        return false;
    Statistics().CommitEstimated(Statistics::SourceType::Items, 1);
    if( _item.IsSymlink() ) {
        // NB! The check for symlink must be before the regular/dir check, because they are not mutually exclusive.
        Source::ItemMeta meta;
        meta.base_path_indx = _ctx.FindOrInsertBasePath(_item.Directory());
        meta.base_vfs_indx = _ctx.FindOrInsertHost(_item.Host());
        meta.flags = Source::ItemFlags::symlink;
        _ctx.metas.emplace_back(meta);
        _ctx.filenames.push_back(std::string{_item.Filename()}, nullptr);
    }
    else if( _item.IsReg() ) {
        Source::ItemMeta meta;
        meta.base_path_indx = _ctx.FindOrInsertBasePath(_item.Directory());
        meta.base_vfs_indx = _ctx.FindOrInsertHost(_item.Host());
        _ctx.metas.emplace_back(meta);
        _ctx.filenames.push_back(std::string{_item.Filename()}, nullptr);
        Statistics().CommitEstimated(Statistics::SourceType::Bytes, _item.Size());
    }
    else if( _item.IsDir() ) {
        Source::ItemMeta meta;
        meta.base_path_indx = _ctx.FindOrInsertBasePath(_item.Directory());
        meta.base_vfs_indx = _ctx.FindOrInsertHost(_item.Host());
        meta.flags = Source::ItemFlags::is_dir;
        _ctx.metas.emplace_back(meta);
        _ctx.filenames.push_back(std::string{_item.Filename()} + "/", nullptr);
        const auto directory_node = &_ctx.filenames.back();
        return ScanDirectoryContents(
            _item.Path(), meta.base_vfs_indx, meta.base_path_indx, directory_node, _ctx, _bulk_scratch);
    }
    return true;
}

bool CompressionJob::ScanItem(const std::string &_full_path,
                              const std::string &_filename,
                              unsigned _vfs_no,
                              unsigned _basepath_no,
                              const base::chained_strings::node *_prefix,
                              Source &_ctx,
                              std::vector<char> &_bulk_scratch)
{
    if( BlockIfPaused(); IsStopped() )
        return false;

    VFSStat stat_buffer;
    const auto &vfs = _ctx.base_hosts[_vfs_no];

    while( true ) {
        const std::expected<VFSStat, Error> exp_stat = vfs->Stat(_full_path, VFSFlags::F_NoFollow);
        if( exp_stat ) {
            stat_buffer = *exp_stat;
            break;
        }
        switch( m_SourceScanError(exp_stat.error(), _full_path, *vfs) ) {
            case SourceScanErrorResolution::Stop:
                Stop();
                return false;
            case SourceScanErrorResolution::Skip:
                return true;
            case SourceScanErrorResolution::Retry:
                continue;
        }
    }

    Statistics().CommitEstimated(Statistics::SourceType::Items, 1);

    if( S_ISREG(stat_buffer.mode) ) {
        Source::ItemMeta meta;
        meta.base_vfs_indx = static_cast<uint16_t>(_vfs_no);
        meta.base_path_indx = _basepath_no;
        _ctx.metas.emplace_back(meta);
        _ctx.filenames.push_back(_filename, _prefix);
        Statistics().CommitEstimated(Statistics::SourceType::Bytes, stat_buffer.size);
    }
    else if( S_ISLNK(stat_buffer.mode) ) {
        Source::ItemMeta meta;
        meta.base_vfs_indx = static_cast<uint16_t>(_vfs_no);
        meta.base_path_indx = _basepath_no;
        meta.flags = Source::ItemFlags::symlink;
        _ctx.metas.emplace_back(meta);
        _ctx.filenames.push_back(_filename, _prefix);
    }
    else if( S_ISDIR(stat_buffer.mode) ) {
        Source::ItemMeta meta;
        meta.base_vfs_indx = static_cast<uint16_t>(_vfs_no);
        meta.base_path_indx = _basepath_no;
        meta.flags = Source::ItemFlags::is_dir;
        _ctx.metas.emplace_back(meta);
        _ctx.filenames.push_back(_filename + "/", _prefix);
        const auto directory_node = &_ctx.filenames.back();
        return ScanDirectoryContents(_full_path, _vfs_no, _basepath_no, directory_node, _ctx, _bulk_scratch);
    }

    return true;
}

ssize_t CompressionJob::WriteCallback(struct archive *_archive, void *_client_data, const void *_buffer, size_t _length)
{
    const auto me = static_cast<CompressionJob *>(_client_data);
    return me->WriteCallback(_archive, _buffer, _length);
}

int CompressionJob::CloseCallback(struct archive * /*_archive*/, void *_client_data)
{
    const auto me = static_cast<CompressionJob *>(_client_data);
    if( me->IsStopped() ) {
        me->m_WriteBuffer.clear();
        return ARCHIVE_OK;
    }
    return me->FlushWriteBuffer() ? ARCHIVE_OK : ARCHIVE_FATAL;
}

bool CompressionJob::FlushWriteBuffer()
{
    if( m_WriteBuffer.empty() )
        return true;
    const std::expected<void, Error> rc = m_TargetFile->WriteFile(m_WriteBuffer.data(), m_WriteBuffer.size());
    m_WriteBuffer.clear();
    if( !rc ) {
        m_TargetFileLastError = rc.error();
        return false;
    }
    return true;
}

ssize_t CompressionJob::WriteCallback(struct archive * /*_archive*/, const void *_buffer, size_t _length)
{
    if( _length == 0 )
        return 0;
    if( IsStopped() ) {
        m_WriteBuffer.clear();
        return static_cast<ssize_t>(_length);
    }

    const auto *bytes = static_cast<const std::byte *>(_buffer);
    if( _length <= m_WriteBufferCapacity - m_WriteBuffer.size() ) {
        m_WriteBuffer.insert(m_WriteBuffer.end(), bytes, bytes + _length);
        return static_cast<ssize_t>(_length);
    }

    if( !FlushWriteBuffer() )
        return ARCHIVE_FATAL;

    if( _length >= m_WriteBufferCapacity ) {
        const std::expected<void, Error> rc = m_TargetFile->WriteFile(_buffer, _length);
        if( !rc ) {
            m_TargetFileLastError = rc.error();
            return ARCHIVE_FATAL;
        }
        return static_cast<ssize_t>(_length);
    }

    m_WriteBuffer.insert(m_WriteBuffer.end(), bytes, bytes + _length);
    return static_cast<ssize_t>(_length);
}

bool CompressionJob::IsEncrypted() const noexcept
{
    return !m_Password.empty();
}

void CompressionJob::archive_entry_copy_stat(struct archive_entry *_ae, const VFSStat &_vfs_stat)
{
    struct ::stat sys_stat;
    VFSStat::ToSysStat(_vfs_stat, sys_stat);
    ::archive_entry_copy_stat(_ae, &sys_stat);
}

bool CompressionJob::WriteEAs(struct archive *_a,
                              std::span<const std::byte> _md,
                              std::string_view _path,
                              std::string_view _name)
{
    const std::string metadata_path = fmt::format("__MACOSX/{}._{}", _path, _name);
    struct archive_entry *const entry = PrepareArchiveEntry();
    archive_entry_set_pathname(entry, metadata_path.c_str());
    archive_entry_set_size(entry, static_cast<la_int64_t>(_md.size()));
    archive_entry_set_filetype(entry, AE_IFREG);
    archive_entry_set_perm(entry, 0644);
    if( archive_write_header(_a, entry) < 0 )
        return false;
    const auto *write_ptr = _md.data();
    size_t to_write = _md.size();
    while( to_write > 0 ) {
        const ssize_t ret = archive_write_data(_a, write_ptr, to_write);
        if( ret <= 0 )
            return false;
        write_ptr += ret;
        to_write -= static_cast<size_t>(ret);
    }

    return true;
}

bool CompressionJob::WriteEAsIfAny(VFSFile &_src, struct archive *_a, std::string_view _source_fn)
{
    assert(!utility::PathManip::HasTrailingSlash(_source_fn));

    // will quit almost immediately if there's no EAs
    const std::vector<std::byte> metadata = vfs::BuildAppleDoubleFromEA(_src);
    if( metadata.empty() )
        return true;

    const std::string_view item_name = utility::PathManip::Filename(_source_fn);
    if( item_name.empty() )
        return false;

    const std::string_view parent_path = utility::PathManip::Parent(_source_fn);
    // NB! an empty parent path is ok here

    return WriteEAs(_a, metadata, parent_path, item_name);
}

} // namespace nc::ops
