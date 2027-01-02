// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "ParallelZipWriter.h"
#include <Base/algo.h>
#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <libdeflate.h>
#include <limits>
#include <zlib.h>
#include <zstd.h>

namespace nc::ops {

namespace {
namespace parallel_zip_detail {

constexpr uint32_t kSigLFH = 0x04034b50u;
constexpr uint32_t kSigDataDesc = 0x08074b50u;
constexpr uint32_t kSigCD = 0x02014b50u;
constexpr uint32_t kSigZip64EOCD = 0x06064b50u;
constexpr uint32_t kSigZip64Locator = 0x07064b50u;
constexpr uint32_t kSigEOCD = 0x06054b50u;

constexpr uint16_t kFlagDataDesc = 0x0008u;
constexpr uint16_t kFlagUTF8 = 0x0800u;

constexpr uint16_t kMethodStore = 0u;
constexpr uint16_t kMethodDeflate = 8u;
constexpr uint16_t kMethodZstd = 93u;

constexpr uint16_t kExtraZip64 = 0x0001u;
constexpr uint16_t kExtraExtTime = 0x5455u;

constexpr uint16_t kMaxU16 = 0xFFFFu;
constexpr uint32_t kMaxU32 = 0xFFFFFFFFu;

constexpr size_t kWriteBufferSize = size_t{1024} * 1024;
constexpr size_t kStreamChunkSize = size_t{1024} * 1024;

void AppendU16(std::vector<uint8_t> &_out, const uint16_t _v)
{
    _out.push_back(static_cast<uint8_t>(_v & 0xFFu));
    _out.push_back(static_cast<uint8_t>((_v >> 8u) & 0xFFu));
}

void AppendU32(std::vector<uint8_t> &_out, const uint32_t _v)
{
    _out.push_back(static_cast<uint8_t>(_v & 0xFFu));
    _out.push_back(static_cast<uint8_t>((_v >> 8u) & 0xFFu));
    _out.push_back(static_cast<uint8_t>((_v >> 16u) & 0xFFu));
    _out.push_back(static_cast<uint8_t>((_v >> 24u) & 0xFFu));
}

void AppendU64(std::vector<uint8_t> &_out, const uint64_t _v)
{
    AppendU32(_out, static_cast<uint32_t>(_v & 0xFFFFFFFFu));
    AppendU32(_out, static_cast<uint32_t>((_v >> 32u) & 0xFFFFFFFFu));
}

void TimeToDos(const time_t _t, uint16_t &_dos_time, uint16_t &_dos_date) noexcept
{
    struct tm tm_buf{};
    if( localtime_r(&_t, &tm_buf) == nullptr ) {
        _dos_time = 0;
        _dos_date = (1u << 5u) | 1u;
        return;
    }
    const int year = std::clamp(tm_buf.tm_year + 1900, 1980, 2107) - 1980;
    const int month = std::clamp(tm_buf.tm_mon + 1, 1, 12);
    const int day = std::clamp(tm_buf.tm_mday, 1, 31);
    const int hour = std::clamp(tm_buf.tm_hour, 0, 23);
    const int min = std::clamp(tm_buf.tm_min, 0, 59);
    const int sec = std::clamp(tm_buf.tm_sec, 0, 59) / 2;

    _dos_date = static_cast<uint16_t>((year << 9) | (month << 5) | day);
    _dos_time = static_cast<uint16_t>((hour << 11) | (min << 5) | sec);
}

std::vector<uint8_t> BuildExtTimeExtra(const time_t _mtime)
{
    std::vector<uint8_t> extra;
    if( _mtime < 0 || static_cast<uint64_t>(_mtime) > std::numeric_limits<uint32_t>::max() )
        return extra;
    extra.reserve(9);
    AppendU16(extra, kExtraExtTime);
    AppendU16(extra, 5);
    extra.push_back(0x01u); // mtime flag
    AppendU32(extra, static_cast<uint32_t>(_mtime));
    return extra;
}

uint32_t ComputeCrc32(uint32_t _init, const uint8_t *_data, size_t _len) noexcept
{
    uLong crc = _init;
    constexpr size_t kStep = size_t{1} << 30;
    while( _len > 0 ) {
        const size_t n = std::min(_len, kStep);
        crc = ::crc32(crc, _data, static_cast<uInt>(n));
        _data += n;
        _len -= n;
    }
    return static_cast<uint32_t>(crc);
}

uint32_t ExternalAttrsForMeta(const ParallelZipWriter::EntryMetadata &_meta) noexcept
{
    mode_t mode = _meta.mode;
    if( _meta.is_dir )
        mode = (mode & ~S_IFMT) | S_IFDIR;
    else if( _meta.is_symlink )
        mode = (mode & ~S_IFMT) | S_IFLNK;
    else if( (mode & S_IFMT) == 0 )
        mode |= S_IFREG;
    return (static_cast<uint32_t>(mode) << 16u) | (_meta.is_dir ? 0x10u : 0u);
}

uint16_t VersionNeededForEntry(const uint16_t _method, const bool _needs_zip64) noexcept
{
    if( _method == kMethodZstd )
        return 63u;
    if( _needs_zip64 )
        return 45u;
    return 20u;
}

std::expected<size_t, Error>
ReadFullChunk(const ParallelZipWriter::ChunkReader &_read_chunk, uint8_t *_dst, const size_t _target)
{
    size_t got = 0;
    while( got < _target ) {
        const auto rc = _read_chunk(_dst + got, _target - got);
        if( !rc )
            return std::unexpected(rc.error());
        if( *rc == 0 )
            break;
        got += *rc;
    }
    return got;
}

} // namespace parallel_zip_detail
} // namespace

struct ParallelZipWriter::BufferedOutput {
    VFSFile &file;
    const CancelCheck &cancel_check;
    std::vector<uint8_t> buf;
    size_t used = 0;
    uint64_t written = 0;

    BufferedOutput(VFSFile &_file, const CancelCheck &_cancel)
        : file(_file), cancel_check(_cancel), buf(parallel_zip_detail::kWriteBufferSize)
    {
    }

    [[nodiscard]] std::expected<void, Error> Write(const void *_data, const size_t _len)
    {
        if( cancel_check && cancel_check() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        if( _len == 0 )
            return {};

        const auto *ptr = static_cast<const uint8_t *>(_data);
        if( _len <= buf.size() - used ) {
            std::memcpy(buf.data() + used, ptr, _len);
            used += _len;
            written += _len;
            return {};
        }

        if( used > 0 ) {
            if( const auto rc = Flush(); !rc )
                return rc;
        }

        if( _len < buf.size() ) {
            std::memcpy(buf.data(), ptr, _len);
            used = _len;
            written += _len;
            return {};
        }

        if( const auto rc = WriteDirect(ptr, _len); !rc )
            return rc;
        written += _len;
        return {};
    }

    [[nodiscard]] std::expected<void, Error> Flush()
    {
        if( used == 0 )
            return {};
        if( const auto rc = WriteDirect(buf.data(), used); !rc )
            return rc;
        used = 0;
        return {};
    }

    [[nodiscard]] uint64_t Tell() const noexcept { return written; }

private:
    [[nodiscard]] std::expected<void, Error> WriteDirect(const uint8_t *_ptr, size_t _remaining)
    {
        while( _remaining > 0 ) {
            if( cancel_check && cancel_check() )
                return std::unexpected(Error{Error::POSIX, ECANCELED});
            const auto rc = file.Write(_ptr, _remaining);
            if( !rc )
                return std::unexpected(rc.error());
            if( *rc == 0 )
                return std::unexpected(Error{Error::POSIX, EIO});
            _ptr += *rc;
            _remaining -= *rc;
        }
        return {};
    }
};

struct ParallelZipWriter::WorkerCompressors {
    libdeflate_compressor *deflate = nullptr;
    ZSTD_CCtx *zstd = nullptr;
    z_stream zs{};
    bool zs_init = false;
    int deflate_level = 6;
    int zlib_level = 6;

    WorkerCompressors(const int _deflate_level, const int _zlib_level) noexcept
        : deflate_level(_deflate_level), zlib_level(_zlib_level)
    {
    }

    ~WorkerCompressors()
    {
        if( deflate != nullptr )
            libdeflate_free_compressor(deflate);
        if( zstd != nullptr )
            ZSTD_freeCCtx(zstd);
        if( zs_init )
            deflateEnd(&zs);
    }

    WorkerCompressors(const WorkerCompressors &) = delete;
    WorkerCompressors &operator=(const WorkerCompressors &) = delete;

    libdeflate_compressor *EnsureDeflate() noexcept
    {
        if( deflate == nullptr )
            deflate = libdeflate_alloc_compressor(deflate_level);
        return deflate;
    }

    ZSTD_CCtx *EnsureZstd() noexcept
    {
        if( zstd == nullptr )
            zstd = ZSTD_createCCtx();
        return zstd;
    }

    z_stream *EnsureZlibStream() noexcept
    {
        if( !zs_init ) {
            if( deflateInit2(&zs, zlib_level, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY) != Z_OK )
                return nullptr;
            zs_init = true;
        }
        return &zs;
    }
};

bool ParallelZipWriter::ShouldAutoStore(const std::string_view _path) noexcept
{
    const size_t slash = _path.rfind('/');
    const std::string_view name = (slash == std::string_view::npos) ? _path : _path.substr(slash + 1);
    const size_t dot = name.rfind('.');
    if( dot == std::string_view::npos || dot == 0 || dot + 1 >= name.size() )
        return false;
    const std::string_view raw_ext = name.substr(dot + 1);
    if( raw_ext.size() > 8 )
        return false;

    char lower[8];
    for( size_t i = 0; i < raw_ext.size(); ++i ) {
        const unsigned char c = static_cast<unsigned char>(raw_ext[i]);
        lower[i] = static_cast<char>((c >= 'A' && c <= 'Z') ? (c - 'A' + 'a') : c);
    }
    const std::string_view ext{lower, raw_ext.size()};

    // Strictly binary already-compressed media & archive formats (deliberately excludes ambiguous
    // extensions such as .ts [TypeScript], .avi, .dmg, .pkg, .pdf).
    static constexpr std::array<std::string_view, 40> kAutoStoreExts = {
        "7z",   "aac",  "apk", "avif", "br",   "bz2",  "docx", "epub",  "flac", "gif", "gz",  "heic", "heif", "ipa",
        "jpeg", "jpg",  "jxl", "lz4",  "m4a",  "m4v",  "mkv",  "mov",   "mp3",  "mp4", "ogg", "opus", "png",  "pptx",
        "rar",  "tbz2", "tgz", "txz",  "tzst", "webm", "webp", "woff2", "xlsx", "xz",  "zip", "zst",
    };
    static_assert(std::is_sorted(kAutoStoreExts.begin(), kAutoStoreExts.end()));
    return std::binary_search(kAutoStoreExts.begin(), kAutoStoreExts.end(), ext);
}

int ParallelZipWriter::LibdeflateLevel(const int _user_level) noexcept
{
    constexpr int kMap[9] = {1, 2, 3, 4, 5, 6, 7, 9, 12};
    return kMap[std::clamp(_user_level, 1, 9) - 1];
}

int ParallelZipWriter::NativeZstdLevel(const int _user_level) noexcept
{
    constexpr int kMap[9] = {1, 2, 3, 4, 5, 6, 9, 12, 16};
    return kMap[std::clamp(_user_level, 1, 9) - 1];
}

ParallelZipWriter::ParallelZipWriter(VFSFile &_target_file,
                                     const CompressionMethod _method,
                                     const int _level,
                                     const unsigned _worker_count,
                                     CancelCheck _cancel_check,
                                     BytesProcessedCallback _on_bytes_processed)
    : m_Method(_method), m_Level(std::clamp(_level, 1, 9)),
      m_WorkerCount(_worker_count >= 2 ? std::min(_worker_count, 12u) : 0u), m_CancelCheck(std::move(_cancel_check)),
      m_OnBytesProcessed(std::move(_on_bytes_processed)),
      m_Out(std::make_unique<BufferedOutput>(_target_file, m_CancelCheck))
{
    if( m_WorkerCount >= 2 )
        StartThreads();
    else
        m_InlineCompressors = std::make_unique<WorkerCompressors>(LibdeflateLevel(m_Level), m_Level);
}

ParallelZipWriter::~ParallelZipWriter()
{
    Abort();
}

void ParallelZipWriter::SetZip64ThresholdForTesting(const uint64_t _threshold) noexcept
{
    m_Zip64Limit = std::max<uint64_t>(_threshold, 64ULL);
}

void ParallelZipWriter::StartThreads()
{
    m_ThreadsStarted = true;
    m_Workers.reserve(m_WorkerCount);
    for( unsigned i = 0; i < m_WorkerCount; ++i )
        m_Workers.emplace_back([this] { WorkerLoop(); });
    m_WriterThread = std::thread([this] { WriterLoop(); });
}

void ParallelZipWriter::JoinThreads() noexcept
{
    if( !m_ThreadsStarted )
        return;
    for( auto &w : m_Workers ) {
        if( w.joinable() )
            w.join();
    }
    m_Workers.clear();
    if( m_WriterThread.joinable() )
        m_WriterThread.join();
    m_ThreadsStarted = false;
}

void ParallelZipWriter::Abort() noexcept
{
    {
        const std::lock_guard<std::mutex> lock(m_Mutex);
        m_Abort.store(true, std::memory_order_release);
        m_BlockAbort = true;
        m_FinishRequested = true;
        m_FileTasks.clear();
        m_BlockTasks.clear();
    }
    m_WorkCV.notify_all();
    m_SpaceCV.notify_all();
    m_WriteCV.notify_all();
    JoinThreads();
    {
        const std::lock_guard<std::mutex> lock(m_Mutex);
        m_CompletedFiles.clear();
        m_CompletedBlocks.clear();
    }
}

void ParallelZipWriter::SetFatalError(Error _err)
{
    {
        const std::lock_guard<std::mutex> lock(m_Mutex);
        if( !m_FatalError )
            m_FatalError = std::move(_err);
        m_Abort.store(true, std::memory_order_release);
        m_BlockAbort = true;
    }
    m_WorkCV.notify_all();
    m_SpaceCV.notify_all();
    m_WriteCV.notify_all();
}

std::optional<Error> ParallelZipWriter::CheckAbortOrError()
{
    if( m_CancelCheck && m_CancelCheck() ) {
        SetFatalError(Error{Error::POSIX, ECANCELED});
        return Error{Error::POSIX, ECANCELED};
    }
    const std::lock_guard<std::mutex> lock(m_Mutex);
    if( m_FatalError )
        return *m_FatalError;
    if( m_Abort.load(std::memory_order_acquire) )
        return Error{Error::POSIX, ECANCELED};
    return std::nullopt;
}

ParallelZipWriter::CompletedFile ParallelZipWriter::CompressInMemoryTask(FileTask &&_task,
                                                                         WorkerCompressors &_comp) const
{
    using namespace parallel_zip_detail;
    CompletedFile out;
    out.seq = _task.seq;
    out.meta = std::move(_task.meta);
    out.uncomp_size = _task.payload.size();
    out.report_bytes = _task.report_bytes;
    out.reserved_bytes = _task.reserved_bytes;

    if( _task.payload.empty() ) {
        out.method = kMethodStore;
        out.crc32 = 0;
        return out;
    }

    out.crc32 = ComputeCrc32(0u, _task.payload.data(), _task.payload.size());

    const bool try_compress = _task.allow_compress && m_Method != CompressionMethod::store &&
                              _task.payload.size() > 1 && !ShouldAutoStore(out.meta.zip_path);

    if( try_compress && m_Method == CompressionMethod::deflate ) {
        libdeflate_compressor *const c = _comp.EnsureDeflate();
        if( c == nullptr ) {
            out.error = Error{Error::POSIX, ENOMEM};
            return out;
        }
        // Only accept compressed output strictly smaller than raw input (fall back to STORE otherwise).
        std::vector<uint8_t> comp(_task.payload.size() - 1);
        const size_t comp_sz =
            libdeflate_deflate_compress(c, _task.payload.data(), _task.payload.size(), comp.data(), comp.size());
        if( comp_sz > 0 && comp_sz < _task.payload.size() ) {
            comp.resize(comp_sz);
            out.method = kMethodDeflate;
            out.comp_payload = std::move(comp);
            return out;
        }
    }
    else if( try_compress && m_Method == CompressionMethod::zstd ) {
        ZSTD_CCtx *const cctx = _comp.EnsureZstd();
        if( cctx == nullptr ) {
            out.error = Error{Error::POSIX, ENOMEM};
            return out;
        }
        const int zstd_level = NativeZstdLevel(m_Level);
        std::vector<uint8_t> comp(ZSTD_compressBound(_task.payload.size()));
        const size_t rc =
            ZSTD_compressCCtx(cctx, comp.data(), comp.size(), _task.payload.data(), _task.payload.size(), zstd_level);
        if( ZSTD_isError(rc) ) {
            out.error = Error{Error::POSIX, EIO};
            return out;
        }
        if( rc < _task.payload.size() ) {
            comp.resize(rc);
            out.method = kMethodZstd;
            out.comp_payload = std::move(comp);
            return out;
        }
    }

    out.method = kMethodStore;
    out.comp_payload = std::move(_task.payload);
    return out;
}

void ParallelZipWriter::WorkerLoop()
{
    using namespace parallel_zip_detail;
    WorkerCompressors comp(LibdeflateLevel(m_Level), m_Level);

    while( true ) {
        std::optional<FileTask> file_task;
        std::optional<DeflateBlockTask> block_task;

        {
            std::unique_lock<std::mutex> lock(m_Mutex);
            m_WorkCV.wait(lock, [&] {
                if( m_Abort.load(std::memory_order_acquire) )
                    return true;
                if( !m_BlockAbort && !m_BlockTasks.empty() )
                    return true;
                if( !m_FileTasks.empty() )
                    return true;
                return m_FinishRequested;
            });

            if( m_Abort.load(std::memory_order_acquire) )
                return;

            if( !m_BlockAbort && !m_BlockTasks.empty() ) {
                block_task = std::move(m_BlockTasks.front());
                m_BlockTasks.pop_front();
                ++m_ActiveBlockWorkers;
            }
            else if( !m_FileTasks.empty() ) {
                file_task = std::move(m_FileTasks.front());
                m_FileTasks.pop_front();
            }
            else if( m_FinishRequested ) {
                return;
            }
        }

        if( file_task ) {
            CompletedFile completed = CompressInMemoryTask(std::move(*file_task), comp);
            if( completed.error ) {
                SetFatalError(*completed.error);
                return;
            }
            {
                const std::lock_guard<std::mutex> lock(m_Mutex);
                if( m_Abort.load(std::memory_order_acquire) )
                    return;
                const uint64_t seq = completed.seq;
                m_CompletedFiles.emplace(seq, std::move(completed));
            }
            m_WriteCV.notify_all();
        }
        else if( block_task ) {
            DeflateBlockResult res;
            res.block_index = block_task->block_index;
            res.uncomp_size = block_task->data.size();
            res.crc32 =
                block_task->data.empty() ? 0u : ComputeCrc32(0u, block_task->data.data(), block_task->data.size());

            z_stream *const zs = comp.EnsureZlibStream();
            if( zs == nullptr ) {
                res.error = Error{Error::POSIX, ENOMEM};
            }
            else if( deflateReset(zs) != Z_OK ||
                     (!block_task->dict.empty() &&
                      deflateSetDictionary(zs, block_task->dict.data(), static_cast<uInt>(block_task->dict.size())) !=
                          Z_OK) ) {
                res.error = Error{Error::POSIX, EIO};
            }
            else {
                const size_t bound =
                    static_cast<size_t>(deflateBound(zs, static_cast<uLong>(block_task->data.size()))) + 32;
                std::vector<uint8_t> out(bound);
                zs->next_in = block_task->data.empty() ? nullptr : block_task->data.data();
                zs->avail_in = static_cast<uInt>(block_task->data.size());
                size_t out_pos = 0;
                const int flush = block_task->is_last ? Z_FINISH : Z_SYNC_FLUSH;
                while( true ) {
                    if( out_pos == out.size() )
                        out.resize(out.size() + std::max<size_t>(65536, out.size() / 2));
                    const size_t avail = std::min<size_t>(out.size() - out_pos, std::numeric_limits<uInt>::max());
                    zs->next_out = out.data() + out_pos;
                    zs->avail_out = static_cast<uInt>(avail);
                    const int zrc = deflate(zs, flush);
                    out_pos += avail - zs->avail_out;
                    if( block_task->is_last ) {
                        if( zrc == Z_STREAM_END )
                            break;
                        if( (zrc != Z_OK && zrc != Z_BUF_ERROR) || (zrc == Z_BUF_ERROR && zs->avail_out > 0) ) {
                            res.error = Error{Error::POSIX, EIO};
                            break;
                        }
                    }
                    else {
                        if( zrc != Z_OK && zrc != Z_BUF_ERROR ) {
                            res.error = Error{Error::POSIX, EIO};
                            break;
                        }
                        if( zs->avail_in == 0 && zs->avail_out > 0 )
                            break;
                    }
                }
                if( !res.error ) {
                    out.resize(out_pos);
                    res.compressed = std::move(out);
                }
            }

            {
                const std::lock_guard<std::mutex> lock(m_Mutex);
                --m_ActiveBlockWorkers;
                if( !m_Abort.load(std::memory_order_acquire) && !m_BlockAbort )
                    m_CompletedBlocks.emplace(res.block_index, std::move(res));
            }
            m_WriteCV.notify_all();
        }
    }
}

void ParallelZipWriter::WriterLoop()
{
    while( true ) {
        CompletedFile item;
        {
            std::unique_lock<std::mutex> lock(m_Mutex);
            m_WriteCV.wait(lock, [&] {
                if( m_Abort.load(std::memory_order_acquire) )
                    return true;
                if( m_CompletedFiles.find(m_NextWrittenSeq) != m_CompletedFiles.end() )
                    return true;
                return m_FinishRequested && m_NextWrittenSeq == m_NextSubmitSeq;
            });

            if( m_Abort.load(std::memory_order_acquire) )
                return;

            const auto it = m_CompletedFiles.find(m_NextWrittenSeq);
            if( it == m_CompletedFiles.end() ) {
                if( m_FinishRequested && m_NextWrittenSeq == m_NextSubmitSeq )
                    return;
                continue;
            }
            item = std::move(it->second);
            m_CompletedFiles.erase(it);
        }

        const auto rc = WriteCompletedFile(item);
        if( !rc ) {
            SetFatalError(rc.error());
            return;
        }

        if( item.report_bytes && item.uncomp_size > 0 && m_OnBytesProcessed )
            m_OnBytesProcessed(item.uncomp_size);

        {
            const std::lock_guard<std::mutex> lock(m_Mutex);
            m_InflightBytes = (m_InflightBytes >= item.reserved_bytes) ? (m_InflightBytes - item.reserved_bytes) : 0;
            if( m_InflightItems > 0 )
                --m_InflightItems;
            ++m_NextWrittenSeq;
        }
        m_SpaceCV.notify_all();
        m_WriteCV.notify_all();
    }
}

std::expected<void, Error> ParallelZipWriter::WriteLocalFileHeader(const uint16_t _version_needed,
                                                                   const uint16_t _gp_flags,
                                                                   const uint16_t _method,
                                                                   const uint16_t _dos_time,
                                                                   const uint16_t _dos_date,
                                                                   const uint32_t _crc32,
                                                                   const uint64_t _comp_size,
                                                                   const uint64_t _uncomp_size,
                                                                   const bool _zip64_dd,
                                                                   const std::string_view _filename,
                                                                   const std::vector<uint8_t> &_base_extra)
{
    using namespace parallel_zip_detail;
    if( _filename.size() > kMaxU16 )
        return std::unexpected(Error{Error::POSIX, ENAMETOOLONG});

    const bool use_dd = (_gp_flags & kFlagDataDesc) != 0;
    const bool need_zip64_lfh = use_dd ? _zip64_dd : (_comp_size >= m_Zip64Limit || _uncomp_size >= m_Zip64Limit);
    const uint16_t eff_version = need_zip64_lfh ? std::max<uint16_t>(_version_needed, 45u) : _version_needed;

    m_ExtraScratch.assign(_base_extra.begin(), _base_extra.end());
    if( need_zip64_lfh ) {
        // APPNOTE 4.5.3: Local File Header ZIP64 extra MUST carry both original and compressed sizes.
        // For streamed Data Descriptor entries, both sizes are zero in LFH and carried in the 24-byte DD.
        AppendU16(m_ExtraScratch, kExtraZip64);
        AppendU16(m_ExtraScratch, 16);
        AppendU64(m_ExtraScratch, use_dd ? 0ULL : _uncomp_size);
        AppendU64(m_ExtraScratch, use_dd ? 0ULL : _comp_size);
    }

    if( m_ExtraScratch.size() > kMaxU16 )
        return std::unexpected(Error{Error::POSIX, EOVERFLOW});

    m_HdrScratch.clear();
    m_HdrScratch.reserve(30 + _filename.size() + m_ExtraScratch.size());
    AppendU32(m_HdrScratch, kSigLFH);
    AppendU16(m_HdrScratch, eff_version);
    AppendU16(m_HdrScratch, _gp_flags);
    AppendU16(m_HdrScratch, _method);
    AppendU16(m_HdrScratch, _dos_time);
    AppendU16(m_HdrScratch, _dos_date);
    uint32_t lfh_comp = 0;
    uint32_t lfh_uncomp = 0;
    if( !use_dd ) {
        lfh_comp = need_zip64_lfh ? kMaxU32 : static_cast<uint32_t>(_comp_size);
        lfh_uncomp = need_zip64_lfh ? kMaxU32 : static_cast<uint32_t>(_uncomp_size);
    }
    AppendU32(m_HdrScratch, use_dd ? 0u : _crc32);
    AppendU32(m_HdrScratch, lfh_comp);
    AppendU32(m_HdrScratch, lfh_uncomp);
    AppendU16(m_HdrScratch, static_cast<uint16_t>(_filename.size()));
    AppendU16(m_HdrScratch, static_cast<uint16_t>(m_ExtraScratch.size()));
    m_HdrScratch.insert(m_HdrScratch.end(), _filename.begin(), _filename.end());
    m_HdrScratch.insert(m_HdrScratch.end(), m_ExtraScratch.begin(), m_ExtraScratch.end());
    return m_Out->Write(m_HdrScratch.data(), m_HdrScratch.size());
}

std::expected<void, Error> ParallelZipWriter::WriteCompletedFile(const CompletedFile &_item)
{
    using namespace parallel_zip_detail;
    const uint64_t lfh_offset = m_Out->Tell();
    const uint64_t comp_size = _item.comp_payload.size();
    const uint64_t uncomp_size = _item.uncomp_size;
    const bool need_zip64 = (comp_size >= m_Zip64Limit || uncomp_size >= m_Zip64Limit || lfh_offset >= m_Zip64Limit);
    const uint16_t ver_needed = VersionNeededForEntry(_item.method, need_zip64);

    uint16_t dos_time = 0;
    uint16_t dos_date = 0;
    TimeToDos(_item.meta.mtime, dos_time, dos_date);
    std::vector<uint8_t> base_extra = BuildExtTimeExtra(_item.meta.mtime);

    if( const auto rc = WriteLocalFileHeader(ver_needed,
                                             kFlagUTF8,
                                             _item.method,
                                             dos_time,
                                             dos_date,
                                             _item.crc32,
                                             comp_size,
                                             uncomp_size,
                                             /*_zip64_dd=*/false,
                                             _item.meta.zip_path,
                                             base_extra);
        !rc ) {
        return rc;
    }

    if( !_item.comp_payload.empty() ) {
        if( const auto rc = m_Out->Write(_item.comp_payload.data(), _item.comp_payload.size()); !rc )
            return rc;
    }

    m_CDRecords.push_back(CDRecord{
        .version_made_by = static_cast<uint16_t>((3u << 8u) | ver_needed),
        .version_needed = ver_needed,
        .gp_flags = kFlagUTF8,
        .method = _item.method,
        .dos_time = dos_time,
        .dos_date = dos_date,
        .crc32 = _item.crc32,
        .comp_size = comp_size,
        .uncomp_size = uncomp_size,
        .external_attr = ExternalAttrsForMeta(_item.meta),
        .local_header_offset = lfh_offset,
        .filename = _item.meta.zip_path,
        .base_extra = std::move(base_extra),
    });
    return {};
}

std::expected<void, Error> ParallelZipWriter::DrainPipeline()
{
    if( !m_ThreadsStarted )
        return {};
    std::unique_lock<std::mutex> lock(m_Mutex);
    while( true ) {
        if( m_FatalError )
            return std::unexpected(*m_FatalError);
        if( m_Abort.load(std::memory_order_acquire) )
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        if( m_NextWrittenSeq == m_NextSubmitSeq )
            return {};
        m_WriteCV.wait_for(lock, std::chrono::milliseconds(50), [&] {
            return m_Abort.load(std::memory_order_acquire) || m_NextWrittenSeq == m_NextSubmitSeq;
        });
        if( m_CancelCheck && m_CancelCheck() ) {
            if( !m_FatalError )
                m_FatalError = Error{Error::POSIX, ECANCELED};
            m_Abort.store(true, std::memory_order_release);
            m_BlockAbort = true;
            lock.unlock();
            m_WorkCV.notify_all();
            m_SpaceCV.notify_all();
            m_WriteCV.notify_all();
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        }
    }
}

std::expected<void, Error> ParallelZipWriter::AddInMemoryEntry(EntryMetadata _meta,
                                                               std::vector<uint8_t> _payload,
                                                               const bool _allow_compress,
                                                               const bool _report_bytes)
{
    if( m_Finished )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( _meta.zip_path.size() > parallel_zip_detail::kMaxU16 )
        return std::unexpected(Error{Error::POSIX, ENAMETOOLONG});
    if( const auto err = CheckAbortOrError() )
        return std::unexpected(*err);

    if( !m_ThreadsStarted ) {
        FileTask task;
        task.seq = m_NextSubmitSeq++;
        task.meta = std::move(_meta);
        task.payload = std::move(_payload);
        task.allow_compress = _allow_compress;
        task.report_bytes = _report_bytes;
        CompletedFile completed = CompressInMemoryTask(std::move(task), *m_InlineCompressors);
        if( completed.error ) {
            SetFatalError(*completed.error);
            return std::unexpected(*completed.error);
        }
        if( const auto rc = WriteCompletedFile(completed); !rc ) {
            SetFatalError(rc.error());
            return rc;
        }
        if( completed.report_bytes && completed.uncomp_size > 0 && m_OnBytesProcessed )
            m_OnBytesProcessed(completed.uncomp_size);
        ++m_NextWrittenSeq;
        return {};
    }

    const size_t reserved = std::max<size_t>(_payload.size(), 4096);
    {
        std::unique_lock<std::mutex> lock(m_Mutex);
        while( true ) {
            if( m_FatalError )
                return std::unexpected(*m_FatalError);
            if( m_Abort.load(std::memory_order_acquire) )
                return std::unexpected(Error{Error::POSIX, ECANCELED});
            const bool have_room = (m_InflightItems == 0) || (m_InflightBytes + reserved <= kMaxInflightBytes &&
                                                              m_InflightItems < kMaxInflightItems);
            if( have_room )
                break;
            m_SpaceCV.wait_for(lock, std::chrono::milliseconds(50), [&] {
                return m_Abort.load(std::memory_order_acquire) || m_InflightItems == 0 ||
                       (m_InflightBytes + reserved <= kMaxInflightBytes && m_InflightItems < kMaxInflightItems);
            });
            if( m_CancelCheck && m_CancelCheck() ) {
                if( !m_FatalError )
                    m_FatalError = Error{Error::POSIX, ECANCELED};
                m_Abort.store(true, std::memory_order_release);
                m_BlockAbort = true;
                lock.unlock();
                m_WorkCV.notify_all();
                m_SpaceCV.notify_all();
                m_WriteCV.notify_all();
                return std::unexpected(Error{Error::POSIX, ECANCELED});
            }
        }

        FileTask task;
        task.seq = m_NextSubmitSeq++;
        task.meta = std::move(_meta);
        task.payload = std::move(_payload);
        task.allow_compress = _allow_compress;
        task.report_bytes = _report_bytes;
        task.reserved_bytes = reserved;
        m_InflightBytes += reserved;
        ++m_InflightItems;
        m_FileTasks.push_back(std::move(task));
    }
    m_WorkCV.notify_one();
    return {};
}

std::expected<void, Error> ParallelZipWriter::AddStreamedFile(EntryMetadata _meta,
                                                              const uint64_t _estimated_size,
                                                              const std::optional<uint64_t> _exact_size,
                                                              const ChunkReader &_read_chunk)
{
    if( m_Finished )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( _meta.zip_path.size() > parallel_zip_detail::kMaxU16 )
        return std::unexpected(Error{Error::POSIX, ENAMETOOLONG});
    if( const auto err = CheckAbortOrError() )
        return std::unexpected(*err);
    if( const auto rc = DrainPipeline(); !rc )
        return rc;

    // Leave a 4 MiB margin below the 32-bit threshold so worst-case incompressible expansion
    // cannot overflow a 32-bit Data Descriptor. Also enable ZIP64 DD whenever source size is
    // not guaranteed exact (non-native VFS streams can exceed 4 GiB even if stat.size is small).
    const uint64_t dd_limit = (m_Zip64Limit > (4ULL << 20)) ? (m_Zip64Limit - (4ULL << 20)) : m_Zip64Limit;
    const bool zip64_dd = !_exact_size.has_value() || (_estimated_size >= dd_limit);

    const bool auto_store = (m_Method == CompressionMethod::store) || ShouldAutoStore(_meta.zip_path);
    if( auto_store )
        return StreamStore(_meta, zip64_dd, _read_chunk);
    if( m_Method == CompressionMethod::zstd )
        return StreamZstd(_meta, zip64_dd, _exact_size, _read_chunk);
    if( m_Method == CompressionMethod::deflate ) {
        if( m_ThreadsStarted && m_WorkerCount >= 2 )
            return StreamParallelDeflate(_meta, zip64_dd, _read_chunk);
        return StreamSerialDeflate(_meta, zip64_dd, _read_chunk);
    }
    return StreamStore(_meta, zip64_dd, _read_chunk);
}

std::expected<void, Error>
ParallelZipWriter::StreamStore(const EntryMetadata &_meta, const bool _zip64_dd, const ChunkReader &_read_chunk)
{
    using namespace parallel_zip_detail;
    const uint64_t lfh_offset = m_Out->Tell();
    const uint16_t gp_flags = static_cast<uint16_t>(kFlagUTF8 | kFlagDataDesc);
    const uint16_t init_ver = VersionNeededForEntry(kMethodStore, _zip64_dd);

    uint16_t dos_time = 0;
    uint16_t dos_date = 0;
    TimeToDos(_meta.mtime, dos_time, dos_date);
    std::vector<uint8_t> base_extra = BuildExtTimeExtra(_meta.mtime);

    if( const auto rc = WriteLocalFileHeader(
            init_ver, gp_flags, kMethodStore, dos_time, dos_date, 0, 0, 0, _zip64_dd, _meta.zip_path, base_extra);
        !rc ) {
        SetFatalError(rc.error());
        return rc;
    }

    std::vector<uint8_t> buf(kStreamChunkSize);
    uint32_t crc = 0;
    uint64_t total_bytes = 0;

    while( true ) {
        if( const auto err = CheckAbortOrError() )
            return std::unexpected(*err);
        const auto n_exp = _read_chunk(buf.data(), buf.size());
        if( !n_exp ) {
            SetFatalError(n_exp.error());
            return std::unexpected(n_exp.error());
        }
        if( *n_exp == 0 )
            break;
        crc = ComputeCrc32(crc, buf.data(), *n_exp);
        if( const auto rc = m_Out->Write(buf.data(), *n_exp); !rc ) {
            SetFatalError(rc.error());
            return rc;
        }
        total_bytes += *n_exp;
        if( m_OnBytesProcessed )
            m_OnBytesProcessed(*n_exp);
    }

    std::vector<uint8_t> dd;
    AppendU32(dd, kSigDataDesc);
    AppendU32(dd, crc);
    if( _zip64_dd ) {
        AppendU64(dd, total_bytes);
        AppendU64(dd, total_bytes);
    }
    else {
        if( total_bytes >= kMaxU32 ) {
            SetFatalError(Error{Error::POSIX, EOVERFLOW});
            return std::unexpected(Error{Error::POSIX, EOVERFLOW});
        }
        AppendU32(dd, static_cast<uint32_t>(total_bytes));
        AppendU32(dd, static_cast<uint32_t>(total_bytes));
    }
    if( const auto rc = m_Out->Write(dd.data(), dd.size()); !rc ) {
        SetFatalError(rc.error());
        return rc;
    }

    const bool cd_zip64 = (_zip64_dd || total_bytes >= m_Zip64Limit || lfh_offset >= m_Zip64Limit);
    const uint16_t final_ver = VersionNeededForEntry(kMethodStore, cd_zip64);
    m_CDRecords.push_back(CDRecord{
        .version_made_by = static_cast<uint16_t>((3u << 8u) | final_ver),
        .version_needed = final_ver,
        .gp_flags = gp_flags,
        .method = kMethodStore,
        .dos_time = dos_time,
        .dos_date = dos_date,
        .crc32 = crc,
        .comp_size = total_bytes,
        .uncomp_size = total_bytes,
        .external_attr = ExternalAttrsForMeta(_meta),
        .local_header_offset = lfh_offset,
        .force_zip64_sizes = _zip64_dd,
        .filename = _meta.zip_path,
        .base_extra = std::move(base_extra),
    });
    return {};
}

std::expected<void, Error>
ParallelZipWriter::StreamSerialDeflate(const EntryMetadata &_meta, const bool _zip64_dd, const ChunkReader &_read_chunk)
{
    using namespace parallel_zip_detail;
    const uint64_t lfh_offset = m_Out->Tell();
    const uint16_t gp_flags = static_cast<uint16_t>(kFlagUTF8 | kFlagDataDesc);
    const uint16_t init_ver = VersionNeededForEntry(kMethodDeflate, _zip64_dd);

    uint16_t dos_time = 0;
    uint16_t dos_date = 0;
    TimeToDos(_meta.mtime, dos_time, dos_date);
    std::vector<uint8_t> base_extra = BuildExtTimeExtra(_meta.mtime);

    if( const auto rc = WriteLocalFileHeader(
            init_ver, gp_flags, kMethodDeflate, dos_time, dos_date, 0, 0, 0, _zip64_dd, _meta.zip_path, base_extra);
        !rc ) {
        SetFatalError(rc.error());
        return rc;
    }

    z_stream *const zs = m_InlineCompressors->EnsureZlibStream();
    if( zs == nullptr || deflateReset(zs) != Z_OK ) {
        SetFatalError(Error{Error::POSIX, ENOMEM});
        return std::unexpected(Error{Error::POSIX, ENOMEM});
    }

    std::vector<uint8_t> in_buf(kStreamChunkSize);
    std::vector<uint8_t> out_buf(kStreamChunkSize);
    uint32_t crc = 0;
    uint64_t total_uncomp = 0;
    uint64_t total_comp = 0;
    bool eof = false;

    while( !eof ) {
        if( const auto err = CheckAbortOrError() )
            return std::unexpected(*err);
        const auto n_exp = _read_chunk(in_buf.data(), in_buf.size());
        if( !n_exp ) {
            SetFatalError(n_exp.error());
            return std::unexpected(n_exp.error());
        }
        const size_t n = *n_exp;
        if( n == 0 ) {
            eof = true;
        }
        else {
            crc = ComputeCrc32(crc, in_buf.data(), n);
            total_uncomp += n;
            if( m_OnBytesProcessed )
                m_OnBytesProcessed(n);
        }

        zs->next_in = in_buf.data();
        zs->avail_in = static_cast<uInt>(n);
        const int flush = eof ? Z_FINISH : Z_NO_FLUSH;
        while( true ) {
            zs->next_out = out_buf.data();
            zs->avail_out = static_cast<uInt>(out_buf.size());
            const int zrc = deflate(zs, flush);
            const size_t produced = out_buf.size() - zs->avail_out;
            if( (zrc != Z_OK && zrc != Z_STREAM_END && zrc != Z_BUF_ERROR) ||
                (eof && zrc == Z_BUF_ERROR && produced == 0) ) {
                SetFatalError(Error{Error::POSIX, EIO});
                return std::unexpected(Error{Error::POSIX, EIO});
            }
            if( produced > 0 ) {
                if( const auto rc = m_Out->Write(out_buf.data(), produced); !rc ) {
                    SetFatalError(rc.error());
                    return rc;
                }
                total_comp += produced;
            }
            if( zrc == Z_STREAM_END || (!eof && zs->avail_in == 0 && zs->avail_out > 0) )
                break;
        }
    }

    std::vector<uint8_t> dd;
    AppendU32(dd, kSigDataDesc);
    AppendU32(dd, crc);
    if( _zip64_dd ) {
        AppendU64(dd, total_comp);
        AppendU64(dd, total_uncomp);
    }
    else {
        if( total_comp >= kMaxU32 || total_uncomp >= kMaxU32 ) {
            SetFatalError(Error{Error::POSIX, EOVERFLOW});
            return std::unexpected(Error{Error::POSIX, EOVERFLOW});
        }
        AppendU32(dd, static_cast<uint32_t>(total_comp));
        AppendU32(dd, static_cast<uint32_t>(total_uncomp));
    }
    if( const auto rc = m_Out->Write(dd.data(), dd.size()); !rc ) {
        SetFatalError(rc.error());
        return rc;
    }

    const bool cd_zip64 =
        (_zip64_dd || total_comp >= m_Zip64Limit || total_uncomp >= m_Zip64Limit || lfh_offset >= m_Zip64Limit);
    const uint16_t final_ver = VersionNeededForEntry(kMethodDeflate, cd_zip64);
    m_CDRecords.push_back(CDRecord{
        .version_made_by = static_cast<uint16_t>((3u << 8u) | final_ver),
        .version_needed = final_ver,
        .gp_flags = gp_flags,
        .method = kMethodDeflate,
        .dos_time = dos_time,
        .dos_date = dos_date,
        .crc32 = crc,
        .comp_size = total_comp,
        .uncomp_size = total_uncomp,
        .external_attr = ExternalAttrsForMeta(_meta),
        .local_header_offset = lfh_offset,
        .force_zip64_sizes = _zip64_dd,
        .filename = _meta.zip_path,
        .base_extra = std::move(base_extra),
    });
    return {};
}

std::expected<void, Error> ParallelZipWriter::StreamParallelDeflate(const EntryMetadata &_meta,
                                                                    const bool _zip64_dd,
                                                                    const ChunkReader &_read_chunk)
{
    using namespace parallel_zip_detail;
    const uint64_t lfh_offset = m_Out->Tell();
    const uint16_t gp_flags = static_cast<uint16_t>(kFlagUTF8 | kFlagDataDesc);
    const uint16_t init_ver = VersionNeededForEntry(kMethodDeflate, _zip64_dd);

    uint16_t dos_time = 0;
    uint16_t dos_date = 0;
    TimeToDos(_meta.mtime, dos_time, dos_date);
    std::vector<uint8_t> base_extra = BuildExtTimeExtra(_meta.mtime);

    if( const auto rc = WriteLocalFileHeader(
            init_ver, gp_flags, kMethodDeflate, dos_time, dos_date, 0, 0, 0, _zip64_dd, _meta.zip_path, base_extra);
        !rc ) {
        SetFatalError(rc.error());
        return rc;
    }

    // Ensure all worker threads have stopped touching block state before returning on any path.
    const auto cleanup_blocks = at_scope_end([&] {
        std::unique_lock<std::mutex> lock(m_Mutex);
        m_BlockAbort = true;
        m_BlockTasks.clear();
        m_WorkCV.notify_all();
        m_WriteCV.wait(lock, [&] { return m_ActiveBlockWorkers == 0; });
        m_CompletedBlocks.clear();
        m_BlockAbort = false;
    });

    {
        const std::lock_guard<std::mutex> lock(m_Mutex);
        m_BlockAbort = false;
        m_BlockTasks.clear();
        m_CompletedBlocks.clear();
    }

    uint32_t total_crc = 0;
    uint64_t total_uncomp = 0;
    uint64_t total_comp = 0;
    uint64_t next_submit_block = 0;
    uint64_t next_write_block = 0;
    const size_t max_inflight_blocks = std::max<size_t>(4, static_cast<size_t>(m_WorkerCount) * 2);

    const auto drain_ready_blocks = [&](const bool _wait_for_one) -> std::expected<void, Error> {
        bool drained_any = false;
        while( next_write_block < next_submit_block ) {
            std::optional<DeflateBlockResult> ready;
            {
                std::unique_lock<std::mutex> lock(m_Mutex);
                if( _wait_for_one && !drained_any &&
                    m_CompletedBlocks.find(next_write_block) == m_CompletedBlocks.end() ) {
                    m_WriteCV.wait_for(lock, std::chrono::milliseconds(50), [&] {
                        return m_Abort.load(std::memory_order_acquire) ||
                               m_CompletedBlocks.find(next_write_block) != m_CompletedBlocks.end();
                    });
                }
                if( m_FatalError )
                    return std::unexpected(*m_FatalError);
                if( m_Abort.load(std::memory_order_acquire) )
                    return std::unexpected(Error{Error::POSIX, ECANCELED});
                const auto it = m_CompletedBlocks.find(next_write_block);
                if( it == m_CompletedBlocks.end() )
                    break;
                ready = std::move(it->second);
                m_CompletedBlocks.erase(it);
            }

            if( ready->error ) {
                SetFatalError(*ready->error);
                return std::unexpected(*ready->error);
            }
            if( !ready->compressed.empty() ) {
                if( const auto rc = m_Out->Write(ready->compressed.data(), ready->compressed.size()); !rc ) {
                    SetFatalError(rc.error());
                    return rc;
                }
                total_comp += ready->compressed.size();
            }
            if( next_write_block == 0 )
                total_crc = ready->crc32;
            else
                total_crc = static_cast<uint32_t>(
                    ::crc32_combine(total_crc, ready->crc32, static_cast<z_off_t>(ready->uncomp_size)));
            total_uncomp += ready->uncomp_size;
            if( ready->uncomp_size > 0 && m_OnBytesProcessed )
                m_OnBytesProcessed(ready->uncomp_size);
            ++next_write_block;
            drained_any = true;
        }
        return {};
    };

    std::vector<uint8_t> cur_block(kParallelDeflateBlockSize);
    const auto first_n = ReadFullChunk(_read_chunk, cur_block.data(), cur_block.size());
    if( !first_n ) {
        SetFatalError(first_n.error());
        return std::unexpected(first_n.error());
    }
    cur_block.resize(*first_n);

    if( cur_block.empty() ) {
        // Empty file reached via streaming path: emit valid 2-byte final empty DEFLATE block.
        const uint8_t empty_deflate[2] = {0x03u, 0x00u};
        if( const auto rc = m_Out->Write(empty_deflate, sizeof(empty_deflate)); !rc ) {
            SetFatalError(rc.error());
            return rc;
        }
        total_comp = sizeof(empty_deflate);
    }
    else {
        std::vector<uint8_t> prev_dict;
        prev_dict.reserve(kDeflateDictSize);

        while( true ) {
            if( const auto err = CheckAbortOrError() )
                return std::unexpected(*err);

            std::vector<uint8_t> next_block(kParallelDeflateBlockSize);
            const auto next_n = ReadFullChunk(_read_chunk, next_block.data(), next_block.size());
            if( !next_n ) {
                SetFatalError(next_n.error());
                return std::unexpected(next_n.error());
            }
            next_block.resize(*next_n);
            const bool is_last = next_block.empty();

            std::vector<uint8_t> next_dict;
            if( !is_last ) {
                const size_t dict_len = std::min(cur_block.size(), kDeflateDictSize);
                next_dict.assign(cur_block.end() - static_cast<ptrdiff_t>(dict_len), cur_block.end());
            }

            // Backpressure: drain completed blocks before submitting beyond max_inflight_blocks.
            while( next_submit_block - next_write_block >= max_inflight_blocks ) {
                if( const auto err = CheckAbortOrError() )
                    return std::unexpected(*err);
                if( const auto rc = drain_ready_blocks(/*_wait_for_one=*/true); !rc )
                    return rc;
            }

            DeflateBlockTask task;
            task.block_index = next_submit_block++;
            task.dict = std::move(prev_dict);
            task.data = std::move(cur_block);
            task.is_last = is_last;

            {
                const std::lock_guard<std::mutex> lock(m_Mutex);
                if( m_Abort.load(std::memory_order_acquire) )
                    return std::unexpected(m_FatalError.value_or(Error{Error::POSIX, ECANCELED}));
                m_BlockTasks.push_back(std::move(task));
            }
            m_WorkCV.notify_one();

            // Eagerly write any blocks that have already completed to keep output flowing smoothly.
            if( const auto rc = drain_ready_blocks(/*_wait_for_one=*/false); !rc )
                return rc;

            if( is_last )
                break;

            prev_dict = std::move(next_dict);
            cur_block = std::move(next_block);
        }

        while( next_write_block < next_submit_block ) {
            if( const auto err = CheckAbortOrError() )
                return std::unexpected(*err);
            if( const auto rc = drain_ready_blocks(/*_wait_for_one=*/true); !rc )
                return rc;
        }
    }

    std::vector<uint8_t> dd;
    AppendU32(dd, kSigDataDesc);
    AppendU32(dd, total_crc);
    if( _zip64_dd ) {
        AppendU64(dd, total_comp);
        AppendU64(dd, total_uncomp);
    }
    else {
        if( total_comp >= kMaxU32 || total_uncomp >= kMaxU32 ) {
            SetFatalError(Error{Error::POSIX, EOVERFLOW});
            return std::unexpected(Error{Error::POSIX, EOVERFLOW});
        }
        AppendU32(dd, static_cast<uint32_t>(total_comp));
        AppendU32(dd, static_cast<uint32_t>(total_uncomp));
    }
    if( const auto rc = m_Out->Write(dd.data(), dd.size()); !rc ) {
        SetFatalError(rc.error());
        return rc;
    }

    const bool cd_zip64 =
        (_zip64_dd || total_comp >= m_Zip64Limit || total_uncomp >= m_Zip64Limit || lfh_offset >= m_Zip64Limit);
    const uint16_t final_ver = VersionNeededForEntry(kMethodDeflate, cd_zip64);
    m_CDRecords.push_back(CDRecord{
        .version_made_by = static_cast<uint16_t>((3u << 8u) | final_ver),
        .version_needed = final_ver,
        .gp_flags = gp_flags,
        .method = kMethodDeflate,
        .dos_time = dos_time,
        .dos_date = dos_date,
        .crc32 = total_crc,
        .comp_size = total_comp,
        .uncomp_size = total_uncomp,
        .external_attr = ExternalAttrsForMeta(_meta),
        .local_header_offset = lfh_offset,
        .force_zip64_sizes = _zip64_dd,
        .filename = _meta.zip_path,
        .base_extra = std::move(base_extra),
    });
    return {};
}

std::expected<void, Error> ParallelZipWriter::StreamZstd(const EntryMetadata &_meta,
                                                         const bool _zip64_dd,
                                                         const std::optional<uint64_t> _exact_size,
                                                         const ChunkReader &_read_chunk)
{
    using namespace parallel_zip_detail;
    const uint64_t lfh_offset = m_Out->Tell();
    const uint16_t gp_flags = static_cast<uint16_t>(kFlagUTF8 | kFlagDataDesc);
    const uint16_t init_ver = VersionNeededForEntry(kMethodZstd, _zip64_dd);

    uint16_t dos_time = 0;
    uint16_t dos_date = 0;
    TimeToDos(_meta.mtime, dos_time, dos_date);
    std::vector<uint8_t> base_extra = BuildExtTimeExtra(_meta.mtime);

    if( const auto rc = WriteLocalFileHeader(
            init_ver, gp_flags, kMethodZstd, dos_time, dos_date, 0, 0, 0, _zip64_dd, _meta.zip_path, base_extra);
        !rc ) {
        SetFatalError(rc.error());
        return rc;
    }

    std::unique_ptr<ZSTD_CCtx, decltype(&ZSTD_freeCCtx)> cctx(ZSTD_createCCtx(), &ZSTD_freeCCtx);
    if( !cctx ) {
        SetFatalError(Error{Error::POSIX, ENOMEM});
        return std::unexpected(Error{Error::POSIX, ENOMEM});
    }

    if( ZSTD_isError(ZSTD_CCtx_setParameter(cctx.get(), ZSTD_c_compressionLevel, NativeZstdLevel(m_Level))) ) {
        SetFatalError(Error{Error::POSIX, EIO});
        return std::unexpected(Error{Error::POSIX, EIO});
    }
    if( m_WorkerCount >= 2 )
        std::ignore = ZSTD_CCtx_setParameter(cctx.get(), ZSTD_c_nbWorkers, static_cast<int>(m_WorkerCount));
    if( _exact_size )
        std::ignore = ZSTD_CCtx_setPledgedSrcSize(cctx.get(), *_exact_size);

    std::vector<uint8_t> in_buf(kStreamChunkSize);
    std::vector<uint8_t> out_buf(std::max<size_t>(ZSTD_CStreamOutSize(), size_t{256} * 1024));
    uint32_t crc = 0;
    uint64_t total_uncomp = 0;
    uint64_t total_comp = 0;
    bool eof = false;

    while( !eof ) {
        if( const auto err = CheckAbortOrError() )
            return std::unexpected(*err);
        const auto n_exp = _read_chunk(in_buf.data(), in_buf.size());
        if( !n_exp ) {
            SetFatalError(n_exp.error());
            return std::unexpected(n_exp.error());
        }
        const size_t n = *n_exp;
        if( n == 0 ) {
            eof = true;
        }
        else {
            crc = ComputeCrc32(crc, in_buf.data(), n);
            total_uncomp += n;
            if( m_OnBytesProcessed )
                m_OnBytesProcessed(n);
        }

        ZSTD_inBuffer input{in_buf.data(), n, 0};
        const ZSTD_EndDirective mode = eof ? ZSTD_e_end : ZSTD_e_continue;
        while( true ) {
            if( const auto err = CheckAbortOrError() )
                return std::unexpected(*err);
            ZSTD_outBuffer output{out_buf.data(), out_buf.size(), 0};
            const size_t rem = ZSTD_compressStream2(cctx.get(), &output, &input, mode);
            if( ZSTD_isError(rem) ) {
                SetFatalError(Error{Error::POSIX, EIO});
                return std::unexpected(Error{Error::POSIX, EIO});
            }
            if( output.pos > 0 ) {
                if( const auto rc = m_Out->Write(out_buf.data(), output.pos); !rc ) {
                    SetFatalError(rc.error());
                    return rc;
                }
                total_comp += output.pos;
            }
            if( eof ) {
                if( rem == 0 )
                    break;
            }
            else {
                if( input.pos == input.size )
                    break;
            }
        }
    }

    std::vector<uint8_t> dd;
    AppendU32(dd, kSigDataDesc);
    AppendU32(dd, crc);
    if( _zip64_dd ) {
        AppendU64(dd, total_comp);
        AppendU64(dd, total_uncomp);
    }
    else {
        if( total_comp >= kMaxU32 || total_uncomp >= kMaxU32 ) {
            SetFatalError(Error{Error::POSIX, EOVERFLOW});
            return std::unexpected(Error{Error::POSIX, EOVERFLOW});
        }
        AppendU32(dd, static_cast<uint32_t>(total_comp));
        AppendU32(dd, static_cast<uint32_t>(total_uncomp));
    }
    if( const auto rc = m_Out->Write(dd.data(), dd.size()); !rc ) {
        SetFatalError(rc.error());
        return rc;
    }

    const bool cd_zip64 =
        (_zip64_dd || total_comp >= m_Zip64Limit || total_uncomp >= m_Zip64Limit || lfh_offset >= m_Zip64Limit);
    const uint16_t final_ver = VersionNeededForEntry(kMethodZstd, cd_zip64);
    m_CDRecords.push_back(CDRecord{
        .version_made_by = static_cast<uint16_t>((3u << 8u) | final_ver),
        .version_needed = final_ver,
        .gp_flags = gp_flags,
        .method = kMethodZstd,
        .dos_time = dos_time,
        .dos_date = dos_date,
        .crc32 = crc,
        .comp_size = total_comp,
        .uncomp_size = total_uncomp,
        .external_attr = ExternalAttrsForMeta(_meta),
        .local_header_offset = lfh_offset,
        .force_zip64_sizes = _zip64_dd,
        .filename = _meta.zip_path,
        .base_extra = std::move(base_extra),
    });
    return {};
}

std::expected<void, Error> ParallelZipWriter::Finish()
{
    using namespace parallel_zip_detail;
    if( m_Finished )
        return {};
    m_Finished = true;

    if( m_ThreadsStarted ) {
        if( const auto rc = DrainPipeline(); !rc ) {
            Abort();
            return rc;
        }
        {
            const std::lock_guard<std::mutex> lock(m_Mutex);
            m_FinishRequested = true;
        }
        m_WorkCV.notify_all();
        m_SpaceCV.notify_all();
        m_WriteCV.notify_all();
        JoinThreads();
    }

    if( const auto err = CheckAbortOrError() )
        return std::unexpected(*err);

    const uint64_t cd_offset = m_Out->Tell();
    std::vector<uint8_t> cd_extra;
    std::vector<uint8_t> cd_hdr;

    for( const CDRecord &rec : m_CDRecords ) {
        const bool z64_uncomp = rec.force_zip64_sizes || rec.uncomp_size >= m_Zip64Limit;
        const bool z64_comp = rec.force_zip64_sizes || rec.comp_size >= m_Zip64Limit;
        const bool z64_off = rec.local_header_offset >= m_Zip64Limit;
        const bool need_z64 = z64_uncomp || z64_comp || z64_off;

        cd_extra.assign(rec.base_extra.begin(), rec.base_extra.end());
        if( need_z64 ) {
            const uint16_t z64_sz =
                static_cast<uint16_t>((z64_uncomp ? 8 : 0) + (z64_comp ? 8 : 0) + (z64_off ? 8 : 0));
            AppendU16(cd_extra, kExtraZip64);
            AppendU16(cd_extra, z64_sz);
            if( z64_uncomp )
                AppendU64(cd_extra, rec.uncomp_size);
            if( z64_comp )
                AppendU64(cd_extra, rec.comp_size);
            if( z64_off )
                AppendU64(cd_extra, rec.local_header_offset);
        }

        if( rec.filename.size() > kMaxU16 || cd_extra.size() > kMaxU16 )
            return std::unexpected(Error{Error::POSIX, EOVERFLOW});

        const uint16_t ver_needed = need_z64 ? std::max<uint16_t>(rec.version_needed, 45u) : rec.version_needed;
        const uint16_t ver_made_by = static_cast<uint16_t>((3u << 8u) | ver_needed);

        cd_hdr.clear();
        cd_hdr.reserve(46 + rec.filename.size() + cd_extra.size());
        AppendU32(cd_hdr, kSigCD);
        AppendU16(cd_hdr, ver_made_by);
        AppendU16(cd_hdr, ver_needed);
        AppendU16(cd_hdr, rec.gp_flags);
        AppendU16(cd_hdr, rec.method);
        AppendU16(cd_hdr, rec.dos_time);
        AppendU16(cd_hdr, rec.dos_date);
        AppendU32(cd_hdr, rec.crc32);
        AppendU32(cd_hdr, z64_comp ? kMaxU32 : static_cast<uint32_t>(rec.comp_size));
        AppendU32(cd_hdr, z64_uncomp ? kMaxU32 : static_cast<uint32_t>(rec.uncomp_size));
        AppendU16(cd_hdr, static_cast<uint16_t>(rec.filename.size()));
        AppendU16(cd_hdr, static_cast<uint16_t>(cd_extra.size()));
        AppendU16(cd_hdr, 0u); // comment length
        AppendU16(cd_hdr, 0u); // disk number start
        AppendU16(cd_hdr, 0u); // internal file attributes
        AppendU32(cd_hdr, rec.external_attr);
        AppendU32(cd_hdr, z64_off ? kMaxU32 : static_cast<uint32_t>(rec.local_header_offset));
        cd_hdr.insert(cd_hdr.end(), rec.filename.begin(), rec.filename.end());
        cd_hdr.insert(cd_hdr.end(), cd_extra.begin(), cd_extra.end());

        if( const auto rc = m_Out->Write(cd_hdr.data(), cd_hdr.size()); !rc )
            return rc;
    }

    const uint64_t cd_size = m_Out->Tell() - cd_offset;
    const uint64_t entry_count = m_CDRecords.size();
    const bool need_z64_eocd = (entry_count >= kMaxU16 || cd_size >= m_Zip64Limit || cd_offset >= m_Zip64Limit);

    if( need_z64_eocd ) {
        const uint64_t z64_eocd_offset = m_Out->Tell();
        std::vector<uint8_t> z64;
        z64.reserve(56 + 20);
        // ZIP64 End of Central Directory Record (56 bytes)
        AppendU32(z64, kSigZip64EOCD);
        AppendU64(z64, 44ULL);
        AppendU16(z64, static_cast<uint16_t>((3u << 8u) | 45u));
        AppendU16(z64, 45u);
        AppendU32(z64, 0u);
        AppendU32(z64, 0u);
        AppendU64(z64, entry_count);
        AppendU64(z64, entry_count);
        AppendU64(z64, cd_size);
        AppendU64(z64, cd_offset);
        // ZIP64 End of Central Directory Locator (20 bytes)
        AppendU32(z64, kSigZip64Locator);
        AppendU32(z64, 0u);
        AppendU64(z64, z64_eocd_offset);
        AppendU32(z64, 1u);
        if( const auto rc = m_Out->Write(z64.data(), z64.size()); !rc )
            return rc;
    }

    std::vector<uint8_t> eocd;
    eocd.reserve(22);
    AppendU32(eocd, kSigEOCD);
    AppendU16(eocd, 0u);
    AppendU16(eocd, 0u);
    AppendU16(eocd, entry_count >= kMaxU16 ? kMaxU16 : static_cast<uint16_t>(entry_count));
    AppendU16(eocd, entry_count >= kMaxU16 ? kMaxU16 : static_cast<uint16_t>(entry_count));
    AppendU32(eocd, cd_size >= m_Zip64Limit ? kMaxU32 : static_cast<uint32_t>(cd_size));
    AppendU32(eocd, cd_offset >= m_Zip64Limit ? kMaxU32 : static_cast<uint32_t>(cd_offset));
    AppendU16(eocd, 0u); // archive comment length
    if( const auto rc = m_Out->Write(eocd.data(), eocd.size()); !rc )
        return rc;

    return m_Out->Flush();
}

} // namespace nc::ops
