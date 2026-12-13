// Copyright (C) 2022-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Host.h"
#include "../ArcLA/Host.h"
#include "../Log.h"
#include <Base/algo.h>
#include <RoutedIO/RoutedIO.h>
#include <Utility/ExtensionLowercaseComparison.h>
#include <Utility/PathManip.h>
#include <VFS/VFSListingInput.h>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <filesystem>
#include <fmt/format.h>
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>
#include <sys/dirent.h>
#include <unistd.h>
#include <vector>

namespace nc::vfs {

const char *const ArchiveRawHost::UniqueTag = "arc_libarchive_raw";

// An arbitrary picked value, invented out of a blue. Should presumably cover reasonable uses cases
// while giving a protection about potential traps, like accidentally expanding a 100GB .gz file.
static constexpr uint64_t g_ArcLARawMaxBytes = 64ULL * 1024ULL * 1024ULL;

// A filename to be used if we failed to deduce or extract it
static constexpr const char *g_ArcLARawLastResortFilename = "data";

// Lowercase FormC extensions supported by this VFS
static constexpr std::string g_ArcLARawExtensionsList[] = {"bz2", "gz", "lz", "lz4", "lzma", "lzo", "xz", "z", "zst"};

// O(1) unordered set of the extensions
static ankerl::unordered_dense::set<std::string, UnorderedStringHashEqual, UnorderedStringHashEqual>
MakeArcLARawExtensionsSet()
{
    ankerl::unordered_dense::set<std::string, UnorderedStringHashEqual, UnorderedStringHashEqual> extensions;
    extensions.reserve(std::size(g_ArcLARawExtensionsList));
    // NB! unordered_dense 5.x requires the range-inserted elements to be convertible to the value type,
    // while std::string_view -> std::string conversion is explicit.
    for( auto extension : g_ArcLARawExtensionsList )
        extensions.emplace(extension);
    return extensions;
}

[[clang::no_destroy]] static const auto g_ArcLARawExtensionsSet = MakeArcLARawExtensionsSet();

namespace {

std::atomic_uint64_t g_RawTempCounter{0};

bool IsWritableRawFilter(const int _filter_code) noexcept
{
    switch( _filter_code ) {
        case ARCHIVE_FILTER_GZIP:
        case ARCHIVE_FILTER_BZIP2:
        case ARCHIVE_FILTER_XZ:
        case ARCHIVE_FILTER_ZSTD:
        case ARCHIVE_FILTER_LZ4:
        case ARCHIVE_FILTER_LZMA:
            return true;
        default:
            return false;
    }
}

int AddRawWriteFilter(struct archive *_arc, const int _filter_code) noexcept
{
    switch( _filter_code ) {
        case ARCHIVE_FILTER_GZIP:
            return archive_write_add_filter_gzip(_arc);
        case ARCHIVE_FILTER_BZIP2:
            return archive_write_add_filter_bzip2(_arc);
        case ARCHIVE_FILTER_XZ:
            return archive_write_add_filter_xz(_arc);
        case ARCHIVE_FILTER_ZSTD:
            return archive_write_add_filter_zstd(_arc);
        case ARCHIVE_FILTER_LZ4:
            return archive_write_add_filter_lz4(_arc);
        case ARCHIVE_FILTER_LZMA:
            return archive_write_add_filter_lzma(_arc);
        default:
            return ARCHIVE_FATAL;
    }
}

bool RawSrcStatMatches(const VFSStat &_expected, const VFSStat &_current, const bool _is_native) noexcept
{
    if( _expected.size != _current.size || _expected.mtime.tv_sec != _current.mtime.tv_sec )
        return false;
    if( _is_native )
        return _expected.inode == _current.inode && _expected.mtime.tv_nsec == _current.mtime.tv_nsec;
    return true;
}

std::expected<std::vector<std::byte>, Error> CompressRawBuffer(const std::vector<std::byte> &_plain,
                                                               const int _filter_code,
                                                               const std::string &_filename,
                                                               const time_t _mtime)
{
    struct archive *arc = archive_write_new();
    if( arc == nullptr )
        return std::unexpected(Error{Error::POSIX, ENOMEM});
    auto free_arc = at_scope_end([&] { archive_write_free(arc); });

    if( archive_write_set_format_raw(arc) != ARCHIVE_OK )
        return std::unexpected(Error{Error::POSIX, EIO});
    if( AddRawWriteFilter(arc, _filter_code) != ARCHIVE_OK )
        return std::unexpected(Error{Error::POSIX, ENOTSUP});
    archive_write_set_bytes_in_last_block(arc, 1);

    std::vector<std::byte> compressed;
    const auto write_cb =
        [](struct archive * /*_a*/, void *_client, const void *_buf, const size_t _len) -> la_ssize_t {
        auto *out = static_cast<std::vector<std::byte> *>(_client);
        const auto *bytes = static_cast<const std::byte *>(_buf);
        out->insert(out->end(), bytes, bytes + _len);
        return static_cast<la_ssize_t>(_len);
    };

    if( archive_write_open(arc, &compressed, nullptr, write_cb, nullptr) != ARCHIVE_OK ) {
        const int err = archive_errno(arc);
        return std::unexpected(Error{Error::POSIX, err != 0 ? err : EIO});
    }

    struct archive_entry *entry = archive_entry_new();
    if( entry == nullptr )
        return std::unexpected(Error{Error::POSIX, ENOMEM});
    auto free_entry = at_scope_end([&] { archive_entry_free(entry); });

    archive_entry_set_pathname(entry, _filename.c_str());
    archive_entry_set_filetype(entry, AE_IFREG);
    archive_entry_set_perm(entry, 0644);
    archive_entry_set_size(entry, static_cast<la_int64_t>(_plain.size()));
    archive_entry_set_mtime(entry, _mtime, 0);

    if( archive_write_header(arc, entry) != ARCHIVE_OK ) {
        const int err = archive_errno(arc);
        return std::unexpected(Error{Error::POSIX, err != 0 ? err : EIO});
    }

    size_t offset = 0;
    while( offset < _plain.size() ) {
        const size_t chunk = std::min<size_t>(65536, _plain.size() - offset);
        const la_ssize_t written = archive_write_data(arc, _plain.data() + offset, chunk);
        if( written < 0 ) {
            const int err = archive_errno(arc);
            return std::unexpected(Error{Error::POSIX, err != 0 ? err : EIO});
        }
        if( written == 0 )
            return std::unexpected(Error{Error::POSIX, EIO});
        offset += static_cast<size_t>(written);
    }

    if( archive_write_close(arc) != ARCHIVE_OK ) {
        const int err = archive_errno(arc);
        return std::unexpected(Error{Error::POSIX, err != 0 ? err : EIO});
    }

    return compressed;
}

class ArchiveRawFile final : public VFSFile
{
public:
    ArchiveRawFile(std::string_view _path, std::shared_ptr<ArchiveRawHost> _host) : VFSFile(_path, std::move(_host)) {}

    ~ArchiveRawFile() override
    {
        // Unclosed writes are discarded cleanly without modifying the compressed backing file.
        if( m_Mode == Mode::Read )
            std::ignore = Close();
    }

    std::expected<void, Error> Open(const unsigned long _open_flags, const VFSCancelChecker &_cancel_checker) override
    {
        if( m_Mode != Mode::None )
            return std::unexpected(Error{Error::POSIX, EBUSY});
        if( _cancel_checker && _cancel_checker() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});

        const auto host = std::dynamic_pointer_cast<ArchiveRawHost>(Host());
        if( !host )
            return std::unexpected(Error{Error::POSIX, EINVAL});

        if( (_open_flags & VFSFlags::OF_Write) != 0 ) {
            if( !host->IsWritable() )
                return std::unexpected(Error{Error::POSIX, ENOTSUP});
            if( (_open_flags & VFSFlags::OF_NoExist) != 0 )
                return std::unexpected(Error{Error::POSIX, EEXIST});

            m_WriteBuf.clear();
            m_Pos = 0;
            if( (_open_flags & VFSFlags::OF_Append) != 0 && (_open_flags & VFSFlags::OF_Truncate) == 0 ) {
                const auto snap = host->SnapshotData();
                if( snap ) {
                    m_WriteBuf = *snap;
                    m_Pos = m_WriteBuf.size();
                }
            }
            m_Mode = Mode::Write;
            return {};
        }

        m_ReadSnap = host->SnapshotData();
        m_Pos = 0;
        m_Mode = Mode::Read;
        return {};
    }

    bool IsOpened() const override { return m_Mode != Mode::None; }

    std::expected<void, Error> Close() override
    {
        if( m_Mode == Mode::None )
            return {};
        if( m_Mode == Mode::Read ) {
            m_ReadSnap.reset();
            m_Pos = 0;
            m_Mode = Mode::None;
            return {};
        }

        auto payload = std::move(m_WriteBuf);
        m_WriteBuf.clear();
        m_Pos = 0;
        m_Mode = Mode::None;
        const auto host = std::dynamic_pointer_cast<ArchiveRawHost>(Host());
        return host->CommitNewData(std::move(payload));
    }

    ReadParadigm GetReadParadigm() const override { return ReadParadigm::Random; }

    WriteParadigm GetWriteParadigm() const override
    {
        return Host()->IsWritable() ? WriteParadigm::Seek : WriteParadigm::NoWrite;
    }

    std::expected<uint64_t, Error> Pos() const override
    {
        if( m_Mode == Mode::None )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        return static_cast<uint64_t>(m_Pos);
    }

    std::expected<uint64_t, Error> Size() const override
    {
        if( m_Mode == Mode::None )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        if( m_Mode == Mode::Write )
            return static_cast<uint64_t>(m_WriteBuf.size());
        return m_ReadSnap ? static_cast<uint64_t>(m_ReadSnap->size()) : 0ULL;
    }

    bool Eof() const override
    {
        if( m_Mode == Mode::None )
            return true;
        const size_t read_sz = m_ReadSnap ? m_ReadSnap->size() : 0;
        const size_t sz = (m_Mode == Mode::Write) ? m_WriteBuf.size() : read_sz;
        return m_Pos >= sz;
    }

    std::expected<size_t, Error> Read(void *_buf, const size_t _size) override
    {
        if( m_Mode != Mode::Read || !m_ReadSnap )
            return std::unexpected(Error{Error::POSIX, EBADF});
        if( m_Pos >= m_ReadSnap->size() || _size == 0 )
            return 0;
        const size_t to_read = std::min(_size, m_ReadSnap->size() - m_Pos);
        std::memcpy(_buf, m_ReadSnap->data() + m_Pos, to_read);
        m_Pos += to_read;
        return to_read;
    }

    std::expected<size_t, Error> ReadAt(const off_t _pos, void *_buf, const size_t _size) override
    {
        if( m_Mode != Mode::Read || !m_ReadSnap )
            return std::unexpected(Error{Error::POSIX, EBADF});
        if( _pos < 0 )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        const auto upos = static_cast<size_t>(_pos);
        if( upos >= m_ReadSnap->size() || _size == 0 )
            return 0;
        const size_t to_read = std::min(_size, m_ReadSnap->size() - upos);
        std::memcpy(_buf, m_ReadSnap->data() + upos, to_read);
        return to_read;
    }

    std::expected<size_t, Error> Write(const void *_buf, const size_t _size) override
    {
        if( m_Mode != Mode::Write )
            return std::unexpected(Error{Error::POSIX, EBADF});
        if( _size == 0 )
            return 0;
        if( m_Pos + _size > g_ArcLARawMaxBytes )
            return std::unexpected(Error{Error::POSIX, EFBIG});
        if( m_Pos + _size > m_WriteBuf.size() )
            m_WriteBuf.resize(m_Pos + _size);
        std::memcpy(m_WriteBuf.data() + m_Pos, _buf, _size);
        m_Pos += _size;
        return _size;
    }

    std::expected<uint64_t, Error> Seek(const off_t _off, const int _basis) override
    {
        if( m_Mode == Mode::None )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        const size_t read_sz = m_ReadSnap ? m_ReadSnap->size() : 0;
        const auto cur_size = static_cast<off_t>((m_Mode == Mode::Write) ? m_WriteBuf.size() : read_sz);
        off_t target = 0;
        if( _basis == Seek_Set )
            target = _off;
        else if( _basis == Seek_Cur )
            target = static_cast<off_t>(m_Pos) + _off;
        else if( _basis == Seek_End )
            target = cur_size + _off;
        else
            return std::unexpected(Error{Error::POSIX, EINVAL});
        if( target < 0 )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        m_Pos = static_cast<size_t>(target);
        return static_cast<uint64_t>(m_Pos);
    }

private:
    enum class Mode : uint8_t {
        None,
        Read,
        Write,
    };

    Mode m_Mode = Mode::None;
    std::shared_ptr<const std::vector<std::byte>> m_ReadSnap;
    std::vector<std::byte> m_WriteBuf;
    size_t m_Pos = 0;
};

} // namespace

struct ArchiveRawHost::Extracted {
    Extracted() = default;
    Extracted(const Error &_err) : bytes(std::unexpected(_err)) {};

    std::expected<std::vector<std::byte>, Error> bytes;
    std::string filename;
    time_t mtime = 0;
    int filter_code = ARCHIVE_FILTER_NONE;
    int filter_count = 0;
};

ArchiveRawHost::Extracted ArchiveRawHost::read_stream(const uint64_t _max_bytes,
                                                      const std::string &_path,
                                                      VFSHost &_parent,
                                                      const VFSCancelChecker &_cancel_checker)
{
    static constexpr size_t buf_sz = 256ULL * 1024ULL;
    struct State {
        VFSFilePtr source_file;
        std::unique_ptr<std::byte[]> inbuf;
        std::unique_ptr<std::byte[]> outbuf;
        VFSCancelChecker cancel_checker;
    } st;

    if( const std::expected<std::shared_ptr<VFSFile>, Error> exp = _parent.CreateFile(_path, _cancel_checker); exp )
        st.source_file = *exp;
    else
        return exp.error();

    if( const std::expected<void, Error> rc = st.source_file->Open(VFSFlags::OF_Read); !rc )
        return rc.error();
    if( st.source_file->Size().value_or(0) <= 0 )
        return Error{Error::POSIX, EFTYPE};
    if( st.source_file->GetReadParadigm() < VFSFile::ReadParadigm::Sequential )
        return Error{Error::POSIX, EINVAL};

    st.inbuf = std::make_unique<std::byte[]>(buf_sz);
    st.outbuf = std::make_unique<std::byte[]>(buf_sz);
    st.cancel_checker = _cancel_checker;

    const auto myread = [](struct archive *a, void *client_data, const void **buff) -> ssize_t {
        const State &st = *static_cast<State *>(client_data);
        if( st.cancel_checker && st.cancel_checker() ) {
            archive_set_error(a, ECANCELED, "user-canceled");
            return ARCHIVE_FATAL;
        }
        const std::expected<size_t, Error> result = st.source_file->Read(st.inbuf.get(), buf_sz);
        if( !result ) {
            archive_set_error(a, EIO, "I/O error");
            return ARCHIVE_FATAL; // handle somehow
        }
        *buff = static_cast<void *>(st.inbuf.get());
        return *result;
    };

    archive *arc = archive_read_new();
    const auto cleanup_arc = at_scope_end([arc] { archive_read_free(arc); });
    const auto require = [](int rc) {
        if( rc != 0 )
            abort();
    };
    require(archive_read_support_filter_bzip2(arc));
    require(archive_read_support_filter_gzip(arc));
    require(archive_read_support_filter_zstd(arc));
    require(archive_read_support_filter_lzma(arc));
    require(archive_read_support_filter_lzip(arc));
    require(archive_read_support_filter_lzop(arc));
    require(archive_read_support_filter_compress(arc));
    require(archive_read_support_filter_xz(arc));
    require(archive_read_support_filter_lz4(arc));
    archive_read_support_format_raw(arc);
    archive_read_set_callback_data(arc, &st);
    archive_read_set_read_callback(arc, myread);
    int arc_rc = archive_read_open1(arc);
    if( arc_rc != ARCHIVE_OK )
        return Error{Error::POSIX, archive_errno(arc)};

    const int filter_code = archive_filter_code(arc, 0);
    const int filter_count = archive_filter_count(arc);
    if( filter_code == ARCHIVE_FILTER_NONE ) {
        // libarchive always supports "none" compression filter as a fallback, but in this
        // configuration it doesn't make any sense, so reject such files.
        return Error{Error::POSIX, EFTYPE};
    }

    archive_entry *entry;
    arc_rc = archive_read_next_header(arc, &entry);
    if( arc_rc != ARCHIVE_OK )
        return Error{Error::POSIX, archive_errno(arc)};

    Extracted extr;
    extr.filter_code = filter_code;
    extr.filter_count = filter_count;

    const auto entry_pathname = archive_entry_pathname(entry);
    if( entry_pathname != nullptr && std::string_view("data") != entry_pathname )
        extr.filename = utility::PathManip::Filename(entry_pathname);

    if( archive_entry_mtime_is_set(entry) )
        extr.mtime = archive_entry_mtime(entry);

    uint64_t total_size = 0;
    while( true ) {
        if( st.cancel_checker && st.cancel_checker() ) {
            return Error{Error::POSIX, ECANCELED};
        }
        const ssize_t size = archive_read_data(arc, st.outbuf.get(), buf_sz);
        if( size < 0 )
            return Error{Error::POSIX, archive_errno(arc)};
        if( size == 0 )
            break; // EOF?
        total_size += size;
        if( total_size > _max_bytes )
            return Error{Error::POSIX, EFBIG};
        extr.bytes->insert(extr.bytes->end(), st.outbuf.get(), st.outbuf.get() + size);
    }

    return extr;
}

class VFSArchiveRawHostConfiguration
{
public:
    std::string path;

    [[nodiscard]] static const char *Tag() noexcept { return ArchiveRawHost::UniqueTag; }

    [[nodiscard]] const char *Junction() const noexcept { return path.c_str(); }

    bool operator==(const VFSArchiveRawHostConfiguration &_rhs) const noexcept { return path == _rhs.path; }
};

ArchiveRawHost::ArchiveRawHost(const std::string_view _path,
                               const VFSHostPtr &_parent,
                               VFSCancelChecker _cancel_checker)
    : Host(_path, _parent, UniqueTag), m_Configuration(VFSArchiveRawHostConfiguration{std::string(_path)})
{
    Init(_cancel_checker);
}

ArchiveRawHost::ArchiveRawHost(const VFSHostPtr &_parent,
                               const VFSConfiguration &_config,
                               VFSCancelChecker _cancel_checker)
    : Host(_config.Get<VFSArchiveRawHostConfiguration>().path, _parent, UniqueTag), m_Configuration(_config)
{
    Init(_cancel_checker);
}

VFSMeta ArchiveRawHost::Meta()
{
    VFSMeta m;
    m.Tag = UniqueTag;
    m.SpawnWithConfig =
        [](const VFSHostPtr &_parent, const VFSConfiguration &_config, VFSCancelChecker _cancel_checker) {
            return std::make_shared<ArchiveRawHost>(_parent, _config, _cancel_checker);
        };
    return m;
}

void ArchiveRawHost::Init(const VFSCancelChecker &_cancel_checker)
{
    const auto &path = Configuration().Get<VFSArchiveRawHostConfiguration>().path;
    const std::expected<VFSStat, Error> src_st = Parent()->Stat(path, Flags::F_NoFollow, _cancel_checker);
    if( !src_st )
        throw ErrorException(src_st.error());
    m_SrcStat = *src_st;

    auto extracted = read_stream(g_ArcLARawMaxBytes, path, *Parent(), _cancel_checker);
    if( !extracted.bytes ) {
        Log::Warn("unable to open {}({}), error: {}", path.c_str(), Parent()->Tag(), extracted.bytes.error());
        throw ErrorException(extracted.bytes.error());
    }

    m_Data = std::make_shared<std::vector<std::byte>>(std::move(*extracted.bytes));
    m_Filename = extracted.filename;
    if( m_Filename.empty() )
        m_Filename = DeduceFilename(path);
    if( m_Filename.empty() )
        m_Filename = g_ArcLARawLastResortFilename;
    m_MTime.tv_nsec = 0;
    m_MTime.tv_sec = extracted.mtime;
    if( m_MTime.tv_sec == 0 )
        m_MTime = m_SrcStat.mtime;

    m_FilterCode = extracted.filter_code;
    const std::string_view parent_dir = utility::PathManip::Parent(path);
    const bool parent_writable = Parent() && Parent()->IsWritableAtPath(parent_dir.empty() ? "/" : parent_dir);
    m_Editable = parent_writable && extracted.filter_count <= 2 && IsWritableRawFilter(m_FilterCode);
}

bool ArchiveRawHost::IsWritable() const
{
    return ArchiveHost::IsEditingEnabled() && m_Editable;
}

bool ArchiveRawHost::IsImmutableFS() const noexcept
{
    return !IsWritable();
}

std::shared_ptr<const std::vector<std::byte>> ArchiveRawHost::SnapshotData() const
{
    const std::shared_lock lock(m_DataLock);
    return m_Data;
}

std::expected<void, Error> ArchiveRawHost::CommitNewData(std::vector<std::byte> _new_data,
                                                         const VFSCancelChecker &_cancel_checker)
{
    if( !IsWritable() )
        return std::unexpected(Error{Error::POSIX, ENOTSUP});

    const std::unique_lock commit_lock(m_CommitMutex);

    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});

    VFSStat expected_stat;
    std::string filename;
    int filter_code = ARCHIVE_FILTER_NONE;
    {
        const std::shared_lock lock(m_DataLock);
        expected_stat = m_SrcStat;
        filename = m_Filename;
        filter_code = m_FilterCode;
    }

    const bool is_native_parent = Parent()->IsNativeFS();
    const std::string junction(JunctionPath());
    const std::string_view parent_dir_sv = utility::PathManip::Parent(junction);
    const std::string parent_dir = parent_dir_sv.empty() ? "/" : std::string(parent_dir_sv);
    const std::string_view base_name = utility::PathManip::Filename(junction);

    // Pre-check external modification conflict.
    {
        const auto cur_stat = Parent()->Stat(junction, Flags::F_NoFollow, _cancel_checker);
        if( !cur_stat )
            return std::unexpected(cur_stat.error());
        if( !RawSrcStatMatches(expected_stat, *cur_stat, is_native_parent) )
            return std::unexpected(Error{Error::POSIX, ESTALE});
    }

    const time_t now = std::time(nullptr);
    auto compressed_exp = CompressRawBuffer(_new_data, filter_code, filename, now);
    if( !compressed_exp )
        return std::unexpected(compressed_exp.error());
    const auto &compressed = *compressed_exp;

    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});

    VFSHost::WriteBatchGuard parent_batch(Parent());

    std::string tmp_path;
    VFSFilePtr tmp_file;
    const auto open_flags =
        VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_NoExist | VFSFlags::OF_IRUsr | VFSFlags::OF_IWUsr;
    for( int attempt = 0; attempt < 64; ++attempt ) {
        tmp_path = fmt::format("{}.{}.nc-tmp-{}-{}",
                               EnsureTrailingSlash(parent_dir),
                               base_name,
                               static_cast<long>(getpid()),
                               ++g_RawTempCounter);
        auto exp_file = Parent()->CreateFile(tmp_path, _cancel_checker);
        if( !exp_file )
            return std::unexpected(exp_file.error());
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
    auto cleanup_tmp = at_scope_end([&] {
        if( tmp_file && tmp_file->IsOpened() )
            std::ignore = tmp_file->Close();
        if( !swapped && !tmp_path.empty() )
            std::ignore = Parent()->Unlink(tmp_path);
    });

    if( tmp_file->GetWriteParadigm() == VFSFile::WriteParadigm::Upload ) {
        if( const auto rc = tmp_file->SetUploadSize(compressed.size()); !rc )
            return rc;
    }

    size_t offset = 0;
    while( offset < compressed.size() ) {
        if( _cancel_checker && _cancel_checker() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        const auto w = tmp_file->Write(compressed.data() + offset, compressed.size() - offset);
        if( !w )
            return std::unexpected(w.error());
        if( *w == 0 )
            return std::unexpected(Error{Error::POSIX, EIO});
        offset += *w;
    }

    if( const auto rc = tmp_file->Close(); !rc )
        return rc;
    tmp_file.reset();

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

    std::ignore = Parent()->SetPermissions(tmp_path, static_cast<uint16_t>(expected_stat.mode & 07777));

    // Final conflict check before atomic swap.
    {
        const auto cur_stat = Parent()->Stat(junction, Flags::F_NoFollow, _cancel_checker);
        if( !cur_stat )
            return std::unexpected(cur_stat.error());
        if( !RawSrcStatMatches(expected_stat, *cur_stat, is_native_parent) )
            return std::unexpected(Error{Error::POSIX, ESTALE});
    }

    if( const auto rc = Parent()->Rename(tmp_path, junction, _cancel_checker); !rc ) {
        if( is_native_parent )
            return rc;
        const std::string backup_path = fmt::format("{}.{}.nc-bak-{}-{}",
                                                    EnsureTrailingSlash(parent_dir),
                                                    base_name,
                                                    static_cast<long>(getpid()),
                                                    ++g_RawTempCounter);
        if( const auto bak_rc = Parent()->Rename(junction, backup_path, _cancel_checker); !bak_rc )
            return rc;
        if( const auto swap_rc = Parent()->Rename(tmp_path, junction, _cancel_checker); !swap_rc ) {
            std::ignore = Parent()->Rename(backup_path, junction);
            return swap_rc;
        }
        std::ignore = Parent()->Unlink(backup_path);
    }
    swapped = true;

    if( is_native_parent && !parent_dir.empty() ) {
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

    const auto refreshed_stat = Parent()->Stat(junction, Flags::F_NoFollow, _cancel_checker);
    {
        const std::unique_lock lock(m_DataLock);
        m_Data = std::make_shared<std::vector<std::byte>>(std::move(_new_data));
        m_MTime.tv_sec = now;
        m_MTime.tv_nsec = 0;
        if( refreshed_stat )
            m_SrcStat = *refreshed_stat;
    }

    NotifyObservers();
    return {};
}

std::expected<std::shared_ptr<VFSFile>, Error>
ArchiveRawHost::CreateFile(std::string_view _path, [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    if( !_path.starts_with('/') )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( m_Filename != _path.substr(1) )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    return std::make_shared<ArchiveRawFile>(_path, std::static_pointer_cast<ArchiveRawHost>(shared_from_this()));
}

std::expected<VFSStat, Error> ArchiveRawHost::Stat(std::string_view _path,
                                                   [[maybe_unused]] unsigned long _flags,
                                                   [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    if( _path.empty() || _path[0] != '/' )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( _path == "/" ) {
        VFSStat st;
        st.mode = S_IFDIR | S_IRUSR | S_IXUSR | (IsWritable() ? S_IWUSR : 0);
        st.meaning.mode = 1;
        return st;
    }

    if( m_Filename != _path.substr(1) )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    const std::shared_lock lock(m_DataLock);
    VFSStat st;
    st.size = m_Data ? m_Data->size() : 0;
    st.meaning.size = 1;
    st.mode_bits.reg = 1;
    st.mode_bits.rusr = 1;
    st.mode_bits.rgrp = 1;
    if( IsWritable() )
        st.mode_bits.wusr = 1;
    st.meaning.mode = 1;
    st.mtime = st.atime = st.ctime = st.btime = m_MTime;
    st.meaning.mtime = st.meaning.atime = st.meaning.ctime = st.meaning.btime = 1;
    return st;
}

std::expected<void, Error>
ArchiveRawHost::IterateDirectoryListing(std::string_view _path,
                                        const std::function<bool(const VFSDirEnt &_dirent)> &_handler)
{
    if( !_path.starts_with('/') || !_handler )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( _path != "/" )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    VFSDirEnt entry;
    entry.type = VFSDirEnt::Reg;
    entry.name = m_Filename;

    _handler(entry);

    return {};
}

std::expected<VFSListingPtr, Error>
ArchiveRawHost::FetchDirectoryListing(std::string_view _path,
                                      unsigned long _flags,
                                      [[maybe_unused]] const VFSCancelChecker &_cancel_checker)

{
    if( _path.empty() || _path[0] != '/' )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( _path != "/" )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    const std::shared_lock lock(m_DataLock);
    const uint64_t data_size = m_Data ? m_Data->size() : 0;

    using nc::base::variable_container;
    ListingInput listing_source;
    listing_source.hosts[0] = shared_from_this();
    listing_source.directories[0] = "/";
    listing_source.atimes.reset(variable_container<>::type::common);
    listing_source.mtimes.reset(variable_container<>::type::common);
    listing_source.ctimes.reset(variable_container<>::type::common);
    listing_source.btimes.reset(variable_container<>::type::common);
    listing_source.sizes.reset(variable_container<>::type::dense);

    size_t index = 0;
    if( !(_flags & VFSFlags::F_NoDotDot) ) {
        listing_source.filenames.emplace_back("..");
        listing_source.unix_types.emplace_back(DT_DIR);
        listing_source.unix_modes.emplace_back(S_IRUSR | S_IXUSR | S_IFDIR);
        listing_source.atimes.insert(index, m_MTime.tv_sec);
        listing_source.btimes.insert(index, m_MTime.tv_sec);
        listing_source.ctimes.insert(index, m_MTime.tv_sec);
        listing_source.mtimes.insert(index, m_MTime.tv_sec);
        listing_source.sizes.insert(index, data_size);
        ++index;
    }

    listing_source.filenames.emplace_back(m_Filename);
    listing_source.unix_types.emplace_back(DT_REG);
    listing_source.unix_modes.emplace_back(S_IRUSR | S_IRGRP | S_IFREG | (IsWritable() ? S_IWUSR : 0));
    listing_source.atimes.insert(index, m_MTime.tv_sec);
    listing_source.btimes.insert(index, m_MTime.tv_sec);
    listing_source.ctimes.insert(index, m_MTime.tv_sec);
    listing_source.mtimes.insert(index, m_MTime.tv_sec);
    listing_source.sizes.insert(index, data_size);

    return VFSListing::Build(std::move(listing_source));
}

bool ArchiveRawHost::IsDirectoryChangeObservationAvailable([[maybe_unused]] std::string_view _path)
{
    return IsWritable();
}

HostDirObservationTicket ArchiveRawHost::ObserveDirectoryChanges(std::string_view _path, std::function<void()> _handler)
{
    if( _path != "/" || !_handler )
        return {};
    const std::lock_guard<std::mutex> lock(m_ObserversLock);
    const unsigned long ticket = m_NextObserverTicket++;
    m_Observers.push_back(DirObserver{.ticket = ticket, .handler = std::move(_handler)});
    return {ticket, shared_from_this()};
}

void ArchiveRawHost::StopDirChangeObserving(unsigned long _ticket)
{
    const std::lock_guard<std::mutex> lock(m_ObserversLock);
    std::erase_if(m_Observers, [=](const DirObserver &_o) { return _o.ticket == _ticket; });
}

void ArchiveRawHost::NotifyObservers()
{
    std::vector<std::function<void()>> handlers;
    {
        const std::lock_guard<std::mutex> lock(m_ObserversLock);
        handlers.reserve(m_Observers.size());
        for( const auto &o : m_Observers )
            handlers.push_back(o.handler);
    }
    for( const auto &h : handlers )
        h();
}

std::string_view ArchiveRawHost::DeduceFilename(std::string_view _path) noexcept
{
    const auto filename = utility::PathManip::Filename(_path);
    if( filename.empty() )
        return {};
    const auto original_extension = utility::PathManip::Extension(filename);
    if( original_extension.empty() )
        return {};
    const auto lowercase_formc_extension =
        utility::ExtensionLowercaseComparison::Instance().ExtensionToLowercase(original_extension);
    if( !g_ArcLARawExtensionsSet.contains(lowercase_formc_extension) )
        return {};
    if( lowercase_formc_extension.size() + 1 < filename.size() )
        return filename.substr(0, filename.size() - lowercase_formc_extension.size() - 1);
    else
        return {};
}

bool ArchiveRawHost::HasSupportedExtension(std::string_view _path) noexcept
{
    const auto filename = utility::PathManip::Filename(_path);
    if( filename.empty() )
        return false;
    const auto original_extension = utility::PathManip::Extension(filename);
    if( original_extension.empty() )
        return false;
    const auto lowercase_formc_extension =
        utility::ExtensionLowercaseComparison::Instance().ExtensionToLowercase(original_extension);
    return g_ArcLARawExtensionsSet.contains(lowercase_formc_extension);
}

VFSConfiguration ArchiveRawHost::Configuration() const
{
    return m_Configuration;
}

} // namespace nc::vfs
