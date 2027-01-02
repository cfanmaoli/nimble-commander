// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>

#include "File.h"
#include "Internal.h"
#include <Base/StackAllocator.h>
#include <VFS/AppleDoubleEA.h>
#include <algorithm>
#include <array>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <filesystem>
#include <fmt/format.h>
#include <libdeflate.h>
#include <limits>
#include <pthread.h>
#include <sys/param.h>
#include <unistd.h>
#include <zlib.h>
#include <zstd.h>

namespace nc::vfs::arc {

namespace {

constexpr uint32_t kZipSigLFH = 0x04034b50u;
constexpr uint16_t kZipFlagEncryptedMask = 0x0041u;
constexpr uint16_t kZipMethodStore = 0u;
constexpr uint16_t kZipMethodDeflate = 8u;
constexpr uint16_t kZipMethodZstd = 93u;
constexpr size_t kDirectZipBufSize = 65536;
constexpr uint64_t kWholeBufferDecompressCap = 64ULL * 1024ULL * 1024ULL;

std::optional<pthread_key_t> LibdeflateTLSKey() noexcept
{
    static const std::optional<pthread_key_t> key = []() -> std::optional<pthread_key_t> {
        pthread_key_t k{};
        if( pthread_key_create(
                &k, [](void *_p) { libdeflate_free_decompressor(static_cast<libdeflate_decompressor *>(_p)); }) != 0 )
            return std::nullopt;
        return k;
    }();
    return key;
}

std::optional<pthread_key_t> ZstdDCtxTLSKey() noexcept
{
    static const std::optional<pthread_key_t> key = []() -> std::optional<pthread_key_t> {
        pthread_key_t k{};
        if( pthread_key_create(&k, [](void *_p) { ZSTD_freeDCtx(static_cast<ZSTD_DCtx *>(_p)); }) != 0 )
            return std::nullopt;
        return k;
    }();
    return key;
}

libdeflate_decompressor *ThreadLocalLibdeflateDecompressor() noexcept
{
    const auto key = LibdeflateTLSKey();
    if( !key )
        return nullptr;
    auto *decomp = static_cast<libdeflate_decompressor *>(pthread_getspecific(*key));
    if( decomp == nullptr ) {
        decomp = libdeflate_alloc_decompressor();
        if( decomp != nullptr && pthread_setspecific(*key, decomp) != 0 ) {
            libdeflate_free_decompressor(decomp);
            return nullptr;
        }
    }
    return decomp;
}

ZSTD_DCtx *ThreadLocalZstdDCtx() noexcept
{
    const auto key = ZstdDCtxTLSKey();
    if( !key )
        return nullptr;
    auto *dctx = static_cast<ZSTD_DCtx *>(pthread_getspecific(*key));
    if( dctx == nullptr ) {
        dctx = ZSTD_createDCtx();
        if( dctx != nullptr && pthread_setspecific(*key, dctx) != 0 ) {
            ZSTD_freeDCtx(dctx);
            return nullptr;
        }
    }
    return dctx;
}

uint16_t ReadLE16(const uint8_t *_p) noexcept
{
    return static_cast<uint16_t>(static_cast<uint16_t>(_p[0]) | (static_cast<uint16_t>(_p[1]) << 8u));
}

uint32_t ReadLE32(const uint8_t *_p) noexcept
{
    return static_cast<uint32_t>(_p[0]) | (static_cast<uint32_t>(_p[1]) << 8u) | (static_cast<uint32_t>(_p[2]) << 16u) |
           (static_cast<uint32_t>(_p[3]) << 24u);
}

std::expected<void, Error> ArcFileReadExactAt(VFSFile &_file, const uint64_t _offset, void *_dst, const size_t _len)
{
    auto *ptr = static_cast<uint8_t *>(_dst);
    size_t done = 0;
    while( done < _len ) {
        const auto r = _file.ReadAt(static_cast<off_t>(_offset + done), ptr + done, _len - done);
        if( !r )
            return std::unexpected(r.error());
        if( *r == 0 )
            return std::unexpected(Error{Error::POSIX, EIO});
        done += *r;
    }
    return {};
}

uLong UpdateCrc32(uLong _crc, const uint8_t *_data, size_t _len) noexcept
{
    constexpr size_t kMaxChunk = size_t{1} << 30;
    while( _len > 0 ) {
        const size_t step = std::min(_len, kMaxChunk);
        _crc = ::crc32(_crc, _data, static_cast<uInt>(step));
        _data += step;
        _len -= step;
    }
    return _crc;
}

} // namespace

struct File::DirectZipState {
    VFSFilePtr backing;
    uint64_t payload_offset = 0;
    uint64_t comp_size = 0;
    uint64_t uncomp_size = 0;
    uint32_t expected_crc32 = 0;
    uint16_t method = 0;
    std::vector<uint8_t> buf;
    size_t preload_offset = 0;
    size_t preload_len = 0;
    uint64_t comp_read_pos = 0;
    uint64_t total_out = 0;
    z_stream zs{};
    bool zs_initialized = false;
    ZSTD_DStream *zds = nullptr;
    ZSTD_inBuffer zstd_in{nullptr, 0, 0};
    bool stream_end = false;
    uLong running_crc = 0;
    bool seq_crc_valid = true;
    bool failed = false;

    ~DirectZipState()
    {
        if( zs_initialized )
            inflateEnd(&zs);
        if( zds != nullptr )
            ZSTD_freeDStream(zds);
    }

    std::expected<void, Error> EnsureInflateInitialized()
    {
        if( zs_initialized )
            return {};
        if( inflateInit2(&zs, -MAX_WBITS) != Z_OK )
            return std::unexpected(Error{Error::POSIX, ENOMEM});
        zs_initialized = true;
        if( preload_len > 0 ) {
            zs.next_in = buf.data() + preload_offset;
            zs.avail_in = static_cast<uInt>(preload_len);
            comp_read_pos = preload_len;
        }
        return {};
    }

    std::expected<void, Error> EnsureZstdStreamInitialized()
    {
        if( zds != nullptr )
            return {};
        zds = ZSTD_createDStream();
        if( zds == nullptr )
            return std::unexpected(Error{Error::POSIX, ENOMEM});
        if( preload_len > 0 ) {
            zstd_in = ZSTD_inBuffer{buf.data() + preload_offset, preload_len, 0};
            comp_read_pos = preload_len;
        }
        else {
            zstd_in = ZSTD_inBuffer{nullptr, 0, 0};
        }
        return {};
    }

    std::expected<const uint8_t *, Error> LoadAllCompressedBytes()
    {
        if( comp_size == 0 )
            return buf.data();
        if( preload_len >= comp_size )
            return buf.data() + preload_offset;
        const size_t full_sz = static_cast<size_t>(comp_size);
        std::vector<uint8_t> full(full_sz);
        if( preload_len > 0 )
            std::memcpy(full.data(), buf.data() + preload_offset, preload_len);
        if( const auto rc = ArcFileReadExactAt(
                *backing, payload_offset + preload_len, full.data() + preload_len, full_sz - preload_len);
            !rc )
            return std::unexpected(rc.error());
        buf = std::move(full);
        preload_offset = 0;
        preload_len = full_sz;
        comp_read_pos = comp_size;
        return buf.data();
    }

    std::expected<void, Error> RefillDeflateInput()
    {
        if( comp_read_pos >= comp_size )
            return std::unexpected(Error{Error::POSIX, EIO});
        if( buf.size() < kDirectZipBufSize )
            buf.resize(kDirectZipBufSize);
        const size_t to_read = static_cast<size_t>(std::min<uint64_t>(buf.size(), comp_size - comp_read_pos));
        if( const auto rc = ArcFileReadExactAt(*backing, payload_offset + comp_read_pos, buf.data(), to_read); !rc )
            return rc;
        zs.next_in = buf.data();
        zs.avail_in = static_cast<uInt>(to_read);
        comp_read_pos += to_read;
        return {};
    }

    std::expected<void, Error> RefillZstdInput()
    {
        if( comp_read_pos >= comp_size )
            return std::unexpected(Error{Error::POSIX, EIO});
        if( buf.size() < kDirectZipBufSize )
            buf.resize(kDirectZipBufSize);
        const size_t to_read = static_cast<size_t>(std::min<uint64_t>(buf.size(), comp_size - comp_read_pos));
        if( const auto rc = ArcFileReadExactAt(*backing, payload_offset + comp_read_pos, buf.data(), to_read); !rc )
            return rc;
        zstd_in = ZSTD_inBuffer{buf.data(), to_read, 0};
        comp_read_pos += to_read;
        return {};
    }
};

File::File(std::string_view _relative_path, const std::shared_ptr<ArchiveHost> &_host) : VFSFile(_relative_path, _host)
{
}

File::~File()
{
    if( m_Mode == Mode::StagedWrite )
        DiscardStagedWrite();
    else
        std::ignore = Close();
}

void File::DiscardStagedWrite() noexcept
{
    if( m_StagingFD >= 0 ) {
        ::close(m_StagingFD);
        m_StagingFD = -1;
    }
    if( !m_StagingPath.empty() ) {
        std::error_code ec;
        std::filesystem::remove(m_StagingPath, ec);
        m_StagingPath.clear();
    }
    m_Mode = Mode::None;
    m_Position = 0;
    m_Size = 0;
}

std::expected<void, Error> File::Open(unsigned long _open_flags, const VFSCancelChecker &_cancel_checker)
{
    if( IsOpened() )
        return std::unexpected(Error{Error::POSIX, EBUSY});

    if( std::string_view{Path()}.length() < 2 || Path()[0] != '/' )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    const auto host = std::dynamic_pointer_cast<ArchiveHost>(Host());
    if( !host )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( (_open_flags & VFSFlags::OF_Write) != 0 ) {
        if( !host->IsWritable() )
            return std::unexpected(Error{Error::POSIX, ENOTSUP});

        auto target_exp = host->PrepareWriteFile(Path(), _open_flags);
        if( !target_exp )
            return std::unexpected(target_exp.error());
        auto target = std::move(*target_exp);

        const int fd = ::open(target.staging_path.c_str(), O_RDWR | O_CREAT | O_TRUNC, 0600);
        if( fd < 0 )
            return std::unexpected(Error{Error::POSIX, errno});

        ssize_t initial_size = 0;
        if( target.copy_existing_for_append ) {
            File src_reader(Path(), host);
            const auto open_rc = src_reader.Open(VFSFlags::OF_Read, _cancel_checker);
            if( !open_rc ) {
                ::close(fd);
                std::error_code ec;
                std::filesystem::remove(target.staging_path, ec);
                return std::unexpected(open_rc.error());
            }
            std::vector<char> buf(65536);
            while( true ) {
                const auto r = src_reader.Read(buf.data(), buf.size());
                if( !r ) {
                    std::ignore = src_reader.Close();
                    ::close(fd);
                    std::error_code ec;
                    std::filesystem::remove(target.staging_path, ec);
                    return std::unexpected(r.error());
                }
                if( *r == 0 )
                    break;
                size_t off = 0;
                while( off < *r ) {
                    const ssize_t w = ::write(fd, buf.data() + off, *r - off);
                    if( w < 0 ) {
                        if( errno == EINTR )
                            continue;
                        const int err = errno;
                        std::ignore = src_reader.Close();
                        ::close(fd);
                        std::error_code ec;
                        std::filesystem::remove(target.staging_path, ec);
                        return std::unexpected(Error{Error::POSIX, err});
                    }
                    off += static_cast<size_t>(w);
                }
                initial_size += static_cast<ssize_t>(*r);
            }
            std::ignore = src_reader.Close();
        }

        m_Mode = Mode::StagedWrite;
        m_StagingFD = fd;
        m_StagingPath = std::move(target.staging_path);
        m_WriteMode = target.mode;
        m_AllowOverwrite = target.allow_overwrite;
        m_Position = initial_size;
        m_Size = initial_size;
        m_EA.clear();
        return {};
    }

    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});

    auto read_exp = host->OpenItemForReading(Path(), _open_flags);
    if( !read_exp )
        return std::unexpected(read_exp.error());

    if( auto *staged_read = std::get_if<ArchiveHost::StagedReadResult>(&*read_exp) ) {
        const int fd = ::open(staged_read->temp_path.c_str(), O_RDONLY);
        if( fd < 0 )
            return std::unexpected(Error{Error::POSIX, errno});
        m_Mode = Mode::StagedRead;
        m_StagingFD = fd;
        m_Position = 0;
        m_Size = static_cast<ssize_t>(staged_read->size);
        m_EA.clear();
        return {};
    }

    if( auto *direct_tar = std::get_if<ArchiveHost::DirectTarReadResult>(&*read_exp) ) {
        m_DirectTarBacking = std::move(direct_tar->backing_file);
        m_DirectTarOffset = direct_tar->data_offset;
        m_Position = 0;
        m_Size = static_cast<ssize_t>(direct_tar->size);
        m_EA.clear();
        m_Mode = Mode::DirectTar;
        return {};
    }

    if( auto *direct_zip = std::get_if<ArchiveHost::DirectZipReadResult>(&*read_exp) ) {
        if( !direct_zip->backing_file || direct_zip->local_header_offset > direct_zip->cd_offset ||
            direct_zip->cd_offset - direct_zip->local_header_offset < 30ULL )
            return std::unexpected(Error{Error::POSIX, EIO});

        auto dz = std::make_unique<DirectZipState>();
        dz->backing = std::move(direct_zip->backing_file);
        dz->comp_size = direct_zip->comp_size;
        dz->uncomp_size = direct_zip->uncomp_size;
        dz->expected_crc32 = direct_zip->crc32;
        dz->method = direct_zip->method;
        dz->running_crc = ::crc32(0u, Z_NULL, 0);

        const uint64_t avail_from_lfh = direct_zip->cd_offset - direct_zip->local_header_offset;
        const size_t initial_read = static_cast<size_t>(std::min<uint64_t>(kDirectZipBufSize, avail_from_lfh));
        dz->buf.resize(initial_read);
        if( const auto rc =
                ArcFileReadExactAt(*dz->backing, direct_zip->local_header_offset, dz->buf.data(), initial_read);
            !rc )
            return std::unexpected(Error{Error::POSIX, EIO});

        // Strict Local File Header validation: magic, non-encrypted flags, matching method, and bounds.
        if( ReadLE32(dz->buf.data()) != kZipSigLFH )
            return std::unexpected(Error{Error::POSIX, EIO});
        if( (ReadLE16(dz->buf.data() + 6) & kZipFlagEncryptedMask) != 0 )
            return std::unexpected(Error{Error::POSIX, EIO});
        if( ReadLE16(dz->buf.data() + 8) != dz->method )
            return std::unexpected(Error{Error::POSIX, EIO});

        const uint16_t lfh_name_len = ReadLE16(dz->buf.data() + 26);
        const uint16_t lfh_extra_len = ReadLE16(dz->buf.data() + 28);
        const uint64_t header_total = 30ULL + lfh_name_len + lfh_extra_len;
        if( header_total > avail_from_lfh )
            return std::unexpected(Error{Error::POSIX, EIO});
        dz->payload_offset = direct_zip->local_header_offset + header_total;
        if( dz->comp_size > direct_zip->cd_offset - dz->payload_offset )
            return std::unexpected(Error{Error::POSIX, EIO});

        const uint64_t preloaded =
            (header_total < initial_read) ? std::min<uint64_t>(dz->comp_size, initial_read - header_total) : 0ULL;

        if( dz->method == kZipMethodStore ) {
            if( dz->comp_size != dz->uncomp_size )
                return std::unexpected(Error{Error::POSIX, EIO});
            if( dz->uncomp_size == 0 && dz->expected_crc32 != 0 )
                return std::unexpected(Error{Error::POSIX, EIO});
            if( preloaded > 0 ) {
                dz->preload_offset = static_cast<size_t>(header_total);
                dz->preload_len = static_cast<size_t>(preloaded);
            }
            m_DirectZip = std::move(dz);
            m_Position = 0;
            m_Size = static_cast<ssize_t>(m_DirectZip->uncomp_size);
            m_EA.clear();
            m_Mode = Mode::DirectZipStore;
            return {};
        }

        if( dz->method == kZipMethodDeflate ) {
            if( preloaded > 0 ) {
                dz->preload_offset = static_cast<size_t>(header_total);
                dz->preload_len = static_cast<size_t>(preloaded);
            }

            // Validate zero-length DEFLATE entries eagerly so ReadFile() (which skips Read() when
            // Size() == 0) still catches corrupt empty streams or non-zero CRC32.
            if( dz->uncomp_size == 0 ) {
                if( const auto init_rc = dz->EnsureInflateInitialized(); !init_rc )
                    return std::unexpected(init_rc.error());
                while( !dz->stream_end ) {
                    if( dz->zs.avail_in == 0 ) {
                        if( const auto rc = dz->RefillDeflateInput(); !rc )
                            return std::unexpected(Error{Error::POSIX, EIO});
                    }
                    uint8_t probe = 0;
                    dz->zs.next_out = &probe;
                    dz->zs.avail_out = 1;
                    const int zrc = inflate(&dz->zs, Z_NO_FLUSH);
                    if( dz->zs.avail_out == 0 )
                        return std::unexpected(Error{Error::POSIX, EIO});
                    if( zrc == Z_STREAM_END ) {
                        dz->stream_end = true;
                        break;
                    }
                    if( zrc != Z_OK && zrc != Z_BUF_ERROR )
                        return std::unexpected(Error{Error::POSIX, EIO});
                    if( zrc == Z_BUF_ERROR && dz->zs.avail_in == 0 && dz->comp_read_pos >= dz->comp_size )
                        return std::unexpected(Error{Error::POSIX, EIO});
                }
                if( dz->expected_crc32 != 0 )
                    return std::unexpected(Error{Error::POSIX, EIO});
            }

            m_DirectZip = std::move(dz);
            m_Position = 0;
            m_Size = static_cast<ssize_t>(m_DirectZip->uncomp_size);
            m_EA.clear();
            m_Mode = Mode::DirectZipDeflate;
            return {};
        }

        if( dz->method == kZipMethodZstd ) {
            if( dz->comp_size == 0 )
                return std::unexpected(Error{Error::POSIX, EIO});
            if( preloaded > 0 ) {
                dz->preload_offset = static_cast<size_t>(header_total);
                dz->preload_len = static_cast<size_t>(preloaded);
            }

            // Validate zero-length ZSTD entries eagerly so ReadFile() still catches corrupt streams
            // or non-zero CRC32.
            if( dz->uncomp_size == 0 ) {
                if( const auto init_rc = dz->EnsureZstdStreamInitialized(); !init_rc )
                    return std::unexpected(init_rc.error());
                while( !dz->stream_end ) {
                    if( dz->zstd_in.pos == dz->zstd_in.size && dz->comp_read_pos < dz->comp_size ) {
                        if( const auto rc = dz->RefillZstdInput(); !rc )
                            return std::unexpected(Error{Error::POSIX, EIO});
                    }
                    uint8_t probe = 0;
                    ZSTD_outBuffer zout{&probe, 1, 0};
                    const size_t in_before = dz->zstd_in.pos;
                    const size_t zrc = ZSTD_decompressStream(dz->zds, &zout, &dz->zstd_in);
                    if( ZSTD_isError(zrc) || zout.pos > 0 )
                        return std::unexpected(Error{Error::POSIX, EIO});
                    if( zrc == 0 && dz->zstd_in.pos == dz->zstd_in.size && dz->comp_read_pos >= dz->comp_size ) {
                        dz->stream_end = true;
                        break;
                    }
                    if( dz->zstd_in.pos == in_before )
                        return std::unexpected(Error{Error::POSIX, EIO});
                }
                if( dz->expected_crc32 != 0 )
                    return std::unexpected(Error{Error::POSIX, EIO});
            }

            m_DirectZip = std::move(dz);
            m_Position = 0;
            m_Size = static_cast<ssize_t>(m_DirectZip->uncomp_size);
            m_EA.clear();
            m_Mode = Mode::DirectZipZstd;
            return {};
        }

        return std::unexpected(Error{Error::POSIX, EIO});
    }

    auto &state = std::get<std::unique_ptr<arc::State>>(*read_exp);
    assert(state && state->Entry());

    // read and parse metadata(xattrs) if any
    size_t s = 0;
    m_EA = ExtractEAFromAppleDouble(archive_entry_mac_metadata(state->Entry(), &s), s);

    m_Position = 0;
    m_Size = archive_entry_size(state->Entry());
    m_State = std::move(state);
    m_Mode = Mode::ArchiveRead;

    return {};
}

bool File::IsOpened() const
{
    return m_Mode != Mode::None;
}

std::expected<void, Error> File::Close()
{
    if( m_Mode == Mode::None )
        return {};

    if( m_Mode == Mode::ArchiveRead ) {
        std::dynamic_pointer_cast<ArchiveHost>(Host())->CommitState(std::move(m_State));
        m_State.reset();
        m_Mode = Mode::None;
        return {};
    }

    if( m_Mode == Mode::DirectZipStore || m_Mode == Mode::DirectZipDeflate || m_Mode == Mode::DirectZipZstd ) {
        m_DirectZip.reset();
        m_Mode = Mode::None;
        m_Position = 0;
        m_Size = 0;
        return {};
    }

    if( m_Mode == Mode::DirectTar ) {
        m_DirectTarBacking.reset();
        m_DirectTarOffset = 0;
        m_Mode = Mode::None;
        m_Position = 0;
        m_Size = 0;
        return {};
    }

    if( m_Mode == Mode::StagedRead ) {
        if( m_StagingFD >= 0 ) {
            ::close(m_StagingFD);
            m_StagingFD = -1;
        }
        m_Mode = Mode::None;
        return {};
    }

    // Mode::StagedWrite
    if( m_StagingFD >= 0 ) {
        if( ::close(m_StagingFD) < 0 ) {
            const int err = errno;
            m_StagingFD = -1;
            DiscardStagedWrite();
            return std::unexpected(Error{Error::POSIX, err});
        }
        m_StagingFD = -1;
    }

    std::string staging_path = std::move(m_StagingPath);
    const uint64_t final_size = static_cast<uint64_t>(std::max<ssize_t>(m_Size, 0));
    const uint16_t write_mode = m_WriteMode;
    const bool allow_overwrite = m_AllowOverwrite;
    m_Mode = Mode::None;
    m_Position = 0;
    m_Size = 0;

    const auto host = std::dynamic_pointer_cast<ArchiveHost>(Host());
    const auto rc = host->CommitStagedFile(Path(), staging_path, final_size, write_mode, allow_overwrite);
    if( !rc ) {
        std::error_code ec;
        std::filesystem::remove(staging_path, ec);
    }
    return rc;
}

VFSFile::ReadParadigm File::GetReadParadigm() const
{
    if( m_Mode == Mode::DirectZipStore || m_Mode == Mode::DirectTar )
        return VFSFile::ReadParadigm::Random;
    if( m_Mode == Mode::StagedRead )
        return VFSFile::ReadParadigm::Seek;
    return VFSFile::ReadParadigm::Sequential;
}

VFSFile::WriteParadigm File::GetWriteParadigm() const
{
    return Host()->IsWritable() ? VFSFile::WriteParadigm::Seek : VFSFile::WriteParadigm::NoWrite;
}

std::expected<uint64_t, Error> File::Pos() const
{
    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    return static_cast<uint64_t>(m_Position);
}

std::expected<uint64_t, Error> File::Size() const
{
    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    return static_cast<uint64_t>(m_Size);
}

bool File::Eof() const
{
    if( !IsOpened() )
        return true;
    return m_Position >= m_Size;
}

std::expected<size_t, Error> File::Read(void *_buf, size_t _size)
{
    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( m_Mode == Mode::StagedWrite )
        return std::unexpected(Error{Error::POSIX, EBADF});
    if( Eof() )
        return 0;

    assert(_buf != nullptr);

    if( m_Mode == Mode::StagedRead ) {
        while( true ) {
            const ssize_t n = ::read(m_StagingFD, _buf, _size);
            if( n < 0 ) {
                if( errno == EINTR )
                    continue;
                return std::unexpected(Error{Error::POSIX, errno});
            }
            m_Position += n;
            return static_cast<size_t>(n);
        }
    }

    if( m_Mode == Mode::DirectTar ) {
        if( m_Position < 0 || m_Position >= m_Size )
            return 0;
        const size_t remaining = static_cast<size_t>(m_Size - m_Position);
        const size_t to_read = std::min(_size, remaining);
        if( to_read == 0 )
            return 0;
        const auto r = m_DirectTarBacking->ReadAt(
            static_cast<off_t>(m_DirectTarOffset + static_cast<uint64_t>(m_Position)), _buf, to_read);
        if( !r )
            return std::unexpected(r.error());
        if( *r == 0 )
            return std::unexpected(Error{Error::POSIX, EIO});
        m_Position += static_cast<ssize_t>(*r);
        return *r;
    }

    if( m_Mode == Mode::DirectZipStore ) {
        if( m_Position < 0 || m_Position >= m_Size )
            return 0;
        auto &dz = *m_DirectZip;
        if( dz.failed )
            return std::unexpected(Error{Error::POSIX, EIO});
        const size_t remaining = static_cast<size_t>(m_Size - m_Position);
        const size_t to_read = std::min(_size, remaining);
        if( to_read == 0 )
            return 0;

        size_t got = 0;
        const auto pos_u64 = static_cast<uint64_t>(m_Position);
        if( pos_u64 < dz.preload_len ) {
            got = static_cast<size_t>(std::min<uint64_t>(to_read, dz.preload_len - pos_u64));
            std::memcpy(_buf, dz.buf.data() + dz.preload_offset + static_cast<size_t>(pos_u64), got);
        }
        else {
            const auto r = dz.backing->ReadAt(static_cast<off_t>(dz.payload_offset + pos_u64), _buf, to_read);
            if( !r ) {
                dz.failed = true;
                return std::unexpected(r.error());
            }
            if( *r == 0 ) {
                dz.failed = true;
                return std::unexpected(Error{Error::POSIX, EIO});
            }
            got = *r;
        }

        if( dz.seq_crc_valid ) {
            dz.running_crc = UpdateCrc32(dz.running_crc, static_cast<const uint8_t *>(_buf), got);
            if( static_cast<uint64_t>(m_Position) + got == dz.uncomp_size &&
                static_cast<uint32_t>(dz.running_crc) != dz.expected_crc32 ) {
                dz.failed = true;
                return std::unexpected(Error{Error::POSIX, EIO});
            }
        }
        m_Position += static_cast<ssize_t>(got);
        return got;
    }

    if( m_Mode == Mode::DirectZipDeflate ) {
        if( m_Position < 0 || m_Position >= m_Size )
            return 0;
        auto &dz = *m_DirectZip;
        if( dz.failed )
            return std::unexpected(Error{Error::POSIX, EIO});
        if( _size == 0 || dz.total_out >= dz.uncomp_size )
            return 0;

        // Whole-file fast path using libdeflate (NEON): avoids per-file inflateInit2/inflateEnd
        // overhead and runs ~1.8x faster than streaming zlib-ng when caller supplies a full buffer.
        if( !dz.zs_initialized && dz.total_out == 0 && _size >= dz.uncomp_size &&
            dz.uncomp_size <= kWholeBufferDecompressCap && dz.comp_size <= kWholeBufferDecompressCap ) {
            if( libdeflate_decompressor *const decomp = ThreadLocalLibdeflateDecompressor() ) {
                const auto src_exp = dz.LoadAllCompressedBytes();
                if( !src_exp ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
                const auto drc = libdeflate_deflate_decompress(decomp,
                                                               *src_exp,
                                                               static_cast<size_t>(dz.comp_size),
                                                               _buf,
                                                               static_cast<size_t>(dz.uncomp_size),
                                                               nullptr);
                if( drc != LIBDEFLATE_SUCCESS ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
                const uLong crc = UpdateCrc32(
                    ::crc32(0u, Z_NULL, 0), static_cast<const uint8_t *>(_buf), static_cast<size_t>(dz.uncomp_size));
                if( static_cast<uint32_t>(crc) != dz.expected_crc32 ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
                dz.buf.clear();
                dz.buf.shrink_to_fit();
                dz.running_crc = crc;
                dz.total_out = dz.uncomp_size;
                dz.stream_end = true;
                m_Position += static_cast<ssize_t>(dz.uncomp_size);
                return static_cast<size_t>(dz.uncomp_size);
            }
        }

        if( const auto init_rc = dz.EnsureInflateInitialized(); !init_rc ) {
            dz.failed = true;
            return std::unexpected(init_rc.error());
        }

        const uint64_t remaining = dz.uncomp_size - dz.total_out;

        constexpr size_t kMaxInflateChunk = size_t{1} << 30;
        const size_t target =
            static_cast<size_t>(std::min<uint64_t>(_size, std::min<uint64_t>(remaining, kMaxInflateChunk)));
        auto *const out_begin = static_cast<uint8_t *>(_buf);
        size_t total_produced = 0;

        while( total_produced < target && !dz.stream_end ) {
            if( dz.zs.avail_in == 0 && dz.comp_read_pos < dz.comp_size ) {
                if( const auto rc = dz.RefillDeflateInput(); !rc ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
            }

            const uInt req = static_cast<uInt>(target - total_produced);
            dz.zs.next_out = out_begin + total_produced;
            dz.zs.avail_out = req;
            const int zrc = inflate(&dz.zs, Z_NO_FLUSH);
            const size_t produced = static_cast<size_t>(req - dz.zs.avail_out);
            if( produced > 0 ) {
                dz.running_crc = UpdateCrc32(dz.running_crc, out_begin + total_produced, produced);
                total_produced += produced;
                dz.total_out += produced;
            }

            if( zrc == Z_STREAM_END ) {
                dz.stream_end = true;
                if( dz.total_out != dz.uncomp_size || static_cast<uint32_t>(dz.running_crc) != dz.expected_crc32 ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
                break;
            }
            if( zrc != Z_OK && zrc != Z_BUF_ERROR ) {
                dz.failed = true;
                return std::unexpected(Error{Error::POSIX, EIO});
            }
            if( zrc == Z_BUF_ERROR && produced == 0 && dz.zs.avail_in == 0 && dz.comp_read_pos >= dz.comp_size ) {
                dz.failed = true;
                return std::unexpected(Error{Error::POSIX, EIO});
            }
        }

        // Reached exact expected uncompressed length: verify the DEFLATE stream terminates cleanly
        // with zero extra output bytes and matches the Central Directory CRC32 before returning.
        if( dz.total_out == dz.uncomp_size && !dz.stream_end ) {
            while( !dz.stream_end ) {
                if( dz.zs.avail_in == 0 && dz.comp_read_pos < dz.comp_size ) {
                    if( const auto rc = dz.RefillDeflateInput(); !rc ) {
                        dz.failed = true;
                        return std::unexpected(Error{Error::POSIX, EIO});
                    }
                }
                uint8_t extra_byte = 0;
                dz.zs.next_out = &extra_byte;
                dz.zs.avail_out = 1;
                const int probe_rc = inflate(&dz.zs, Z_NO_FLUSH);
                if( dz.zs.avail_out == 0 ) {
                    // Stream produced more uncompressed bytes than declared in the Central Directory.
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
                if( probe_rc == Z_STREAM_END ) {
                    dz.stream_end = true;
                    break;
                }
                if( probe_rc != Z_OK && probe_rc != Z_BUF_ERROR ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
                if( probe_rc == Z_BUF_ERROR && dz.zs.avail_in == 0 && dz.comp_read_pos >= dz.comp_size ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
            }
            if( static_cast<uint32_t>(dz.running_crc) != dz.expected_crc32 ) {
                dz.failed = true;
                return std::unexpected(Error{Error::POSIX, EIO});
            }
        }

        m_Position += static_cast<ssize_t>(total_produced);
        return total_produced;
    }

    if( m_Mode == Mode::DirectZipZstd ) {
        if( m_Position < 0 || m_Position >= m_Size )
            return 0;
        auto &dz = *m_DirectZip;
        if( dz.failed )
            return std::unexpected(Error{Error::POSIX, EIO});
        if( _size == 0 || dz.total_out >= dz.uncomp_size )
            return 0;

        // Whole-file fast path using thread-local ZSTD_DCtx when caller provides a full buffer.
        if( dz.zds == nullptr && dz.total_out == 0 && _size >= dz.uncomp_size &&
            dz.uncomp_size <= kWholeBufferDecompressCap && dz.comp_size <= kWholeBufferDecompressCap ) {
            if( ZSTD_DCtx *const dctx = ThreadLocalZstdDCtx() ) {
                const auto src_exp = dz.LoadAllCompressedBytes();
                if( !src_exp ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
                const size_t zrc = ZSTD_decompressDCtx(
                    dctx, _buf, static_cast<size_t>(dz.uncomp_size), *src_exp, static_cast<size_t>(dz.comp_size));
                if( ZSTD_isError(zrc) || zrc != dz.uncomp_size ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
                const uLong crc = UpdateCrc32(
                    ::crc32(0u, Z_NULL, 0), static_cast<const uint8_t *>(_buf), static_cast<size_t>(dz.uncomp_size));
                if( static_cast<uint32_t>(crc) != dz.expected_crc32 ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
                dz.buf.clear();
                dz.buf.shrink_to_fit();
                dz.running_crc = crc;
                dz.total_out = dz.uncomp_size;
                dz.stream_end = true;
                m_Position += static_cast<ssize_t>(dz.uncomp_size);
                return static_cast<size_t>(dz.uncomp_size);
            }
        }

        if( const auto init_rc = dz.EnsureZstdStreamInitialized(); !init_rc ) {
            dz.failed = true;
            return std::unexpected(init_rc.error());
        }

        const uint64_t remaining = dz.uncomp_size - dz.total_out;
        const size_t target = static_cast<size_t>(std::min<uint64_t>(_size, remaining));
        auto *const out_begin = static_cast<uint8_t *>(_buf);
        size_t total_produced = 0;

        while( total_produced < target && !dz.stream_end ) {
            if( dz.zstd_in.pos == dz.zstd_in.size && dz.comp_read_pos < dz.comp_size ) {
                if( const auto rc = dz.RefillZstdInput(); !rc ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
            }

            ZSTD_outBuffer zout{out_begin + total_produced, target - total_produced, 0};
            const size_t in_before = dz.zstd_in.pos;
            const size_t zrc = ZSTD_decompressStream(dz.zds, &zout, &dz.zstd_in);
            if( ZSTD_isError(zrc) ) {
                dz.failed = true;
                return std::unexpected(Error{Error::POSIX, EIO});
            }
            if( zout.pos > 0 ) {
                dz.running_crc = UpdateCrc32(dz.running_crc, out_begin + total_produced, zout.pos);
                total_produced += zout.pos;
                dz.total_out += zout.pos;
            }
            if( zrc == 0 && dz.zstd_in.pos == dz.zstd_in.size && dz.comp_read_pos >= dz.comp_size ) {
                dz.stream_end = true;
                if( dz.total_out != dz.uncomp_size || static_cast<uint32_t>(dz.running_crc) != dz.expected_crc32 ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
                break;
            }
            if( zout.pos == 0 && dz.zstd_in.pos == in_before ) {
                dz.failed = true;
                return std::unexpected(Error{Error::POSIX, EIO});
            }
        }

        // Reached declared uncompressed size: finish verifying frame trailer/checksum and ensure
        // no extra uncompressed bytes or trailing corruption exist.
        if( dz.total_out == dz.uncomp_size && !dz.stream_end ) {
            while( !dz.stream_end ) {
                if( dz.zstd_in.pos == dz.zstd_in.size && dz.comp_read_pos < dz.comp_size ) {
                    if( const auto rc = dz.RefillZstdInput(); !rc ) {
                        dz.failed = true;
                        return std::unexpected(Error{Error::POSIX, EIO});
                    }
                }
                uint8_t extra_byte = 0;
                ZSTD_outBuffer zout{&extra_byte, 1, 0};
                const size_t in_before = dz.zstd_in.pos;
                const size_t zrc = ZSTD_decompressStream(dz.zds, &zout, &dz.zstd_in);
                if( ZSTD_isError(zrc) || zout.pos > 0 ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
                if( zrc == 0 && dz.zstd_in.pos == dz.zstd_in.size && dz.comp_read_pos >= dz.comp_size ) {
                    dz.stream_end = true;
                    break;
                }
                if( dz.zstd_in.pos == in_before ) {
                    dz.failed = true;
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
            }
            if( static_cast<uint32_t>(dz.running_crc) != dz.expected_crc32 ) {
                dz.failed = true;
                return std::unexpected(Error{Error::POSIX, EIO});
            }
        }

        m_Position += static_cast<ssize_t>(total_produced);
        return total_produced;
    }

    m_State->ConsumeEntry();
    const ssize_t size = archive_read_data(m_State->Archive(), _buf, _size);
    if( size < 0 ) {
        // TODO: libarchive error - convert it into our errors
        fmt::println("libarchive error: {}", archive_error_string(m_State->Archive()));
        return std::unexpected(Error{Error::POSIX, archive_errno(m_State->Archive())});
    }

    m_Position += size;

    return static_cast<size_t>(size);
}

std::expected<size_t, Error> File::ReadAt(const off_t _pos, void *_buf, const size_t _size)
{
    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( m_Mode != Mode::DirectZipStore && m_Mode != Mode::DirectTar )
        return std::unexpected(Error{Error::POSIX, ENOTSUP});
    if( _pos < 0 || m_Size < 0 || static_cast<uint64_t>(_pos) > static_cast<uint64_t>(m_Size) )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( _size == 0 || static_cast<uint64_t>(_pos) == static_cast<uint64_t>(m_Size) )
        return 0;

    assert(_buf != nullptr);
    const size_t avail = static_cast<size_t>(static_cast<uint64_t>(m_Size) - static_cast<uint64_t>(_pos));
    const size_t to_read = std::min(_size, avail);

    if( m_Mode == Mode::DirectTar ) {
        return m_DirectTarBacking->ReadAt(
            static_cast<off_t>(m_DirectTarOffset + static_cast<uint64_t>(_pos)), _buf, to_read);
    }

    const auto &dz = *m_DirectZip;
    if( dz.failed )
        return std::unexpected(Error{Error::POSIX, EIO});
    const auto pos_u64 = static_cast<uint64_t>(_pos);
    if( pos_u64 < dz.preload_len ) {
        const size_t got = static_cast<size_t>(std::min<uint64_t>(to_read, dz.preload_len - pos_u64));
        std::memcpy(_buf, dz.buf.data() + dz.preload_offset + static_cast<size_t>(pos_u64), got);
        return got;
    }
    return dz.backing->ReadAt(static_cast<off_t>(dz.payload_offset + pos_u64), _buf, to_read);
}

std::expected<size_t, Error> File::Write(const void *_buf, size_t _size)
{
    if( m_Mode != Mode::StagedWrite || m_StagingFD < 0 )
        return std::unexpected(Error{Error::POSIX, EBADF});
    if( _size == 0 )
        return 0;
    assert(_buf != nullptr);

    while( true ) {
        const ssize_t n = ::write(m_StagingFD, _buf, _size);
        if( n < 0 ) {
            if( errno == EINTR )
                continue;
            return std::unexpected(Error{Error::POSIX, errno});
        }
        m_Position += n;
        m_Size = std::max(m_Size, m_Position);
        return static_cast<size_t>(n);
    }
}

std::expected<uint64_t, Error> File::Seek(off_t _off, int _basis)
{
    if( m_Mode == Mode::DirectZipStore || m_Mode == Mode::DirectTar ) {
        int64_t target = 0;
        if( _basis == Seek_Set ) {
            target = static_cast<int64_t>(_off);
        }
        else if( _basis == Seek_Cur ) {
            if( __builtin_add_overflow(static_cast<int64_t>(m_Position), static_cast<int64_t>(_off), &target) )
                return std::unexpected(Error{Error::POSIX, EINVAL});
        }
        else if( _basis == Seek_End ) {
            if( __builtin_add_overflow(static_cast<int64_t>(m_Size), static_cast<int64_t>(_off), &target) )
                return std::unexpected(Error{Error::POSIX, EINVAL});
        }
        else {
            return std::unexpected(Error{Error::POSIX, EINVAL});
        }

        if( target < 0 || target > std::numeric_limits<ssize_t>::max() )
            return std::unexpected(Error{Error::POSIX, EINVAL});
        if( m_Mode == Mode::DirectZipStore && m_DirectZip ) {
            if( target == 0 ) {
                m_DirectZip->running_crc = ::crc32(0u, Z_NULL, 0);
                m_DirectZip->seq_crc_valid = true;
            }
            else if( target != static_cast<int64_t>(m_Position) ) {
                m_DirectZip->seq_crc_valid = false;
            }
        }
        m_Position = static_cast<ssize_t>(target);
        return static_cast<uint64_t>(m_Position);
    }

    if( (m_Mode != Mode::StagedRead && m_Mode != Mode::StagedWrite) || m_StagingFD < 0 )
        return std::unexpected(Error{Error::POSIX, ENOTSUP});

    int whence = SEEK_SET;
    if( _basis == Seek_Set )
        whence = SEEK_SET;
    else if( _basis == Seek_Cur )
        whence = SEEK_CUR;
    else if( _basis == Seek_End )
        whence = SEEK_END;
    else
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const off_t pos = ::lseek(m_StagingFD, _off, whence);
    if( pos < 0 )
        return std::unexpected(Error{Error::POSIX, errno});

    m_Position = static_cast<ssize_t>(pos);
    return static_cast<uint64_t>(pos);
}

unsigned File::XAttrCount() const
{
    return static_cast<unsigned>(m_EA.size());
}

void File::XAttrIterateNames(const XAttrIterateNamesCallback &_handler) const
{
    if( !_handler || m_EA.empty() )
        return;

    for( auto &i : m_EA )
        if( !_handler(i.name) )
            break;
}

std::expected<size_t, Error> File::XAttrGet(const std::string_view _xattr_name, void *_buffer, size_t _buf_size) const
{
    if( !IsOpened() || _xattr_name.empty() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    for( auto &i : m_EA )
        if( _xattr_name == i.name ) {
            if( _buffer == nullptr )
                return i.data_sz;

            const size_t sz = std::min(i.data_sz, static_cast<uint32_t>(_buf_size));
            std::memcpy(_buffer, i.data, sz);
            return sz;
        }

    return std::unexpected(Error{Error::POSIX, ENOATTR});
}

} // namespace nc::vfs::arc
