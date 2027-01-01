// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ZipFastRewriter.h"
#include "Internal.h"
#include <Base/algo.h>
#include <algorithm>
#include <cerrno>
#include <cstdint>
#include <cstring>
#include <ctime>
#include <fcntl.h>
#include <string>
#include <string_view>
#include <unistd.h>
#include <unordered_map>
#include <vector>
#include <zlib.h>

namespace nc::vfs::arc {

namespace {

constexpr uint32_t kSigLFH = 0x04034b50u;
constexpr uint32_t kSigDataDesc = 0x08074b50u;
constexpr uint32_t kSigCD = 0x02014b50u;
constexpr uint32_t kSigZip64EOCD = 0x06064b50u;
constexpr uint32_t kSigZip64Locator = 0x07064b50u;
constexpr uint32_t kSigEOCD = 0x06054b50u;

constexpr uint16_t kFlagEncrypted = 0x0001u;
constexpr uint16_t kFlagDataDesc = 0x0008u;
constexpr uint16_t kFlagUTF8 = 0x0800u;

constexpr uint16_t kMethodStore = 0u;
constexpr uint16_t kMethodDeflate = 8u;

constexpr uint16_t kExtraZip64 = 0x0001u;
constexpr uint16_t kExtraExtTime = 0x5455u;

constexpr uint16_t kMaxU16 = 0xFFFFu;
constexpr uint32_t kMaxU32 = 0xFFFFFFFFu;

constexpr size_t kChunkSize = 65536;
constexpr size_t kIOBufferSize = size_t{256} * 1024;
constexpr uint64_t kInMemoryDeflateThreshold = 256ULL * 1024ULL;

uint16_t ReadU16(const uint8_t *_p) noexcept
{
    return static_cast<uint16_t>(static_cast<uint16_t>(_p[0]) | (static_cast<uint16_t>(_p[1]) << 8u));
}

uint32_t ReadU32(const uint8_t *_p) noexcept
{
    return static_cast<uint32_t>(_p[0]) | (static_cast<uint32_t>(_p[1]) << 8u) | (static_cast<uint32_t>(_p[2]) << 16u) |
           (static_cast<uint32_t>(_p[3]) << 24u);
}

uint64_t ReadU64(const uint8_t *_p) noexcept
{
    return static_cast<uint64_t>(ReadU32(_p)) | (static_cast<uint64_t>(ReadU32(_p + 4)) << 32u);
}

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

std::expected<void, Error> ZipRewriterReadExactAt(VFSFile &_file, const uint64_t _offset, void *_dst, const size_t _len)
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

class BufferedRandomReader
{
public:
    BufferedRandomReader(VFSFile &_file, const uint64_t _file_size)
        : m_File(_file), m_FileSize(_file_size), m_Buf(kIOBufferSize)
    {
    }

    [[nodiscard]] std::expected<void, Error> ReadExactAt(const uint64_t _offset, void *_dst, const size_t _len)
    {
        if( _len == 0 )
            return {};
        if( _offset > m_FileSize || _len > m_FileSize - _offset )
            return std::unexpected(Error{Error::POSIX, EIO});

        if( _offset >= m_BufStart && _offset + _len <= m_BufStart + m_BufLen ) {
            std::memcpy(_dst, m_Buf.data() + static_cast<size_t>(_offset - m_BufStart), _len);
            return {};
        }

        if( _len >= m_Buf.size() )
            return ZipRewriterReadExactAt(m_File, _offset, _dst, _len);

        const size_t to_fill = static_cast<size_t>(std::min<uint64_t>(m_Buf.size(), m_FileSize - _offset));
        size_t filled = 0;
        while( filled < to_fill ) {
            const auto r = m_File.ReadAt(static_cast<off_t>(_offset + filled), m_Buf.data() + filled, to_fill - filled);
            if( !r )
                return std::unexpected(r.error());
            if( *r == 0 ) {
                if( filled < _len )
                    return std::unexpected(Error{Error::POSIX, EIO});
                break;
            }
            filled += *r;
        }
        m_BufStart = _offset;
        m_BufLen = filled;
        std::memcpy(_dst, m_Buf.data(), _len);
        return {};
    }

private:
    VFSFile &m_File;
    uint64_t m_FileSize = 0;
    std::vector<uint8_t> m_Buf;
    uint64_t m_BufStart = 0;
    size_t m_BufLen = 0;
};

class OutputStream
{
public:
    OutputStream(VFSFile &_file, const VFSCancelChecker &_cancel)
        : m_File(_file), m_Cancel(_cancel), m_Buf(kIOBufferSize)
    {
    }

    [[nodiscard]] std::expected<void, Error> Write(const void *_data, const size_t _len)
    {
        if( m_Cancel && m_Cancel() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        if( _len == 0 )
            return {};

        const auto *ptr = static_cast<const uint8_t *>(_data);
        if( m_BufUsed + _len <= m_Buf.size() ) {
            std::memcpy(m_Buf.data() + m_BufUsed, ptr, _len);
            m_BufUsed += _len;
            m_Written += _len;
            return {};
        }

        if( m_BufUsed > 0 ) {
            if( const auto rc = Flush(); !rc )
                return rc;
        }

        if( _len < m_Buf.size() ) {
            std::memcpy(m_Buf.data(), ptr, _len);
            m_BufUsed = _len;
            m_Written += _len;
            return {};
        }

        if( const auto rc = WriteDirect(ptr, _len); !rc )
            return rc;
        m_Written += _len;
        return {};
    }

    [[nodiscard]] std::expected<void, Error> Flush()
    {
        if( m_BufUsed == 0 )
            return {};
        if( const auto rc = WriteDirect(m_Buf.data(), m_BufUsed); !rc )
            return rc;
        m_BufUsed = 0;
        return {};
    }

    [[nodiscard]] uint64_t Tell() const noexcept { return m_Written; }

private:
    [[nodiscard]] std::expected<void, Error> WriteDirect(const uint8_t *_ptr, size_t _remaining)
    {
        while( _remaining > 0 ) {
            if( m_Cancel && m_Cancel() )
                return std::unexpected(Error{Error::POSIX, ECANCELED});
            const auto w = m_File.Write(_ptr, _remaining);
            if( !w )
                return std::unexpected(w.error());
            if( *w == 0 )
                return std::unexpected(Error{Error::POSIX, EIO});
            _ptr += *w;
            _remaining -= *w;
        }
        return {};
    }

    VFSFile &m_File;
    const VFSCancelChecker &m_Cancel;
    std::vector<uint8_t> m_Buf;
    size_t m_BufUsed = 0;
    uint64_t m_Written = 0;
};

struct SourceCDEntry {
    uint16_t version_made_by = 0;
    uint16_t version_needed = 20;
    uint16_t gp_flags = 0;
    uint16_t method = 0;
    uint16_t dos_time = 0;
    uint16_t dos_date = 0;
    uint32_t crc32 = 0;
    uint64_t comp_size = 0;
    uint64_t uncomp_size = 0;
    uint16_t internal_attr = 0;
    uint32_t external_attr = 0;
    uint64_t local_header_offset = 0;
    uint64_t payload_offset = 0;
    std::string raw_name;
    std::vector<uint8_t> cd_extra;
    std::vector<uint8_t> lfh_extra;
    std::string comment;
};

struct ParsedZip {
    std::vector<SourceCDEntry> entries;
    std::string archive_comment;
};

// Strips extra sub-blocks with the given header IDs (e.g. ZIP64 0x0001 and optionally ExtTime 0x5455).
void FilterExtraFields(const std::vector<uint8_t> &_extra, const bool _strip_ext_time, std::vector<uint8_t> &_out)
{
    _out.clear();
    _out.reserve(_extra.size() + 16);
    size_t pos = 0;
    while( pos + 4 <= _extra.size() ) {
        const uint16_t tag = ReadU16(_extra.data() + pos);
        const uint16_t sz = ReadU16(_extra.data() + pos + 2);
        if( pos + 4 + sz > _extra.size() )
            break;
        const bool drop = (tag == kExtraZip64) || (_strip_ext_time && tag == kExtraExtTime);
        if( !drop )
            _out.insert(_out.end(),
                        _extra.begin() + static_cast<ptrdiff_t>(pos),
                        _extra.begin() + static_cast<ptrdiff_t>(pos + 4 + sz));
        pos += 4 + sz;
    }
}

void AppendExtTimeExtra(std::vector<uint8_t> &_extra, const time_t _mtime, const bool _for_local_header)
{
    AppendU16(_extra, kExtraExtTime);
    AppendU16(_extra, 5); // 1 byte flags + 4 bytes mtime
    _extra.push_back(0x01u);
    AppendU32(_extra, static_cast<uint32_t>(_mtime));
    (void)_for_local_header;
}

std::optional<ParsedZip> ParseSourceZip(BufferedRandomReader &_reader, const uint64_t _file_size)
{
    if( _file_size < 22 )
        return std::nullopt;

    const size_t tail_len = static_cast<size_t>(std::min<uint64_t>(_file_size, 65536ULL + 22ULL));
    const uint64_t tail_start = _file_size - tail_len;
    std::vector<uint8_t> tail(tail_len);
    if( !_reader.ReadExactAt(tail_start, tail.data(), tail_len) )
        return std::nullopt;

    // Locate EOCD scanning backwards so comments containing signature bytes cannot fool us.
    std::optional<size_t> eocd_rel;
    for( size_t i = tail_len - 22 + 1; i-- > 0; ) {
        if( ReadU32(tail.data() + i) == kSigEOCD ) {
            const uint16_t comment_len = ReadU16(tail.data() + i + 20);
            if( i + 22 + comment_len == tail_len ) {
                eocd_rel = i;
                break;
            }
        }
    }
    if( !eocd_rel )
        return std::nullopt;

    const uint8_t *eocd = tail.data() + *eocd_rel;
    const uint64_t eocd_abs = tail_start + *eocd_rel;
    const uint16_t disk_num = ReadU16(eocd + 4);
    const uint16_t cd_disk = ReadU16(eocd + 6);
    uint64_t cd_entries = ReadU16(eocd + 10);
    uint64_t cd_size = ReadU32(eocd + 12);
    uint64_t cd_offset = ReadU32(eocd + 16);
    const uint16_t comment_len = ReadU16(eocd + 20);

    if( (disk_num != 0 && disk_num != kMaxU16) || (cd_disk != 0 && cd_disk != kMaxU16) )
        return std::nullopt;

    ParsedZip parsed;
    if( comment_len > 0 )
        parsed.archive_comment.assign(reinterpret_cast<const char *>(eocd + 22), comment_len);

    // Handle ZIP64 EOCD Locator if present immediately before EOCD.
    const bool needs_zip64 = (cd_entries == kMaxU16 || cd_size == kMaxU32 || cd_offset == kMaxU32 ||
                              disk_num == kMaxU16 || cd_disk == kMaxU16);
    if( needs_zip64 ) {
        if( eocd_abs < 20 )
            return std::nullopt;
        uint8_t loc[20];
        if( !_reader.ReadExactAt(eocd_abs - 20, loc, sizeof(loc)) )
            return std::nullopt;
        if( ReadU32(loc) != kSigZip64Locator )
            return std::nullopt;
        const uint32_t loc_disk = ReadU32(loc + 4);
        const uint64_t z64_offset = ReadU64(loc + 8);
        const uint32_t total_disks = ReadU32(loc + 16);
        if( loc_disk != 0 || total_disks > 1 || z64_offset + 56 > eocd_abs - 20 )
            return std::nullopt;

        uint8_t z64[56];
        if( !_reader.ReadExactAt(z64_offset, z64, sizeof(z64)) )
            return std::nullopt;
        if( ReadU32(z64) != kSigZip64EOCD )
            return std::nullopt;
        if( ReadU32(z64 + 16) != 0 || ReadU32(z64 + 20) != 0 )
            return std::nullopt;
        cd_entries = ReadU64(z64 + 32);
        cd_size = ReadU64(z64 + 40);
        cd_offset = ReadU64(z64 + 48);
    }

    if( cd_offset > eocd_abs || cd_size > eocd_abs - cd_offset || cd_size > 256ULL * 1024ULL * 1024ULL )
        return std::nullopt;

    std::vector<uint8_t> cd_buf(static_cast<size_t>(cd_size));
    if( cd_size > 0 && !_reader.ReadExactAt(cd_offset, cd_buf.data(), cd_buf.size()) )
        return std::nullopt;

    parsed.entries.reserve(static_cast<size_t>(std::min<uint64_t>(cd_entries, 1000000ULL)));

    size_t pos = 0;
    for( uint64_t i = 0; i < cd_entries; ++i ) {
        if( pos + 46 > cd_buf.size() )
            return std::nullopt;
        const uint8_t *h = cd_buf.data() + pos;
        if( ReadU32(h) != kSigCD )
            return std::nullopt;

        SourceCDEntry e;
        e.version_made_by = ReadU16(h + 4);
        e.version_needed = ReadU16(h + 6);
        e.gp_flags = ReadU16(h + 8);
        e.method = ReadU16(h + 10);
        e.dos_time = ReadU16(h + 12);
        e.dos_date = ReadU16(h + 14);
        e.crc32 = ReadU32(h + 16);
        e.comp_size = ReadU32(h + 20);
        e.uncomp_size = ReadU32(h + 24);
        const uint16_t name_len = ReadU16(h + 28);
        const uint16_t extra_len = ReadU16(h + 30);
        const uint16_t entry_comment_len = ReadU16(h + 32);
        const uint16_t entry_disk = ReadU16(h + 34);
        e.internal_attr = ReadU16(h + 36);
        e.external_attr = ReadU32(h + 38);
        e.local_header_offset = ReadU32(h + 42);

        if( (e.gp_flags & kFlagEncrypted) != 0 || (entry_disk != 0 && entry_disk != kMaxU16) )
            return std::nullopt;

        const size_t total_len = 46ULL + name_len + extra_len + entry_comment_len;
        if( pos + total_len > cd_buf.size() )
            return std::nullopt;

        e.raw_name.assign(reinterpret_cast<const char *>(h + 46), name_len);
        e.cd_extra.assign(h + 46 + name_len, h + 46 + name_len + extra_len);
        e.comment.assign(reinterpret_cast<const char *>(h + 46 + name_len + extra_len), entry_comment_len);

        // Resolve ZIP64 extra field (0x0001) if any 32-bit field saturated.
        if( e.uncomp_size == kMaxU32 || e.comp_size == kMaxU32 || e.local_header_offset == kMaxU32 ) {
            bool resolved_zip64 = false;
            size_t epos = 0;
            while( epos + 4 <= e.cd_extra.size() ) {
                const uint16_t tag = ReadU16(e.cd_extra.data() + epos);
                const uint16_t sz = ReadU16(e.cd_extra.data() + epos + 2);
                if( epos + 4 + sz > e.cd_extra.size() )
                    break;
                if( tag == kExtraZip64 ) {
                    size_t zpos = epos + 4;
                    const size_t zend = zpos + sz;
                    if( e.uncomp_size == kMaxU32 ) {
                        if( zpos + 8 > zend )
                            return std::nullopt;
                        e.uncomp_size = ReadU64(e.cd_extra.data() + zpos);
                        zpos += 8;
                    }
                    if( e.comp_size == kMaxU32 ) {
                        if( zpos + 8 > zend )
                            return std::nullopt;
                        e.comp_size = ReadU64(e.cd_extra.data() + zpos);
                        zpos += 8;
                    }
                    if( e.local_header_offset == kMaxU32 ) {
                        if( zpos + 8 > zend )
                            return std::nullopt;
                        e.local_header_offset = ReadU64(e.cd_extra.data() + zpos);
                        zpos += 8;
                    }
                    resolved_zip64 = true;
                    break;
                }
                epos += 4 + sz;
            }
            if( !resolved_zip64 )
                return std::nullopt;
        }

        // Validate Local File Header and compute raw compressed payload offset BEFORE writing any output bytes.
        if( e.local_header_offset + 30 > cd_offset )
            return std::nullopt;
        uint8_t lfh[30];
        if( !_reader.ReadExactAt(e.local_header_offset, lfh, sizeof(lfh)) )
            return std::nullopt;
        if( ReadU32(lfh) != kSigLFH )
            return std::nullopt;
        const uint16_t lfh_name_len = ReadU16(lfh + 26);
        const uint16_t lfh_extra_len = ReadU16(lfh + 28);
        e.payload_offset = e.local_header_offset + 30ULL + lfh_name_len + lfh_extra_len;
        if( e.payload_offset > cd_offset || e.comp_size > cd_offset - e.payload_offset )
            return std::nullopt;

        if( lfh_extra_len > 0 ) {
            e.lfh_extra.resize(lfh_extra_len);
            if( !_reader.ReadExactAt(e.local_header_offset + 30ULL + lfh_name_len, e.lfh_extra.data(), lfh_extra_len) )
                return std::nullopt;
        }

        parsed.entries.push_back(std::move(e));
        pos += total_len;
    }

    if( pos != cd_buf.size() )
        return std::nullopt;

    return parsed;
}

struct WrittenCDRecord {
    uint16_t version_made_by = 0;
    uint16_t version_needed = 20;
    uint16_t gp_flags = 0;
    uint16_t method = 0;
    uint16_t dos_time = 0;
    uint16_t dos_date = 0;
    uint32_t crc32 = 0;
    uint64_t comp_size = 0;
    uint64_t uncomp_size = 0;
    uint16_t internal_attr = 0;
    uint32_t external_attr = 0;
    uint64_t local_header_offset = 0;
    std::string filename;
    std::vector<uint8_t> extra;
    std::string comment;
};

std::string ToZipRelPath(const std::string_view _norm_path, const bool _is_dir)
{
    std::string rel = _norm_path.starts_with('/') ? std::string(_norm_path.substr(1)) : std::string(_norm_path);
    if( _is_dir && !rel.empty() && rel.back() != '/' )
        rel.push_back('/');
    return rel;
}

std::expected<void, Error> WriteLocalFileHeader(OutputStream &_out,
                                                const uint16_t _version_needed,
                                                const uint16_t _gp_flags,
                                                const uint16_t _method,
                                                const uint16_t _dos_time,
                                                const uint16_t _dos_date,
                                                const uint32_t _crc32,
                                                const uint64_t _comp_size,
                                                const uint64_t _uncomp_size,
                                                const std::string_view _filename,
                                                const std::vector<uint8_t> &_base_extra,
                                                std::vector<uint8_t> &_extra_scratch,
                                                std::vector<uint8_t> &_hdr_scratch)
{
    const bool use_dd = (_gp_flags & kFlagDataDesc) != 0;
    const bool need_zip64 = !use_dd && (_comp_size >= kMaxU32 || _uncomp_size >= kMaxU32);
    const uint16_t eff_version = need_zip64 ? std::max<uint16_t>(_version_needed, 45) : _version_needed;

    _extra_scratch.assign(_base_extra.begin(), _base_extra.end());
    if( need_zip64 ) {
        AppendU16(_extra_scratch, kExtraZip64);
        AppendU16(_extra_scratch, 16);
        AppendU64(_extra_scratch, _uncomp_size);
        AppendU64(_extra_scratch, _comp_size);
    }

    _hdr_scratch.clear();
    _hdr_scratch.reserve(30 + _filename.size() + _extra_scratch.size());
    AppendU32(_hdr_scratch, kSigLFH);
    AppendU16(_hdr_scratch, eff_version);
    AppendU16(_hdr_scratch, _gp_flags);
    AppendU16(_hdr_scratch, _method);
    AppendU16(_hdr_scratch, _dos_time);
    AppendU16(_hdr_scratch, _dos_date);
    uint32_t lfh_comp = 0;
    uint32_t lfh_uncomp = 0;
    if( !use_dd ) {
        lfh_comp = need_zip64 ? kMaxU32 : static_cast<uint32_t>(_comp_size);
        lfh_uncomp = need_zip64 ? kMaxU32 : static_cast<uint32_t>(_uncomp_size);
    }
    AppendU32(_hdr_scratch, use_dd ? 0u : _crc32);
    AppendU32(_hdr_scratch, lfh_comp);
    AppendU32(_hdr_scratch, lfh_uncomp);
    if( _filename.size() > kMaxU16 || _extra_scratch.size() > kMaxU16 )
        return std::unexpected(Error{Error::POSIX, EOVERFLOW});
    AppendU16(_hdr_scratch, static_cast<uint16_t>(_filename.size()));
    AppendU16(_hdr_scratch, static_cast<uint16_t>(_extra_scratch.size()));
    _hdr_scratch.insert(_hdr_scratch.end(), _filename.begin(), _filename.end());
    _hdr_scratch.insert(_hdr_scratch.end(), _extra_scratch.begin(), _extra_scratch.end());
    return _out.Write(_hdr_scratch.data(), _hdr_scratch.size());
}

std::expected<WrittenCDRecord, Error> WriteStagedRegularFile(OutputStream &_out,
                                                             const std::string &_rel_path,
                                                             const StagedEntry &_staged,
                                                             const VFSCancelChecker &_cancel,
                                                             std::vector<uint8_t> &_extra_scratch,
                                                             std::vector<uint8_t> &_hdr_scratch)
{
    const int fd = ::open(_staged.temp_path.c_str(), O_RDONLY | O_CLOEXEC);
    if( fd < 0 )
        return std::unexpected(Error{Error::POSIX, errno});
    auto close_fd = at_scope_end([&] { ::close(fd); });

    const uint64_t file_size = _staged.st.st_size > 0 ? static_cast<uint64_t>(_staged.st.st_size) : 0ULL;
    uint16_t dos_time = 0;
    uint16_t dos_date = 0;
    TimeToDos(_staged.st.st_mtimespec.tv_sec, dos_time, dos_date);

    std::vector<uint8_t> ext_time;
    AppendExtTimeExtra(ext_time, _staged.st.st_mtimespec.tv_sec, true);

    const uint32_t ext_attr = static_cast<uint32_t>(_staged.st.st_mode) << 16u;
    const uint64_t lfh_offset = _out.Tell();

    // Small files (<= 256 KB): compress in memory so we can fall back to STORE when incompressible
    // and avoid a trailing Data Descriptor.
    if( file_size <= kInMemoryDeflateThreshold ) {
        std::vector<uint8_t> raw(static_cast<size_t>(file_size));
        size_t done = 0;
        while( done < raw.size() ) {
            const ssize_t r = ::read(fd, raw.data() + done, raw.size() - done);
            if( r < 0 ) {
                if( errno == EINTR )
                    continue;
                return std::unexpected(Error{Error::POSIX, errno});
            }
            if( r == 0 )
                break;
            done += static_cast<size_t>(r);
        }
        raw.resize(done);

        const uint32_t crc =
            raw.empty() ? 0u : static_cast<uint32_t>(::crc32(0u, raw.data(), static_cast<uInt>(raw.size())));

        uint16_t method = kMethodStore;
        std::vector<uint8_t> deflated;
        if( !raw.empty() ) {
            z_stream zs{};
            if( deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY) == Z_OK ) {
                auto end_z = at_scope_end([&] { deflateEnd(&zs); });
                deflated.resize(deflateBound(&zs, static_cast<uLong>(raw.size())));
                zs.next_in = raw.data();
                zs.avail_in = static_cast<uInt>(raw.size());
                zs.next_out = deflated.data();
                zs.avail_out = static_cast<uInt>(deflated.size());
                if( deflate(&zs, Z_FINISH) == Z_STREAM_END && zs.total_out < raw.size() ) {
                    deflated.resize(zs.total_out);
                    method = kMethodDeflate;
                }
            }
        }

        const std::vector<uint8_t> &payload = (method == kMethodDeflate) ? deflated : raw;
        const uint16_t gp_flags = kFlagUTF8;
        if( const auto rc = WriteLocalFileHeader(_out,
                                                 20,
                                                 gp_flags,
                                                 method,
                                                 dos_time,
                                                 dos_date,
                                                 crc,
                                                 payload.size(),
                                                 raw.size(),
                                                 _rel_path,
                                                 ext_time,
                                                 _extra_scratch,
                                                 _hdr_scratch);
            !rc ) {
            return std::unexpected(rc.error());
        }
        if( !payload.empty() ) {
            if( const auto rc = _out.Write(payload.data(), payload.size()); !rc )
                return std::unexpected(rc.error());
        }

        return WrittenCDRecord{
            .version_made_by = static_cast<uint16_t>((3u << 8u) | 20u),
            .version_needed = 20,
            .gp_flags = gp_flags,
            .method = method,
            .dos_time = dos_time,
            .dos_date = dos_date,
            .crc32 = crc,
            .comp_size = payload.size(),
            .uncomp_size = raw.size(),
            .internal_attr = 0,
            .external_attr = ext_attr,
            .local_header_offset = lfh_offset,
            .filename = _rel_path,
            .extra = std::move(ext_time),
            .comment = {},
        };
    }

    // Large files (> 256 KB): stream deflate in O(1) memory with Data Descriptor (bit 3).
    // Leave a 4 MiB margin below 4 GiB so worst-case incompressible deflate block expansion
    // (~1.3 MiB for 4 GiB) cannot overflow a 32-bit Data Descriptor.
    const bool zip64_dd = file_size >= (kMaxU32 - (4ULL << 20));
    const uint16_t ver_needed = zip64_dd ? 45 : 20;
    const uint16_t gp_flags = static_cast<uint16_t>(kFlagUTF8 | kFlagDataDesc);

    if( const auto rc = WriteLocalFileHeader(_out,
                                             ver_needed,
                                             gp_flags,
                                             kMethodDeflate,
                                             dos_time,
                                             dos_date,
                                             0,
                                             0,
                                             0,
                                             _rel_path,
                                             ext_time,
                                             _extra_scratch,
                                             _hdr_scratch);
        !rc ) {
        return std::unexpected(rc.error());
    }

    z_stream zs{};
    if( deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY) != Z_OK )
        return std::unexpected(Error{Error::POSIX, ENOMEM});
    auto end_z = at_scope_end([&] { deflateEnd(&zs); });

    std::vector<uint8_t> in_buf(kChunkSize);
    std::vector<uint8_t> out_buf(kChunkSize);
    uLong crc = ::crc32(0u, Z_NULL, 0);
    uint64_t total_uncomp = 0;
    uint64_t total_comp = 0;

    bool eof = false;
    while( !eof ) {
        if( _cancel && _cancel() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});

        const ssize_t r = ::read(fd, in_buf.data(), in_buf.size());
        if( r < 0 ) {
            if( errno == EINTR )
                continue;
            return std::unexpected(Error{Error::POSIX, errno});
        }
        if( r == 0 ) {
            eof = true;
        }
        else {
            crc = ::crc32(crc, in_buf.data(), static_cast<uInt>(r));
            total_uncomp += static_cast<uint64_t>(r);
        }

        zs.next_in = in_buf.data();
        zs.avail_in = static_cast<uInt>(r);
        const int flush = eof ? Z_FINISH : Z_NO_FLUSH;

        while( true ) {
            zs.next_out = out_buf.data();
            zs.avail_out = static_cast<uInt>(out_buf.size());
            const int zrc = deflate(&zs, flush);
            if( zrc == Z_STREAM_ERROR )
                return std::unexpected(Error{Error::POSIX, EIO});

            const size_t produced = out_buf.size() - zs.avail_out;
            if( produced > 0 ) {
                if( const auto rc = _out.Write(out_buf.data(), produced); !rc )
                    return std::unexpected(rc.error());
                total_comp += produced;
            }
            if( zrc == Z_STREAM_END || (!eof && zs.avail_in == 0 && zs.avail_out > 0) )
                break;
        }
    }

    // Write trailing Data Descriptor (ZIP64 8-byte sizes if version_needed >= 45, else 4-byte).
    std::vector<uint8_t> dd;
    AppendU32(dd, kSigDataDesc);
    AppendU32(dd, static_cast<uint32_t>(crc));
    if( zip64_dd ) {
        AppendU64(dd, total_comp);
        AppendU64(dd, total_uncomp);
    }
    else {
        if( total_comp >= kMaxU32 || total_uncomp >= kMaxU32 )
            return std::unexpected(Error{Error::POSIX, EOVERFLOW});
        AppendU32(dd, static_cast<uint32_t>(total_comp));
        AppendU32(dd, static_cast<uint32_t>(total_uncomp));
    }
    if( const auto rc = _out.Write(dd.data(), dd.size()); !rc )
        return std::unexpected(rc.error());

    const uint16_t final_ver = (zip64_dd || total_comp >= kMaxU32 || total_uncomp >= kMaxU32) ? 45 : 20;
    return WrittenCDRecord{
        .version_made_by = static_cast<uint16_t>((3u << 8u) | final_ver),
        .version_needed = final_ver,
        .gp_flags = gp_flags,
        .method = kMethodDeflate,
        .dos_time = dos_time,
        .dos_date = dos_date,
        .crc32 = static_cast<uint32_t>(crc),
        .comp_size = total_comp,
        .uncomp_size = total_uncomp,
        .internal_attr = 0,
        .external_attr = ext_attr,
        .local_header_offset = lfh_offset,
        .filename = _rel_path,
        .extra = std::move(ext_time),
        .comment = {},
    };
}

} // namespace

std::optional<std::expected<void, Error>> TryRewriteZipFast(VFSFile &_src_file,
                                                            const uint32_t _expected_entry_count,
                                                            const ArchiveOverlay &_overlay,
                                                            VFSFile &_out_file,
                                                            const VFSCancelChecker &_cancel_checker)
{
    if( _src_file.GetReadParadigm() < VFSFile::ReadParadigm::Random )
        return std::nullopt;
    const auto size_exp = _src_file.Size();
    if( !size_exp || *size_exp < 22 )
        return std::nullopt;

    BufferedRandomReader reader(_src_file, *size_exp);
    auto parsed_opt = ParseSourceZip(reader, *size_exp);
    if( !parsed_opt )
        return std::nullopt;
    const ParsedZip &parsed = *parsed_opt;

    // Require a strict 1-to-1 match between Central Directory indices and libarchive's aruid numbering.
    if( parsed.entries.size() != _expected_entry_count )
        return std::nullopt;

    struct SurvivingTarget {
        std::string_view norm_path;
        const StagedEntry *entry = nullptr;
    };
    std::unordered_map<uint32_t, SurvivingTarget> surviving;
    surviving.reserve(_overlay.entries.size());

    for( const auto &[path, entry] : _overlay.entries ) {
        if( entry.source == StagedEntry::Source::Original && entry.orig_aruid != 0 &&
            entry.orig_aruid != SyntheticArUID ) {
            if( entry.orig_aruid > parsed.entries.size() )
                return std::nullopt;
            const SourceCDEntry &cd = parsed.entries[entry.orig_aruid - 1];
            // Sanity-check that untouched entries match their CD pathnames (guards against
            // non-UTF-8 decoded path mismatches or unusual libarchive reordering).
            if( !entry.meta_modified ) {
                std::string cd_path = cd.raw_name.starts_with('/') ? cd.raw_name : ("/" + cd.raw_name);
                const auto cd_norm = NormalizeArchivePath(cd_path);
                if( !cd_norm || *cd_norm != path )
                    return std::nullopt;
            }
            surviving.emplace(entry.orig_aruid, SurvivingTarget{.norm_path = path, .entry = &entry});
        }
    }

    // Pre-validate 16-bit header field limits before writing any bytes to _out_file so oversized
    // names/extras/comments cleanly fall back (std::nullopt) to libarchive full rewrite.
    if( parsed.archive_comment.size() > kMaxU16 )
        return std::nullopt;
    for( const auto &[aruid, target] : surviving ) {
        const SourceCDEntry &src = parsed.entries[aruid - 1];
        const bool is_dir = S_ISDIR(target.entry->st.st_mode);
        const std::string rel_path = ToZipRelPath(target.norm_path, is_dir);
        constexpr size_t kMaxAddedExtra = 32 + 16; // ZIP64 (up to 28B) + UT ext time (9B) + slack
        if( rel_path.size() > kMaxU16 || src.comment.size() > kMaxU16 ||
            src.cd_extra.size() + kMaxAddedExtra > kMaxU16 || src.lfh_extra.size() + kMaxAddedExtra > kMaxU16 ) {
            return std::nullopt;
        }
    }
    for( const auto &[path, staged] : _overlay.entries ) {
        const bool is_dir = S_ISDIR(staged.st.st_mode);
        if( ToZipRelPath(path, is_dir).size() > kMaxU16 )
            return std::nullopt;
    }

    OutputStream out(_out_file, _cancel_checker);
    std::vector<WrittenCDRecord> written_cd;
    written_cd.reserve(_overlay.entries.size());
    std::vector<uint8_t> copy_buf(kIOBufferSize);
    std::vector<uint8_t> lfh_extra_scratch;
    std::vector<uint8_t> extra_scratch;
    std::vector<uint8_t> hdr_scratch;

    // Pass 1: Raw-copy every surviving original entry in original archive order without recompression.
    for( uint32_t idx = 0; idx < parsed.entries.size(); ++idx ) {
        if( _cancel_checker && _cancel_checker() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});

        const uint32_t aruid = idx + 1;
        const auto it = surviving.find(aruid);
        if( it == surviving.end() )
            continue;

        const SourceCDEntry &src = parsed.entries[idx];
        const SurvivingTarget &target = it->second;
        const StagedEntry &staged = *target.entry;
        const bool is_dir = S_ISDIR(staged.st.st_mode);
        const std::string rel_path = ToZipRelPath(target.norm_path, is_dir);

        uint16_t gp_flags = static_cast<uint16_t>((src.gp_flags & ~kFlagDataDesc) | kFlagUTF8);
        uint16_t dos_time = src.dos_time;
        uint16_t dos_date = src.dos_date;
        uint16_t version_made_by = src.version_made_by;
        uint32_t external_attr = src.external_attr;

        FilterExtraFields(src.lfh_extra, staged.meta_modified, lfh_extra_scratch);
        std::vector<uint8_t> cd_extra;
        FilterExtraFields(src.cd_extra, staged.meta_modified, cd_extra);

        if( staged.meta_modified ) {
            TimeToDos(staged.st.st_mtimespec.tv_sec, dos_time, dos_date);
            version_made_by = static_cast<uint16_t>((3u << 8u) | std::max<uint16_t>(src.version_needed, 20u));
            external_attr = (static_cast<uint32_t>(staged.st.st_mode) << 16u) | (external_attr & 0xFFFFu);
            AppendExtTimeExtra(lfh_extra_scratch, staged.st.st_mtimespec.tv_sec, true);
            AppendExtTimeExtra(cd_extra, staged.st.st_mtimespec.tv_sec, false);
        }

        const uint64_t lfh_offset = out.Tell();
        if( const auto rc = WriteLocalFileHeader(out,
                                                 std::max<uint16_t>(src.version_needed, 20u),
                                                 gp_flags,
                                                 src.method,
                                                 dos_time,
                                                 dos_date,
                                                 src.crc32,
                                                 src.comp_size,
                                                 src.uncomp_size,
                                                 rel_path,
                                                 lfh_extra_scratch,
                                                 extra_scratch,
                                                 hdr_scratch);
            !rc ) {
            return rc;
        }

        // Stream raw compressed payload bytes verbatim via the 256 KiB read-ahead reader.
        uint64_t copied = 0;
        while( copied < src.comp_size ) {
            if( _cancel_checker && _cancel_checker() )
                return std::unexpected(Error{Error::POSIX, ECANCELED});
            const size_t chunk = static_cast<size_t>(std::min<uint64_t>(copy_buf.size(), src.comp_size - copied));
            if( const auto rc = reader.ReadExactAt(src.payload_offset + copied, copy_buf.data(), chunk); !rc )
                return rc;
            if( const auto rc = out.Write(copy_buf.data(), chunk); !rc )
                return rc;
            copied += chunk;
        }

        written_cd.push_back(WrittenCDRecord{
            .version_made_by = version_made_by,
            .version_needed = std::max<uint16_t>(src.version_needed, 20u),
            .gp_flags = gp_flags,
            .method = src.method,
            .dos_time = dos_time,
            .dos_date = dos_date,
            .crc32 = src.crc32,
            .comp_size = src.comp_size,
            .uncomp_size = src.uncomp_size,
            .internal_attr = src.internal_attr,
            .external_attr = external_attr,
            .local_header_offset = lfh_offset,
            .filename = rel_path,
            .extra = std::move(cd_extra),
            .comment = src.comment,
        });
    }

    // Pass 2: Emit newly created dirs, symlinks, staged regular files, and empty synthetic dirs.
    for( const auto &[path, staged] : _overlay.entries ) {
        if( _cancel_checker && _cancel_checker() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});

        if( staged.source == StagedEntry::Source::Original ) {
            if( staged.orig_aruid != SyntheticArUID )
                continue;
            if( _overlay.HasChildren(path) && !staged.meta_modified )
                continue;
        }

        const bool is_dir = S_ISDIR(staged.st.st_mode);
        const std::string rel_path = ToZipRelPath(path, is_dir);

        if( is_dir ) {
            uint16_t dos_time = 0;
            uint16_t dos_date = 0;
            TimeToDos(staged.st.st_mtimespec.tv_sec, dos_time, dos_date);
            std::vector<uint8_t> ext_time;
            AppendExtTimeExtra(ext_time, staged.st.st_mtimespec.tv_sec, true);
            const uint64_t lfh_offset = out.Tell();
            if( const auto rc = WriteLocalFileHeader(out,
                                                     20,
                                                     kFlagUTF8,
                                                     kMethodStore,
                                                     dos_time,
                                                     dos_date,
                                                     0,
                                                     0,
                                                     0,
                                                     rel_path,
                                                     ext_time,
                                                     extra_scratch,
                                                     hdr_scratch);
                !rc ) {
                return rc;
            }
            written_cd.push_back(WrittenCDRecord{
                .version_made_by = static_cast<uint16_t>((3u << 8u) | 20u),
                .version_needed = 20,
                .gp_flags = kFlagUTF8,
                .method = kMethodStore,
                .dos_time = dos_time,
                .dos_date = dos_date,
                .crc32 = 0,
                .comp_size = 0,
                .uncomp_size = 0,
                .internal_attr = 0,
                .external_attr = (static_cast<uint32_t>(staged.st.st_mode) << 16u) | 0x10u,
                .local_header_offset = lfh_offset,
                .filename = rel_path,
                .extra = std::move(ext_time),
                .comment = {},
            });
        }
        else if( S_ISLNK(staged.st.st_mode) ) {
            uint16_t dos_time = 0;
            uint16_t dos_date = 0;
            TimeToDos(staged.st.st_mtimespec.tv_sec, dos_time, dos_date);
            std::vector<uint8_t> ext_time;
            AppendExtTimeExtra(ext_time, staged.st.st_mtimespec.tv_sec, true);
            const auto *target_bytes = reinterpret_cast<const uint8_t *>(staged.symlink_target.data());
            const uint32_t crc =
                staged.symlink_target.empty()
                    ? 0u
                    : static_cast<uint32_t>(::crc32(0u, target_bytes, static_cast<uInt>(staged.symlink_target.size())));
            const uint64_t lfh_offset = out.Tell();
            if( const auto rc = WriteLocalFileHeader(out,
                                                     20,
                                                     kFlagUTF8,
                                                     kMethodStore,
                                                     dos_time,
                                                     dos_date,
                                                     crc,
                                                     staged.symlink_target.size(),
                                                     staged.symlink_target.size(),
                                                     rel_path,
                                                     ext_time,
                                                     extra_scratch,
                                                     hdr_scratch);
                !rc ) {
                return rc;
            }
            if( !staged.symlink_target.empty() ) {
                if( const auto rc = out.Write(staged.symlink_target.data(), staged.symlink_target.size()); !rc )
                    return rc;
            }
            written_cd.push_back(WrittenCDRecord{
                .version_made_by = static_cast<uint16_t>((3u << 8u) | 20u),
                .version_needed = 20,
                .gp_flags = kFlagUTF8,
                .method = kMethodStore,
                .dos_time = dos_time,
                .dos_date = dos_date,
                .crc32 = crc,
                .comp_size = staged.symlink_target.size(),
                .uncomp_size = staged.symlink_target.size(),
                .internal_attr = 0,
                .external_attr = static_cast<uint32_t>(staged.st.st_mode) << 16u,
                .local_header_offset = lfh_offset,
                .filename = rel_path,
                .extra = std::move(ext_time),
                .comment = {},
            });
        }
        else if( staged.source == StagedEntry::Source::StagedFile ) {
            auto rec = WriteStagedRegularFile(out, rel_path, staged, _cancel_checker, extra_scratch, hdr_scratch);
            if( !rec )
                return std::unexpected(rec.error());
            written_cd.push_back(std::move(*rec));
        }
    }

    // Pass 3: Write Central Directory (reusing scratch buffers across all records).
    const uint64_t cd_offset = out.Tell();
    for( const auto &rec : written_cd ) {
        const bool z64_uncomp = rec.uncomp_size >= kMaxU32;
        const bool z64_comp = rec.comp_size >= kMaxU32;
        const bool z64_off = rec.local_header_offset >= kMaxU32;
        const bool need_z64 = z64_uncomp || z64_comp || z64_off;

        extra_scratch.assign(rec.extra.begin(), rec.extra.end());
        if( need_z64 ) {
            const uint16_t z64_sz =
                static_cast<uint16_t>((z64_uncomp ? 8 : 0) + (z64_comp ? 8 : 0) + (z64_off ? 8 : 0));
            AppendU16(extra_scratch, kExtraZip64);
            AppendU16(extra_scratch, z64_sz);
            if( z64_uncomp )
                AppendU64(extra_scratch, rec.uncomp_size);
            if( z64_comp )
                AppendU64(extra_scratch, rec.comp_size);
            if( z64_off )
                AppendU64(extra_scratch, rec.local_header_offset);
        }

        const uint16_t ver_needed = need_z64 ? std::max<uint16_t>(rec.version_needed, 45u) : rec.version_needed;
        hdr_scratch.clear();
        hdr_scratch.reserve(46 + rec.filename.size() + extra_scratch.size() + rec.comment.size());
        AppendU32(hdr_scratch, kSigCD);
        AppendU16(hdr_scratch, rec.version_made_by);
        AppendU16(hdr_scratch, ver_needed);
        AppendU16(hdr_scratch, rec.gp_flags);
        AppendU16(hdr_scratch, rec.method);
        AppendU16(hdr_scratch, rec.dos_time);
        AppendU16(hdr_scratch, rec.dos_date);
        AppendU32(hdr_scratch, rec.crc32);
        AppendU32(hdr_scratch, z64_comp ? kMaxU32 : static_cast<uint32_t>(rec.comp_size));
        AppendU32(hdr_scratch, z64_uncomp ? kMaxU32 : static_cast<uint32_t>(rec.uncomp_size));
        if( rec.filename.size() > kMaxU16 || extra_scratch.size() > kMaxU16 || rec.comment.size() > kMaxU16 )
            return std::unexpected(Error{Error::POSIX, EOVERFLOW});
        AppendU16(hdr_scratch, static_cast<uint16_t>(rec.filename.size()));
        AppendU16(hdr_scratch, static_cast<uint16_t>(extra_scratch.size()));
        AppendU16(hdr_scratch, static_cast<uint16_t>(rec.comment.size()));
        AppendU16(hdr_scratch, 0); // disk number start
        AppendU16(hdr_scratch, rec.internal_attr);
        AppendU32(hdr_scratch, rec.external_attr);
        AppendU32(hdr_scratch, z64_off ? kMaxU32 : static_cast<uint32_t>(rec.local_header_offset));
        hdr_scratch.insert(hdr_scratch.end(), rec.filename.begin(), rec.filename.end());
        hdr_scratch.insert(hdr_scratch.end(), extra_scratch.begin(), extra_scratch.end());
        hdr_scratch.insert(hdr_scratch.end(), rec.comment.begin(), rec.comment.end());
        if( const auto rc = out.Write(hdr_scratch.data(), hdr_scratch.size()); !rc )
            return rc;
    }

    const uint64_t cd_size = out.Tell() - cd_offset;
    const uint64_t cd_count = written_cd.size();
    const bool need_z64_eocd = (cd_count >= kMaxU16 || cd_size >= kMaxU32 || cd_offset >= kMaxU32);

    if( need_z64_eocd ) {
        const uint64_t z64_eocd_offset = out.Tell();
        hdr_scratch.clear();
        hdr_scratch.reserve(56 + 20);
        // ZIP64 EOCD Record
        AppendU32(hdr_scratch, kSigZip64EOCD);
        AppendU64(hdr_scratch, 44);
        AppendU16(hdr_scratch, static_cast<uint16_t>((3u << 8u) | 45u));
        AppendU16(hdr_scratch, 45);
        AppendU32(hdr_scratch, 0); // disk number
        AppendU32(hdr_scratch, 0); // cd start disk
        AppendU64(hdr_scratch, cd_count);
        AppendU64(hdr_scratch, cd_count);
        AppendU64(hdr_scratch, cd_size);
        AppendU64(hdr_scratch, cd_offset);
        // ZIP64 EOCD Locator
        AppendU32(hdr_scratch, kSigZip64Locator);
        AppendU32(hdr_scratch, 0); // disk with zip64 eocd
        AppendU64(hdr_scratch, z64_eocd_offset);
        AppendU32(hdr_scratch, 1); // total disks
        if( const auto rc = out.Write(hdr_scratch.data(), hdr_scratch.size()); !rc )
            return rc;
    }

    hdr_scratch.clear();
    hdr_scratch.reserve(22 + parsed.archive_comment.size());
    AppendU32(hdr_scratch, kSigEOCD);
    AppendU16(hdr_scratch, 0);
    AppendU16(hdr_scratch, 0);
    AppendU16(hdr_scratch, need_z64_eocd ? kMaxU16 : static_cast<uint16_t>(cd_count));
    AppendU16(hdr_scratch, need_z64_eocd ? kMaxU16 : static_cast<uint16_t>(cd_count));
    AppendU32(hdr_scratch, need_z64_eocd ? kMaxU32 : static_cast<uint32_t>(cd_size));
    AppendU32(hdr_scratch, need_z64_eocd ? kMaxU32 : static_cast<uint32_t>(cd_offset));
    if( parsed.archive_comment.size() > kMaxU16 )
        return std::unexpected(Error{Error::POSIX, EOVERFLOW});
    AppendU16(hdr_scratch, static_cast<uint16_t>(parsed.archive_comment.size()));
    hdr_scratch.insert(hdr_scratch.end(), parsed.archive_comment.begin(), parsed.archive_comment.end());
    if( const auto rc = out.Write(hdr_scratch.data(), hdr_scratch.size()); !rc )
        return rc;

    if( const auto rc = out.Flush(); !rc )
        return rc;

    return std::expected<void, Error>{};
}

} // namespace nc::vfs::arc
