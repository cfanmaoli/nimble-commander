// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Protocol.h"
#include <algorithm>
#include <cassert>

namespace nc::vfs::sftp::proto {

Writer::Writer(Type _type)
{
    m_Buffer.reserve(64);
    m_Buffer.resize(4); // length placeholder
    m_Buffer.push_back(static_cast<uint8_t>(_type));
}

Writer &Writer::U8(uint8_t _v)
{
    m_Buffer.push_back(_v);
    return *this;
}

Writer &Writer::U32(uint32_t _v)
{
    m_Buffer.push_back(static_cast<uint8_t>(_v >> 24));
    m_Buffer.push_back(static_cast<uint8_t>(_v >> 16));
    m_Buffer.push_back(static_cast<uint8_t>(_v >> 8));
    m_Buffer.push_back(static_cast<uint8_t>(_v));
    return *this;
}

Writer &Writer::U64(uint64_t _v)
{
    U32(static_cast<uint32_t>(_v >> 32));
    U32(static_cast<uint32_t>(_v));
    return *this;
}

Writer &Writer::String(std::string_view _s)
{
    U32(static_cast<uint32_t>(_s.size()));
    m_Buffer.insert(m_Buffer.end(), _s.begin(), _s.end());
    return *this;
}

Writer &Writer::Bytes(std::span<const uint8_t> _bytes)
{
    U32(static_cast<uint32_t>(_bytes.size()));
    m_Buffer.insert(m_Buffer.end(), _bytes.begin(), _bytes.end());
    return *this;
}

Writer &Writer::Attrs(const Attributes &_attrs)
{
    // Extended attributes are never sent.
    const uint32_t flags = _attrs.flags & ~Attributes::Extended;
    U32(flags);
    if( flags & Attributes::Size )
        U64(_attrs.size);
    if( flags & Attributes::UidGid ) {
        U32(_attrs.uid);
        U32(_attrs.gid);
    }
    if( flags & Attributes::Permissions )
        U32(_attrs.permissions);
    if( flags & Attributes::AcModTime ) {
        U32(_attrs.atime);
        U32(_attrs.mtime);
    }
    return *this;
}

std::vector<uint8_t> Writer::Finish()
{
    const uint32_t length = static_cast<uint32_t>(m_Buffer.size() - 4);
    m_Buffer[0] = static_cast<uint8_t>(length >> 24);
    m_Buffer[1] = static_cast<uint8_t>(length >> 16);
    m_Buffer[2] = static_cast<uint8_t>(length >> 8);
    m_Buffer[3] = static_cast<uint8_t>(length);
    return std::move(m_Buffer);
}

Reader::Reader(std::span<const uint8_t> _data) noexcept : m_Data(_data)
{
}

std::optional<uint8_t> Reader::U8() noexcept
{
    if( m_Data.empty() )
        return std::nullopt;
    const uint8_t v = m_Data[0];
    m_Data = m_Data.subspan(1);
    return v;
}

std::optional<uint32_t> Reader::U32() noexcept
{
    if( m_Data.size() < 4 )
        return std::nullopt;
    const uint32_t v = (static_cast<uint32_t>(m_Data[0]) << 24) | (static_cast<uint32_t>(m_Data[1]) << 16) |
                       (static_cast<uint32_t>(m_Data[2]) << 8) | static_cast<uint32_t>(m_Data[3]);
    m_Data = m_Data.subspan(4);
    return v;
}

std::optional<uint64_t> Reader::U64() noexcept
{
    const std::optional<uint32_t> hi = U32();
    if( !hi )
        return std::nullopt;
    const std::optional<uint32_t> lo = U32();
    if( !lo )
        return std::nullopt;
    return (static_cast<uint64_t>(*hi) << 32) | *lo;
}

std::optional<std::string_view> Reader::String() noexcept
{
    const std::optional<uint32_t> length = U32();
    if( !length || *length > m_Data.size() )
        return std::nullopt;
    const std::string_view s(reinterpret_cast<const char *>(m_Data.data()), *length);
    m_Data = m_Data.subspan(*length);
    return s;
}

std::optional<Attributes> Reader::Attrs() noexcept
{
    Attributes a;
    const std::optional<uint32_t> flags = U32();
    if( !flags )
        return std::nullopt;
    a.flags = *flags;
    if( a.flags & Attributes::Size ) {
        const auto size = U64();
        if( !size )
            return std::nullopt;
        a.size = *size;
    }
    if( a.flags & Attributes::UidGid ) {
        const auto uid = U32();
        const auto gid = U32();
        if( !uid || !gid )
            return std::nullopt;
        a.uid = *uid;
        a.gid = *gid;
    }
    if( a.flags & Attributes::Permissions ) {
        const auto perm = U32();
        if( !perm )
            return std::nullopt;
        a.permissions = *perm;
    }
    if( a.flags & Attributes::AcModTime ) {
        const auto atime = U32();
        const auto mtime = U32();
        if( !atime || !mtime )
            return std::nullopt;
        a.atime = *atime;
        a.mtime = *mtime;
    }
    if( a.flags & Attributes::Extended ) {
        // Extended attributes are skipped.
        const auto count = U32();
        if( !count )
            return std::nullopt;
        for( uint32_t i = 0; i < *count; ++i )
            if( !String() || !String() )
                return std::nullopt;
    }
    return a;
}

size_t Reader::Remaining() const noexcept
{
    return m_Data.size();
}

FrameResult ExtractPacket(std::span<const uint8_t> _buffer, Packet &_packet, size_t &_consumed)
{
    Reader reader(_buffer);
    const std::optional<uint32_t> length = reader.U32();
    if( !length )
        return FrameResult::NeedMore;
    if( *length > MaxIncomingPacketLength )
        return FrameResult::TooLarge;
    if( *length < 5 ) // type + id/version
        return FrameResult::Malformed;
    if( reader.Remaining() < *length )
        return FrameResult::NeedMore;

    const std::span<const uint8_t> payload = _buffer.subspan(4, *length);
    _packet.type = static_cast<Type>(payload[0]);
    _packet.id = (static_cast<uint32_t>(payload[1]) << 24) | (static_cast<uint32_t>(payload[2]) << 16) |
                 (static_cast<uint32_t>(payload[3]) << 8) | static_cast<uint32_t>(payload[4]);
    _packet.body.assign(payload.begin() + 5, payload.end());
    _consumed = 4 + *length;
    return FrameResult::Ok;
}

std::vector<uint8_t> EncodeInit(uint32_t _version)
{
    return Writer(Type::Init).U32(_version).Finish();
}

std::vector<uint8_t> EncodeOpen(uint32_t _id, std::string_view _path, uint32_t _pflags, const Attributes &_attrs)
{
    return Writer(Type::Open).U32(_id).String(_path).U32(_pflags).Attrs(_attrs).Finish();
}

std::vector<uint8_t> EncodeHandleRequest(Type _type, uint32_t _id, std::string_view _handle)
{
    return Writer(_type).U32(_id).String(_handle).Finish();
}

std::vector<uint8_t> EncodePathRequest(Type _type, uint32_t _id, std::string_view _path)
{
    return Writer(_type).U32(_id).String(_path).Finish();
}

std::vector<uint8_t> EncodeRead(uint32_t _id, std::string_view _handle, uint64_t _offset, uint32_t _length)
{
    return Writer(Type::Read).U32(_id).String(_handle).U64(_offset).U32(_length).Finish();
}

std::vector<uint8_t>
EncodeWrite(uint32_t _id, std::string_view _handle, uint64_t _offset, std::span<const uint8_t> _data)
{
    return Writer(Type::Write).U32(_id).String(_handle).U64(_offset).Bytes(_data).Finish();
}

std::vector<uint8_t> EncodePathAttrsRequest(Type _type, uint32_t _id, std::string_view _path, const Attributes &_a)
{
    return Writer(_type).U32(_id).String(_path).Attrs(_a).Finish();
}

std::vector<uint8_t> EncodeTwoPathsRequest(Type _type, uint32_t _id, std::string_view _path1, std::string_view _path2)
{
    return Writer(_type).U32(_id).String(_path1).String(_path2).Finish();
}

std::vector<uint8_t> EncodeExtended(uint32_t _id, std::string_view _name, std::span<const std::string_view> _strings)
{
    Writer w(Type::Extended);
    w.U32(_id).String(_name);
    for( const std::string_view s : _strings )
        w.String(s);
    return w.Finish();
}

bool VersionInfo::HasExtension(std::string_view _name) const noexcept
{
    return std::ranges::any_of(extensions, [&](const auto &_ext) { return _ext.first == _name; });
}

std::optional<VersionInfo> DecodeVersion(const Packet &_packet)
{
    if( _packet.type != Type::Version )
        return std::nullopt;
    VersionInfo info;
    info.version = _packet.id;
    Reader reader(_packet.body);
    while( reader.Remaining() != 0 ) {
        const auto name = reader.String();
        const auto data = reader.String();
        if( !name || !data )
            return std::nullopt;
        info.extensions.emplace_back(std::string(*name), std::string(*data));
    }
    return info;
}

std::optional<StatusInfo> DecodeStatus(std::span<const uint8_t> _body)
{
    Reader reader(_body);
    const auto code = reader.U32();
    if( !code )
        return std::nullopt;
    StatusInfo info;
    info.code = *code;
    if( const auto message = reader.String() )
        info.message = *message;
    return info;
}

std::optional<std::string> DecodeHandle(std::span<const uint8_t> _body)
{
    Reader reader(_body);
    const auto handle = reader.String();
    if( !handle )
        return std::nullopt;
    return std::string(*handle);
}

std::optional<std::string_view> DecodeData(std::span<const uint8_t> _body)
{
    Reader reader(_body);
    return reader.String();
}

std::optional<std::vector<NameEntry>> DecodeName(std::span<const uint8_t> _body)
{
    Reader reader(_body);
    const auto count = reader.U32();
    if( !count )
        return std::nullopt;
    // every entry occupies at least 12 bytes, so a bogus count can't cause a huge allocation
    if( *count > reader.Remaining() / 12 )
        return std::nullopt;
    std::vector<NameEntry> entries;
    entries.reserve(*count);
    for( uint32_t i = 0; i < *count; ++i ) {
        const auto filename = reader.String();
        if( !filename )
            return std::nullopt;
        const auto longname = reader.String();
        if( !longname )
            return std::nullopt;
        const auto attrs = reader.Attrs();
        if( !attrs )
            return std::nullopt;
        entries.push_back(
            NameEntry{.filename = std::string(*filename), .longname = std::string(*longname), .attrs = *attrs});
    }
    return entries;
}

std::optional<Attributes> DecodeAttrs(std::span<const uint8_t> _body)
{
    Reader reader(_body);
    return reader.Attrs();
}

std::optional<FSStat> DecodeStatVFS(std::span<const uint8_t> _body)
{
    Reader reader(_body);
    FSStat st;
    for( uint64_t *field : {&st.bsize,
                            &st.frsize,
                            &st.blocks,
                            &st.bfree,
                            &st.bavail,
                            &st.files,
                            &st.ffree,
                            &st.favail,
                            &st.fsid,
                            &st.flag,
                            &st.namemax} ) {
        const auto v = reader.U64();
        if( !v )
            return std::nullopt;
        *field = *v;
    }
    return st;
}

std::optional<Limits> DecodeLimits(std::span<const uint8_t> _body)
{
    Reader reader(_body);
    Limits limits;
    for( uint64_t *field :
         {&limits.max_packet_length, &limits.max_read_length, &limits.max_write_length, &limits.max_open_handles} ) {
        const auto v = reader.U64();
        if( !v )
            return std::nullopt;
        *field = *v;
    }
    return limits;
}

} // namespace nc::vfs::sftp::proto
