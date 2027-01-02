// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>

#include "Host.h"
#include "../ListingInput.h"
#include "ArchiveMutation.h"
#include "EncodingDetection.h"
#include "File.h"
#include "Internal.h"
#include "ZipFastRewriter.h"
#include <Base/CFStackAllocator.h>
#include <Base/UnorderedUtil.h>
#include <Base/algo.h>
#include <Base/StackAllocator.h>
#include <Base/CFPtr.h>
#include <Utility/DataBlockAnalysis.h>
#include <Utility/PathManip.h>
#include <RoutedIO/RoutedIO.h>
#include <VFS/AppleDoubleEA.h>
#include <VFS/Log.h>
#include <atomic>
#include <cerrno>
#include <fcntl.h>
#include <filesystem>
#include <fmt/format.h>
#include <mutex>
#include <shared_mutex>
#include <sys/dirent.h>
#include <sys/param.h>
#include <unistd.h>

namespace nc::vfs {

const char *const ArchiveHost::UniqueTag = "arc_libarchive";

namespace {

std::atomic_bool g_ArchiveEditingEnabled{true};
std::atomic_uint64_t g_TempArchiveCounter{0};

std::expected<std::string, Error> CreateStandaloneTempFilePath()
{
    std::error_code ec;
    std::filesystem::path base = std::filesystem::temp_directory_path(ec);
    if( ec || base.empty() )
        base = "/tmp";
    std::string tmpl = (base / "nc-arc-write-XXXXXX").native();
    std::vector<char> buf(tmpl.begin(), tmpl.end());
    buf.push_back('\0');
    const int fd = mkstemp(buf.data());
    if( fd < 0 )
        return std::unexpected(Error{Error::POSIX, errno});
    ::close(fd);
    return std::string(buf.data());
}

std::optional<std::string> ResolveOverlaySymlinks(const arc::ArchiveOverlay &_overlay,
                                                  const std::string_view _norm_path,
                                                  const unsigned long _flags)
{
    if( (_flags & VFSFlags::F_NoFollow) != 0 || _norm_path == "/" )
        return std::string(_norm_path);

    std::string current(_norm_path);
    for( int depth = 0; depth < 32; ++depth ) {
        const auto *entry = _overlay.Find(current);
        if( !entry )
            return current;
        if( !S_ISLNK(entry->st.st_mode) )
            return current;

        std::filesystem::path target(entry->symlink_target);
        std::filesystem::path resolved;
        if( target.is_relative() ) {
            resolved = std::filesystem::path(arc::ArchiveParentDir(current)) / target;
        }
        else {
            resolved = target;
        }
        resolved = resolved.lexically_normal();
        auto next_norm = arc::NormalizeArchivePath(resolved.native());
        if( !next_norm )
            return std::nullopt;
        current = std::move(*next_norm);
    }
    return std::nullopt;
}

bool SourceStatMatches(const struct stat &_expected, const VFSStat &_current, const bool _is_native_parent) noexcept
{
    if( static_cast<uint64_t>(_expected.st_size) != _current.size )
        return false;
    if( _expected.st_mtimespec.tv_sec != _current.mtime.tv_sec )
        return false;
    if( _is_native_parent ) {
        return _expected.st_ino == _current.inode && _expected.st_mtimespec.tv_nsec == _current.mtime.tv_nsec;
    }
    return true;
}

// Local staging writer used when Parent() only supports Upload-paradigm writes (e.g. FTP/WebDAV)
// that require SetUploadSize() before streaming bytes.
class LocalStagingOutFile final : public VFSFile
{
public:
    LocalStagingOutFile(std::string _path, const int _fd)
        : VFSFile(_path, VFSHost::DummyHost()), m_Path(std::move(_path)), m_FD(_fd)
    {
    }
    ~LocalStagingOutFile() override { std::ignore = Close(); }

    bool IsOpened() const override { return m_FD >= 0; }
    WriteParadigm GetWriteParadigm() const override { return WriteParadigm::Sequential; }
    std::expected<uint64_t, Error> Size() const override { return m_Size; }
    std::expected<uint64_t, Error> Pos() const override { return m_Size; }

    std::expected<size_t, Error> Write(const void *_buf, const size_t _size) override
    {
        if( m_FD < 0 )
            return std::unexpected(Error{Error::POSIX, EBADF});
        while( true ) {
            const ssize_t n = ::write(m_FD, _buf, _size);
            if( n < 0 ) {
                if( errno == EINTR )
                    continue;
                return std::unexpected(Error{Error::POSIX, errno});
            }
            m_Size += static_cast<uint64_t>(n);
            return static_cast<size_t>(n);
        }
    }

    std::expected<void, Error> Close() override
    {
        if( m_FD >= 0 ) {
            const int rc = ::close(m_FD);
            m_FD = -1;
            if( rc < 0 )
                return std::unexpected(Error{Error::POSIX, errno});
        }
        return {};
    }

    const std::string &LocalPath() const noexcept { return m_Path; }

private:
    std::string m_Path;
    int m_FD = -1;
    uint64_t m_Size = 0;
};

} // namespace

struct ArchiveHost::Impl {
    // Path to a dir including trailing slash -> Dir structure
    using PathToDirT = ankerl::unordered_dense::
        segmented_map<std::string, arc::Dir, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>;

    using SymlinksT = ankerl::unordered_dense::map<uint32_t, Symlink>;

    struct DirObserver {
        unsigned long ticket = 0;
        std::string path;
        std::function<void()> handler;
    };

    mutable std::shared_mutex m_IndexLock;
    std::mutex m_CommitMutex;

    std::shared_ptr<VFSFile> m_ArFile;
    std::shared_ptr<arc::Mediator> m_Mediator;
    struct ::archive *m_Arc = nullptr;
    PathToDirT m_PathToDir;

    uint32_t m_TotalFiles = 0;
    uint32_t m_TotalDirs = 0;
    uint32_t m_TotalRegs = 0;
    std::atomic<uint32_t> m_LastItemUID{0};
    uint32_t m_TotalArchiveHeaders = 0;
    uint64_t m_ArchivedFilesTotalSize = 0;

    bool m_NeedsPathResolving = false; // true if there are any symlinks present in archive
    SymlinksT m_Symlinks;
    std::recursive_mutex m_SymlinksResolveLock;

    // TODO: this leaves 4 bytes of gaps, i.e. for 500K# archive = 2MB of waste(!)
    std::vector<std::pair<arc::Dir *, uint32_t>> m_EntryByUID; // points to directory and entry No inside it

    std::vector<std::unique_ptr<arc::State>> m_States;
    std::mutex m_StatesLock;
    std::atomic<uint64_t> m_ArchiveGeneration{1};

    struct stat m_SrcFileStat{};
    arc::ArchiveFormatInfo m_FormatInfo;
    std::atomic_bool m_Editable{false};

    std::unique_ptr<arc::ArchiveOverlay> m_Overlay;
    size_t m_BatchDepth = 0;

    std::optional<CFStringEncoding> m_DetectedEncoding;
    ankerl::unordered_dense::set<uint32_t> m_MacMetadataUIDs;
    ankerl::unordered_dense::map<uint32_t, arc::ZipFastEntry> m_ZipFastEntries;
    ankerl::unordered_dense::map<uint32_t, arc::TarFastEntry> m_TarFastEntries;

    std::mutex m_ObserversLock;
    std::vector<DirObserver> m_Observers;
    unsigned long m_NextObserverTicket = 1;
};

class VFSArchiveHostConfiguration
{
public:
    std::string path;
    std::optional<std::string> password;

    [[nodiscard]] static const char *Tag() { return ArchiveHost::UniqueTag; }

    [[nodiscard]] const char *Junction() const { return path.c_str(); }

    bool operator==(const VFSArchiveHostConfiguration &_rhs) const
    {
        return path == _rhs.path && password == _rhs.password;
    }
};

static VFSConfiguration ComposeConfiguration(const std::string_view _path, std::optional<std::string> _passwd)
{
    VFSArchiveHostConfiguration config;
    config.path = _path;
    config.password = std::move(_passwd);
    return {std::move(config)};
}

void ArchiveHost::AppendDecodedStringToUTF8(const std::span<const std::byte> _bytes,
                                            const CFStringEncoding _encoding,
                                            std::pmr::string &_to)
{
    const base::CFStackAllocator alloc;
    const base::CFPtr<CFStringRef> str = base::CFPtr<CFStringRef>::adopt(CFStringCreateWithBytesNoCopy(
        alloc, reinterpret_cast<const UInt8 *>(_bytes.data()), _bytes.size(), _encoding, false, kCFAllocatorNull));
    if( str ) {
        if( const char *utf8 = CFStringGetCStringPtr(str.get(), kCFStringEncodingUTF8) ) {
            _to.append(utf8);
            return;
        }
        else {
            char buf[4096];
            if( CFStringGetCString(str.get(), buf, std::size(buf), kCFStringEncodingUTF8) ) {
                _to.append(buf);
                return;
            }
        }
    }

    // corrupt string - just append raw bytes as a fallback
    _to.append(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
}

ArchiveHost::ArchiveHost(const std::string_view _path,
                         const VFSHostPtr &_parent,
                         std::optional<std::string> _password,
                         VFSCancelChecker _cancel_checker)
    : Host(_path, _parent, UniqueTag), I(std::make_unique<Impl>()),
      m_Configuration(ComposeConfiguration(_path, std::move(_password)))
{
    assert(_parent);
    if( const std::expected<void, Error> rc = DoInit(_cancel_checker); !rc ) {
        if( I->m_Arc != nullptr ) { // TODO: ugly
            archive_read_free(I->m_Arc);
            I->m_Arc = nullptr;
        }
        throw ErrorException(rc.error());
    }
}

ArchiveHost::ArchiveHost(const VFSHostPtr &_parent, const VFSConfiguration &_config, VFSCancelChecker _cancel_checker)
    : Host(_config.Get<VFSArchiveHostConfiguration>().path, _parent, UniqueTag), I(std::make_unique<Impl>()),
      m_Configuration(_config)
{
    assert(_parent);
    if( const std::expected<void, Error> rc = DoInit(_cancel_checker); !rc ) {
        if( I->m_Arc != nullptr ) { // TODO: ugly
            archive_read_free(I->m_Arc);
            I->m_Arc = nullptr;
        }
        throw ErrorException(rc.error());
    }
}

ArchiveHost::~ArchiveHost()
{
    if( I->m_Arc != nullptr )
        archive_read_free(I->m_Arc);
}

void ArchiveHost::SetEditingEnabled(const bool _enabled) noexcept
{
    g_ArchiveEditingEnabled.store(_enabled, std::memory_order_relaxed);
}

bool ArchiveHost::IsEditingEnabled() noexcept
{
    return g_ArchiveEditingEnabled.load(std::memory_order_relaxed);
}

bool ArchiveHost::IsWritable() const
{
    if( !IsEditingEnabled() )
        return false;
    return I->m_Editable.load(std::memory_order_acquire);
}

bool ArchiveHost::IsImmutableFS() const noexcept
{
    return !IsWritable();
}

VFSConfiguration ArchiveHost::Configuration() const
{
    return m_Configuration;
}

const VFSArchiveHostConfiguration &ArchiveHost::Config() const
{
    return m_Configuration.GetUnchecked<VFSArchiveHostConfiguration>();
}

VFSMeta ArchiveHost::Meta()
{
    VFSMeta m;
    m.Tag = UniqueTag;
    m.SpawnWithConfig =
        [](const VFSHostPtr &_parent, const VFSConfiguration &_config, VFSCancelChecker _cancel_checker) {
            return std::make_shared<ArchiveHost>(_parent, _config, _cancel_checker);
        };
    return m;
}

std::expected<void, Error> ArchiveHost::DoInit(const VFSCancelChecker &_cancel_checker)
{
    using namespace arc;
    assert(I->m_Arc == nullptr);
    int res = 0;

    StackAllocator alloc;
    const std::pmr::string path(JunctionPath(), &alloc);

    {
        const std::expected<VFSStat, Error> st = Parent()->Stat(path, 0, _cancel_checker);
        if( !st )
            return std::unexpected(st.error());
        VFSStat::ToSysStat(*st, I->m_SrcFileStat);
    }

    VFSFilePtr source_file;
    if( auto exp = Parent()->CreateFile(path, _cancel_checker); exp )
        source_file = *exp;
    else
        return std::unexpected(exp.error());

    if( const std::expected<void, Error> rc = source_file->Open(VFSFlags::OF_Read); !rc )
        return rc;

    if( const std::expected<uint64_t, Error> source_file_size = source_file->Size(); !source_file_size )
        return std::unexpected(source_file_size.error());
    else if( *source_file_size == 0 )
        return std::unexpected(
            Error{Error::POSIX, EFTYPE}); // libarchive thinks that zero-bytes archives are OK, but I don't think so.

    if( Parent()->IsNativeFS() ) {
        I->m_ArFile = source_file;
    }
    else {
        const auto wrapping = std::make_shared<VFSSeqToRandomROWrapperFile>(source_file);
        if( const std::expected<void, Error> rc = wrapping->Open(VFSFlags::OF_Read, _cancel_checker); !rc )
            return rc;
        I->m_ArFile = wrapping;
    }

    if( I->m_ArFile->GetReadParadigm() < VFSFile::ReadParadigm::Sequential ) {
        I->m_ArFile.reset();
        return std::unexpected(Error{Error::POSIX, EINVAL});
    }

    I->m_Mediator = std::make_shared<Mediator>();
    I->m_Mediator->file = I->m_ArFile;

    I->m_Arc = SpawnLibarchive();

    archive_read_set_callback_data(I->m_Arc, I->m_Mediator.get());
    archive_read_set_read_callback(I->m_Arc, Mediator::myread);
    archive_read_set_seek_callback(I->m_Arc, Mediator::myseek);
    res = archive_read_open1(I->m_Arc);
    if( res < 0 ) {
        const int err = archive_errno(I->m_Arc);
        archive_read_free(I->m_Arc);
        I->m_Arc = nullptr;
        I->m_Mediator.reset();
        I->m_ArFile.reset();
        return std::unexpected(Error{Error::POSIX, err});
    }

    // we should fail is archive is encrypted and there's no password provided
    if( archive_read_has_encrypted_entries(I->m_Arc) > 0 && !Config().password )
        return std::unexpected(Error{Error::POSIX, ENEEDAUTH});

    const std::expected<void, Error> list_rc = ReadArchiveListing(_cancel_checker);
    const bool has_encrypted = archive_read_has_encrypted_entries(I->m_Arc) > 0;
    if( has_encrypted && !Config().password )
        return std::unexpected(Error{Error::POSIX, ENEEDAUTH});

    if( !list_rc )
        return std::unexpected(list_rc.error());

    const int fmt_code = archive_format(I->m_Arc);
    const int flt_count = archive_filter_count(I->m_Arc);
    const int flt_code = flt_count > 0 ? archive_filter_code(I->m_Arc, 0) : ARCHIVE_FILTER_NONE;
    const std::string_view parent_dir = utility::PathManip::Parent(JunctionPath());
    const bool parent_writable = Parent() && Parent()->IsWritableAtPath(parent_dir.empty() ? "/" : parent_dir);

    I->m_FormatInfo.format_code = fmt_code;
    I->m_FormatInfo.filter_code = flt_code;
    I->m_FormatInfo.filter_count = flt_count;
    I->m_FormatInfo.has_encrypted = has_encrypted;
    I->m_FormatInfo.editable =
        parent_writable && ArchiveFormatInfo::IsEditableFormat(
                               fmt_code, flt_code, flt_count, has_encrypted, Config().password.has_value());
    I->m_Editable.store(I->m_FormatInfo.editable, std::memory_order_release);

    if( (fmt_code & ARCHIVE_FORMAT_BASE_MASK) == ARCHIVE_FORMAT_ZIP && flt_code == ARCHIVE_FILTER_NONE &&
        !has_encrypted && I->m_ArFile && I->m_ArFile->IsOpened() &&
        I->m_ArFile->GetReadParadigm() == VFSFile::ReadParadigm::Random ) {
        BuildZipFastReadIndex();
    }
    I->m_MacMetadataUIDs.clear();

    return {};
}

namespace {

uint16_t ZipReadU16(const uint8_t *_p) noexcept
{
    return static_cast<uint16_t>(static_cast<uint16_t>(_p[0]) | (static_cast<uint16_t>(_p[1]) << 8u));
}

uint32_t ZipReadU32(const uint8_t *_p) noexcept
{
    return static_cast<uint32_t>(_p[0]) | (static_cast<uint32_t>(_p[1]) << 8u) | (static_cast<uint32_t>(_p[2]) << 16u) |
           (static_cast<uint32_t>(_p[3]) << 24u);
}

uint64_t ZipReadU64(const uint8_t *_p) noexcept
{
    return static_cast<uint64_t>(ZipReadU32(_p)) | (static_cast<uint64_t>(ZipReadU32(_p + 4)) << 32u);
}

bool ZipReadExactAt(VFSFile &_file, const uint64_t _offset, void *_dst, const size_t _len)
{
    auto *ptr = static_cast<uint8_t *>(_dst);
    size_t done = 0;
    while( done < _len ) {
        const auto r = _file.ReadAt(static_cast<off_t>(_offset + done), ptr + done, _len - done);
        if( !r || *r == 0 )
            return false;
        done += *r;
    }
    return true;
}

bool IsAppleDoubleZipEntry(const std::string_view _raw_name) noexcept
{
    if( _raw_name.starts_with("__MACOSX/") || _raw_name.find("/__MACOSX/") != std::string_view::npos )
        return true;
    if( _raw_name.starts_with(".AppleDouble/") || _raw_name.find("/.AppleDouble/") != std::string_view::npos )
        return true;
    const size_t slash = _raw_name.rfind('/');
    const std::string_view base = (slash == std::string_view::npos) ? _raw_name : _raw_name.substr(slash + 1);
    return base.starts_with("._");
}

std::optional<std::string> AppleDoubleCompanionNormPath(const std::string_view _decoded_norm)
{
    std::string_view norm = _decoded_norm;
    while( norm.starts_with("/./") )
        norm.remove_prefix(2);

    // "/__MACOSX/dir/._name" or "/prefix/__MACOSX/dir/._name" -> "/[prefix/]dir/name"
    if( const size_t pos = norm.find("/__MACOSX/"); pos != std::string_view::npos ) {
        const std::string_view prefix = norm.substr(0, pos + 1);
        const std::string_view rest = norm.substr(pos + std::string_view{"/__MACOSX/"}.size());
        const size_t slash = rest.rfind('/');
        const std::string_view dir = (slash == std::string_view::npos) ? std::string_view{} : rest.substr(0, slash + 1);
        const std::string_view base = (slash == std::string_view::npos) ? rest : rest.substr(slash + 1);
        if( base.starts_with("._") && base.size() > 2 ) {
            std::string comp(prefix);
            comp.append(dir);
            comp.append(base.substr(2));
            return comp;
        }
        return std::nullopt;
    }
    // "/dir/.AppleDouble/name" -> "/dir/name"
    if( const size_t pos = norm.find("/.AppleDouble/"); pos != std::string_view::npos ) {
        const std::string_view rest = norm.substr(pos + std::string_view{"/.AppleDouble/"}.size());
        if( !rest.empty() ) {
            std::string comp(norm.substr(0, pos + 1));
            comp.append(rest);
            return comp;
        }
        return std::nullopt;
    }
    // Sibling AppleDouble: "/dir/._name" or "/._name" -> "/dir/name" or "/name"
    if( const size_t slash = norm.rfind('/'); slash != std::string_view::npos ) {
        const std::string_view base = norm.substr(slash + 1);
        if( base.starts_with("._") && base.size() > 2 ) {
            std::string comp(norm.substr(0, slash + 1));
            comp.append(base.substr(2));
            return comp;
        }
    }
    return std::nullopt;
}

} // namespace

void ArchiveHost::BuildZipFastReadIndex()
{
    constexpr uint32_t kSigCD = 0x02014b50u;
    constexpr uint32_t kSigZip64EOCD = 0x06064b50u;
    constexpr uint32_t kSigZip64Locator = 0x07064b50u;
    constexpr uint32_t kSigEOCD = 0x06054b50u;
    constexpr uint16_t kFlagEncryptedMask = 0x0041u; // bit 0 (encrypted) | bit 6 (strong encryption)
    constexpr uint16_t kMethodStore = 0u;
    constexpr uint16_t kMethodDeflate = 8u;
    constexpr uint16_t kMethodZstd = 93u;
    constexpr uint16_t kExtraZip64 = 0x0001u;
    constexpr uint16_t kMaxU16 = 0xFFFFu;
    constexpr uint32_t kMaxU32 = 0xFFFFFFFFu;

    if( !I->m_ArFile || !I->m_ArFile->IsOpened() || I->m_ArFile->GetReadParadigm() != VFSFile::ReadParadigm::Random )
        return;

    const auto size_exp = I->m_ArFile->Size();
    if( !size_exp || *size_exp < 22 )
        return;
    const uint64_t file_size = *size_exp;

    const size_t tail_len = static_cast<size_t>(std::min<uint64_t>(file_size, 65536ULL + 22ULL));
    const uint64_t tail_start = file_size - tail_len;
    std::vector<uint8_t> tail(tail_len);
    if( !ZipReadExactAt(*I->m_ArFile, tail_start, tail.data(), tail_len) )
        return;

    std::optional<size_t> eocd_rel;
    for( size_t i = tail_len - 22 + 1; i-- > 0; ) {
        if( ZipReadU32(tail.data() + i) == kSigEOCD ) {
            const uint16_t comment_len = ZipReadU16(tail.data() + i + 20);
            if( i + 22 + comment_len == tail_len ) {
                eocd_rel = i;
                break;
            }
        }
    }
    if( !eocd_rel )
        return;

    const uint8_t *const eocd = tail.data() + *eocd_rel;
    const uint64_t eocd_abs = tail_start + *eocd_rel;
    const uint16_t disk_num = ZipReadU16(eocd + 4);
    const uint16_t cd_disk = ZipReadU16(eocd + 6);
    uint64_t cd_entries = ZipReadU16(eocd + 10);
    uint64_t cd_size = ZipReadU32(eocd + 12);
    uint64_t cd_offset = ZipReadU32(eocd + 16);

    if( (disk_num != 0 && disk_num != kMaxU16) || (cd_disk != 0 && cd_disk != kMaxU16) )
        return;

    const bool needs_zip64 = (cd_entries == kMaxU16 || cd_size == kMaxU32 || cd_offset == kMaxU32 ||
                              disk_num == kMaxU16 || cd_disk == kMaxU16);
    if( needs_zip64 ) {
        if( eocd_abs < 20 )
            return;
        uint8_t loc[20];
        if( !ZipReadExactAt(*I->m_ArFile, eocd_abs - 20, loc, sizeof(loc)) )
            return;
        if( ZipReadU32(loc) != kSigZip64Locator )
            return;
        const uint32_t loc_disk = ZipReadU32(loc + 4);
        const uint64_t z64_offset = ZipReadU64(loc + 8);
        const uint32_t total_disks = ZipReadU32(loc + 16);
        if( loc_disk != 0 || total_disks > 1 || eocd_abs < 76 || z64_offset > eocd_abs - 76 )
            return;

        uint8_t z64[56];
        if( !ZipReadExactAt(*I->m_ArFile, z64_offset, z64, sizeof(z64)) )
            return;
        if( ZipReadU32(z64) != kSigZip64EOCD )
            return;
        if( ZipReadU32(z64 + 16) != 0 || ZipReadU32(z64 + 20) != 0 )
            return;
        cd_entries = ZipReadU64(z64 + 32);
        cd_size = ZipReadU64(z64 + 40);
        cd_offset = ZipReadU64(z64 + 48);
    }

    if( cd_offset > eocd_abs || cd_size > eocd_abs - cd_offset || cd_size > 256ULL * 1024ULL * 1024ULL )
        return;
    if( cd_size == 0 || cd_entries == 0 )
        return;

    std::vector<uint8_t> cd_buf(static_cast<size_t>(cd_size));
    if( !ZipReadExactAt(*I->m_ArFile, cd_offset, cd_buf.data(), cd_buf.size()) )
        return;

    StackAllocator alloc;
    std::pmr::string decoded_path{&alloc};
    ankerl::unordered_dense::set<std::string, UnorderedStringHashEqual, UnorderedStringHashEqual> seen_paths;
    ankerl::unordered_dense::set<std::string, UnorderedStringHashEqual, UnorderedStringHashEqual> excluded_paths;
    seen_paths.reserve(static_cast<size_t>(std::min<uint64_t>(cd_entries, 1000000ULL)));

    size_t pos = 0;
    for( uint64_t i = 0; i < cd_entries; ++i ) {
        if( pos + 46 > cd_buf.size() ) {
            I->m_ZipFastEntries.clear();
            return;
        }
        const uint8_t *const h = cd_buf.data() + pos;
        if( ZipReadU32(h) != kSigCD ) {
            I->m_ZipFastEntries.clear();
            return;
        }

        const uint16_t gp_flags = ZipReadU16(h + 8);
        const uint16_t method = ZipReadU16(h + 10);
        const uint32_t crc = ZipReadU32(h + 16);
        uint64_t comp_size = ZipReadU32(h + 20);
        uint64_t uncomp_size = ZipReadU32(h + 24);
        const uint16_t name_len = ZipReadU16(h + 28);
        const uint16_t extra_len = ZipReadU16(h + 30);
        const uint16_t comment_len = ZipReadU16(h + 32);
        const uint16_t entry_disk = ZipReadU16(h + 34);
        uint64_t lfh_offset = ZipReadU32(h + 42);

        const size_t total_len = 46ULL + name_len + extra_len + comment_len;
        if( pos + total_len > cd_buf.size() ) {
            I->m_ZipFastEntries.clear();
            return;
        }
        const std::string_view raw_name(reinterpret_cast<const char *>(h + 46), name_len);
        const uint8_t *const extra_ptr = h + 46 + name_len;
        pos += total_len;

        if( raw_name.empty() )
            continue;
        if( entry_disk != 0 && entry_disk != kMaxU16 ) {
            I->m_ZipFastEntries.clear();
            return;
        }

        decoded_path.clear();
        if( raw_name[0] != '/' )
            decoded_path.push_back('/');
        if( I->m_DetectedEncoding ) {
            AppendDecodedStringToUTF8({reinterpret_cast<const std::byte *>(raw_name.data()), raw_name.size()},
                                      *I->m_DetectedEncoding,
                                      decoded_path);
        }
        else if( IsValidUTF8String(raw_name.data(), raw_name.size()) ) {
            decoded_path.append(raw_name.data(), raw_name.size());
        }
        else {
            // Non-UTF-8 without recorded encoding: skip fast path for this entry.
            continue;
        }

        while( decoded_path.size() > 1 && decoded_path.back() == '/' )
            decoded_path.pop_back();
        if( decoded_path == "/" || decoded_path == "/." )
            continue;

        if( IsAppleDoubleZipEntry(raw_name) ) {
            if( auto comp = AppleDoubleCompanionNormPath(decoded_path) ) {
                if( std::string_view{decoded_path.data(), decoded_path.size()}.starts_with("/./") )
                    excluded_paths.insert("/." + *comp);
                excluded_paths.insert(std::move(*comp));
            }
            continue;
        }

        const auto [seen_it, inserted] = seen_paths.emplace(decoded_path.data(), decoded_path.size());
        if( !inserted ) {
            // Duplicate pathname in ZIP Central Directory: fall back to libarchive for safety.
            excluded_paths.emplace(decoded_path.data(), decoded_path.size());
            continue;
        }

        if( (gp_flags & kFlagEncryptedMask) != 0 )
            continue;
        if( method != kMethodStore && method != kMethodDeflate && method != kMethodZstd )
            continue;

        // Resolve ZIP64 extra field (0x0001) when any 32-bit field is saturated.
        if( uncomp_size == kMaxU32 || comp_size == kMaxU32 || lfh_offset == kMaxU32 ) {
            bool resolved_z64 = false;
            size_t epos = 0;
            while( epos + 4 <= extra_len ) {
                const uint16_t tag = ZipReadU16(extra_ptr + epos);
                const uint16_t sz = ZipReadU16(extra_ptr + epos + 2);
                if( epos + 4 + sz > extra_len )
                    break;
                if( tag == kExtraZip64 ) {
                    size_t zpos = epos + 4;
                    const size_t zend = zpos + sz;
                    if( uncomp_size == kMaxU32 ) {
                        if( zpos + 8 > zend )
                            break;
                        uncomp_size = ZipReadU64(extra_ptr + zpos);
                        zpos += 8;
                    }
                    if( comp_size == kMaxU32 ) {
                        if( zpos + 8 > zend )
                            break;
                        comp_size = ZipReadU64(extra_ptr + zpos);
                        zpos += 8;
                    }
                    if( lfh_offset == kMaxU32 ) {
                        if( zpos + 8 > zend )
                            break;
                        lfh_offset = ZipReadU64(extra_ptr + zpos);
                        zpos += 8;
                    }
                    resolved_z64 = true;
                    break;
                }
                epos += 4 + sz;
            }
            if( !resolved_z64 )
                continue;
        }

        if( method == kMethodStore && comp_size != uncomp_size )
            continue;
        if( lfh_offset > cd_offset || cd_offset - lfh_offset < 30ULL )
            continue;
        if( comp_size > cd_offset - lfh_offset - 30ULL )
            continue;

        const arc::DirEntry *const entry = FindEntryUnlocked(decoded_path);
        if( entry == nullptr || !S_ISREG(entry->st.st_mode) || entry->aruid == 0 ||
            entry->aruid == arc::SyntheticArUID )
            continue;
        if( I->m_MacMetadataUIDs.contains(entry->aruid) )
            continue;
        if( entry->st.st_size < 0 || static_cast<uint64_t>(entry->st.st_size) != uncomp_size )
            continue;

        I->m_ZipFastEntries.emplace(entry->aruid,
                                    arc::ZipFastEntry{
                                        .local_header_offset = lfh_offset,
                                        .cd_offset = cd_offset,
                                        .comp_size = comp_size,
                                        .uncomp_size = uncomp_size,
                                        .crc32 = crc,
                                        .method = method,
                                        .gp_flags = gp_flags,
                                    });
    }

    for( const std::string &excl : excluded_paths ) {
        if( const arc::DirEntry *const entry = FindEntryUnlocked(excl) )
            I->m_ZipFastEntries.erase(entry->aruid);
    }
}

std::expected<void, Error> ArchiveHost::ReadArchiveListing(const VFSCancelChecker &_cancel_checker)
{
    using namespace arc;
    assert(I->m_Arc != nullptr);
    uint32_t aruid = 0;

    Dir *parent_dir = nullptr;
    {
        // Manually "invent" the root directory
        assert(I->m_PathToDir.empty());
        Dir root_dir;
        root_dir.full_path = "/";
        root_dir.name_in_parent = "";
        const auto ret = I->m_PathToDir.emplace("/", std::move(root_dir));
        parent_dir = &ret.first->second;
    }

    std::optional<CFStringEncoding> detected_encoding;
    StackAllocator alloc;

    const bool backing_random =
        I->m_ArFile && I->m_ArFile->IsOpened() && I->m_ArFile->GetReadParadigm() == VFSFile::ReadParadigm::Random;
    const uint64_t backing_file_size = backing_random ? I->m_ArFile->Size().value_or(0) : 0;

    // This string will be reused for each entry path decoding
    std::pmr::string path{&alloc};

    struct archive_entry *aentry;
    int ret = 0;
    while( (ret = archive_read_next_header(I->m_Arc, &aentry)) == ARCHIVE_OK ) {
        if( (aruid & 63u) == 0 && _cancel_checker && _cancel_checker() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        aruid++;
        const struct stat *stat = archive_entry_stat(aentry);
        if( stat == nullptr )
            continue; // check for broken archives

        const char *entry_pathname = archive_entry_pathname(aentry);
        if( entry_pathname == nullptr )
            continue; // check for broken archives

        const size_t entry_pathname_len = std::string_view{entry_pathname}.length();
        if( entry_pathname_len == 0 )
            continue;

        const bool entry_pathname_has_heading_slash = entry_pathname[0] == '/';

        // When decoding each entry path - reuse the same buffer, clearing it first.
        // If the entry doesn't start with a slash - add it manually to the beginning.
        path.clear();
        if( !entry_pathname_has_heading_slash )
            path += '/';

        // pathname can be represented in ANY encoding.
        // if we already have figured out it - convert from it to UTF8 immediately
        if( detected_encoding ) {
            AppendDecodedStringToUTF8(
                {reinterpret_cast<const std::byte *>(entry_pathname), entry_pathname_len}, *detected_encoding, path);
        }
        else {
            // if we don't know any specific encoding setting for this archive - check for UTF8.
            // this checking is supposed to be very fast, for most archives it will return true
            if( IsValidUTF8String(entry_pathname, entry_pathname_len) ) {
                // we can use the path straightaway
                path.append(entry_pathname, entry_pathname_len);
            }
            else {
                // if this archive doesn't use a valid UTF8 encoding -
                // find it out and decode to UTF8
                if( !detected_encoding )
                    detected_encoding = DetectEncoding(entry_pathname, entry_pathname_len);

                AppendDecodedStringToUTF8({reinterpret_cast<const std::byte *>(entry_pathname), entry_pathname_len},
                                          *detected_encoding,
                                          path);
            }
        }

        if( path == "/" )
            continue; // skip root entry - they are handled manually outside

        if( path == "/." )
            continue; // skip "." entry for ISO for example

        const bool isdir = (stat->st_mode & S_IFMT) == S_IFDIR;
        const bool isreg = (stat->st_mode & S_IFMT) == S_IFREG;
        const bool issymlink = (stat->st_mode & S_IFMT) == S_IFLNK;
        const std::string_view parent_path = utility::PathManip::Parent(path);
        const std::string_view filename = utility::PathManip::Filename(path);

        if( parent_dir->full_path != parent_path ) {
            Dir *const new_parent = FindOrBuildDir(parent_path);
            if( new_parent == nullptr ) {
                continue; // skip entries with bogus paths
            }
            parent_dir = new_parent;
        }

        DirEntry *entry = nullptr;
        unsigned entry_index_in_dir = 0;
        if( isdir ) { // check if it wasn't added before via FindOrBuildDir
            if( const auto name_it = parent_dir->name_to_index.find(filename);
                name_it != parent_dir->name_to_index.end() ) {
                auto &it = parent_dir->entries[name_it->second];
                if( (it.st.st_mode & S_IFMT) == S_IFDIR ) {
                    assert(it.aruid == SyntheticArUID);
                    entry = &it;
                    entry_index_in_dir = name_it->second;
                }
                else {
                    // A non-dir entry with the same name appeared earlier; still locate any synthetic
                    // dummy directory inserted by InsertDummyDirInto() so it is upgraded in place.
                    for( unsigned idx = 0; idx < parent_dir->entries.size(); ++idx ) {
                        auto &candidate = parent_dir->entries[idx];
                        if( candidate.name == filename && (candidate.st.st_mode & S_IFMT) == S_IFDIR &&
                            candidate.aruid == SyntheticArUID ) {
                            entry = &candidate;
                            entry_index_in_dir = idx;
                            break;
                        }
                    }
                }
            }
        }

        if( entry == nullptr ) {
            parent_dir->entries.emplace_back();
            entry_index_in_dir = static_cast<unsigned>(parent_dir->entries.size() - 1);
            entry = &parent_dir->entries.back();
            entry->name = filename;
            parent_dir->name_to_index.emplace(entry->name, entry_index_in_dir);
        }

        entry->aruid = aruid;
        entry->st = *stat;
        I->m_ArchivedFilesTotalSize += stat->st_size;

        // Fixup the missing timestamps.
        // On the outside ArchiveHost pretends that atime, btime, ctime and mtime are always set, but libarchive might
        // provide only a subset if any at all.
        // Also don't believe when a file reports with a straight face that its timestamp is legitimately 1970.
        // Provide the first fallback priority to existing mtime and then to mtime of the source file itself.
        if( const bool is_mtime_set = archive_entry_mtime_is_set(aentry) != 0 && entry->st.st_mtimespec.tv_sec != 0;
            !is_mtime_set )
            entry->st.st_mtimespec = I->m_SrcFileStat.st_mtimespec;
        if( const bool is_ctime_set = archive_entry_ctime_is_set(aentry) != 0 && entry->st.st_ctimespec.tv_sec != 0;
            !is_ctime_set )
            entry->st.st_ctimespec = entry->st.st_mtimespec;
        if( const bool is_atime_set = archive_entry_atime_is_set(aentry) != 0 && entry->st.st_atimespec.tv_sec != 0;
            !is_atime_set )
            entry->st.st_atimespec = entry->st.st_mtimespec;
        if( const bool is_btime_set =
                archive_entry_birthtime_is_set(aentry) != 0 && entry->st.st_birthtimespec.tv_sec != 0;
            !is_btime_set )
            entry->st.st_birthtimespec = entry->st.st_mtimespec;

        if( I->m_EntryByUID.size() <= entry->aruid )
            I->m_EntryByUID.resize(entry->aruid + 1, std::make_pair(nullptr, 0));
        I->m_EntryByUID[entry->aruid] = std::make_pair(parent_dir, entry_index_in_dir);

        size_t mac_meta_sz = 0;
        const bool has_mac_meta = (archive_entry_mac_metadata(aentry, &mac_meta_sz) != nullptr && mac_meta_sz > 0) ||
                                  archive_entry_xattr_count(aentry) > 0;
        if( has_mac_meta )
            I->m_MacMetadataUIDs.insert(entry->aruid);

        if( backing_random && isreg && !has_mac_meta &&
            (archive_format(I->m_Arc) & ARCHIVE_FORMAT_BASE_MASK) == ARCHIVE_FORMAT_TAR &&
            archive_filter_count(I->m_Arc) == 1 && archive_filter_code(I->m_Arc, 0) == ARCHIVE_FILTER_NONE &&
            archive_entry_sparse_count(aentry) == 0 && archive_entry_is_data_encrypted(aentry) == 0 &&
            archive_entry_hardlink(aentry) == nullptr && archive_entry_size_is_set(aentry) != 0 ) {
            const la_int64_t hdr_pos = archive_read_header_position(I->m_Arc);
            const la_int64_t data_off = archive_filter_bytes(I->m_Arc, 0);
            const la_int64_t raw_off = archive_filter_bytes(I->m_Arc, -1);
            const la_int64_t entry_sz = archive_entry_size(aentry);
            if( hdr_pos >= 0 && data_off == raw_off && data_off >= hdr_pos + 512 && (data_off % 512) == 0 &&
                entry_sz >= 0 && static_cast<uint64_t>(data_off) <= backing_file_size &&
                static_cast<uint64_t>(entry_sz) <= backing_file_size - static_cast<uint64_t>(data_off) ) {
                I->m_TarFastEntries.emplace(entry->aruid,
                                            arc::TarFastEntry{
                                                .data_offset = static_cast<uint64_t>(data_off),
                                                .size = static_cast<uint64_t>(entry_sz),
                                            });
            }
        }

        if( issymlink ) { // read any symlink values at archive opening time
            const char *link = archive_entry_symlink(aentry);
            Symlink symlink;
            symlink.uid = entry->aruid;
            if( !link || link[0] == 0 ) { // for invalid symlinks - mark them as invalid without resolving
                symlink.value = "";
                symlink.state = SymlinkState::Invalid;
            }
            else {
                symlink.value = link;
            }
            I->m_Symlinks.emplace(entry->aruid, std::move(symlink));
            I->m_NeedsPathResolving = true;
        }

        if( isdir ) {
            // It's a directory, so ensure the path has a trailing slash to conform map key style
            if( !path.ends_with('/') )
                path += '/';

            // Check if it wasn't added before via FindOrBuildDir
            if( !I->m_PathToDir.contains(path) ) {
                Dir dir;
                dir.full_path = path; // full_path is with trailing slash

                // NB! do no use 'filename' here - it potentially dangles here
                dir.name_in_parent = utility::PathManip::Filename(path);
                I->m_PathToDir.emplace(path, std::move(dir));
            }
        }

        if( isdir )
            I->m_TotalDirs++;
        if( isreg )
            I->m_TotalRegs++;
        I->m_TotalFiles++;
    }

    I->m_DetectedEncoding = detected_encoding;
    I->m_TotalArchiveHeaders = aruid;
    I->m_LastItemUID.store(aruid > 0 ? aruid - 1 : 0, std::memory_order_release);

    UpdateDirectorySize(I->m_PathToDir["/"], "/", true);

    if( ret == ARCHIVE_EOF )
        return {};

    fmt::println("{}", archive_error_string(I->m_Arc));

    if( ret == ARCHIVE_WARN )
        return {};

    return std::unexpected(Error{Error::POSIX, archive_errno(I->m_Arc)});
}

uint64_t
ArchiveHost::UpdateDirectorySize(arc::Dir &_directory, const std::string &_path, const bool _path_free_of_symlinks)
{
    _directory.path_free_of_symlinks = _path_free_of_symlinks;
    uint64_t size = 0;
    for( auto &e : _directory.entries )
        if( S_ISDIR(e.st.st_mode) ) {
            const auto subdir_path = _path + e.name + "/";
            const auto it = I->m_PathToDir.find(subdir_path);
            if( it != std::end(I->m_PathToDir) ) {
                bool entry_is_symlink = false;
                if( const auto nit = _directory.name_to_index.find(e.name); nit != _directory.name_to_index.end() )
                    entry_is_symlink = S_ISLNK(_directory.entries[nit->second].st.st_mode);
                const auto subdir_sz =
                    UpdateDirectorySize(it->second, subdir_path, _path_free_of_symlinks && !entry_is_symlink);
                e.st.st_size = subdir_sz;
                size += subdir_sz;
            }
        }
        else if( S_ISREG(e.st.st_mode) )
            size += e.st.st_size;

    _directory.content_size = size;

    return size;
}

arc::Dir *ArchiveHost::FindOrBuildDir(const std::string_view _path_with_tr_sl)
{
    using namespace arc;
    assert(utility::PathManip::HasTrailingSlash(_path_with_tr_sl));
    if( const auto i = I->m_PathToDir.find(_path_with_tr_sl); i != I->m_PathToDir.end() )
        return &(*i).second;

    const std::string_view parent_path = utility::PathManip::Parent(_path_with_tr_sl);
    if( parent_path.empty() ) {
        return nullptr;
    }

    const std::string_view entry_name = utility::PathManip::Filename(_path_with_tr_sl);
    if( entry_name.empty() ) {
        return nullptr;
    }

    Dir *const parent_dir = FindOrBuildDir(parent_path);
    if( parent_dir == nullptr ) {
        return nullptr;
    }

    // TODO: need to check presense of entry_name in parent_dir

    InsertDummyDirInto(parent_dir, entry_name);
    Dir entry;
    entry.full_path = _path_with_tr_sl;
    entry.name_in_parent = entry_name;
    const auto it = I->m_PathToDir.emplace(_path_with_tr_sl, std::move(entry));
    return &(*it.first).second;
}

void ArchiveHost::InsertDummyDirInto(arc::Dir *_parent, const std::string_view _dir_name)
{
    using namespace arc;
    constexpr mode_t synthetic_mode = S_IFDIR |                     //
                                      S_IRUSR | S_IXUSR | S_IWUSR | //
                                      S_IRGRP | S_IXGRP |           //
                                      S_IROTH | S_IXOTH;

    _parent->entries.emplace_back();
    const auto idx = static_cast<uint32_t>(_parent->entries.size() - 1);
    auto &entry = _parent->entries.back();
    entry.name = _dir_name;
    _parent->name_to_index.emplace(entry.name, idx);
    memset(&entry.st, 0, sizeof(entry.st));
    entry.st.st_mode = synthetic_mode;
    entry.st.st_atimespec = I->m_SrcFileStat.st_atimespec;
    entry.st.st_mtimespec = I->m_SrcFileStat.st_mtimespec;
    entry.st.st_ctimespec = I->m_SrcFileStat.st_ctimespec;
    entry.st.st_birthtimespec = I->m_SrcFileStat.st_birthtimespec;
    entry.st.st_uid = I->m_SrcFileStat.st_uid;
    entry.st.st_gid = I->m_SrcFileStat.st_gid;
    entry.aruid = SyntheticArUID;
}

std::expected<std::shared_ptr<VFSFile>, Error> ArchiveHost::CreateFile(std::string_view _path,
                                                                       const VFSCancelChecker &_cancel_checker)
{
    auto file = std::make_shared<arc::File>(_path, SharedPtr());
    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});
    return file;
}

std::expected<VFSListingPtr, Error> ArchiveHost::FetchDirectoryListing(std::string_view _path,
                                                                       unsigned long _flags,
                                                                       const VFSCancelChecker & /*_cancel_checker*/)
{
    const std::shared_lock lock(I->m_IndexLock);

    if( I->m_Overlay ) {
        auto norm = arc::NormalizeArchivePath(_path);
        if( !norm )
            return std::unexpected(Error{Error::POSIX, ENOENT});
        auto resolved = ResolveOverlaySymlinks(*I->m_Overlay, *norm, _flags);
        if( !resolved || !I->m_Overlay->IsDir(*resolved) )
            return std::unexpected(Error{Error::POSIX, ENOENT});

        using nc::base::variable_container;
        ListingInput listing_source;
        listing_source.hosts[0] = shared_from_this();
        listing_source.directories[0] = EnsureTrailingSlash(std::string(_path));
        listing_source.atimes.reset(variable_container<>::type::dense);
        listing_source.mtimes.reset(variable_container<>::type::dense);
        listing_source.ctimes.reset(variable_container<>::type::dense);
        listing_source.btimes.reset(variable_container<>::type::dense);
        listing_source.unix_flags.reset(variable_container<>::type::dense);
        listing_source.uids.reset(variable_container<>::type::dense);
        listing_source.gids.reset(variable_container<>::type::dense);
        listing_source.sizes.reset(variable_container<>::type::dense);
        listing_source.symlinks.reset(variable_container<>::type::sparse);

        if( !(_flags & VFSFlags::F_NoDotDot) ) {
            listing_source.filenames.emplace_back("..");
            listing_source.unix_types.emplace_back(DT_DIR);
            listing_source.unix_modes.emplace_back(S_IRUSR | S_IXUSR | S_IFDIR);
            const auto curtime = time(nullptr);
            listing_source.atimes.insert(0, curtime);
            listing_source.btimes.insert(0, curtime);
            listing_source.ctimes.insert(0, curtime);
            listing_source.mtimes.insert(0, curtime);
            listing_source.sizes.insert(0, 0);
            listing_source.uids.insert(0, 0);
            listing_source.gids.insert(0, 0);
            listing_source.unix_flags.insert(0, 0);
        }

        const std::string prefix = *resolved == "/" ? "/" : *resolved + "/";
        for( auto it = I->m_Overlay->entries.lower_bound(prefix);
             it != I->m_Overlay->entries.end() && it->first.starts_with(prefix); ) {
            const std::string_view rest = std::string_view(it->first).substr(prefix.size());
            if( rest.empty() ) {
                ++it;
                continue;
            }
            if( const size_t slash = rest.find('/'); slash != std::string_view::npos ) {
                std::string next_key = prefix;
                next_key.append(rest.substr(0, slash));
                next_key.push_back('0'); // '/' + 1 == '0' skips the whole subtree in O(log N)
                it = I->m_Overlay->entries.lower_bound(next_key);
                continue;
            }

            const auto &staged = it->second;
            listing_source.filenames.emplace_back(rest);
            listing_source.unix_types.emplace_back(IFTODT(staged.st.st_mode));
            const int index = static_cast<int>(listing_source.filenames.size() - 1);
            auto st = staged.st;
            if( S_ISLNK(staged.st.st_mode) ) {
                listing_source.symlinks.insert(index, staged.symlink_target);
                if( auto sym_target = ResolveOverlaySymlinks(*I->m_Overlay, it->first, 0) ) {
                    if( const auto *target_entry = I->m_Overlay->Find(*sym_target) )
                        st = target_entry->st;
                }
            }
            listing_source.unix_modes.emplace_back(st.st_mode);
            listing_source.sizes.insert(index, st.st_size);
            listing_source.atimes.insert(index, st.st_atime);
            listing_source.ctimes.insert(index, st.st_ctime);
            listing_source.mtimes.insert(index, st.st_mtime);
            listing_source.btimes.insert(index, st.st_birthtime);
            listing_source.uids.insert(index, st.st_uid);
            listing_source.gids.insert(index, st.st_gid);
            listing_source.unix_flags.insert(index, st.st_flags);
            ++it;
        }
        return VFSListing::Build(std::move(listing_source));
    }

    StackAllocator alloc;
    std::pmr::string path(&alloc);
    if( const std::expected<void, Error> rc = ResolvePathIfNeededUnlocked(_path, path, _flags); !rc )
        return std::unexpected(rc.error());

    if( path.back() != '/' )
        path += '/';

    const auto i = I->m_PathToDir.find(path);
    if( i == I->m_PathToDir.end() )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    const auto &directory = i->second;

    using nc::base::variable_container;
    ListingInput listing_source;
    listing_source.hosts[0] = shared_from_this();
    listing_source.directories[0] = EnsureTrailingSlash(std::string(_path));
    listing_source.atimes.reset(variable_container<>::type::dense);
    listing_source.mtimes.reset(variable_container<>::type::dense);
    listing_source.ctimes.reset(variable_container<>::type::dense);
    listing_source.btimes.reset(variable_container<>::type::dense);
    listing_source.unix_flags.reset(variable_container<>::type::dense);
    listing_source.uids.reset(variable_container<>::type::dense);
    listing_source.gids.reset(variable_container<>::type::dense);
    listing_source.sizes.reset(variable_container<>::type::dense);
    listing_source.symlinks.reset(variable_container<>::type::sparse);

    if( !(_flags & VFSFlags::F_NoDotDot) ) {
        listing_source.filenames.emplace_back("..");
        listing_source.unix_types.emplace_back(DT_DIR);
        listing_source.unix_modes.emplace_back(S_IRUSR | S_IXUSR | S_IFDIR);
        const auto curtime = time(nullptr); // it's better to show date of archive itself
        listing_source.atimes.insert(0, curtime);
        listing_source.btimes.insert(0, curtime);
        listing_source.ctimes.insert(0, curtime);
        listing_source.mtimes.insert(0, curtime);
        listing_source.sizes.insert(0, directory.content_size);
        listing_source.uids.insert(0, 0);
        listing_source.gids.insert(0, 0);
        listing_source.unix_flags.insert(0, 0);
    }

    for( auto &entry : directory.entries ) {
        listing_source.filenames.emplace_back(entry.name);
        listing_source.unix_types.emplace_back(IFTODT(entry.st.st_mode));

        const int index = int(listing_source.filenames.size() - 1);
        auto stat = entry.st;
        if( S_ISLNK(entry.st.st_mode) )
            if( auto symlink = ResolvedSymlinkUnlocked(entry.aruid) ) {
                listing_source.symlinks.insert(index, symlink->value);
                if( symlink->state == SymlinkState::Resolved )
                    if( auto target_entry = FindEntryUnlocked(symlink->target_uid) )
                        stat = target_entry->st;
            }

        listing_source.unix_modes.emplace_back(stat.st_mode);
        listing_source.sizes.insert(index, stat.st_size);
        listing_source.atimes.insert(index, stat.st_atime);
        listing_source.ctimes.insert(index, stat.st_ctime);
        listing_source.mtimes.insert(index, stat.st_mtime);
        listing_source.btimes.insert(index, stat.st_birthtime);
        listing_source.uids.insert(index, stat.st_uid);
        listing_source.gids.insert(index, stat.st_gid);
        listing_source.unix_flags.insert(index, stat.st_flags);
    }

    return VFSListing::Build(std::move(listing_source));
}

bool ArchiveHost::IsDirectory(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel_checker)
{
    if( _path.empty() )
        return false;
    if( _path[0] != '/' )
        return false;
    if( _path == "/" )
        return true;

    return Host::IsDirectory(_path, _flags, _cancel_checker);
}

std::expected<VFSStat, Error>
ArchiveHost::Stat(std::string_view _path, unsigned long _flags, const VFSCancelChecker & /*_cancel_checker*/)
{
    if( _path.empty() )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( _path[0] != '/' )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    if( _path.length() == 1 ) {
        // we have no info about root dir - dummy here
        VFSStat st;
        st.mode = S_IRUSR | S_IFDIR;
        return st;
    }

    const std::shared_lock lock(I->m_IndexLock);

    if( I->m_Overlay ) {
        auto norm = arc::NormalizeArchivePath(_path);
        if( !norm )
            return std::unexpected(Error{Error::POSIX, ENOENT});
        auto resolved = ResolveOverlaySymlinks(*I->m_Overlay, *norm, _flags);
        if( !resolved )
            return std::unexpected(Error{Error::POSIX, ENOENT});
        if( *resolved == "/" ) {
            VFSStat st;
            st.mode = S_IRUSR | S_IFDIR;
            return st;
        }
        if( const auto *entry = I->m_Overlay->Find(*resolved) ) {
            VFSStat st;
            VFSStat::FromSysStat(entry->st, st);
            return st;
        }
        return std::unexpected(Error{Error::POSIX, ENOENT});
    }

    StackAllocator alloc;
    std::pmr::string resolve_buf(&alloc);

    if( const std::expected<void, Error> rc = ResolvePathIfNeededUnlocked(_path, resolve_buf, _flags); !rc )
        return std::unexpected(rc.error());

    if( auto it = FindEntryUnlocked(resolve_buf) ) {
        VFSStat st;
        VFSStat::FromSysStat(it->st, st);
        return st;
    }
    return std::unexpected(Error{Error::POSIX, ENOENT});
}

std::expected<void, Error>
ArchiveHost::ResolvePathIfNeeded(std::string_view _path, std::pmr::string &_resolved_path, unsigned long _flags)
{
    const std::shared_lock lock(I->m_IndexLock);
    return ResolvePathIfNeededUnlocked(_path, _resolved_path, _flags);
}

std::expected<void, Error>
ArchiveHost::ResolvePathIfNeededUnlocked(std::string_view _path, std::pmr::string &_resolved_path, unsigned long _flags)
{
    if( _path.empty() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( !I->m_NeedsPathResolving || (_flags & VFSFlags::F_NoFollow) ) {
        _resolved_path = _path;
    }
    else {
        return ResolvePath(_path, _resolved_path);
    }
    return {};
}

std::expected<void, Error>
ArchiveHost::IterateDirectoryListing(std::string_view _path,
                                     const std::function<bool(const VFSDirEnt &_dirent)> &_handler)
{
    if( !_path.starts_with('/') )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    const std::shared_lock lock(I->m_IndexLock);

    if( I->m_Overlay ) {
        auto norm = arc::NormalizeArchivePath(_path);
        if( !norm )
            return std::unexpected(Error{Error::POSIX, ENOENT});
        auto resolved = ResolveOverlaySymlinks(*I->m_Overlay, *norm, 0);
        if( !resolved || !I->m_Overlay->IsDir(*resolved) )
            return std::unexpected(Error{Error::POSIX, ENOENT});

        const std::string prefix = *resolved == "/" ? "/" : *resolved + "/";
        for( auto it = I->m_Overlay->entries.lower_bound(prefix);
             it != I->m_Overlay->entries.end() && it->first.starts_with(prefix); ) {
            const std::string_view rest = std::string_view(it->first).substr(prefix.size());
            if( rest.empty() ) {
                ++it;
                continue;
            }
            if( const size_t slash = rest.find('/'); slash != std::string_view::npos ) {
                std::string next_key = prefix;
                next_key.append(rest.substr(0, slash));
                next_key.push_back('0'); // '/' + 1 == '0' skips the whole subtree in O(log N)
                it = I->m_Overlay->entries.lower_bound(next_key);
                continue;
            }

            VFSDirEnt dir;
            dir.name = rest;
            const mode_t m = it->second.st.st_mode;
            if( S_ISDIR(m) )
                dir.type = VFSDirEnt::Dir;
            else if( S_ISREG(m) )
                dir.type = VFSDirEnt::Reg;
            else if( S_ISLNK(m) )
                dir.type = VFSDirEnt::Link;
            else
                dir.type = VFSDirEnt::Unknown;

            if( !_handler(dir) )
                break;
            ++it;
        }
        return {};
    }

    StackAllocator alloc;
    std::pmr::string buf(&alloc);

    if( const std::expected<void, Error> rc = ResolvePathIfNeededUnlocked(_path, buf, 0); !rc )
        return std::unexpected(rc.error());

    if( buf.back() != '/' )
        buf += '/'; // we store directories with trailing slash

    const auto i = I->m_PathToDir.find(buf);
    if( i == I->m_PathToDir.end() )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    for( const auto &it : i->second.entries ) {
        VFSDirEnt dir;
        dir.name = it.name;

        if( S_ISDIR(it.st.st_mode) )
            dir.type = VFSDirEnt::Dir;
        else if( S_ISREG(it.st.st_mode) )
            dir.type = VFSDirEnt::Reg;
        else if( S_ISLNK(it.st.st_mode) )
            dir.type = VFSDirEnt::Link;
        else
            dir.type = VFSDirEnt::Unknown; // other stuff is not supported currently

        if( !_handler(dir) )
            break;
    }

    return {};
}

uint32_t ArchiveHost::ItemUID(const char *_filename)
{
    const std::shared_lock lock(I->m_IndexLock);
    return ItemUIDUnlocked(_filename);
}

uint32_t ArchiveHost::ItemUIDUnlocked(const char *_filename)
{
    auto it = FindEntryUnlocked(_filename);
    if( it )
        return it->aruid;
    return 0;
}

const arc::DirEntry *ArchiveHost::FindEntry(std::string_view _path) noexcept
{
    const std::shared_lock lock(I->m_IndexLock);
    return FindEntryUnlocked(_path);
}

const arc::DirEntry *ArchiveHost::FindEntryUnlocked(std::string_view _path) noexcept
{
    if( _path.empty() || _path[0] != '/' )
        return nullptr; // sanitation

    if( _path == "/" )
        return nullptr; // we have no info about root dir

    // Split the full path into a parent directory (including the trailing slash!) and filename
    const std::string_view parent_directory = utility::PathManip::Parent(_path);
    const std::string_view filename = utility::PathManip::Filename(_path);

    // special treatment for dot-dot
    if( filename == ".." )
        return FindEntryUnlocked(parent_directory);

    // 1st - try to find _path directly (assume it's directory)
    const auto i = I->m_PathToDir.find(parent_directory);
    if( i == I->m_PathToDir.end() )
        return nullptr;

    // ok, found dir, now let's find item
    if( const auto name_it = i->second.name_to_index.find(filename); name_it != i->second.name_to_index.end() )
        return &i->second.entries[name_it->second];

    return nullptr;
}

const arc::DirEntry *ArchiveHost::FindEntry(uint32_t _uid) noexcept
{
    const std::shared_lock lock(I->m_IndexLock);
    return FindEntryUnlocked(_uid);
}

const arc::DirEntry *ArchiveHost::FindEntryUnlocked(uint32_t _uid) noexcept
{
    if( !_uid || _uid >= I->m_EntryByUID.size() )
        return nullptr;

    auto dir = I->m_EntryByUID[_uid].first;
    const auto ind = I->m_EntryByUID[_uid].second;

    assert(ind < dir->entries.size());
    return &dir->entries[ind];
}

std::expected<void, Error> ArchiveHost::ResolvePath(std::string_view _path, std::pmr::string &_resolved_path)
{
    if( _path.empty() || _path[0] != '/' )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    std::string_view clean = _path;
    while( clean.size() > 1 && clean.back() == '/' )
        clean.remove_suffix(1);

    if( clean.size() == 1 ) {
        _resolved_path.assign("/", 1);
        return {};
    }

    // O(1) fast path when the parent directory exists directly and has no symlinks anywhere along
    // its ancestor chain: avoids component-by-component traversal and all heap allocations.
    const std::string_view parent_dir = utility::PathManip::Parent(clean);
    const std::string_view filename = utility::PathManip::Filename(clean);
    if( !parent_dir.empty() && !filename.empty() && filename != "." && filename != ".." ) {
        if( const auto dir_it = I->m_PathToDir.find(parent_dir);
            dir_it != I->m_PathToDir.end() && dir_it->second.path_free_of_symlinks ) {
            const auto name_it = dir_it->second.name_to_index.find(filename);
            if( name_it == dir_it->second.name_to_index.end() )
                return std::unexpected(Error{Error::POSIX, ENOENT});

            const arc::DirEntry &entry = dir_it->second.entries[name_it->second];
            if( (entry.st.st_mode & S_IFMT) != S_IFLNK ) {
                _resolved_path.assign(clean.data(), clean.size());
                return {};
            }

            const auto symlink_it = I->m_Symlinks.find(entry.aruid);
            if( symlink_it == I->m_Symlinks.end() )
                return std::unexpected(Error{Error::POSIX, ENOENT});
            const auto &s = symlink_it->second;
            if( s.state == SymlinkState::Unresolved )
                ResolveSymlink(s.uid);
            if( s.state != SymlinkState::Resolved )
                return std::unexpected(Error{Error::POSIX, ENOENT});

            const std::string &target = s.target_path.native();
            _resolved_path.assign(target.data(), target.size());
            while( _resolved_path.size() > 1 && _resolved_path.back() == '/' )
                _resolved_path.pop_back();
            return {};
        }
    }

    // Zero-allocation component-by-component traversal using std::string_view slices into caller's
    // stack-backed pmr::string buffer.
    _resolved_path.clear();
    _resolved_path.push_back('/');

    size_t pos = 1;
    const size_t len = clean.size();
    while( pos < len ) {
        while( pos < len && clean[pos] == '/' )
            ++pos;
        if( pos >= len )
            break;

        const size_t slash = clean.find('/', pos);
        const std::string_view comp =
            (slash == std::string_view::npos) ? clean.substr(pos) : clean.substr(pos, slash - pos);
        pos = (slash == std::string_view::npos) ? len : (slash + 1);

        if( _resolved_path.size() > 1 )
            _resolved_path.push_back('/');
        _resolved_path.append(comp.data(), comp.size());

        const arc::DirEntry *const entry = FindEntryUnlocked(_resolved_path);
        if( !entry )
            return std::unexpected(Error{Error::POSIX, ENOENT});

        if( (entry->st.st_mode & S_IFMT) == S_IFLNK ) {
            const auto symlink_it = I->m_Symlinks.find(entry->aruid);
            if( symlink_it == I->m_Symlinks.end() )
                return std::unexpected(Error{Error::POSIX, ENOENT});

            const auto &s = symlink_it->second;
            if( s.state == SymlinkState::Unresolved )
                ResolveSymlink(s.uid);
            if( s.state != SymlinkState::Resolved )
                return std::unexpected(Error{Error::POSIX, ENOENT}); // current part points to nowhere

            const std::string &target = s.target_path.native();
            _resolved_path.assign(target.data(), target.size());
            while( _resolved_path.size() > 1 && _resolved_path.back() == '/' )
                _resolved_path.pop_back();
        }
    }

    return {};
}

std::expected<VFSStatFS, Error> ArchiveHost::StatFS(std::string_view /*_path*/, const VFSCancelChecker &_cancel_checker)
{
    const std::string_view vol_name = utility::PathManip::Filename(JunctionPath());
    if( vol_name.empty() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    VFSStatFS stat;
    stat.volume_name = vol_name;
    bool writable = false;
    {
        const std::shared_lock lock(I->m_IndexLock);
        stat.total_bytes = I->m_ArchivedFilesTotalSize;
        writable = IsEditingEnabled() && I->m_FormatInfo.editable;
    }
    stat.free_bytes = 0;
    stat.avail_bytes = 0;
    if( writable && Parent() ) {
        const std::string_view parent_dir = utility::PathManip::Parent(JunctionPath());
        if( const auto pstat = Parent()->StatFS(parent_dir.empty() ? "/" : parent_dir, _cancel_checker) ) {
            stat.free_bytes = pstat->free_bytes;
            stat.avail_bytes = pstat->avail_bytes;
        }
    }
    return stat;
}

bool ArchiveHost::ShouldProduceThumbnails() const
{
    return true;
}

std::unique_ptr<arc::State> ArchiveHost::ClosestState(uint32_t _requested_item)
{
    if( _requested_item == 0 )
        return nullptr;

    const std::lock_guard<std::mutex> lock(I->m_StatesLock);

    uint32_t best_delta = std::numeric_limits<uint32_t>::max();
    auto best = I->m_States.end();
    for( auto i = I->m_States.begin(), e = I->m_States.end(); i != e; ++i )
        if( (*i)->UID() < _requested_item || ((*i)->UID() == _requested_item && !(*i)->Consumed()) ) {
            const uint32_t delta = _requested_item - (*i)->UID();
            if( delta < best_delta ) {
                best_delta = delta;
                best = i;
                if( delta <= 1 ) // the closest one is found, no need to search further
                    break;
            }
        }

    if( best != I->m_States.end() ) {
        auto state = std::move(*best);
        I->m_States.erase(best);
        return state;
    }

    return nullptr;
}

void ArchiveHost::CommitState(std::unique_ptr<arc::State> _state)
{
    if( !_state )
        return;

    const uint64_t current_gen = I->m_ArchiveGeneration.load(std::memory_order_acquire);
    if( _state->Generation() != current_gen )
        return;

    // will throw away archives positioned at last item - they are useless
    if( _state->UID() < I->m_LastItemUID.load(std::memory_order_acquire) ) {
        const std::lock_guard<std::mutex> lock(I->m_StatesLock);
        if( _state->Generation() != I->m_ArchiveGeneration.load(std::memory_order_acquire) )
            return;
        I->m_States.emplace_back(std::move(_state));

        constexpr size_t kMaxCachedStates = 8;
        if( I->m_States.size() > kMaxCachedStates )
            I->m_States.erase(I->m_States.begin()); // evict oldest cached state
    }
}

namespace {

// Read-only view over an already-opened random-access VFSFile (using thread-safe ReadAt/pread)
// with its own independent cursor. Keeps archive extraction working even if the backing archive
// file was renamed on disk after the ArchiveHost opened it.
class SharedRandomReadFile final : public VFSFile
{
public:
    explicit SharedRandomReadFile(VFSFilePtr _backing)
        : VFSFile(_backing->Path(), _backing->Host()), m_Backing(std::move(_backing))
    {
    }

    bool IsOpened() const override { return m_Backing && m_Backing->IsOpened(); }
    ReadParadigm GetReadParadigm() const override { return ReadParadigm::Random; }
    std::expected<uint64_t, Error> Size() const override { return m_Backing->Size(); }
    std::expected<uint64_t, Error> Pos() const override { return static_cast<uint64_t>(m_Pos); }
    bool Eof() const override
    {
        const auto sz = m_Backing->Size();
        return !sz || static_cast<uint64_t>(m_Pos) >= *sz;
    }
    std::expected<size_t, Error> Read(void *_buf, const size_t _size) override
    {
        const auto r = m_Backing->ReadAt(m_Pos, _buf, _size);
        if( r )
            m_Pos += static_cast<off_t>(*r);
        return r;
    }
    std::expected<size_t, Error> ReadAt(const off_t _pos, void *_buf, const size_t _size) override
    {
        return m_Backing->ReadAt(_pos, _buf, _size);
    }
    std::expected<uint64_t, Error> Seek(const off_t _off, const int _basis) override
    {
        off_t target = 0;
        if( _basis == Seek_Set ) {
            target = _off;
        }
        else if( _basis == Seek_Cur ) {
            target = m_Pos + _off;
        }
        else if( _basis == Seek_End ) {
            const auto sz = m_Backing->Size();
            if( !sz )
                return std::unexpected(sz.error());
            target = static_cast<off_t>(*sz) + _off;
        }
        else {
            return std::unexpected(Error{Error::POSIX, EINVAL});
        }
        if( target < 0 )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        m_Pos = target;
        return static_cast<uint64_t>(m_Pos);
    }

private:
    VFSFilePtr m_Backing;
    off_t m_Pos = 0;
};

} // namespace

std::expected<std::unique_ptr<arc::State>, Error>
ArchiveHost::ArchiveStateForItem(const char *_filename, const VFSCancelChecker &_cancel_checker)
{
    const uint32_t requested_item = ItemUID(_filename);
    if( requested_item == 0 )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    return ArchiveStateForUID(requested_item, _cancel_checker);
}

std::expected<std::unique_ptr<arc::State>, Error>
ArchiveHost::ArchiveStateForUID(const uint32_t _requested_item, const VFSCancelChecker &_cancel_checker)
{
    if( _requested_item == 0 )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    auto state = ClosestState(_requested_item);

    if( !state ) {
        VFSFilePtr ar_file;
        uint64_t archive_gen = 0;
        {
            const std::shared_lock lock(I->m_IndexLock);
            ar_file = I->m_ArFile;
            archive_gen = I->m_ArchiveGeneration.load(std::memory_order_acquire);
        }
        if( !ar_file )
            return std::unexpected(Error{Error::POSIX, EIO});

        VFSFilePtr file;

        // bad-bad design decision, need to refactor this later
        if( const auto wrapping = std::dynamic_pointer_cast<VFSSeqToRandomROWrapperFile>(ar_file) )
            file = wrapping->Share();
        else
            file = ar_file->Clone();

        if( !file )
            return std::unexpected(Error{Error::POSIX, ENOTSUP});

        if( !file->IsOpened() ) {
            if( const std::expected<void, Error> rc = file->Open(VFSFlags::OF_Read); !rc ) {
                if( ar_file->IsOpened() && ar_file->GetReadParadigm() == VFSFile::ReadParadigm::Random ) {
                    file = std::make_shared<SharedRandomReadFile>(ar_file);
                }
                else {
                    return std::unexpected(rc.error());
                }
            }
        }

        auto new_state = std::make_unique<arc::State>(file, SpawnLibarchive());
        new_state->SetGeneration(archive_gen);

        const int res = new_state->Open();
        if( res < 0 ) {
            return std::unexpected(Error{Error::POSIX, new_state->Errno()});
        }
        state = std::move(new_state);
    }
    else if( state->UID() == _requested_item && !state->Consumed() ) {
        assert(state->Entry());
        return std::move(state);
    }

    bool found = false;
    // TODO: need special case for directories

    // consider case-insensitive comparison later
    struct archive_entry *entry;
    uint32_t entry_uid = state->UID();
    while( archive_read_next_header(state->Archive(), &entry) == ARCHIVE_OK ) {
        if( (entry_uid & 63u) == 0 && _cancel_checker && _cancel_checker() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        entry_uid++;
        if( entry_uid == _requested_item ) {
            found = true;
            break;
        }
    }

    if( !found )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    state->SetEntry(entry, _requested_item);
    return std::move(state);
}

std::expected<ArchiveHost::OpenReadTarget, Error> ArchiveHost::OpenItemForReading(const std::string_view _path,
                                                                                  const unsigned long _open_flags)
{
    uint32_t target_uid = 0;
    {
        const std::shared_lock lock(I->m_IndexLock);

        if( I->m_Overlay ) {
            auto norm = arc::NormalizeArchivePath(_path);
            if( !norm )
                return std::unexpected(Error{Error::POSIX, ENOENT});
            auto resolved = ResolveOverlaySymlinks(*I->m_Overlay, *norm, _open_flags);
            if( !resolved )
                return std::unexpected(Error{Error::POSIX, ENOENT});
            if( *resolved == "/" )
                return std::unexpected(Error{Error::POSIX, EISDIR});

            const auto *entry = I->m_Overlay->Find(*resolved);
            if( !entry )
                return std::unexpected(Error{Error::POSIX, ENOENT});
            if( S_ISDIR(entry->st.st_mode) && !(_open_flags & VFSFlags::OF_Directory) )
                return std::unexpected(Error{Error::POSIX, EISDIR});

            if( entry->source == arc::StagedEntry::Source::StagedFile ) {
                return OpenReadTarget{
                    StagedReadResult{.temp_path = entry->temp_path, .size = static_cast<uint64_t>(entry->st.st_size)}};
            }
            if( entry->source != arc::StagedEntry::Source::Original || entry->orig_aruid == 0 ||
                entry->orig_aruid == arc::SyntheticArUID ) {
                return std::unexpected(Error{Error::POSIX, EISDIR});
            }
            target_uid = entry->orig_aruid;
        }
        else {
            StackAllocator alloc;
            std::pmr::string file_path(&alloc);
            if( const std::expected<void, Error> rc = ResolvePathIfNeededUnlocked(_path, file_path, _open_flags); !rc )
                return std::unexpected(rc.error());

            const auto *entry = FindEntryUnlocked(file_path);
            if( !entry )
                return std::unexpected(Error{Error::POSIX, ENOENT});
            if( S_ISDIR(entry->st.st_mode) && !(_open_flags & VFSFlags::OF_Directory) )
                return std::unexpected(Error{Error::POSIX, EISDIR});

            target_uid = entry->aruid;
        }

        // O(1) direct random/concurrent read fast paths for unencrypted STORE/DEFLATE/ZSTD ZIP entries
        // and uncompressed TAR entries when backed by a random-access file.
        if( target_uid != 0 && I->m_ArFile && I->m_ArFile->IsOpened() &&
            I->m_ArFile->GetReadParadigm() == VFSFile::ReadParadigm::Random ) {
            if( const auto zit = I->m_ZipFastEntries.find(target_uid); zit != I->m_ZipFastEntries.end() ) {
                const auto &ze = zit->second;
                return OpenReadTarget{DirectZipReadResult{
                    .backing_file = I->m_ArFile,
                    .local_header_offset = ze.local_header_offset,
                    .cd_offset = ze.cd_offset,
                    .comp_size = ze.comp_size,
                    .uncomp_size = ze.uncomp_size,
                    .crc32 = ze.crc32,
                    .method = ze.method,
                    .gp_flags = ze.gp_flags,
                }};
            }
            if( const auto tit = I->m_TarFastEntries.find(target_uid); tit != I->m_TarFastEntries.end() ) {
                const auto &te = tit->second;
                return OpenReadTarget{DirectTarReadResult{
                    .backing_file = I->m_ArFile,
                    .data_offset = te.data_offset,
                    .size = te.size,
                }};
            }
        }
    }

    auto state_exp = ArchiveStateForUID(target_uid);
    if( !state_exp )
        return std::unexpected(state_exp.error());
    return OpenReadTarget{std::move(*state_exp)};
}

struct ::archive *ArchiveHost::SpawnLibarchive()
{
    archive *arc = archive_read_new();
    const auto require = [](int rc) {
        if( rc != 0 )
            abort();
    };
    require(archive_read_support_filter_bzip2(arc));
    require(archive_read_support_filter_compress(arc));
    require(archive_read_support_filter_gzip(arc));
    require(archive_read_support_filter_lzip(arc));
    require(archive_read_support_filter_lzma(arc));
    require(archive_read_support_filter_xz(arc));
    require(archive_read_support_filter_uu(arc));
    require(archive_read_support_filter_rpm(arc));
    require(archive_read_support_filter_lzop(arc));
    require(archive_read_support_filter_lz4(arc));
    require(archive_read_support_filter_zstd(arc));

    require(archive_read_support_format_ar(arc));
    require(archive_read_support_format_cpio(arc));
    require(archive_read_support_format_lha(arc));
    require(archive_read_support_format_mtree(arc));
    require(archive_read_support_format_tar(arc));
    require(archive_read_support_format_xar(arc));
    require(archive_read_support_format_7zip(arc));
    require(archive_read_support_format_cab(arc));
    require(archive_read_support_format_iso9660(arc));
    require(archive_read_support_format_warc(arc));
    require(archive_read_support_format_zip(arc));
    require(archive_read_support_format_rar(arc));
    require(archive_read_support_format_rar5(arc));

    if( Config().password )
        archive_read_add_passphrase(arc, Config().password->c_str());
    return arc;
}

void ArchiveHost::ResolveSymlink(uint32_t _uid)
{
    if( !_uid || _uid >= I->m_EntryByUID.size() )
        return;

    const auto iter = I->m_Symlinks.find(_uid);
    if( iter == std::end(I->m_Symlinks) )
        return;

    const std::lock_guard<std::recursive_mutex> lock(I->m_SymlinksResolveLock);
    auto &symlink = iter->second;
    if( symlink.state != SymlinkState::Unresolved )
        return; // was resolved in race condition

    if( symlink.value == "." || symlink.value == "./" ) {
        symlink.state = SymlinkState::Loop; // special upfront treating for some weird cases
        return;
    }

    symlink.state = SymlinkState::CurrentlyResolving;
    auto make_invalid_state = at_scope_end([&] { symlink.state = SymlinkState::Invalid; });

    const std::filesystem::path &symlink_path = symlink.value;
    std::filesystem::path result_path;
    if( symlink_path.is_relative() ) {
        result_path = I->m_EntryByUID[_uid].first->full_path;

        for( const auto &i : symlink_path ) {
            if( i != "" && i != "." ) {
                if( i == ".." ) {
                    if( !result_path.has_filename() )
                        result_path = result_path.parent_path(); // "/meow/bark/" -> "/meow/bark"
                    result_path = result_path.parent_path();
                }
                else {
                    result_path /= i;
                }
            }

            const uint32_t curr_uid = ItemUIDUnlocked(result_path.c_str());
            if( curr_uid == _uid ) {
                make_invalid_state.disengage();
                symlink.state = SymlinkState::Loop;
                return;
            }
            if( curr_uid == 0 )
                return;

            if( const auto sym_it = I->m_Symlinks.find(curr_uid); sym_it != std::end(I->m_Symlinks) ) {
                // current entry is a symlink - needs an additional processing
                const auto &s = sym_it->second;

                if( s.state == SymlinkState::CurrentlyResolving ) {
                    make_invalid_state.disengage();
                    symlink.state = SymlinkState::Loop;
                    return;
                }

                if( s.state == SymlinkState::Unresolved )
                    ResolveSymlink(s.uid);

                if( s.state != SymlinkState::Resolved ) {
                    if( s.state == SymlinkState::Loop ) {
                        // the current part is a looping symlinks, mark the original symlink as a loop as well
                        make_invalid_state.disengage();
                        symlink.state = SymlinkState::Loop;
                    }
                    return; // current part points to nowhere
                }

                result_path = s.target_path;
            }
        }
    }
    else {
        result_path = symlink_path;
    }

    const uint32_t result_uid = ItemUIDUnlocked(result_path.c_str());
    if( result_uid == 0 )
        return;

    make_invalid_state.disengage();
    symlink.target_path = std::move(result_path);
    symlink.target_uid = result_uid;
    symlink.state = SymlinkState::Resolved;
}

const ArchiveHost::Symlink *ArchiveHost::ResolvedSymlink(uint32_t _uid)
{
    const std::shared_lock lock(I->m_IndexLock);
    return ResolvedSymlinkUnlocked(_uid);
}

const ArchiveHost::Symlink *ArchiveHost::ResolvedSymlinkUnlocked(uint32_t _uid)
{
    const auto iter = I->m_Symlinks.find(_uid);
    if( iter == std::end(I->m_Symlinks) )
        return nullptr;

    if( iter->second.state == SymlinkState::Unresolved )
        ResolveSymlink(_uid);

    return &iter->second;
}

std::expected<std::string, Error> ArchiveHost::ReadSymlink(std::string_view _symlink_path,
                                                           const VFSCancelChecker & /*_cancel_checker*/)
{
    const std::shared_lock lock(I->m_IndexLock);

    if( I->m_Overlay ) {
        auto norm = arc::NormalizeArchivePath(_symlink_path);
        if( !norm )
            return std::unexpected(Error{Error::POSIX, ENOENT});
        const auto *entry = I->m_Overlay->Find(*norm);
        if( !entry )
            return std::unexpected(Error{Error::POSIX, ENOENT});
        if( !S_ISLNK(entry->st.st_mode) )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        return entry->symlink_target;
    }

    auto entry = FindEntryUnlocked(_symlink_path);
    if( !entry )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    if( (entry->st.st_mode & S_IFMT) != S_IFLNK )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const auto symlink_it = I->m_Symlinks.find(entry->aruid);
    if( symlink_it == std::end(I->m_Symlinks) )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    const std::filesystem::path &val = symlink_it->second.value;
    return val.native();
}

uint32_t ArchiveHost::StatTotalFiles() const
{
    const std::shared_lock lock(I->m_IndexLock);
    return I->m_TotalFiles;
}

uint32_t ArchiveHost::StatTotalDirs() const
{
    const std::shared_lock lock(I->m_IndexLock);
    return I->m_TotalDirs;
}

uint32_t ArchiveHost::StatTotalRegs() const
{
    const std::shared_lock lock(I->m_IndexLock);
    return I->m_TotalRegs;
}

std::shared_ptr<const ArchiveHost> ArchiveHost::SharedPtr() const
{
    return std::static_pointer_cast<const ArchiveHost>(Host::SharedPtr());
}

std::shared_ptr<ArchiveHost> ArchiveHost::SharedPtr()
{
    return std::static_pointer_cast<ArchiveHost>(Host::SharedPtr());
}

void ArchiveHost::EnsureOverlayUnlocked()
{
    if( I->m_Overlay )
        return;

    auto overlay = std::make_unique<arc::ArchiveOverlay>();
    for( const auto &[dir_path, dir] : I->m_PathToDir ) {
        for( const auto &entry : dir.entries ) {
            std::string full_path = dir_path;
            full_path += entry.name;
            auto norm = arc::NormalizeArchivePath(full_path);
            if( !norm || *norm == "/" )
                continue;

            arc::StagedEntry se;
            se.source = arc::StagedEntry::Source::Original;
            se.orig_aruid = entry.aruid;
            se.st = entry.st;
            if( S_ISLNK(entry.st.st_mode) ) {
                if( const auto sym_it = I->m_Symlinks.find(entry.aruid); sym_it != I->m_Symlinks.end() )
                    se.symlink_target = sym_it->second.value.native();
            }
            overlay->entries.emplace(std::move(*norm), std::move(se));
        }
    }
    I->m_Overlay = std::move(overlay);
}

std::expected<ArchiveHost::WriteTarget, Error> ArchiveHost::PrepareWriteFile(const std::string_view _path,
                                                                             const unsigned long _open_flags)
{
    auto norm = arc::NormalizeArchivePath(_path);
    if( !norm || *norm == "/" )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::unique_lock commit_lock(I->m_CommitMutex);
    const std::unique_lock index_lock(I->m_IndexLock);

    if( !IsEditingEnabled() || !I->m_FormatInfo.editable )
        return std::unexpected(Error{Error::POSIX, ENOTSUP});

    const std::string_view parent = arc::ArchiveParentDir(*norm);
    bool parent_exists = false;
    bool parent_is_dir = false;
    bool entry_exists = false;
    bool entry_is_dir = false;
    uint16_t existing_mode = 0644;

    if( I->m_Overlay ) {
        parent_exists = I->m_Overlay->Exists(parent);
        parent_is_dir = I->m_Overlay->IsDir(parent);
        if( const auto *e = I->m_Overlay->Find(*norm) ) {
            entry_exists = true;
            entry_is_dir = S_ISDIR(e->st.st_mode);
            existing_mode = static_cast<uint16_t>(e->st.st_mode & 07777);
        }
    }
    else {
        if( parent == "/" ) {
            parent_exists = true;
            parent_is_dir = true;
        }
        else if( const auto *pe = FindEntryUnlocked(parent) ) {
            parent_exists = true;
            parent_is_dir = S_ISDIR(pe->st.st_mode);
        }
        if( const auto *e = FindEntryUnlocked(*norm) ) {
            entry_exists = true;
            entry_is_dir = S_ISDIR(e->st.st_mode);
            existing_mode = static_cast<uint16_t>(e->st.st_mode & 07777);
        }
    }

    if( !parent_is_dir )
        return std::unexpected(Error{Error::POSIX, parent_exists ? ENOTDIR : ENOENT});

    if( entry_exists ) {
        if( entry_is_dir )
            return std::unexpected(Error{Error::POSIX, EISDIR});
        if( (_open_flags & VFSFlags::OF_NoExist) != 0 )
            return std::unexpected(Error{Error::POSIX, EEXIST});
    }
    else if( (_open_flags & VFSFlags::OF_Create) == 0 ) {
        return std::unexpected(Error{Error::POSIX, ENOENT});
    }

    std::expected<std::string, Error> staging_exp;
    if( I->m_Overlay )
        staging_exp = I->m_Overlay->AllocateStagingFilePath();
    else
        staging_exp = CreateStandaloneTempFilePath();

    if( !staging_exp )
        return std::unexpected(staging_exp.error());

    WriteTarget target;
    target.staging_path = std::move(*staging_exp);
    const uint16_t requested_mode = static_cast<uint16_t>(_open_flags & 0777);
    if( requested_mode != 0 )
        target.mode = requested_mode;
    else if( entry_exists && existing_mode != 0 )
        target.mode = existing_mode;
    else
        target.mode = 0644;
    target.allow_overwrite = (_open_flags & VFSFlags::OF_NoExist) == 0;
    target.copy_existing_for_append =
        entry_exists && ((_open_flags & VFSFlags::OF_Append) != 0) && ((_open_flags & VFSFlags::OF_Truncate) == 0);
    return target;
}

std::expected<void, Error> ArchiveHost::CommitStagedFile(const std::string_view _path,
                                                         std::string _staging_path,
                                                         const uint64_t _size,
                                                         const uint16_t _mode,
                                                         const bool _overwrite,
                                                         const VFSCancelChecker &_cancel_checker)
{
    auto norm = arc::NormalizeArchivePath(_path);
    if( !norm || *norm == "/" )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::unique_lock commit_lock(I->m_CommitMutex);
    bool need_commit = false;
    {
        const std::unique_lock index_lock(I->m_IndexLock);
        if( !IsEditingEnabled() || !I->m_FormatInfo.editable )
            return std::unexpected(Error{Error::POSIX, ENOTSUP});
        EnsureOverlayUnlocked();
        if( const auto rc = I->m_Overlay->PutStagedFile(*norm, std::move(_staging_path), _size, _mode, _overwrite);
            !rc ) {
            if( I->m_BatchDepth == 0 && !I->m_Overlay->dirty )
                I->m_Overlay.reset();
            return rc;
        }
        need_commit = (I->m_BatchDepth == 0);
    }

    if( need_commit ) {
        const auto rc = CommitOverlayLocked(_cancel_checker);
        if( !rc ) {
            const std::unique_lock index_lock(I->m_IndexLock);
            I->m_Overlay.reset();
        }
        return rc;
    }
    return {};
}

std::expected<void, Error>
ArchiveHost::CreateDirectory(const std::string_view _path, const int _mode, const VFSCancelChecker &_cancel_checker)
{
    auto norm = arc::NormalizeArchivePath(_path);
    if( !norm )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::unique_lock commit_lock(I->m_CommitMutex);
    bool need_commit = false;
    {
        const std::unique_lock index_lock(I->m_IndexLock);
        if( !IsEditingEnabled() || !I->m_FormatInfo.editable )
            return std::unexpected(Error{Error::POSIX, ENOTSUP});
        EnsureOverlayUnlocked();
        if( const auto rc = I->m_Overlay->CreateDirectory(*norm, _mode); !rc ) {
            if( I->m_BatchDepth == 0 && !I->m_Overlay->dirty )
                I->m_Overlay.reset();
            return rc;
        }
        need_commit = (I->m_BatchDepth == 0);
    }

    if( need_commit ) {
        const auto rc = CommitOverlayLocked(_cancel_checker);
        if( !rc ) {
            const std::unique_lock index_lock(I->m_IndexLock);
            I->m_Overlay.reset();
        }
        return rc;
    }
    return {};
}

std::expected<void, Error> ArchiveHost::CreateSymlink(const std::string_view _symlink_path,
                                                      const std::string_view _symlink_value,
                                                      const VFSCancelChecker &_cancel_checker)
{
    auto norm = arc::NormalizeArchivePath(_symlink_path);
    if( !norm )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::unique_lock commit_lock(I->m_CommitMutex);
    bool need_commit = false;
    {
        const std::unique_lock index_lock(I->m_IndexLock);
        if( !IsEditingEnabled() || !I->m_FormatInfo.editable )
            return std::unexpected(Error{Error::POSIX, ENOTSUP});
        EnsureOverlayUnlocked();
        if( const auto rc = I->m_Overlay->CreateSymlink(*norm, _symlink_value); !rc ) {
            if( I->m_BatchDepth == 0 && !I->m_Overlay->dirty )
                I->m_Overlay.reset();
            return rc;
        }
        need_commit = (I->m_BatchDepth == 0);
    }

    if( need_commit ) {
        const auto rc = CommitOverlayLocked(_cancel_checker);
        if( !rc ) {
            const std::unique_lock index_lock(I->m_IndexLock);
            I->m_Overlay.reset();
        }
        return rc;
    }
    return {};
}

std::expected<void, Error> ArchiveHost::Unlink(const std::string_view _path, const VFSCancelChecker &_cancel_checker)
{
    auto norm = arc::NormalizeArchivePath(_path);
    if( !norm )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::unique_lock commit_lock(I->m_CommitMutex);
    bool need_commit = false;
    {
        const std::unique_lock index_lock(I->m_IndexLock);
        if( !IsEditingEnabled() || !I->m_FormatInfo.editable )
            return std::unexpected(Error{Error::POSIX, ENOTSUP});
        EnsureOverlayUnlocked();
        if( const auto rc = I->m_Overlay->Unlink(*norm); !rc ) {
            if( I->m_BatchDepth == 0 && !I->m_Overlay->dirty )
                I->m_Overlay.reset();
            return rc;
        }
        need_commit = (I->m_BatchDepth == 0);
    }

    if( need_commit ) {
        const auto rc = CommitOverlayLocked(_cancel_checker);
        if( !rc ) {
            const std::unique_lock index_lock(I->m_IndexLock);
            I->m_Overlay.reset();
        }
        return rc;
    }
    return {};
}

std::expected<void, Error> ArchiveHost::RemoveDirectory(const std::string_view _path,
                                                        const VFSCancelChecker &_cancel_checker)
{
    auto norm = arc::NormalizeArchivePath(_path);
    if( !norm )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::unique_lock commit_lock(I->m_CommitMutex);
    bool need_commit = false;
    {
        const std::unique_lock index_lock(I->m_IndexLock);
        if( !IsEditingEnabled() || !I->m_FormatInfo.editable )
            return std::unexpected(Error{Error::POSIX, ENOTSUP});
        EnsureOverlayUnlocked();
        if( const auto rc = I->m_Overlay->RemoveDirectory(*norm); !rc ) {
            if( I->m_BatchDepth == 0 && !I->m_Overlay->dirty )
                I->m_Overlay.reset();
            return rc;
        }
        need_commit = (I->m_BatchDepth == 0);
    }

    if( need_commit ) {
        const auto rc = CommitOverlayLocked(_cancel_checker);
        if( !rc ) {
            const std::unique_lock index_lock(I->m_IndexLock);
            I->m_Overlay.reset();
        }
        return rc;
    }
    return {};
}

std::expected<void, Error> ArchiveHost::Rename(const std::string_view _old_path,
                                               const std::string_view _new_path,
                                               const VFSCancelChecker &_cancel_checker)
{
    auto old_norm = arc::NormalizeArchivePath(_old_path);
    auto new_norm = arc::NormalizeArchivePath(_new_path);
    if( !old_norm || !new_norm )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::unique_lock commit_lock(I->m_CommitMutex);
    bool need_commit = false;
    {
        const std::unique_lock index_lock(I->m_IndexLock);
        if( !IsEditingEnabled() || !I->m_FormatInfo.editable )
            return std::unexpected(Error{Error::POSIX, ENOTSUP});
        EnsureOverlayUnlocked();
        if( const auto rc = I->m_Overlay->Rename(*old_norm, *new_norm); !rc ) {
            if( I->m_BatchDepth == 0 && !I->m_Overlay->dirty )
                I->m_Overlay.reset();
            return rc;
        }
        need_commit = (I->m_BatchDepth == 0);
    }

    if( need_commit ) {
        const auto rc = CommitOverlayLocked(_cancel_checker);
        if( !rc ) {
            const std::unique_lock index_lock(I->m_IndexLock);
            I->m_Overlay.reset();
        }
        return rc;
    }
    return {};
}

std::expected<void, Error> ArchiveHost::SetTimes(const std::string_view _path,
                                                 const std::optional<time_t> _birth_time,
                                                 const std::optional<time_t> _mod_time,
                                                 const std::optional<time_t> _chg_time,
                                                 const std::optional<time_t> _acc_time,
                                                 const VFSCancelChecker &_cancel_checker)
{
    auto norm = arc::NormalizeArchivePath(_path);
    if( !norm )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::unique_lock commit_lock(I->m_CommitMutex);
    bool need_commit = false;
    {
        const std::unique_lock index_lock(I->m_IndexLock);
        if( !IsEditingEnabled() || !I->m_FormatInfo.editable )
            return std::unexpected(Error{Error::POSIX, ENOTSUP});
        EnsureOverlayUnlocked();
        if( const auto rc = I->m_Overlay->SetTimes(*norm, _birth_time, _mod_time, _chg_time, _acc_time); !rc ) {
            if( I->m_BatchDepth == 0 && !I->m_Overlay->dirty )
                I->m_Overlay.reset();
            return rc;
        }
        need_commit = (I->m_BatchDepth == 0);
    }

    if( need_commit ) {
        const auto rc = CommitOverlayLocked(_cancel_checker);
        if( !rc ) {
            const std::unique_lock index_lock(I->m_IndexLock);
            I->m_Overlay.reset();
        }
        return rc;
    }
    return {};
}

std::expected<void, Error>
ArchiveHost::SetPermissions(const std::string_view _path, const uint16_t _mode, const VFSCancelChecker &_cancel_checker)
{
    auto norm = arc::NormalizeArchivePath(_path);
    if( !norm )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::unique_lock commit_lock(I->m_CommitMutex);
    bool need_commit = false;
    {
        const std::unique_lock index_lock(I->m_IndexLock);
        if( !IsEditingEnabled() || !I->m_FormatInfo.editable )
            return std::unexpected(Error{Error::POSIX, ENOTSUP});
        EnsureOverlayUnlocked();
        if( const auto rc = I->m_Overlay->SetPermissions(*norm, _mode); !rc ) {
            if( I->m_BatchDepth == 0 && !I->m_Overlay->dirty )
                I->m_Overlay.reset();
            return rc;
        }
        need_commit = (I->m_BatchDepth == 0);
    }

    if( need_commit ) {
        const auto rc = CommitOverlayLocked(_cancel_checker);
        if( !rc ) {
            const std::unique_lock index_lock(I->m_IndexLock);
            I->m_Overlay.reset();
        }
        return rc;
    }
    return {};
}

std::expected<void, Error> ArchiveHost::BeginWriteBatch()
{
    const std::unique_lock commit_lock(I->m_CommitMutex);
    const std::unique_lock index_lock(I->m_IndexLock);
    if( !IsEditingEnabled() || !I->m_FormatInfo.editable )
        return std::unexpected(Error{Error::POSIX, ENOTSUP});
    ++I->m_BatchDepth;
    return {};
}

std::expected<void, Error> ArchiveHost::CommitWriteBatch(const VFSCancelChecker &_cancel_checker)
{
    const std::unique_lock commit_lock(I->m_CommitMutex);
    {
        const std::unique_lock index_lock(I->m_IndexLock);
        if( I->m_BatchDepth == 0 )
            return {};
        --I->m_BatchDepth;
        if( I->m_BatchDepth > 0 )
            return {};
        if( !I->m_Overlay || !I->m_Overlay->dirty ) {
            I->m_Overlay.reset();
            return {};
        }
    }

    const auto rc = CommitOverlayLocked(_cancel_checker);
    if( !rc ) {
        const std::unique_lock index_lock(I->m_IndexLock);
        I->m_Overlay.reset();
    }
    return rc;
}

void ArchiveHost::AbortWriteBatch()
{
    const std::unique_lock commit_lock(I->m_CommitMutex);
    const std::unique_lock index_lock(I->m_IndexLock);
    if( I->m_BatchDepth > 0 )
        --I->m_BatchDepth;
    if( I->m_BatchDepth == 0 )
        I->m_Overlay.reset();
}

std::expected<void, Error> ArchiveHost::CommitOverlayLocked(const VFSCancelChecker &_cancel_checker)
{
    arc::ArchiveFormatInfo format_info;
    struct stat expected_stat{};
    VFSFilePtr ar_file;
    uint64_t staged_bytes = 0;
    uint32_t total_archive_headers = 0;

    {
        const std::shared_lock index_lock(I->m_IndexLock);
        if( !I->m_Overlay || !I->m_Overlay->dirty ) {
            return {};
        }
        format_info = I->m_FormatInfo;
        expected_stat = I->m_SrcFileStat;
        ar_file = I->m_ArFile;
        total_archive_headers = I->m_TotalArchiveHeaders;
        for( const auto &[_, entry] : I->m_Overlay->entries ) {
            if( entry.source == arc::StagedEntry::Source::StagedFile && entry.st.st_size > 0 )
                staged_bytes += static_cast<uint64_t>(entry.st.st_size);
        }
    }

    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});

    const bool is_native_parent = Parent()->IsNativeFS();
    const std::string junction(JunctionPath());
    const std::string_view parent_dir_sv = utility::PathManip::Parent(junction);
    const std::string parent_dir = parent_dir_sv.empty() ? "/" : std::string(parent_dir_sv);
    const std::string_view base_name = utility::PathManip::Filename(junction);

    // Optimistic concurrency check before doing rewrite work.
    {
        const auto cur_stat = Parent()->Stat(junction, VFSFlags::F_NoFollow, _cancel_checker);
        if( !cur_stat )
            return std::unexpected(cur_stat.error());
        if( !SourceStatMatches(expected_stat, *cur_stat, is_native_parent) )
            return std::unexpected(Error{Error::POSIX, ESTALE});
    }

    // Coarse free-space pre-check to fail fast on an obviously full volume.
    if( const auto fs_stat = Parent()->StatFS(parent_dir, _cancel_checker); fs_stat && fs_stat->avail_bytes > 0 ) {
        const uint64_t min_needed = staged_bytes + 65536;
        if( fs_stat->avail_bytes < min_needed )
            return std::unexpected(Error{Error::POSIX, ENOSPC});
    }

    // Helper that rewrites the archive into _out_file: tries the zero-recompression ZIP fast path
    // first for unencrypted ZIPs on a random-access backing file, falling back seamlessly to
    // libarchive for encrypted ZIPs, non-ZIP formats, or unusual ZIP layouts.
    const auto write_new_archive = [&](VFSFile &_out_file) -> std::expected<void, Error> {
        const bool can_try_zip_fast = (format_info.format_code & ARCHIVE_FORMAT_BASE_MASK) == ARCHIVE_FORMAT_ZIP &&
                                      format_info.filter_code == ARCHIVE_FILTER_NONE && !format_info.has_encrypted &&
                                      ar_file && ar_file->IsOpened() &&
                                      ar_file->GetReadParadigm() == VFSFile::ReadParadigm::Random;

        if( can_try_zip_fast ) {
            if( auto fast_rc = arc::TryRewriteZipFast(
                    *ar_file, total_archive_headers, *I->m_Overlay, _out_file, _cancel_checker) ) {
                return *fast_rc;
            }
        }

        // Open a dedicated libarchive reader over the already-opened original archive inode/buffer.
        std::unique_ptr<arc::State> src_state;
        if( ar_file && ar_file->IsOpened() ) {
            VFSFilePtr reader_file;
            if( ar_file->GetReadParadigm() == VFSFile::ReadParadigm::Random )
                reader_file = std::make_shared<SharedRandomReadFile>(ar_file);
            else if( const auto wrapping = std::dynamic_pointer_cast<VFSSeqToRandomROWrapperFile>(ar_file) )
                reader_file = wrapping->Share();
            else
                reader_file = ar_file->Clone();

            if( reader_file && !reader_file->IsOpened() ) {
                if( const auto rc = reader_file->Open(VFSFlags::OF_Read, _cancel_checker); !rc )
                    return std::unexpected(rc.error());
            }
            if( reader_file ) {
                src_state = std::make_unique<arc::State>(reader_file, SpawnLibarchive());
                if( src_state->Open() < 0 ) {
                    const int err = src_state->Errno();
                    return std::unexpected(Error{Error::POSIX, err != 0 ? err : EIO});
                }
            }
        }

        return arc::RewriteArchiveWithLibarchive(src_state ? src_state->Archive() : nullptr,
                                                 format_info,
                                                 Config().password,
                                                 *I->m_Overlay,
                                                 _out_file,
                                                 _cancel_checker);
    };

    // Wrap parent writes in a WriteBatchGuard so nested editable archives (e.g. outer.zip/inner.zip)
    // coalesce temp-file creation, chmod, and atomic rename into a single parent archive rebuild.
    VFSHost::WriteBatchGuard parent_batch(Parent());

    // Allocate a sibling temporary archive file on the parent host.
    std::string tmp_path;
    VFSFilePtr tmp_file;
    const auto open_flags =
        VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_NoExist | VFSFlags::OF_IRUsr | VFSFlags::OF_IWUsr;
    for( int attempt = 0; attempt < 64; ++attempt ) {
        const uint64_t seq = ++g_TempArchiveCounter;
        tmp_path = fmt::format(
            "{}.{}.nc-tmp-{}-{}", EnsureTrailingSlash(parent_dir), base_name, static_cast<long>(getpid()), seq);
        auto exp_file = Parent()->CreateFile(tmp_path, _cancel_checker);
        if( !exp_file )
            return std::unexpected(exp_file.error());
        if( (*exp_file)->GetWriteParadigm() == VFSFile::WriteParadigm::Upload ) {
            // Upload-paradigm remote hosts (FTP/WebDAV) require SetUploadSize() before writing;
            // keep tmp_file unopened here and upload after staging locally.
            tmp_file = std::move(*exp_file);
            break;
        }
        if( const auto rc = (*exp_file)->Open(open_flags, _cancel_checker); rc ) {
            tmp_file = std::move(*exp_file);
            break;
        }
        else if( rc.error() != Error{Error::POSIX, EEXIST} ) {
            return std::unexpected(rc.error());
        }
    }
    if( !tmp_file )
        return std::unexpected(Error{Error::POSIX, EEXIST});

    bool swapped = false;
    bool remote_tmp_created = tmp_file->IsOpened();
    auto cleanup_tmp = at_scope_end([&] {
        if( tmp_file && tmp_file->IsOpened() )
            std::ignore = tmp_file->Close();
        if( !swapped && remote_tmp_created && !tmp_path.empty() )
            std::ignore = Parent()->Unlink(tmp_path);
    });

    if( tmp_file->GetWriteParadigm() == VFSFile::WriteParadigm::Upload ) {
        // Stage to a local temp file first so we know the exact byte size for SetUploadSize().
        auto local_path_exp = CreateStandaloneTempFilePath();
        if( !local_path_exp )
            return std::unexpected(local_path_exp.error());
        const std::string local_path = std::move(*local_path_exp);
        auto cleanup_local = at_scope_end([&] {
            std::error_code ec;
            std::filesystem::remove(local_path, ec);
        });

        const int lfd = ::open(local_path.c_str(), O_WRONLY | O_TRUNC | O_CLOEXEC, 0600);
        if( lfd < 0 )
            return std::unexpected(Error{Error::POSIX, errno});
        LocalStagingOutFile local_out(local_path, lfd);

        if( const auto rc = write_new_archive(local_out); !rc )
            return rc;
        if( const auto rc = local_out.Close(); !rc )
            return rc;

        const uint64_t upload_size = local_out.Size().value_or(0);
        if( const auto rc = tmp_file->Open(open_flags, _cancel_checker); !rc )
            return rc;
        remote_tmp_created = true;
        if( const auto rc = tmp_file->SetUploadSize(upload_size); !rc )
            return rc;

        const int rfd = ::open(local_path.c_str(), O_RDONLY | O_CLOEXEC);
        if( rfd < 0 )
            return std::unexpected(Error{Error::POSIX, errno});
        auto close_rfd = at_scope_end([&] { ::close(rfd); });

        std::vector<char> buf(65536);
        while( true ) {
            if( _cancel_checker && _cancel_checker() )
                return std::unexpected(Error{Error::POSIX, ECANCELED});
            const ssize_t r = ::read(rfd, buf.data(), buf.size());
            if( r < 0 ) {
                if( errno == EINTR )
                    continue;
                return std::unexpected(Error{Error::POSIX, errno});
            }
            if( r == 0 )
                break;
            size_t off = 0;
            while( off < static_cast<size_t>(r) ) {
                const auto w = tmp_file->Write(buf.data() + off, static_cast<size_t>(r) - off);
                if( !w )
                    return std::unexpected(w.error());
                if( *w == 0 )
                    return std::unexpected(Error{Error::POSIX, EIO});
                off += *w;
            }
        }
        if( const auto rc = tmp_file->Close(); !rc )
            return rc;
        tmp_file.reset();
    }
    else {
        if( const auto rc = write_new_archive(*tmp_file); !rc )
            return rc;
        if( const auto rc = tmp_file->Close(); !rc )
            return rc;
        tmp_file.reset();
    }

    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});

    // Flush the new archive to stable storage before it replaces the original, so that a crash or a
    // power loss right after the rename can't leave a truncated archive in its place. F_FULLFSYNC is
    // not supported by every filesystem (e.g. some network volumes); fsync() is the fallback there.
    if( is_native_parent ) {
        auto &io = routedio::RoutedIO::Default;
        const int sync_fd = io.open(tmp_path.c_str(), O_RDONLY | O_CLOEXEC);
        if( sync_fd < 0 )
            return std::unexpected(Error{Error::POSIX, errno});
        const int sync_rc = ::fcntl(sync_fd, F_FULLFSYNC) == 0 ? 0 : ::fsync(sync_fd);
        const int sync_errno = errno;
        io.close(sync_fd);
        if( sync_rc != 0 )
            return std::unexpected(Error{Error::POSIX, sync_errno});
    }

    // Preserve original archive file permissions before swapping into place.
    std::ignore = Parent()->SetPermissions(tmp_path, static_cast<uint16_t>(expected_stat.st_mode & 07777));

    // Final optimistic concurrency check immediately prior to atomic rename.
    {
        const auto cur_stat = Parent()->Stat(junction, VFSFlags::F_NoFollow, _cancel_checker);
        if( !cur_stat )
            return std::unexpected(cur_stat.error());
        if( !SourceStatMatches(expected_stat, *cur_stat, is_native_parent) )
            return std::unexpected(Error{Error::POSIX, ESTALE});
    }

    // Replace original archive; if a non-native remote server rejects overwrite-on-rename
    // (e.g. SFTP v3), fall back to a rollback-safe 3-step swap via a backup name.
    if( const auto rc = Parent()->Rename(tmp_path, junction, _cancel_checker); !rc ) {
        if( is_native_parent )
            return rc;
        const std::string backup_path = fmt::format("{}.{}.nc-bak-{}-{}",
                                                    EnsureTrailingSlash(parent_dir),
                                                    base_name,
                                                    static_cast<long>(getpid()),
                                                    ++g_TempArchiveCounter);
        if( const auto bak_rc = Parent()->Rename(junction, backup_path, _cancel_checker); !bak_rc )
            return rc;
        if( const auto swap_rc = Parent()->Rename(tmp_path, junction, _cancel_checker); !swap_rc ) {
            std::ignore = Parent()->Rename(backup_path, junction);
            return swap_rc;
        }
        std::ignore = Parent()->Unlink(backup_path);
    }
    swapped = true;

    if( is_native_parent ) {
        auto &io = routedio::RoutedIO::Default;
        const int dir_fd = io.open(parent_dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if( dir_fd >= 0 ) {
            if( ::fcntl(dir_fd, F_FULLFSYNC) != 0 )
                std::ignore = ::fsync(dir_fd);
            io.close(dir_fd);
        }
    }

    if( const auto commit_parent_rc = parent_batch.Commit(_cancel_checker); !commit_parent_rc )
        return commit_parent_rc;

    // Disk rename has already committed the new archive; reload without cancellation so a late
    // cancel cannot leave the in-memory index pointing at the pre-commit archive.
    std::unique_ptr<ArchiveHost> staged_host;
    try {
        staged_host = std::make_unique<ArchiveHost>(Parent(), m_Configuration, VFSCancelChecker{});
    } catch( const ErrorException &ex ) {
        const std::unique_lock index_lock(I->m_IndexLock);
        {
            const std::lock_guard<std::mutex> states_lock(I->m_StatesLock);
            I->m_ArchiveGeneration.fetch_add(1, std::memory_order_acq_rel);
            I->m_States.clear();
        }
        I->m_Overlay.reset();
        I->m_SrcFileStat = {};
        I->m_Editable.store(false, std::memory_order_release);
        return std::unexpected(ex.error());
    }

    {
        const std::unique_lock index_lock(I->m_IndexLock);
        const arc::ArchiveFormatInfo prev_format = I->m_FormatInfo;
        {
            const std::lock_guard<std::mutex> states_lock(I->m_StatesLock);
            I->m_ArchiveGeneration.fetch_add(1, std::memory_order_acq_rel);
            I->m_States.clear();
        }
        I->m_Overlay.reset();
        std::swap(I->m_Arc, staged_host->I->m_Arc);
        std::swap(I->m_Mediator, staged_host->I->m_Mediator);
        std::swap(I->m_ArFile, staged_host->I->m_ArFile);
        std::swap(I->m_PathToDir, staged_host->I->m_PathToDir);
        std::swap(I->m_Symlinks, staged_host->I->m_Symlinks);
        std::swap(I->m_EntryByUID, staged_host->I->m_EntryByUID);
        std::swap(I->m_DetectedEncoding, staged_host->I->m_DetectedEncoding);
        std::swap(I->m_MacMetadataUIDs, staged_host->I->m_MacMetadataUIDs);
        std::swap(I->m_ZipFastEntries, staged_host->I->m_ZipFastEntries);
        std::swap(I->m_TarFastEntries, staged_host->I->m_TarFastEntries);
        I->m_TotalFiles = staged_host->I->m_TotalFiles;
        I->m_TotalDirs = staged_host->I->m_TotalDirs;
        I->m_TotalRegs = staged_host->I->m_TotalRegs;
        I->m_LastItemUID.store(staged_host->I->m_LastItemUID.load(std::memory_order_acquire),
                               std::memory_order_release);
        I->m_TotalArchiveHeaders = staged_host->I->m_TotalArchiveHeaders;
        I->m_ArchivedFilesTotalSize = staged_host->I->m_ArchivedFilesTotalSize;
        I->m_NeedsPathResolving = staged_host->I->m_NeedsPathResolving;
        I->m_SrcFileStat = staged_host->I->m_SrcFileStat;
        I->m_FormatInfo = staged_host->I->m_FormatInfo;
        if( I->m_FormatInfo.format_code == 0 || I->m_FormatInfo.format_code == ARCHIVE_FORMAT_EMPTY ) {
            I->m_FormatInfo = prev_format;
        }
        else if( prev_format.has_encrypted && I->m_FormatInfo.format_code == prev_format.format_code ) {
            I->m_FormatInfo.has_encrypted = true;
        }
        I->m_Editable.store(I->m_FormatInfo.editable, std::memory_order_release);
    }

    NotifyAllDirectoryObservers();
    return {};
}

bool ArchiveHost::IsDirectoryChangeObservationAvailable([[maybe_unused]] std::string_view _path)
{
    return IsWritable();
}

HostDirObservationTicket ArchiveHost::ObserveDirectoryChanges(std::string_view _path, std::function<void()> _handler)
{
    if( _path.empty() || _path[0] != '/' || !_handler )
        return {};

    const std::lock_guard<std::mutex> lock(I->m_ObserversLock);
    const unsigned long ticket = I->m_NextObserverTicket++;
    std::string dir_path(_path);
    if( dir_path.back() != '/' )
        dir_path.push_back('/');
    I->m_Observers.push_back(
        Impl::DirObserver{.ticket = ticket, .path = std::move(dir_path), .handler = std::move(_handler)});
    return {ticket, shared_from_this()};
}

void ArchiveHost::StopDirChangeObserving(unsigned long _ticket)
{
    const std::lock_guard<std::mutex> lock(I->m_ObserversLock);
    std::erase_if(I->m_Observers, [=](const Impl::DirObserver &_o) { return _o.ticket == _ticket; });
}

void ArchiveHost::NotifyAllDirectoryObservers()
{
    std::vector<std::function<void()>> handlers;
    {
        const std::lock_guard<std::mutex> lock(I->m_ObserversLock);
        handlers.reserve(I->m_Observers.size());
        for( const auto &o : I->m_Observers )
            handlers.push_back(o.handler);
    }
    for( const auto &h : handlers )
        h();
}

} // namespace nc::vfs
