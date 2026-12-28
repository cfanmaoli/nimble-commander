// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "../include/VFS/ArchiveInspection.h"
#include "../include/VFS/VFSSeqToRandomWrapper.h"
#include "ArcHelper/Helper.h"
#include "ArcHelper/Protocol.h"
#include "ArcLA/EncodingDetection.h"
#include "ArcLARaw/Host.h"
#include <Base/CFPtr.h>
#include <Base/CFStackAllocator.h>
#include <Base/StackAllocator.h>
#include <Base/algo.h>
#include <Utility/DataBlockAnalysis.h>
#include <Utility/PathManip.h>
#include <algorithm>
#include <array>
#include <bzlib.h>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <initializer_list>
#include <libarchive/archive.h>
#include <libarchive/archive_entry.h>
#include <limits>
#include <lz4frame.h>
#include <lzma.h>
#include <memory>
#include <memory_resource>
#include <optional>
#include <span>
#include <sys/stat.h>
#include <zlib.h>
#include <zstd.h>

namespace nc::vfs {
namespace {
namespace archive_inspection_detail {

constexpr std::chrono::seconds kRarHelperInspectTimeout{15};
constexpr size_t kInspectionReadChunkSize = 16384;
constexpr size_t kReplayBufferCapacity = 65536;
constexpr uint64_t kMaxLzmaDecoderMemory = 64ULL * 1024ULL * 1024ULL;
constexpr uint64_t kMaxCompressedHeaderBytes = 64ULL * 1024ULL * 1024ULL;
constexpr size_t kMaxRarTotalOutputBytes = 32ULL * 1024ULL * 1024ULL;
constexpr size_t kMaxRarSingleLineBytes = 256ULL * 1024ULL;

enum class NormalizePathStatus : uint8_t {
    Ok = 0,
    Empty,
    LimitExceeded
};

struct NormalizedPathResult {
    NormalizePathStatus status = NormalizePathStatus::Empty;
    std::string path;
};

size_t MaxRawPathBytes(const size_t _max_path_bytes) noexcept
{
    if( _max_path_bytes == 0 )
        return 0;
    constexpr size_t kRawMultiplier = 4;
    if( _max_path_bytes > std::numeric_limits<size_t>::max() / kRawMultiplier )
        return std::numeric_limits<size_t>::max();
    return _max_path_bytes * kRawMultiplier;
}

size_t MaxHeadersToScan(const size_t _max_entries) noexcept
{
    if( _max_entries == 0 )
        return 0;
    if( _max_entries > std::numeric_limits<size_t>::max() / 2 )
        return std::numeric_limits<size_t>::max();
    return std::max(_max_entries * 2, size_t{64});
}

std::string ASCIILower(std::string_view _sv)
{
    std::string out{_sv};
    std::ranges::transform(out, out.begin(), [](unsigned char _ch) {
        return (_ch >= 'A' && _ch <= 'Z') ? static_cast<char>(_ch - 'A' + 'a') : static_cast<char>(_ch);
    });
    return out;
}

bool ContainsCaseInsensitive(std::string_view _haystack, std::string_view _needle) noexcept
{
    if( _needle.empty() )
        return true;
    if( _haystack.size() < _needle.size() )
        return false;
    const auto sub = std::ranges::search(_haystack, _needle, [](char _a, char _b) {
        return std::tolower(static_cast<unsigned char>(_a)) == std::tolower(static_cast<unsigned char>(_b));
    });
    return !sub.empty();
}

bool IsEncryptedErrorText(std::string_view _msg) noexcept
{
    return ContainsCaseInsensitive(_msg, "passphrase") || ContainsCaseInsensitive(_msg, "encrypted") ||
           ContainsCaseInsensitive(_msg, "password");
}

NormalizedPathResult NormalizeEntryPath(const std::string_view _raw, const size_t _max_bytes, const size_t _max_depth)
{
    NormalizedPathResult out;
    out.path.reserve(_max_bytes > 0 ? std::min(_raw.size(), _max_bytes) : _raw.size());

    size_t depth = 0;
    size_t pos = 0;
    while( pos < _raw.size() ) {
        while( pos < _raw.size() && _raw[pos] == '/' )
            ++pos;
        if( pos >= _raw.size() )
            break;
        size_t end = _raw.find('/', pos);
        if( end == std::string_view::npos )
            end = _raw.size();
        const std::string_view component = _raw.substr(pos, end - pos);
        pos = end;

        if( component.empty() || component == "." || component == ".." )
            continue;
        if( _max_depth > 0 && depth >= _max_depth ) {
            out.status = NormalizePathStatus::LimitExceeded;
            out.path.clear();
            return out;
        }
        const size_t sep_len = out.path.empty() ? 0 : 1;
        if( _max_bytes > 0 &&
            (component.size() > _max_bytes || (out.path.size() + sep_len) > (_max_bytes - component.size())) ) {
            out.status = NormalizePathStatus::LimitExceeded;
            out.path.clear();
            return out;
        }
        if( !out.path.empty() )
            out.path.push_back('/');
        out.path.append(component);
        ++depth;
    }
    out.status = out.path.empty() ? NormalizePathStatus::Empty : NormalizePathStatus::Ok;
    return out;
}

void AppendDecodedUTF8(const std::span<const std::byte> _bytes, const CFStringEncoding _encoding, std::pmr::string &_to)
{
    const base::CFStackAllocator alloc;
    const base::CFPtr<CFStringRef> str =
        base::CFPtr<CFStringRef>::adopt(CFStringCreateWithBytesNoCopy(alloc,
                                                                      reinterpret_cast<const UInt8 *>(_bytes.data()),
                                                                      static_cast<CFIndex>(_bytes.size()),
                                                                      _encoding,
                                                                      false,
                                                                      kCFAllocatorNull));
    if( str ) {
        if( const char *utf8 = CFStringGetCStringPtr(str.get(), kCFStringEncodingUTF8) ) {
            _to.append(utf8);
            return;
        }
        char buf[4096];
        if( CFStringGetCString(str.get(), buf, static_cast<CFIndex>(sizeof(buf)), kCFStringEncodingUTF8) ) {
            _to.append(buf);
            return;
        }
    }
    _to.append(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
}

void DecodeEntryPathname(std::string_view _raw,
                         std::optional<CFStringEncoding> &_detected_encoding,
                         std::pmr::string &_out)
{
    _out.clear();
    if( _detected_encoding ) {
        AppendDecodedUTF8({reinterpret_cast<const std::byte *>(_raw.data()), _raw.size()}, *_detected_encoding, _out);
        return;
    }
    if( IsValidUTF8String(_raw.data(), _raw.size()) ) {
        _out.append(_raw);
        return;
    }
    _detected_encoding = arc::DetectEncoding(_raw.data(), _raw.size());
    AppendDecodedUTF8({reinterpret_cast<const std::byte *>(_raw.data()), _raw.size()}, *_detected_encoding, _out);
}

std::string FilterDisplayName(const int _filter_code)
{
    switch( _filter_code ) {
        case ARCHIVE_FILTER_GZIP:
            return "GZIP";
        case ARCHIVE_FILTER_BZIP2:
            return "BZIP2";
        case ARCHIVE_FILTER_XZ:
            return "XZ";
        case ARCHIVE_FILTER_ZSTD:
            return "ZSTD";
        case ARCHIVE_FILTER_LZMA:
            return "LZMA";
        case ARCHIVE_FILTER_LZ4:
            return "LZ4";
        default:
            return {};
    }
}

std::string FormatDisplayName(const int _format_code, const int _filter_code, const std::string_view _path_hint)
{
    const int base = _format_code & ARCHIVE_FORMAT_BASE_MASK;
    std::string fmt_label;
    switch( base ) {
        case ARCHIVE_FORMAT_ZIP:
            fmt_label = "ZIP";
            break;
        case ARCHIVE_FORMAT_7ZIP:
            fmt_label = "7-Zip";
            break;
        case ARCHIVE_FORMAT_RAR:
        case ARCHIVE_FORMAT_RAR_V5:
            fmt_label = "RAR";
            break;
        case ARCHIVE_FORMAT_TAR:
            fmt_label = "TAR";
            break;
        case ARCHIVE_FORMAT_ISO9660:
            fmt_label = "ISO 9660";
            break;
        case ARCHIVE_FORMAT_CAB:
            fmt_label = "CAB";
            break;
        case ARCHIVE_FORMAT_XAR:
            fmt_label = "XAR";
            break;
        case ARCHIVE_FORMAT_CPIO:
            fmt_label = "CPIO";
            break;
        case ARCHIVE_FORMAT_AR:
            fmt_label = "AR";
            break;
        case ARCHIVE_FORMAT_LHA:
            fmt_label = "LHA";
            break;
        case ARCHIVE_FORMAT_MTREE:
            fmt_label = "MTREE";
            break;
        case ARCHIVE_FORMAT_WARC:
            fmt_label = "WARC";
            break;
        case ARCHIVE_FORMAT_SHAR:
            fmt_label = "SHAR";
            break;
        case ARCHIVE_FORMAT_RAW:
            fmt_label = FilterDisplayName(_filter_code);
            return fmt_label.empty() ? GuessArchiveFormatLabel(_path_hint) : fmt_label;
        default:
            return GuessArchiveFormatLabel(_path_hint);
    }

    const std::string flt_label = FilterDisplayName(_filter_code);
    if( !flt_label.empty() && _filter_code != ARCHIVE_FILTER_NONE && base == ARCHIVE_FORMAT_TAR )
        return fmt_label + " · " + flt_label;
    if( !flt_label.empty() && _filter_code != ARCHIVE_FILTER_NONE && base != ARCHIVE_FORMAT_ZIP &&
        base != ARCHIVE_FORMAT_7ZIP && base != ARCHIVE_FORMAT_RAR && base != ARCHIVE_FORMAT_RAR_V5 ) {
        return fmt_label + " · " + flt_label;
    }
    return fmt_label;
}

bool IsRecognizedContainerFormat(const int _format_code) noexcept
{
    const int base = _format_code & ARCHIVE_FORMAT_BASE_MASK;
    return base == ARCHIVE_FORMAT_ZIP || base == ARCHIVE_FORMAT_7ZIP || base == ARCHIVE_FORMAT_RAR ||
           base == ARCHIVE_FORMAT_RAR_V5 || base == ARCHIVE_FORMAT_TAR || base == ARCHIVE_FORMAT_ISO9660 ||
           base == ARCHIVE_FORMAT_CAB || base == ARCHIVE_FORMAT_XAR || base == ARCHIVE_FORMAT_CPIO ||
           base == ARCHIVE_FORMAT_AR || base == ARCHIVE_FORMAT_LHA || base == ARCHIVE_FORMAT_MTREE ||
           base == ARCHIVE_FORMAT_WARC || base == ARCHIVE_FORMAT_SHAR;
}

// Single-budget input reader with a bounded prefix replay buffer so sniffing and
// pre-validation never lose bytes on non-seekable streams and never reset the read budget.
class BoundedInputStream
{
public:
    BoundedInputStream(VFSFilePtr _file, VFSCancelChecker _cancel_checker, const uint64_t _max_read_bytes)
        : m_File(std::move(_file)), m_CancelChecker(std::move(_cancel_checker)), m_MaxReadBytes(_max_read_bytes)
    {
    }

    [[nodiscard]] bool Cancelled() const noexcept { return m_Cancelled; }
    [[nodiscard]] bool BudgetExceeded() const noexcept { return m_BudgetExceeded; }
    [[nodiscard]] uint64_t TotalBytesRead() const noexcept { return m_TotalBytesRead; }
    [[nodiscard]] bool CanSeek() const noexcept
    {
        return m_File && m_File->GetReadParadigm() >= VFSFile::ReadParadigm::Seek;
    }
    [[nodiscard]] bool CanRandomAccess() const noexcept
    {
        return m_File && m_File->GetReadParadigm() >= VFSFile::ReadParadigm::Random;
    }

    void ExpandReplayCapacity(const size_t _cap) noexcept
    {
        const size_t bounded = static_cast<size_t>(std::min<uint64_t>(_cap, kMaxCompressedHeaderBytes));
        if( bounded > m_ReplayCapacity )
            m_ReplayCapacity = bounded;
    }

    [[nodiscard]] std::optional<size_t> Read(void *_dst, const size_t _cap)
    {
        if( m_CancelChecker && m_CancelChecker() ) {
            m_Cancelled = true;
            return std::nullopt;
        }
        if( _cap == 0 )
            return size_t{0};

        if( m_ReplayValid && m_LogicalPos < m_Replay.size() ) {
            const size_t avail = m_Replay.size() - static_cast<size_t>(m_LogicalPos);
            const size_t take = std::min(_cap, avail);
            std::memcpy(_dst, m_Replay.data() + static_cast<size_t>(m_LogicalPos), take);
            m_LogicalPos += take;
            return take;
        }

        if( m_FileEof )
            return size_t{0};

        if( m_MaxReadBytes > 0 && m_TotalBytesRead > m_MaxReadBytes ) {
            m_BudgetExceeded = true;
            return std::nullopt;
        }

        size_t to_read = _cap;
        if( m_MaxReadBytes > 0 ) {
            const uint64_t remain = m_MaxReadBytes - m_TotalBytesRead;
            to_read = static_cast<size_t>(std::min<uint64_t>(_cap, remain + 1));
        }

        const std::expected<size_t, Error> res = m_File->Read(_dst, to_read);
        if( !res )
            return std::nullopt;
        if( *res == 0 ) {
            m_FileEof = true;
            return size_t{0};
        }

        const uint64_t read_start = m_FilePos;
        m_TotalBytesRead += *res;
        m_FilePos += *res;
        m_LogicalPos += *res;

        if( m_ReplayValid && read_start == m_Replay.size() && m_Replay.size() < m_ReplayCapacity ) {
            const size_t room = m_ReplayCapacity - m_Replay.size();
            const size_t record = std::min(*res, room);
            const auto *src = static_cast<const uint8_t *>(_dst);
            m_Replay.insert(m_Replay.end(), src, src + record);
        }

        if( m_MaxReadBytes > 0 && m_TotalBytesRead > m_MaxReadBytes ) {
            m_BudgetExceeded = true;
            return std::nullopt;
        }
        return *res;
    }

    [[nodiscard]] bool ReadExact(void *_dst, const size_t _len)
    {
        auto *out = static_cast<uint8_t *>(_dst);
        size_t done = 0;
        while( done < _len ) {
            const auto got = Read(out + done, _len - done);
            if( !got || *got == 0 )
                return false;
            done += *got;
        }
        return true;
    }

    [[nodiscard]] std::span<const uint8_t> SniffPrefix(const size_t _want)
    {
        const size_t target = std::min(_want, m_ReplayCapacity);
        if( !RewindToStart() )
            return {};
        std::array<uint8_t, 4096> scratch{};
        while( m_Replay.size() < target ) {
            const size_t need = std::min(scratch.size(), target - m_Replay.size());
            const auto got = Read(scratch.data(), need);
            if( !got || *got == 0 )
                break;
        }
        std::ignore = RewindToStart();
        return std::span<const uint8_t>{m_Replay.data(), std::min(m_Replay.size(), target)};
    }

    [[nodiscard]] bool RewindToStart()
    {
        if( m_ReplayValid && m_LogicalPos <= m_Replay.size() ) {
            m_LogicalPos = 0;
            return true;
        }
        if( CanSeek() ) {
            const auto rc = m_File->Seek(0, VFSFile::Seek_Set);
            if( !rc )
                return false;
            m_LogicalPos = 0;
            m_FilePos = 0;
            m_FileEof = false;
            m_ReplayValid = false;
            return true;
        }
        return false;
    }

    [[nodiscard]] std::optional<uint64_t> Seek(const int64_t _offset, const int _whence)
    {
        if( m_CancelChecker && m_CancelChecker() ) {
            m_Cancelled = true;
            return std::nullopt;
        }
        if( m_MaxReadBytes > 0 && m_TotalBytesRead > m_MaxReadBytes ) {
            m_BudgetExceeded = true;
            return std::nullopt;
        }
        if( !CanSeek() )
            return std::nullopt;
        const std::expected<uint64_t, Error> res = m_File->Seek(static_cast<off_t>(_offset), _whence);
        if( !res )
            return std::nullopt;
        m_LogicalPos = *res;
        m_FilePos = *res;
        m_FileEof = false;
        m_ReplayValid = false;
        return *res;
    }

private:
    VFSFilePtr m_File;
    VFSCancelChecker m_CancelChecker;
    uint64_t m_MaxReadBytes = 0;
    uint64_t m_TotalBytesRead = 0;
    uint64_t m_LogicalPos = 0;
    uint64_t m_FilePos = 0;
    size_t m_ReplayCapacity = kReplayBufferCapacity;
    std::vector<uint8_t> m_Replay;
    bool m_ReplayValid = true;
    bool m_FileEof = false;
    bool m_Cancelled = false;
    bool m_BudgetExceeded = false;
};

int DetectOuterCompressionFilter(const std::span<const uint8_t> _prefix, const std::string_view _path_hint) noexcept
{
    if( _prefix.size() >= 2 && _prefix[0] == 0x1F && _prefix[1] == 0x8B )
        return ARCHIVE_FILTER_GZIP;
    if( _prefix.size() >= 4 && _prefix[0] == 'B' && _prefix[1] == 'Z' && _prefix[2] == 'h' && _prefix[3] >= '1' &&
        _prefix[3] <= '9' ) {
        return ARCHIVE_FILTER_BZIP2;
    }
    if( _prefix.size() >= 6 && _prefix[0] == 0xFD && _prefix[1] == '7' && _prefix[2] == 'z' && _prefix[3] == 'X' &&
        _prefix[4] == 'Z' && _prefix[5] == 0x00 ) {
        return ARCHIVE_FILTER_XZ;
    }
    if( _prefix.size() >= 4 && _prefix[0] == 0x28 && _prefix[1] == 0xB5 && _prefix[2] == 0x2F && _prefix[3] == 0xFD )
        return ARCHIVE_FILTER_ZSTD;
    if( _prefix.size() >= 4 && _prefix[0] == 0x04 && _prefix[1] == 0x22 && _prefix[2] == 0x4D && _prefix[3] == 0x18 )
        return ARCHIVE_FILTER_LZ4;

    const std::string lower = ASCIILower(utility::PathManip::Filename(_path_hint));
    if( (lower.ends_with(".lzma") || lower.ends_with(".tar.lzma")) && _prefix.size() >= 13 && _prefix[0] < 225 )
        return ARCHIVE_FILTER_LZMA;
    return ARCHIVE_FILTER_NONE;
}

// Strict byte-metered outer decompressor. Every decoded output byte is counted as it leaves the
// codec, bounding decompression before libarchive sees a single header or entry.
class BoundedDecompressingStream
{
public:
    BoundedDecompressingStream(BoundedInputStream &_input,
                               const int _filter_code,
                               const uint64_t _max_decompressed_bytes)
        : m_Input(_input), m_FilterCode(_filter_code), m_MaxDecompressedBytes(_max_decompressed_bytes),
          m_InBuf(kInspectionReadChunkSize)
    {
        InitCodec();
    }

    ~BoundedDecompressingStream() { DestroyCodec(); }

    BoundedDecompressingStream(const BoundedDecompressingStream &) = delete;
    BoundedDecompressingStream &operator=(const BoundedDecompressingStream &) = delete;

    [[nodiscard]] bool IsReady() const noexcept { return m_CodecReady; }
    [[nodiscard]] int FilterCode() const noexcept { return m_FilterCode; }
    [[nodiscard]] uint64_t BytesProduced() const noexcept { return m_TotalProduced; }
    [[nodiscard]] bool SawValidStream() const noexcept { return m_TotalProduced > 0 || m_Eof; }
    [[nodiscard]] bool BudgetExceeded() const noexcept { return m_BudgetExceeded || m_Input.BudgetExceeded(); }
    [[nodiscard]] bool Cancelled() const noexcept { return m_Input.Cancelled(); }
    [[nodiscard]] bool HasDecodeError() const noexcept { return m_DecodeError; }

    [[nodiscard]] std::optional<size_t> Read(void *_dst, const size_t _cap)
    {
        if( !m_CodecReady || m_DecodeError )
            return std::nullopt;
        if( m_Eof )
            return size_t{0};
        if( m_MaxDecompressedBytes > 0 && m_TotalProduced > m_MaxDecompressedBytes ) {
            m_BudgetExceeded = true;
            return std::nullopt;
        }

        size_t out_limit = std::min(_cap, kInspectionReadChunkSize);
        if( m_MaxDecompressedBytes > 0 ) {
            const uint64_t remain = m_MaxDecompressedBytes - m_TotalProduced;
            out_limit = static_cast<size_t>(std::min<uint64_t>(out_limit, remain + 1));
        }

        while( true ) {
            if( m_InPos == m_InLen && !m_InputEof ) {
                const auto got = m_Input.Read(m_InBuf.data(), m_InBuf.size());
                if( !got )
                    return std::nullopt;
                if( *got == 0 ) {
                    m_InputEof = true;
                }
                else {
                    m_InPos = 0;
                    m_InLen = *got;
                    m_FrameBoundary = false;
                }
            }

            if( m_InputEof && m_InPos == m_InLen && m_FrameBoundary ) {
                m_Eof = true;
                return size_t{0};
            }

            size_t produced = 0;
            const bool ok = StepDecode(static_cast<uint8_t *>(_dst), out_limit, produced);
            if( !ok )
                return std::nullopt;
            if( produced > 0 ) {
                m_TotalProduced += produced;
                if( m_MaxDecompressedBytes > 0 && m_TotalProduced > m_MaxDecompressedBytes ) {
                    m_BudgetExceeded = true;
                    return std::nullopt;
                }
                return produced;
            }
            if( m_Eof )
                return size_t{0};
            if( m_InputEof && m_InPos == m_InLen ) {
                if( m_FrameBoundary ) {
                    m_Eof = true;
                    return size_t{0};
                }
                // Truncated compressed stream without producing output.
                m_DecodeError = true;
                return std::nullopt;
            }
        }
    }

private:
    void InitCodec()
    {
        switch( m_FilterCode ) {
            case ARCHIVE_FILTER_GZIP:
                m_ZStream = {};
                m_CodecReady =
                    inflateInit2_(&m_ZStream, 16 + MAX_WBITS, ZLIB_VERSION, static_cast<int>(sizeof(z_stream))) == Z_OK;
                break;
            case ARCHIVE_FILTER_BZIP2:
                m_BZStream = {};
                m_CodecReady = BZ2_bzDecompressInit(&m_BZStream, 0, 0) == BZ_OK;
                break;
            case ARCHIVE_FILTER_XZ:
                m_LzmaStream = {};
                m_CodecReady = lzma_stream_decoder(&m_LzmaStream, kMaxLzmaDecoderMemory, LZMA_CONCATENATED) == LZMA_OK;
                break;
            case ARCHIVE_FILTER_LZMA:
                m_LzmaStream = {};
                m_CodecReady = lzma_alone_decoder(&m_LzmaStream, kMaxLzmaDecoderMemory) == LZMA_OK;
                break;
            case ARCHIVE_FILTER_ZSTD:
                m_ZstdStream = ZSTD_createDStream();
                m_CodecReady = (m_ZstdStream != nullptr);
                break;
            case ARCHIVE_FILTER_LZ4:
                m_CodecReady = !LZ4F_isError(LZ4F_createDecompressionContext(&m_Lz4Ctx, LZ4F_VERSION));
                break;
            default:
                m_CodecReady = false;
                break;
        }
    }

    void DestroyCodec() noexcept
    {
        if( !m_CodecReady )
            return;
        switch( m_FilterCode ) {
            case ARCHIVE_FILTER_GZIP:
                inflateEnd(&m_ZStream);
                break;
            case ARCHIVE_FILTER_BZIP2:
                BZ2_bzDecompressEnd(&m_BZStream);
                break;
            case ARCHIVE_FILTER_XZ:
            case ARCHIVE_FILTER_LZMA:
                lzma_end(&m_LzmaStream);
                break;
            case ARCHIVE_FILTER_ZSTD:
                ZSTD_freeDStream(m_ZstdStream);
                m_ZstdStream = nullptr;
                break;
            case ARCHIVE_FILTER_LZ4:
                LZ4F_freeDecompressionContext(m_Lz4Ctx);
                m_Lz4Ctx = nullptr;
                break;
            default:
                break;
        }
        m_CodecReady = false;
    }

    bool EnsureInputBytes(const size_t _min_bytes)
    {
        while( (m_InLen - m_InPos) < _min_bytes && !m_InputEof ) {
            const size_t rem = m_InLen - m_InPos;
            if( rem > 0 && m_InPos > 0 )
                std::memmove(m_InBuf.data(), m_InBuf.data() + m_InPos, rem);
            m_InPos = 0;
            m_InLen = rem;
            const auto more = m_Input.Read(m_InBuf.data() + m_InLen, m_InBuf.size() - m_InLen);
            if( !more )
                return false;
            if( *more == 0 )
                m_InputEof = true;
            else
                m_InLen += *more;
        }
        return true;
    }

    bool StepDecode(uint8_t *_out, const size_t _out_cap, size_t &_produced)
    {
        _produced = 0;
        switch( m_FilterCode ) {
            case ARCHIVE_FILTER_GZIP: {
                m_ZStream.next_in = m_InBuf.data() + m_InPos;
                m_ZStream.avail_in = static_cast<uInt>(m_InLen - m_InPos);
                m_ZStream.next_out = _out;
                m_ZStream.avail_out = static_cast<uInt>(_out_cap);

                const int rc = inflate(&m_ZStream, Z_NO_FLUSH);
                m_InPos = m_InLen - m_ZStream.avail_in;
                _produced = _out_cap - m_ZStream.avail_out;

                if( rc == Z_OK )
                    return true;
                if( rc == Z_STREAM_END ) {
                    // Preserve any partial trailing signature bytes and refill before deciding EOF.
                    if( !EnsureInputBytes(2) )
                        return false;
                    if( (m_InLen - m_InPos) >= 2 && m_InBuf[m_InPos] == 0x1F && m_InBuf[m_InPos + 1] == 0x8B ) {
                        if( inflateReset2(&m_ZStream, 16 + MAX_WBITS) != Z_OK ) {
                            m_DecodeError = true;
                            return false;
                        }
                        return true;
                    }
                    m_Eof = true;
                    return true;
                }
                if( rc == Z_BUF_ERROR && !m_InputEof )
                    return true;
                m_DecodeError = true;
                return false;
            }
            case ARCHIVE_FILTER_BZIP2: {
                m_BZStream.next_in = reinterpret_cast<char *>(m_InBuf.data() + m_InPos);
                m_BZStream.avail_in = static_cast<unsigned int>(m_InLen - m_InPos);
                m_BZStream.next_out = reinterpret_cast<char *>(_out);
                m_BZStream.avail_out = static_cast<unsigned int>(_out_cap);

                const int rc = BZ2_bzDecompress(&m_BZStream);
                m_InPos = m_InLen - m_BZStream.avail_in;
                _produced = _out_cap - m_BZStream.avail_out;

                if( rc == BZ_OK )
                    return true;
                if( rc == BZ_STREAM_END ) {
                    if( !EnsureInputBytes(4) )
                        return false;
                    if( (m_InLen - m_InPos) >= 4 && m_InBuf[m_InPos] == 'B' && m_InBuf[m_InPos + 1] == 'Z' &&
                        m_InBuf[m_InPos + 2] == 'h' && m_InBuf[m_InPos + 3] >= '1' && m_InBuf[m_InPos + 3] <= '9' ) {
                        BZ2_bzDecompressEnd(&m_BZStream);
                        m_BZStream = {};
                        if( BZ2_bzDecompressInit(&m_BZStream, 0, 0) != BZ_OK ) {
                            m_CodecReady = false;
                            m_DecodeError = true;
                            return false;
                        }
                        return true;
                    }
                    m_Eof = true;
                    return true;
                }
                m_DecodeError = true;
                return false;
            }
            case ARCHIVE_FILTER_XZ:
            case ARCHIVE_FILTER_LZMA: {
                m_LzmaStream.next_in = m_InBuf.data() + m_InPos;
                m_LzmaStream.avail_in = m_InLen - m_InPos;
                m_LzmaStream.next_out = _out;
                m_LzmaStream.avail_out = _out_cap;

                const lzma_action action = m_InputEof ? LZMA_FINISH : LZMA_RUN;
                const lzma_ret rc = lzma_code(&m_LzmaStream, action);
                m_InPos = m_InLen - m_LzmaStream.avail_in;
                _produced = _out_cap - m_LzmaStream.avail_out;

                if( rc == LZMA_OK )
                    return true;
                if( rc == LZMA_STREAM_END ) {
                    m_Eof = true;
                    return true;
                }
                if( rc == LZMA_MEMLIMIT_ERROR ) {
                    m_BudgetExceeded = true;
                    return false;
                }
                m_DecodeError = true;
                return false;
            }
            case ARCHIVE_FILTER_ZSTD: {
                ZSTD_inBuffer in{.src = m_InBuf.data() + m_InPos, .size = m_InLen - m_InPos, .pos = 0};
                ZSTD_outBuffer out{.dst = _out, .size = _out_cap, .pos = 0};
                const size_t rc = ZSTD_decompressStream(m_ZstdStream, &out, &in);
                m_InPos += in.pos;
                _produced = out.pos;

                if( ZSTD_isError(rc) != 0 ) {
                    m_DecodeError = true;
                    return false;
                }
                m_FrameBoundary = (rc == 0);
                if( rc == 0 && m_InPos == m_InLen && m_InputEof )
                    m_Eof = true;
                return true;
            }
            case ARCHIVE_FILTER_LZ4: {
                size_t src_size = m_InLen - m_InPos;
                size_t dst_size = _out_cap;
                const size_t rc =
                    LZ4F_decompress(m_Lz4Ctx, _out, &dst_size, m_InBuf.data() + m_InPos, &src_size, nullptr);
                m_InPos += src_size;
                _produced = dst_size;

                if( LZ4F_isError(rc) != 0 ) {
                    m_DecodeError = true;
                    return false;
                }
                m_FrameBoundary = (rc == 0);
                if( rc == 0 && m_InPos == m_InLen && m_InputEof )
                    m_Eof = true;
                return true;
            }
            default:
                m_DecodeError = true;
                return false;
        }
    }

    BoundedInputStream &m_Input;
    int m_FilterCode = ARCHIVE_FILTER_NONE;
    uint64_t m_MaxDecompressedBytes = 0;
    uint64_t m_TotalProduced = 0;
    std::vector<uint8_t> m_InBuf;
    size_t m_InPos = 0;
    size_t m_InLen = 0;
    bool m_InputEof = false;
    bool m_FrameBoundary = false;
    bool m_Eof = false;
    bool m_CodecReady = false;
    bool m_BudgetExceeded = false;
    bool m_DecodeError = false;

    z_stream m_ZStream{};
    bz_stream m_BZStream{};
    lzma_stream m_LzmaStream{};
    ZSTD_DStream *m_ZstdStream = nullptr;
    LZ4F_dctx *m_Lz4Ctx = nullptr;
};

uint16_t ReadBE16(const uint8_t *_p) noexcept
{
    return static_cast<uint16_t>((static_cast<uint16_t>(_p[0]) << 8U) | static_cast<uint16_t>(_p[1]));
}

uint64_t ReadBE64(const uint8_t *_p) noexcept
{
    uint64_t v = 0;
    for( size_t i = 0; i < 8; ++i )
        v = (v << 8U) | static_cast<uint64_t>(_p[i]);
    return v;
}

uint32_t ReadLE32(const uint8_t *_p) noexcept
{
    return static_cast<uint32_t>(_p[0]) | (static_cast<uint32_t>(_p[1]) << 8U) | (static_cast<uint32_t>(_p[2]) << 16U) |
           (static_cast<uint32_t>(_p[3]) << 24U);
}

uint64_t ReadLE64(const uint8_t *_p) noexcept
{
    uint64_t v = 0;
    for( size_t i = 0; i < 8; ++i )
        v |= static_cast<uint64_t>(_p[i]) << (8U * i);
    return v;
}

struct SevenZipCursor {
    std::span<const uint8_t> data;
    size_t pos = 0;

    [[nodiscard]] std::optional<uint8_t> ReadByte() noexcept
    {
        if( pos >= data.size() )
            return std::nullopt;
        return data[pos++];
    }

    [[nodiscard]] bool Skip(const uint64_t _n) noexcept
    {
        if( _n > data.size() - pos )
            return false;
        pos += static_cast<size_t>(_n);
        return true;
    }

    [[nodiscard]] std::optional<uint64_t> ReadUint64() noexcept
    {
        const auto first = ReadByte();
        if( !first )
            return std::nullopt;
        uint8_t mask = 0x80;
        uint64_t value = 0;
        unsigned extra = 0;
        while( extra < 8 && (*first & mask) != 0 ) {
            const auto next = ReadByte();
            if( !next )
                return std::nullopt;
            value |= static_cast<uint64_t>(*next) << (8U * extra);
            mask >>= 1U;
            ++extra;
        }
        if( extra < 8 )
            value |= static_cast<uint64_t>(*first & static_cast<uint8_t>(mask - 1U)) << (8U * extra);
        return value;
    }
};

enum class HeaderPrevalidationStatus : uint8_t {
    Ok = 0,
    BudgetExceeded,
    Malformed,
    Cancelled
};

bool Validate7zHeaderCoder(const std::span<const uint8_t> _coder_id, const std::span<const uint8_t> _props) noexcept
{
    auto matches = [&](const std::initializer_list<uint8_t> _expected) {
        return _coder_id.size() == _expected.size() && std::ranges::equal(_coder_id, _expected);
    };

    if( matches({0x00}) ) // Copy
        return true;
    if( matches({0x03, 0x01, 0x01}) ) { // LZMA1
        if( _props.size() != 5 )
            return false;
        const uint32_t dict_size = ReadLE32(_props.data() + 1);
        return dict_size <= kMaxLzmaDecoderMemory;
    }
    if( matches({0x21}) ) { // LZMA2
        if( _props.size() != 1 || _props[0] > 40 )
            return false;
        const uint8_t d = _props[0];
        const uint64_t dict_size =
            (d == 40) ? uint64_t{0xFFFFFFFFULL} : (uint64_t{2U | (d & 1U)} << (static_cast<unsigned>(d / 2U) + 11U));
        return dict_size <= kMaxLzmaDecoderMemory;
    }
    if( matches({0x04, 0x01, 0x08}) || matches({0x04, 0x02, 0x02}) || matches({0x06, 0xF1, 0x07, 0x01}) ||
        matches({0x03}) || matches({0x03, 0x03, 0x01, 0x03}) || matches({0x03, 0x03, 0x01, 0x1B}) ||
        matches({0x03, 0x03, 0x02, 0x05}) || matches({0x03, 0x03, 0x04, 0x01}) || matches({0x03, 0x03, 0x05, 0x01}) ||
        matches({0x03, 0x03, 0x07, 0x01}) || matches({0x03, 0x03, 0x08, 0x05}) || matches({0x03, 0x03, 0x0A, 0x01}) ) {
        return true;
    }
    return false;
}

// Bounds format-internal compressed metadata headers (XAR zlib TOC, 7-Zip kEncodedHeader)
// before libarchive opens and allocates them. Never silently falls through on incomplete validation.
HeaderPrevalidationStatus PrevalidateCompressedContainerHeader(BoundedInputStream &_input,
                                                               const std::span<const uint8_t> _prefix,
                                                               const uint64_t _file_size,
                                                               const ArchiveInspectionOptions &_options,
                                                               std::string &_error_detail)
{
    const uint64_t hdr_budget = (_options.max_decompressed_bytes > 0)
                                    ? std::min<uint64_t>(_options.max_decompressed_bytes, kMaxCompressedHeaderBytes)
                                    : kMaxCompressedHeaderBytes;

    // 1. XAR: 28-byte big-endian header ("xar!") followed by a zlib-compressed XML TOC.
    if( _prefix.size() >= 28 && _prefix[0] == 'x' && _prefix[1] == 'a' && _prefix[2] == 'r' && _prefix[3] == '!' ) {
        const uint16_t header_size = ReadBE16(_prefix.data() + 4);
        const uint64_t toc_comp = ReadBE64(_prefix.data() + 8);
        const uint64_t toc_uncomp = ReadBE64(_prefix.data() + 16);
        if( header_size < 28 || header_size > 4096 || toc_comp == 0 ) {
            _error_detail = "Malformed XAR header";
            return HeaderPrevalidationStatus::Malformed;
        }
        if( toc_uncomp > hdr_budget || toc_comp > kMaxCompressedHeaderBytes ||
            (_options.max_read_bytes > 0 && toc_comp > _options.max_read_bytes) ) {
            _error_detail = "Archive exceeded inspection decompression limit";
            return HeaderPrevalidationStatus::BudgetExceeded;
        }
        if( !_input.CanSeek() ) {
            if( toc_comp > (kMaxCompressedHeaderBytes - header_size) ||
                (_options.max_read_bytes > 0 &&
                 toc_comp > (_options.max_read_bytes - std::min<uint64_t>(header_size, _options.max_read_bytes))) ) {
                _error_detail = "Archive exceeded inspection decompression limit";
                return HeaderPrevalidationStatus::BudgetExceeded;
            }
            _input.ExpandReplayCapacity(static_cast<size_t>(header_size + toc_comp));
        }

        if( !_input.RewindToStart() ) {
            _error_detail = "Unable to rewind XAR stream for header validation";
            return HeaderPrevalidationStatus::Malformed;
        }
        std::vector<uint8_t> skip_buf(header_size);
        if( !_input.ReadExact(skip_buf.data(), skip_buf.size()) ) {
            if( _input.Cancelled() )
                return HeaderPrevalidationStatus::Cancelled;
            if( _input.BudgetExceeded() ) {
                _error_detail = "Archive exceeded inspection decompression limit";
                return HeaderPrevalidationStatus::BudgetExceeded;
            }
            _error_detail = "Truncated XAR header";
            return HeaderPrevalidationStatus::Malformed;
        }

        z_stream z{};
        if( inflateInit_(&z, ZLIB_VERSION, static_cast<int>(sizeof(z_stream))) != Z_OK ) {
            _error_detail = "Failed to initialize XAR TOC decoder";
            return HeaderPrevalidationStatus::Malformed;
        }
        const auto end_z = at_scope_end([&] { inflateEnd(&z); });
        std::vector<uint8_t> in_buf(kInspectionReadChunkSize);
        std::vector<uint8_t> out_buf(kInspectionReadChunkSize);
        uint64_t comp_rem = toc_comp;
        uint64_t total_out = 0;
        bool saw_stream_end = false;
        while( !saw_stream_end && comp_rem > 0 ) {
            const size_t want = static_cast<size_t>(std::min<uint64_t>(comp_rem, in_buf.size()));
            const auto got = _input.Read(in_buf.data(), want);
            if( _input.Cancelled() )
                return HeaderPrevalidationStatus::Cancelled;
            if( _input.BudgetExceeded() ) {
                _error_detail = "Archive exceeded inspection decompression limit";
                return HeaderPrevalidationStatus::BudgetExceeded;
            }
            if( !got || *got == 0 ) {
                _error_detail = "Truncated XAR TOC stream";
                return HeaderPrevalidationStatus::Malformed;
            }
            comp_rem -= *got;
            z.next_in = in_buf.data();
            z.avail_in = static_cast<uInt>(*got);
            while( z.avail_in > 0 ) {
                const uint64_t out_rem = (total_out <= hdr_budget) ? (hdr_budget - total_out) : 0;
                const size_t out_cap = static_cast<size_t>(std::min<uint64_t>(out_buf.size(), out_rem + 1));
                z.next_out = out_buf.data();
                z.avail_out = static_cast<uInt>(out_cap);
                const int rc = inflate(&z, Z_NO_FLUSH);
                total_out += (out_cap - z.avail_out);
                if( total_out > hdr_budget ) {
                    _error_detail = "Archive exceeded inspection decompression limit";
                    return HeaderPrevalidationStatus::BudgetExceeded;
                }
                if( rc == Z_STREAM_END ) {
                    saw_stream_end = true;
                    break;
                }
                if( rc != Z_OK ) {
                    _error_detail = "Corrupt XAR TOC stream";
                    return HeaderPrevalidationStatus::Malformed;
                }
            }
        }
        if( !saw_stream_end ) {
            _error_detail = "Incomplete XAR TOC stream";
            return HeaderPrevalidationStatus::Malformed;
        }
        if( !_input.RewindToStart() ) {
            _error_detail = "Unable to rewind XAR stream after header validation";
            return HeaderPrevalidationStatus::Malformed;
        }
        return HeaderPrevalidationStatus::Ok;
    }

    // 2. 7-Zip: 32-byte signature header pointing to kHeader (0x01) or kEncodedHeader (0x17).
    static constexpr std::array<uint8_t, 6> k7zMagic{0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C};
    if( _prefix.size() >= 32 && std::memcmp(_prefix.data(), k7zMagic.data(), k7zMagic.size()) == 0 ) {
        const uint64_t next_hdr_off = ReadLE64(_prefix.data() + 12);
        const uint64_t next_hdr_size = ReadLE64(_prefix.data() + 20);
        if( next_hdr_size == 0 )
            return HeaderPrevalidationStatus::Ok;
        if( next_hdr_size > hdr_budget || (_options.max_read_bytes > 0 && next_hdr_size > _options.max_read_bytes) ) {
            _error_detail = "Archive exceeded inspection decompression limit";
            return HeaderPrevalidationStatus::BudgetExceeded;
        }
        if( !_input.CanSeek() || next_hdr_off > (std::numeric_limits<uint64_t>::max() - 32ULL) ) {
            _error_detail = "Unable to validate 7-Zip header on non-seekable stream";
            return HeaderPrevalidationStatus::Malformed;
        }
        const uint64_t abs_off = 32ULL + next_hdr_off;
        if( abs_off > _file_size || next_hdr_size > (_file_size - abs_off) ||
            abs_off > static_cast<uint64_t>(std::numeric_limits<int64_t>::max()) ) {
            _error_detail = "Malformed 7-Zip header offset";
            return HeaderPrevalidationStatus::Malformed;
        }
        if( !_input.Seek(static_cast<int64_t>(abs_off), VFSFile::Seek_Set) ) {
            if( _input.Cancelled() )
                return HeaderPrevalidationStatus::Cancelled;
            if( _input.BudgetExceeded() ) {
                _error_detail = "Archive exceeded inspection decompression limit";
                return HeaderPrevalidationStatus::BudgetExceeded;
            }
            _error_detail = "Unable to seek to 7-Zip header";
            return HeaderPrevalidationStatus::Malformed;
        }
        std::vector<uint8_t> hdr_bytes(static_cast<size_t>(next_hdr_size));
        if( !_input.ReadExact(hdr_bytes.data(), hdr_bytes.size()) ) {
            if( _input.Cancelled() )
                return HeaderPrevalidationStatus::Cancelled;
            if( _input.BudgetExceeded() ) {
                _error_detail = "Archive exceeded inspection decompression limit";
                return HeaderPrevalidationStatus::BudgetExceeded;
            }
            _error_detail = "Truncated 7-Zip header";
            return HeaderPrevalidationStatus::Malformed;
        }

        SevenZipCursor cur{.data = hdr_bytes, .pos = 0};
        const auto top_id = cur.ReadByte();
        if( !top_id ) {
            _error_detail = "Empty 7-Zip header";
            return HeaderPrevalidationStatus::Malformed;
        }
        if( *top_id == 0x01 ) { // kHeader (uncompressed; already bounded by next_hdr_size <= hdr_budget)
            if( !_input.RewindToStart() ) {
                _error_detail = "Unable to rewind 7-Zip stream";
                return HeaderPrevalidationStatus::Malformed;
            }
            return HeaderPrevalidationStatus::Ok;
        }
        if( *top_id != 0x17 ) { // Must be kHeader or kEncodedHeader
            _error_detail = "Unsupported 7-Zip header type";
            return HeaderPrevalidationStatus::Malformed;
        }

        // Strict parse of kEncodedHeader (0x17): never silently return Ok on incomplete/unknown fields.
        constexpr uint64_t kMaxFolders = 16;
        constexpr uint64_t kMaxCodersPerFolder = 4;
        uint64_t total_packed = 0;
        uint64_t total_unpacked = 0;
        std::vector<uint64_t> folder_out_streams;
        bool saw_unpack_info = false;
        bool saw_coders_unpack_size = false;
        bool saw_top_end = false;

        while( const auto prop = cur.ReadByte() ) {
            if( *prop == 0x00 ) { // kEnd
                saw_top_end = true;
                break;
            }
            if( *prop == 0x06 ) { // kPackInfo
                if( !cur.ReadUint64() ) {
                    _error_detail = "Malformed 7-Zip PackInfo";
                    return HeaderPrevalidationStatus::Malformed;
                }
                const auto num_pack = cur.ReadUint64();
                if( !num_pack || *num_pack > 256 ) {
                    _error_detail = "Archive exceeded inspection decompression limit";
                    return HeaderPrevalidationStatus::BudgetExceeded;
                }
                bool saw_pack_end = false;
                while( const auto p = cur.ReadByte() ) {
                    if( *p == 0x00 ) {
                        saw_pack_end = true;
                        break;
                    }
                    if( *p == 0x09 ) { // kSize
                        for( uint64_t i = 0; i < *num_pack; ++i ) {
                            const auto sz = cur.ReadUint64();
                            if( !sz ) {
                                _error_detail = "Malformed 7-Zip PackInfo size";
                                return HeaderPrevalidationStatus::Malformed;
                            }
                            if( *sz > hdr_budget || total_packed > (hdr_budget - *sz) ) {
                                _error_detail = "Archive exceeded inspection decompression limit";
                                return HeaderPrevalidationStatus::BudgetExceeded;
                            }
                            total_packed += *sz;
                        }
                    }
                    else if( *p == 0x0A ) { // kCRC
                        const auto all_def = cur.ReadByte();
                        if( !all_def ) {
                            _error_detail = "Malformed 7-Zip PackInfo CRC";
                            return HeaderPrevalidationStatus::Malformed;
                        }
                        uint64_t defined = *num_pack;
                        if( *all_def == 0 ) {
                            defined = 0;
                            const uint64_t bytes = (*num_pack + 7ULL) / 8ULL;
                            for( uint64_t b = 0; b < bytes; ++b ) {
                                const auto bits = cur.ReadByte();
                                if( !bits ) {
                                    _error_detail = "Malformed 7-Zip PackInfo CRC bitmask";
                                    return HeaderPrevalidationStatus::Malformed;
                                }
                                for( unsigned k = 0; k < 8; ++k ) {
                                    if( (*bits & (1U << (7U - k))) != 0 )
                                        ++defined;
                                }
                            }
                        }
                        if( !cur.Skip(defined * 4ULL) ) {
                            _error_detail = "Truncated 7-Zip PackInfo CRC";
                            return HeaderPrevalidationStatus::Malformed;
                        }
                    }
                    else {
                        _error_detail = "Unsupported 7-Zip PackInfo property";
                        return HeaderPrevalidationStatus::Malformed;
                    }
                }
                if( !saw_pack_end ) {
                    _error_detail = "Unterminated 7-Zip PackInfo";
                    return HeaderPrevalidationStatus::Malformed;
                }
            }
            else if( *prop == 0x07 ) { // kUnpackInfo
                saw_unpack_info = true;
                bool saw_unpack_end = false;
                while( const auto p = cur.ReadByte() ) {
                    if( *p == 0x00 ) {
                        saw_unpack_end = true;
                        break;
                    }
                    if( *p == 0x0B ) { // kFolder
                        const auto num_folders = cur.ReadUint64();
                        const auto external = cur.ReadByte();
                        if( !num_folders || !external || *external != 0 || *num_folders == 0 ||
                            *num_folders > kMaxFolders ) {
                            _error_detail = "Archive exceeded inspection decompression limit";
                            return HeaderPrevalidationStatus::BudgetExceeded;
                        }
                        folder_out_streams.clear();
                        folder_out_streams.reserve(static_cast<size_t>(*num_folders));
                        for( uint64_t f = 0; f < *num_folders; ++f ) {
                            const auto num_coders = cur.ReadUint64();
                            if( !num_coders || *num_coders == 0 || *num_coders > kMaxCodersPerFolder ) {
                                _error_detail = "Archive exceeded inspection decompression limit";
                                return HeaderPrevalidationStatus::BudgetExceeded;
                            }
                            uint64_t in_streams = 0;
                            uint64_t out_streams = 0;
                            for( uint64_t c = 0; c < *num_coders; ++c ) {
                                const auto flags = cur.ReadByte();
                                if( !flags ) {
                                    _error_detail = "Malformed 7-Zip coder flags";
                                    return HeaderPrevalidationStatus::Malformed;
                                }
                                const uint8_t id_size = *flags & 0x0FU;
                                if( id_size > cur.data.size() - cur.pos ) {
                                    _error_detail = "Truncated 7-Zip coder id";
                                    return HeaderPrevalidationStatus::Malformed;
                                }
                                const std::span<const uint8_t> coder_id = cur.data.subspan(cur.pos, id_size);
                                cur.pos += id_size;

                                uint64_t cin = 1;
                                uint64_t cout = 1;
                                if( (*flags & 0x10U) != 0 ) {
                                    const auto iv = cur.ReadUint64();
                                    const auto ov = cur.ReadUint64();
                                    if( !iv || !ov || *iv == 0 || *ov == 0 || *iv > 16 || *ov > 16 ) {
                                        _error_detail = "Archive exceeded inspection decompression limit";
                                        return HeaderPrevalidationStatus::BudgetExceeded;
                                    }
                                    cin = *iv;
                                    cout = *ov;
                                }
                                in_streams += cin;
                                out_streams += cout;

                                std::span<const uint8_t> coder_props;
                                if( (*flags & 0x20U) != 0 ) {
                                    const auto props_sz = cur.ReadUint64();
                                    if( !props_sz || *props_sz > 256 || *props_sz > (cur.data.size() - cur.pos) ) {
                                        _error_detail = "Malformed 7-Zip coder properties";
                                        return HeaderPrevalidationStatus::Malformed;
                                    }
                                    coder_props = cur.data.subspan(cur.pos, static_cast<size_t>(*props_sz));
                                    cur.pos += static_cast<size_t>(*props_sz);
                                }

                                if( !Validate7zHeaderCoder(coder_id, coder_props) ) {
                                    _error_detail = "Archive exceeded inspection decompression limit";
                                    return HeaderPrevalidationStatus::BudgetExceeded;
                                }
                            }
                            if( out_streams == 0 || in_streams < (out_streams - 1ULL) ) {
                                _error_detail = "Malformed 7-Zip folder bind pairs";
                                return HeaderPrevalidationStatus::Malformed;
                            }
                            const uint64_t bind_pairs = out_streams - 1ULL;
                            for( uint64_t bp = 0; bp < bind_pairs; ++bp ) {
                                if( !cur.ReadUint64() || !cur.ReadUint64() ) {
                                    _error_detail = "Truncated 7-Zip bind pairs";
                                    return HeaderPrevalidationStatus::Malformed;
                                }
                            }
                            const uint64_t packed_streams = in_streams - bind_pairs;
                            if( packed_streams > 1 ) {
                                for( uint64_t ps = 0; ps < packed_streams; ++ps ) {
                                    if( !cur.ReadUint64() ) {
                                        _error_detail = "Truncated 7-Zip packed stream indices";
                                        return HeaderPrevalidationStatus::Malformed;
                                    }
                                }
                            }
                            folder_out_streams.push_back(out_streams);
                        }
                    }
                    else if( *p == 0x0C ) { // kCodersUnpackSize
                        if( folder_out_streams.empty() ) {
                            _error_detail = "Malformed 7-Zip CodersUnpackSize without Folder";
                            return HeaderPrevalidationStatus::Malformed;
                        }
                        saw_coders_unpack_size = true;
                        for( const uint64_t streams : folder_out_streams ) {
                            for( uint64_t s = 0; s < streams; ++s ) {
                                const auto unpack_sz = cur.ReadUint64();
                                if( !unpack_sz ) {
                                    _error_detail = "Truncated 7-Zip CodersUnpackSize";
                                    return HeaderPrevalidationStatus::Malformed;
                                }
                                if( *unpack_sz > hdr_budget || total_unpacked > (hdr_budget - *unpack_sz) ) {
                                    _error_detail = "Archive exceeded inspection decompression limit";
                                    return HeaderPrevalidationStatus::BudgetExceeded;
                                }
                                total_unpacked += *unpack_sz;
                            }
                        }
                    }
                    else if( *p == 0x0A ) { // kCRC
                        const auto all_def = cur.ReadByte();
                        if( !all_def ) {
                            _error_detail = "Malformed 7-Zip UnpackInfo CRC";
                            return HeaderPrevalidationStatus::Malformed;
                        }
                        uint64_t defined = folder_out_streams.size();
                        if( *all_def == 0 ) {
                            defined = 0;
                            const uint64_t bytes = (folder_out_streams.size() + 7ULL) / 8ULL;
                            for( uint64_t b = 0; b < bytes; ++b ) {
                                const auto bits = cur.ReadByte();
                                if( !bits ) {
                                    _error_detail = "Malformed 7-Zip UnpackInfo CRC bitmask";
                                    return HeaderPrevalidationStatus::Malformed;
                                }
                                for( unsigned k = 0; k < 8; ++k ) {
                                    if( (*bits & (1U << (7U - k))) != 0 )
                                        ++defined;
                                }
                            }
                        }
                        if( !cur.Skip(defined * 4ULL) ) {
                            _error_detail = "Truncated 7-Zip UnpackInfo CRC";
                            return HeaderPrevalidationStatus::Malformed;
                        }
                    }
                    else {
                        _error_detail = "Unsupported 7-Zip UnpackInfo property";
                        return HeaderPrevalidationStatus::Malformed;
                    }
                }
                if( !saw_unpack_end ) {
                    _error_detail = "Unterminated 7-Zip UnpackInfo";
                    return HeaderPrevalidationStatus::Malformed;
                }
            }
            else {
                _error_detail = "Unsupported 7-Zip EncodedHeader property";
                return HeaderPrevalidationStatus::Malformed;
            }
        }

        if( !saw_top_end || !saw_unpack_info || !saw_coders_unpack_size ) {
            _error_detail = "Incomplete 7-Zip EncodedHeader";
            return HeaderPrevalidationStatus::Malformed;
        }
        if( !_input.RewindToStart() ) {
            _error_detail = "Unable to rewind 7-Zip stream after header validation";
            return HeaderPrevalidationStatus::Malformed;
        }
        return HeaderPrevalidationStatus::Ok;
    }

    return HeaderPrevalidationStatus::Ok;
}

struct ContainerMediator {
    BoundedInputStream *input = nullptr;
    BoundedDecompressingStream *decompressor = nullptr;
    std::unique_ptr<uint8_t[]> buf{new uint8_t[kInspectionReadChunkSize]};

    static la_ssize_t ReadCallback(struct ::archive * /*_arc*/, void *_client_data, const void **_buff)
    {
        auto *self = static_cast<ContainerMediator *>(_client_data);
        *_buff = self->buf.get();
        const std::optional<size_t> got = (self->decompressor != nullptr)
                                              ? self->decompressor->Read(self->buf.get(), kInspectionReadChunkSize)
                                              : self->input->Read(self->buf.get(), kInspectionReadChunkSize);
        if( !got )
            return ARCHIVE_FATAL;
        return static_cast<la_ssize_t>(*got);
    }

    static la_int64_t
    SeekCallback(struct ::archive * /*_arc*/, void *_client_data, const la_int64_t _offset, const int _whence)
    {
        auto *self = static_cast<ContainerMediator *>(_client_data);
        if( self->decompressor != nullptr || self->input == nullptr )
            return ARCHIVE_FATAL;
        const auto res = self->input->Seek(_offset, _whence);
        if( !res )
            return ARCHIVE_FATAL;
        return static_cast<la_int64_t>(*res);
    }
};

// Container-only reader: ZERO libarchive decompression filters are registered so all outer
// decompression passes through BoundedDecompressingStream with exact byte metering.
// Formats with internal compressed metadata (XAR, 7-Zip) are enabled only on direct uncompressed
// streams that passed PrevalidateCompressedContainerHeader().
struct ::archive *CreateContainerReader(const bool _allow_compressed_metadata_formats)
{
    struct ::archive *arc = archive_read_new();
    if( arc == nullptr )
        return nullptr;

    archive_read_support_filter_none(arc);

    archive_read_support_format_ar(arc);
    archive_read_support_format_cpio(arc);
    archive_read_support_format_lha(arc);
    archive_read_support_format_mtree(arc);
    archive_read_support_format_tar(arc);
    if( _allow_compressed_metadata_formats ) {
        archive_read_support_format_xar(arc);
        archive_read_support_format_7zip(arc);
    }
    archive_read_support_format_cab(arc);
    archive_read_support_format_iso9660(arc);
    archive_read_support_format_warc(arc);
    archive_read_support_format_zip(arc);
    archive_read_support_format_rar(arc);
    archive_read_support_format_rar5(arc);
    archive_read_support_format_empty(arc);
    return arc;
}

// Streams JSON-lines output directly from a RAR helper process, enforcing record-size, total-byte,
// header-count, path-length/depth, and entry-count limits BEFORE allocating entries, and terminating
// and reaping the child process immediately when any limit is reached.
std::optional<ArchiveInspectionResult> StreamInspectRarHelperCommand(const std::string &_executable,
                                                                     const std::vector<std::string> &_args,
                                                                     const ArchiveInspectionOptions &_options,
                                                                     const VFSCancelChecker &_cancel_checker,
                                                                     const uint64_t _compressed_size,
                                                                     const time_t _archive_mtime)
{
    ArchiveInspectionResult result;
    result.format_name = "RAR";
    result.compressed_size = _compressed_size;
    result.archive_mtime = _archive_mtime;
    result.is_streaming_format = false;

    std::expected<rar::ChildProcess, Error> process = rar::ChildProcess::Spawn(_executable, _args, std::nullopt);
    if( !process )
        return std::nullopt;
    const auto terminate_process = at_scope_end([&] { process->Terminate(); });

    const size_t max_raw_path_bytes = MaxRawPathBytes(_options.max_path_bytes);
    const size_t max_headers = MaxHeadersToScan(_options.max_entries);
    const size_t max_line_bytes = (max_raw_path_bytes > 0)
                                      ? std::clamp(max_raw_path_bytes * 4, size_t{65536}, kMaxRarSingleLineBytes)
                                      : kMaxRarSingleLineBytes;
    const size_t max_total_bytes =
        (_options.max_read_bytes > 0)
            ? static_cast<size_t>(std::min<uint64_t>(_options.max_read_bytes, kMaxRarTotalOutputBytes))
            : kMaxRarTotalOutputBytes;

    size_t headers_seen = 0;
    bool stopped_at_limit = false;
    bool parse_failed = false;

    const rar::ReadLinesStatus read_status = rar::ReadChildLines(
        *process,
        _cancel_checker,
        max_line_bytes,
        max_total_bytes,
        kRarHelperInspectTimeout,
        [&](const std::string_view _line) -> bool {
            const rar::ParsedListingLine parsed =
                rar::ParseListingLine(_line, max_raw_path_bytes, /*_split_components=*/false);
            if( parsed.status == rar::ListingLineStatus::Empty || parsed.status == rar::ListingLineStatus::Done )
                return true;
            if( parsed.status == rar::ListingLineStatus::Invalid ) {
                parse_failed = true;
                return false;
            }

            if( max_headers > 0 && headers_seen >= max_headers ) {
                result.truncated = true;
                stopped_at_limit = true;
                return false;
            }
            ++headers_seen;

            if( parsed.status == rar::ListingLineStatus::OversizedName ) {
                result.truncated = true;
                return true;
            }

            const rar::Entry &src = *parsed.entry;
            NormalizedPathResult norm = NormalizeEntryPath(src.name, _options.max_path_bytes, _options.max_path_depth);
            if( norm.status == NormalizePathStatus::LimitExceeded ) {
                result.truncated = true;
                return true;
            }
            if( norm.status != NormalizePathStatus::Ok )
                return true;

            if( src.encrypted )
                result.has_encrypted_entries = true;

            if( _options.max_entries > 0 && result.entries.size() >= _options.max_entries ) {
                result.truncated = true;
                stopped_at_limit = true;
                return false;
            }

            ArchiveInspectionEntry entry;
            entry.path = std::move(norm.path);
            entry.uncompressed_size = src.dir ? 0 : src.size;
            entry.mtime = src.mtime;
            entry.is_dir = src.dir;
            entry.is_symlink = src.IsLink();
            entry.is_encrypted = src.encrypted;
            if( src.link_target &&
                (_options.max_path_bytes == 0 || src.link_target->size() <= _options.max_path_bytes) )
                entry.symlink_target = *src.link_target;

            if( entry.is_dir ) {
                ++result.dir_count;
            }
            else {
                ++result.file_count;
                result.uncompressed_size += entry.uncompressed_size;
            }
            result.entries.push_back(std::move(entry));
            return true;
        });

    switch( read_status ) {
        case rar::ReadLinesStatus::Cancelled:
            process->Terminate();
            result.status = ArchiveInspectionStatus::Cancelled;
            result.entries.clear();
            return result;
        case rar::ReadLinesStatus::TimedOut:
        case rar::ReadLinesStatus::Error:
            process->Terminate();
            return std::nullopt;
        case rar::ReadLinesStatus::LineTooLong:
        case rar::ReadLinesStatus::OutputTooLarge:
            process->Terminate();
            result.truncated = true;
            result.status = ArchiveInspectionStatus::Ok;
            return result;
        case rar::ReadLinesStatus::StoppedByCallback:
            if( stopped_at_limit ) {
                process->Terminate();
                result.status = ArchiveInspectionStatus::Ok;
                return result;
            }
            // Stopped early (e.g. malformed output): close stdout so a noisy child writing past
            // the pipe buffer receives SIGPIPE/EPIPE instead of stalling WaitFor().
            process->CloseStdout();
            break;
        case rar::ReadLinesStatus::Completed:
            break;
    }

    constexpr std::chrono::milliseconds kParseFailExitTimeout{250};
    const std::chrono::milliseconds exit_timeout = parse_failed ? kParseFailExitTimeout : rar::kHelperExitTimeout;
    const std::expected<std::optional<int>, Error> exit_code = process->WaitFor(exit_timeout);
    if( !exit_code || !exit_code->has_value() ) {
        process->Terminate();
        return std::nullopt;
    }

    if( **exit_code != 0 ) {
        const Error mapped = rar::ErrorForHelperExitCode(**exit_code);
        if( mapped == Error{Error::POSIX, ECANCELED} ) {
            result.status = ArchiveInspectionStatus::Cancelled;
            result.entries.clear();
            return result;
        }
        if( mapped == Error{Error::POSIX, ENEEDAUTH} ) {
            result.status = ArchiveInspectionStatus::EncryptedHeaders;
            result.has_encrypted_entries = true;
            result.entries.clear();
            return result;
        }
        return std::nullopt;
    }

    if( parse_failed )
        return std::nullopt;

    result.status = ArchiveInspectionStatus::Ok;
    return result;
}

std::optional<ArchiveInspectionResult> TryInspectWithRarHelper(const VFSHostPtr &_host,
                                                               const std::string_view _path,
                                                               const ArchiveInspectionOptions &_options,
                                                               const VFSCancelChecker &_cancel_checker,
                                                               const uint64_t _compressed_size,
                                                               const time_t _archive_mtime)
{
    if( !_host || !_host->IsNativeFS() )
        return std::nullopt;

    const std::optional<std::string> helper_path = rar::FindHelper();
    if( !helper_path )
        return std::nullopt;

    if( !rar::LooksLikeRarArchive(*_host, _path, _cancel_checker) )
        return std::nullopt;

    const std::vector<std::string> args{"list", std::string{_path}};
    return StreamInspectRarHelperCommand(
        *helper_path, args, _options, _cancel_checker, _compressed_size, _archive_mtime);
}

ArchiveInspectionResult InspectArchiveFileImpl(const VFSFilePtr &_file,
                                               const std::string_view _path_hint,
                                               const ArchiveInspectionOptions &_options,
                                               const VFSCancelChecker &_cancel_checker,
                                               const uint64_t _known_compressed_size,
                                               const time_t _known_mtime)
{
    ArchiveInspectionResult result;
    result.compressed_size = _known_compressed_size;
    result.archive_mtime = _known_mtime;
    result.is_streaming_format = IsStreamingArchivePath(_path_hint);
    result.format_name = GuessArchiveFormatLabel(_path_hint);

    if( _cancel_checker && _cancel_checker() ) {
        result.status = ArchiveInspectionStatus::Cancelled;
        return result;
    }

    if( !_file ) {
        result.status = ArchiveInspectionStatus::Error;
        result.error_detail = "Null archive file handle";
        return result;
    }

    const VFSHostPtr file_host = _file->Host();
    const bool is_remote_host = file_host && !file_host->IsNativeFS() && file_host != VFSHost::DummyHost();
    const auto should_defer = [&] {
        if( _options.force_scan )
            return false;
        if( is_remote_host && result.compressed_size > _options.remote_auto_scan_limit )
            return true;
        if( result.is_streaming_format && result.compressed_size > _options.streaming_auto_scan_limit )
            return true;
        return false;
    };

    if( result.compressed_size > 0 && should_defer() ) {
        result.status = ArchiveInspectionStatus::DeferredLargeArchive;
        return result;
    }

    bool opened_here = false;
    if( !_file->IsOpened() ) {
        const auto open_rc = _file->Open(VFSFlags::OF_Read, _cancel_checker);
        if( !open_rc ) {
            result.status = ArchiveInspectionStatus::Error;
            result.error_detail = open_rc.error().LocalizedFailureReason();
            return result;
        }
        opened_here = true;
    }
    const auto close_if_opened = at_scope_end([&] {
        if( opened_here )
            std::ignore = _file->Close();
    });

    if( result.compressed_size == 0 ) {
        if( const auto sz = _file->Size(); sz )
            result.compressed_size = *sz;
    }
    if( result.compressed_size == 0 ) {
        result.status = ArchiveInspectionStatus::NotAnArchive;
        return result;
    }

    if( should_defer() ) {
        result.status = ArchiveInspectionStatus::DeferredLargeArchive;
        return result;
    }

    if( _file->GetReadParadigm() >= VFSFile::ReadParadigm::Seek ) {
        std::ignore = _file->Seek(0, VFSFile::Seek_Set);
    }

    BoundedInputStream input{_file, _cancel_checker, _options.max_read_bytes};
    const std::span<const uint8_t> prefix = input.SniffPrefix(64);
    if( input.Cancelled() ) {
        result.status = ArchiveInspectionStatus::Cancelled;
        return result;
    }
    if( input.BudgetExceeded() ) {
        result.status = ArchiveInspectionStatus::Error;
        result.error_detail = "Archive exceeded inspection decompression limit";
        return result;
    }
    if( prefix.empty() ) {
        result.status = ArchiveInspectionStatus::NotAnArchive;
        return result;
    }

    const int detected_filter = DetectOuterCompressionFilter(prefix, _path_hint);
    std::unique_ptr<BoundedDecompressingStream> decompressor;
    if( detected_filter != ARCHIVE_FILTER_NONE ) {
        decompressor =
            std::make_unique<BoundedDecompressingStream>(input, detected_filter, _options.max_decompressed_bytes);
        if( !decompressor->IsReady() ) {
            result.status = ArchiveInspectionStatus::Error;
            result.error_detail = "Failed to initialize archive stream decoder";
            return result;
        }
    }
    else {
        const HeaderPrevalidationStatus pre =
            PrevalidateCompressedContainerHeader(input, prefix, result.compressed_size, _options, result.error_detail);
        if( pre == HeaderPrevalidationStatus::Cancelled ) {
            result.status = ArchiveInspectionStatus::Cancelled;
            return result;
        }
        if( pre == HeaderPrevalidationStatus::BudgetExceeded ) {
            result.status = ArchiveInspectionStatus::Error;
            return result;
        }
        if( pre == HeaderPrevalidationStatus::Malformed ) {
            result.status = ArchiveInspectionStatus::NotAnArchive;
            return result;
        }
    }

    const auto make_raw_stream_result = [&]() -> std::optional<ArchiveInspectionResult> {
        if( detected_filter == ARCHIVE_FILTER_NONE || !decompressor )
            return std::nullopt;
        if( decompressor->Cancelled() || decompressor->BudgetExceeded() || decompressor->HasDecodeError() )
            return std::nullopt;
        if( !decompressor->SawValidStream() || !ArchiveRawHost::HasSupportedExtension(_path_hint) )
            return std::nullopt;

        ArchiveInspectionResult raw_res;
        raw_res.status = ArchiveInspectionStatus::Ok;
        raw_res.compressed_size = result.compressed_size;
        raw_res.archive_mtime = result.archive_mtime;
        raw_res.is_streaming_format = true;
        raw_res.uncompressed_size_unknown = true;
        raw_res.format_name = FormatDisplayName(ARCHIVE_FORMAT_RAW, detected_filter, _path_hint);
        raw_res.file_count = 1;

        const std::string_view deduced = ArchiveRawHost::DeduceFilename(_path_hint);
        ArchiveInspectionEntry entry;
        entry.path = deduced.empty() ? std::string{"data"} : std::string{deduced};
        entry.is_dir = false;
        entry.uncompressed_size = 0;
        entry.mtime = result.archive_mtime;
        raw_res.entries.push_back(std::move(entry));
        return raw_res;
    };

    struct ::archive *arc = CreateContainerReader(detected_filter == ARCHIVE_FILTER_NONE);
    if( arc == nullptr ) {
        result.status = ArchiveInspectionStatus::Error;
        result.error_detail = "Failed to initialize libarchive reader";
        return result;
    }
    const auto free_arc = at_scope_end([&] { archive_read_free(arc); });

    ContainerMediator mediator;
    mediator.input = &input;
    mediator.decompressor = decompressor.get();
    archive_read_set_callback_data(arc, &mediator);
    archive_read_set_read_callback(arc, ContainerMediator::ReadCallback);
    if( !decompressor && input.CanRandomAccess() )
        archive_read_set_seek_callback(arc, ContainerMediator::SeekCallback);

    const auto is_cancelled = [&] {
        return input.Cancelled() || (decompressor && decompressor->Cancelled()) ||
               (_cancel_checker && _cancel_checker());
    };
    const auto is_budget_exceeded = [&] {
        return input.BudgetExceeded() || (decompressor && decompressor->BudgetExceeded());
    };

    const int open_res = archive_read_open1(arc);
    if( is_cancelled() ) {
        result.status = ArchiveInspectionStatus::Cancelled;
        return result;
    }
    if( is_budget_exceeded() ) {
        result.status = ArchiveInspectionStatus::Error;
        result.error_detail = "Archive exceeded inspection decompression limit";
        return result;
    }

    if( open_res != ARCHIVE_OK ) {
        const char *err_str = archive_error_string(arc);
        if( err_str != nullptr && IsEncryptedErrorText(err_str) ) {
            result.status = ArchiveInspectionStatus::EncryptedHeaders;
            result.has_encrypted_entries = true;
            return result;
        }
        if( auto raw = make_raw_stream_result() )
            return *raw;
        result.status = ArchiveInspectionStatus::NotAnArchive;
        if( err_str != nullptr )
            result.error_detail = err_str;
        return result;
    }

    std::optional<CFStringEncoding> detected_encoding;
    StackAllocator alloc;
    std::pmr::string decoded_path{&alloc};
    std::pmr::string decoded_link{&alloc};

    const size_t max_raw_path_bytes = MaxRawPathBytes(_options.max_path_bytes);
    const size_t max_headers = MaxHeadersToScan(_options.max_entries);
    size_t headers_seen = 0;

    struct ::archive_entry *aentry = nullptr;
    int ret = ARCHIVE_OK;
    while( (ret = archive_read_next_header(arc, &aentry)) == ARCHIVE_OK ) {
        if( is_cancelled() ) {
            result.status = ArchiveInspectionStatus::Cancelled;
            result.entries.clear();
            return result;
        }
        if( max_headers > 0 && headers_seen >= max_headers ) {
            result.truncated = true;
            break;
        }
        ++headers_seen;

        const struct stat *st = archive_entry_stat(aentry);
        const bool is_dir = (st != nullptr) && ((st->st_mode & S_IFMT) == S_IFDIR);
        const uint64_t entry_uncompressed_size =
            (st != nullptr && !is_dir && st->st_size > 0) ? static_cast<uint64_t>(st->st_size) : 0;

        const auto exceeds_scan_budget = [&] {
            if( decompressor && _options.max_decompressed_bytes > 0 ) {
                const uint64_t decompressed_so_far = decompressor->BytesProduced();
                if( decompressed_so_far >= _options.max_decompressed_bytes ||
                    entry_uncompressed_size > (_options.max_decompressed_bytes - decompressed_so_far) ) {
                    return true;
                }
            }
            else if( !input.CanRandomAccess() && _options.max_read_bytes > 0 ) {
                const uint64_t read_so_far = input.TotalBytesRead();
                if( read_so_far >= _options.max_read_bytes ||
                    entry_uncompressed_size > (_options.max_read_bytes - read_so_far) ) {
                    return true;
                }
            }
            return false;
        };

        const char *raw_path = archive_entry_pathname(aentry);
        if( st == nullptr || raw_path == nullptr || raw_path[0] == '\0' ) {
            if( exceeds_scan_budget() ) {
                result.truncated = true;
                break;
            }
            continue;
        }

        const std::string_view raw_path_sv{raw_path};
        if( max_raw_path_bytes > 0 && raw_path_sv.size() > max_raw_path_bytes ) {
            result.truncated = true;
            if( exceeds_scan_budget() )
                break;
            continue;
        }

        DecodeEntryPathname(raw_path_sv, detected_encoding, decoded_path);
        NormalizedPathResult norm = NormalizeEntryPath(decoded_path, _options.max_path_bytes, _options.max_path_depth);
        if( norm.status == NormalizePathStatus::LimitExceeded ) {
            result.truncated = true;
            if( exceeds_scan_budget() )
                break;
            continue;
        }
        if( norm.status != NormalizePathStatus::Ok ) {
            if( exceeds_scan_budget() ) {
                result.truncated = true;
                break;
            }
            continue;
        }

        const bool entry_encrypted =
            archive_entry_is_data_encrypted(aentry) > 0 || archive_entry_is_metadata_encrypted(aentry) > 0;
        if( entry_encrypted )
            result.has_encrypted_entries = true;

        if( _options.max_entries > 0 && result.entries.size() >= _options.max_entries ) {
            result.truncated = true;
            break;
        }

        const bool is_symlink = (st->st_mode & S_IFMT) == S_IFLNK;

        ArchiveInspectionEntry entry;
        entry.path = std::move(norm.path);
        entry.is_dir = is_dir;
        entry.is_symlink = is_symlink;
        entry.is_encrypted = entry_encrypted;
        entry.uncompressed_size = entry_uncompressed_size;

        if( archive_entry_mtime_is_set(aentry) != 0 && st->st_mtimespec.tv_sec != 0 )
            entry.mtime = st->st_mtimespec.tv_sec;

        if( is_symlink ) {
            if( const char *raw_link = archive_entry_symlink(aentry); raw_link != nullptr && raw_link[0] != '\0' ) {
                const std::string_view raw_link_sv{raw_link};
                if( max_raw_path_bytes == 0 || raw_link_sv.size() <= max_raw_path_bytes ) {
                    DecodeEntryPathname(raw_link_sv, detected_encoding, decoded_link);
                    if( _options.max_path_bytes == 0 || decoded_link.size() <= _options.max_path_bytes )
                        entry.symlink_target.assign(decoded_link.data(), decoded_link.size());
                }
            }
        }

        if( is_dir ) {
            ++result.dir_count;
        }
        else {
            ++result.file_count;
            result.uncompressed_size += entry.uncompressed_size;
        }
        result.entries.push_back(std::move(entry));

        // Stop before calling archive_read_next_header again if skipping this entry's
        // payload would exceed the decompression or sequential-read budget.
        if( exceeds_scan_budget() ) {
            result.truncated = true;
            break;
        }
    }

    if( is_cancelled() ) {
        result.status = ArchiveInspectionStatus::Cancelled;
        result.entries.clear();
        return result;
    }

    const int fmt_code = archive_format(arc);
    result.format_name = FormatDisplayName(fmt_code, detected_filter, _path_hint);

    if( is_budget_exceeded() ) {
        if( !result.entries.empty() ) {
            result.truncated = true;
            result.status = ArchiveInspectionStatus::Ok;
            return result;
        }
        result.status = ArchiveInspectionStatus::Error;
        result.error_detail = "Archive exceeded inspection decompression limit";
        return result;
    }

    const char *err_str = archive_error_string(arc);
    const bool err_indicates_encrypted = (err_str != nullptr && IsEncryptedErrorText(err_str));
    const bool arc_has_encrypted = archive_read_has_encrypted_entries(arc) > 0;
    if( arc_has_encrypted )
        result.has_encrypted_entries = true;

    if( result.entries.empty() && (err_indicates_encrypted || (arc_has_encrypted && ret != ARCHIVE_EOF)) ) {
        result.status = ArchiveInspectionStatus::EncryptedHeaders;
        result.has_encrypted_entries = true;
        return result;
    }

    if( ret == ARCHIVE_EOF || result.truncated ) {
        if( !result.entries.empty() || IsRecognizedContainerFormat(fmt_code) ) {
            result.status = ArchiveInspectionStatus::Ok;
            return result;
        }
        if( auto raw = make_raw_stream_result() )
            return *raw;
        result.status = ArchiveInspectionStatus::NotAnArchive;
        return result;
    }
    if( !result.entries.empty() && result.has_encrypted_entries && err_indicates_encrypted ) {
        result.status = ArchiveInspectionStatus::Ok;
        return result;
    }
    if( auto raw = make_raw_stream_result() )
        return *raw;

    result.status = ArchiveInspectionStatus::NotAnArchive;
    if( err_str != nullptr )
        result.error_detail = err_str;
    return result;
}

} // namespace archive_inspection_detail
} // namespace

bool IsStreamingArchivePath(const std::string_view _path) noexcept
{
    const std::string lower_name = archive_inspection_detail::ASCIILower(utility::PathManip::Filename(_path));
    if( lower_name.empty() )
        return false;

    static constexpr std::array<std::string_view, 18> kStreamingSuffixes{
        ".tar.gz",
        ".tar.bz2",
        ".tar.xz",
        ".tar.zst",
        ".tar.lz4",
        ".tar.lzma",
        ".tgz",
        ".tbz",
        ".tbz2",
        ".txz",
        ".tzst",
        ".cpgz",
        ".gz",
        ".gzip",
        ".bz2",
        ".bzip2",
        ".xz",
        ".zst",
    };
    for( const std::string_view suffix : kStreamingSuffixes ) {
        if( lower_name.ends_with(suffix) )
            return true;
    }
    return lower_name.ends_with(".lzma") || lower_name.ends_with(".lz4");
}

std::string GuessArchiveFormatLabel(const std::string_view _path)
{
    const std::string lower_name = archive_inspection_detail::ASCIILower(utility::PathManip::Filename(_path));
    if( lower_name.ends_with(".tar.gz") || lower_name.ends_with(".tgz") )
        return "TAR · GZIP";
    if( lower_name.ends_with(".tar.bz2") || lower_name.ends_with(".tbz2") || lower_name.ends_with(".tbz") )
        return "TAR · BZIP2";
    if( lower_name.ends_with(".tar.xz") || lower_name.ends_with(".txz") )
        return "TAR · XZ";
    if( lower_name.ends_with(".tar.zst") || lower_name.ends_with(".tzst") )
        return "TAR · ZSTD";
    if( lower_name.ends_with(".tar.lz4") )
        return "TAR · LZ4";
    if( lower_name.ends_with(".tar.lzma") )
        return "TAR · LZMA";
    if( lower_name.ends_with(".cpgz") )
        return "CPIO · GZIP";

    const std::string ext = archive_inspection_detail::ASCIILower(utility::PathManip::Extension(lower_name));
    if( ext == "zip" )
        return "ZIP";
    if( ext == "jar" )
        return "JAR";
    if( ext == "war" )
        return "WAR";
    if( ext == "ear" )
        return "EAR";
    if( ext == "apk" )
        return "APK";
    if( ext == "ipa" )
        return "IPA";
    if( ext == "whl" )
        return "WHL";
    if( ext == "7z" )
        return "7-Zip";
    if( ext == "rar" )
        return "RAR";
    if( ext == "tar" )
        return "TAR";
    if( ext == "iso" )
        return "ISO 9660";
    if( ext == "cab" )
        return "CAB";
    if( ext == "xar" )
        return "XAR";
    if( ext == "cpio" )
        return "CPIO";
    if( ext == "pax" )
        return "PAX";
    if( ext == "ar" || ext == "deb" )
        return ext == "deb" ? "DEB" : "AR";
    if( ext == "lha" )
        return "LHA";
    if( ext == "mtree" )
        return "MTREE";
    if( ext == "gz" || ext == "gzip" )
        return "GZIP";
    if( ext == "bz2" || ext == "bzip2" )
        return "BZIP2";
    if( ext == "xz" )
        return "XZ";
    if( ext == "zst" )
        return "ZSTD";
    if( ext == "lz4" )
        return "LZ4";
    if( ext == "lzma" )
        return "LZMA";
    return "ARCHIVE";
}

ArchiveInspectionResult InspectArchive(const VFSHostPtr &_host,
                                       const std::string_view _path,
                                       const ArchiveInspectionOptions &_options,
                                       const VFSCancelChecker &_cancel_checker)
{
    ArchiveInspectionResult result;
    result.format_name = GuessArchiveFormatLabel(_path);
    result.is_streaming_format = IsStreamingArchivePath(_path);

    if( _cancel_checker && _cancel_checker() ) {
        result.status = ArchiveInspectionStatus::Cancelled;
        return result;
    }

    if( !_host || _path.empty() ) {
        result.status = ArchiveInspectionStatus::Error;
        result.error_detail = "Invalid host or path";
        return result;
    }

    const std::expected<VFSStat, Error> st = _host->Stat(_path, 0, _cancel_checker);
    if( _cancel_checker && _cancel_checker() ) {
        result.status = ArchiveInspectionStatus::Cancelled;
        return result;
    }
    if( !st ) {
        result.status = ArchiveInspectionStatus::Error;
        result.error_detail = st.error().LocalizedFailureReason();
        return result;
    }

    result.compressed_size = st->size;
    result.archive_mtime = st->mtime.tv_sec;
    if( st->size == 0 ) {
        result.status = ArchiveInspectionStatus::NotAnArchive;
        return result;
    }

    if( !_options.force_scan ) {
        if( !_host->IsNativeFS() && st->size > _options.remote_auto_scan_limit ) {
            result.status = ArchiveInspectionStatus::DeferredLargeArchive;
            return result;
        }
        if( result.is_streaming_format && st->size > _options.streaming_auto_scan_limit ) {
            result.status = ArchiveInspectionStatus::DeferredLargeArchive;
            return result;
        }
    }

    if( auto rar_res = archive_inspection_detail::TryInspectWithRarHelper(
            _host, _path, _options, _cancel_checker, st->size, st->mtime.tv_sec) ) {
        return *rar_res;
    }

    const std::expected<VFSFilePtr, Error> exp_file = _host->CreateFile(_path, _cancel_checker);
    if( !exp_file ) {
        if( _cancel_checker && _cancel_checker() ) {
            result.status = ArchiveInspectionStatus::Cancelled;
            return result;
        }
        result.status = ArchiveInspectionStatus::Error;
        result.error_detail = exp_file.error().LocalizedFailureReason();
        return result;
    }

    VFSFilePtr source_file = *exp_file;
    if( const auto open_rc = source_file->Open(VFSFlags::OF_Read, _cancel_checker); !open_rc ) {
        if( _cancel_checker && _cancel_checker() ) {
            result.status = ArchiveInspectionStatus::Cancelled;
            return result;
        }
        result.status = ArchiveInspectionStatus::Error;
        result.error_detail = open_rc.error().LocalizedFailureReason();
        return result;
    }
    const auto close_source = at_scope_end([&] { std::ignore = source_file->Close(); });

    VFSFilePtr inspect_file = source_file;
    VFSSeqToRandomROWrapperFilePtr seq_wrapper;
    if( !_host->IsNativeFS() && source_file->GetReadParadigm() < VFSFile::ReadParadigm::Random ) {
        seq_wrapper = std::make_shared<VFSSeqToRandomROWrapperFile>(source_file);
        const auto wrap_rc = seq_wrapper->Open(VFSFlags::OF_Read, _cancel_checker);
        if( !wrap_rc ) {
            if( _cancel_checker && _cancel_checker() ) {
                result.status = ArchiveInspectionStatus::Cancelled;
                return result;
            }
            result.status = ArchiveInspectionStatus::Error;
            result.error_detail = wrap_rc.error().LocalizedFailureReason();
            return result;
        }
        inspect_file = seq_wrapper;
    }
    const auto close_wrapper = at_scope_end([&] {
        if( seq_wrapper )
            std::ignore = seq_wrapper->Close();
    });

    return archive_inspection_detail::InspectArchiveFileImpl(
        inspect_file, _path, _options, _cancel_checker, st->size, st->mtime.tv_sec);
}

ArchiveInspectionResult InspectArchiveFile(const VFSFilePtr &_file,
                                           const std::string_view _path_hint,
                                           const ArchiveInspectionOptions &_options,
                                           const VFSCancelChecker &_cancel_checker)
{
    return archive_inspection_detail::InspectArchiveFileImpl(_file, _path_hint, _options, _cancel_checker, 0, 0);
}

namespace detail {

std::optional<ArchiveInspectionResult> InspectRarHelperCommand(const std::string &_executable,
                                                               const std::vector<std::string> &_args,
                                                               const ArchiveInspectionOptions &_options,
                                                               const VFSCancelChecker &_cancel_checker,
                                                               const uint64_t _compressed_size,
                                                               const time_t _archive_mtime)
{
    return archive_inspection_detail::StreamInspectRarHelperCommand(
        _executable, _args, _options, _cancel_checker, _compressed_size, _archive_mtime);
}

} // namespace detail

} // namespace nc::vfs
