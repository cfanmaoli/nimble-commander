// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "Session.h"
#include <cstdint>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

// Encoder and decoder for SFTP protocol version 3 (draft-ietf-secsh-filexfer-02) as implemented by
// OpenSSH's sftp-server, plus the OpenSSH extensions used by the OpenSSH engine.
// Everything here is pure data transformation without any I/O.
namespace nc::vfs::sftp::proto {

inline constexpr uint32_t Version = 3;

// The largest packet accepted from the server. OpenSSH limits its packets to 256KB, the extra room is for
// other implementations. A larger length almost always means that the stream is out of sync, e.g. when a
// shell startup script prints text before the SFTP server starts.
inline constexpr uint32_t MaxIncomingPacketLength = 4 * 1024 * 1024;

enum class Type : uint8_t {
    Init = 1,
    Version = 2,
    Open = 3,
    Close = 4,
    Read = 5,
    Write = 6,
    LStat = 7,
    FStat = 8,
    SetStat = 9,
    FSetStat = 10,
    OpenDir = 11,
    ReadDir = 12,
    Remove = 13,
    MkDir = 14,
    RmDir = 15,
    RealPath = 16,
    Stat = 17,
    Rename = 18,
    ReadLink = 19,
    Symlink = 20,
    Status = 101,
    Handle = 102,
    Data = 103,
    Name = 104,
    Attrs = 105,
    Extended = 200,
    ExtendedReply = 201
};

// SSH_FX_* status codes of SFTP v3. They have the same values as sftp::Errors::fx_*.
// NOLINTNEXTLINE(performance-enum-size)
enum class StatusCode : uint32_t {
    Ok = 0,
    Eof = 1,
    NoSuchFile = 2,
    PermissionDenied = 3,
    Failure = 4,
    BadMessage = 5,
    NoConnection = 6,
    ConnectionLost = 7,
    OpUnsupported = 8
};

// Builds a single length-prefixed packet.
class Writer
{
public:
    explicit Writer(Type _type);
    Writer &U8(uint8_t _v);
    Writer &U32(uint32_t _v);
    Writer &U64(uint64_t _v);
    Writer &String(std::string_view _s);
    Writer &Bytes(std::span<const uint8_t> _bytes);
    Writer &Attrs(const Attributes &_attrs);

    // Patches the length prefix and returns the complete packet.
    std::vector<uint8_t> Finish();

private:
    std::vector<uint8_t> m_Buffer;
};

// Reads values from a packet body, all reads fail once the data is exhausted.
class Reader
{
public:
    explicit Reader(std::span<const uint8_t> _data) noexcept;
    [[nodiscard]] std::optional<uint8_t> U8() noexcept;
    [[nodiscard]] std::optional<uint32_t> U32() noexcept;
    [[nodiscard]] std::optional<uint64_t> U64() noexcept;
    [[nodiscard]] std::optional<std::string_view> String() noexcept;
    [[nodiscard]] std::optional<Attributes> Attrs() noexcept;
    [[nodiscard]] size_t Remaining() const noexcept;

private:
    std::span<const uint8_t> m_Data;
};

// A received packet. For every type except Version the request id is split off into 'id'.
// For Version the 'id' field holds the protocol version.
struct Packet {
    Type type = Type::Status;
    uint32_t id = 0;
    std::vector<uint8_t> body; // the payload after the type and the id
};

enum class FrameResult : uint8_t {
    Ok,       // a packet was extracted
    NeedMore, // the buffer doesn't contain a complete packet yet
    TooLarge, // the declared length exceeds MaxIncomingPacketLength
    Malformed // the declared length is too small to contain a type and an id
};

// Tries to extract one packet from the beginning of _buffer.
// On success _consumed is set to the number of bytes the packet occupied.
FrameResult ExtractPacket(std::span<const uint8_t> _buffer, Packet &_packet, size_t &_consumed);

// Requests
std::vector<uint8_t> EncodeInit(uint32_t _version);
std::vector<uint8_t> EncodeOpen(uint32_t _id, std::string_view _path, uint32_t _pflags, const Attributes &_attrs);
std::vector<uint8_t> EncodeHandleRequest(Type _type, uint32_t _id, std::string_view _handle); // Close/ReadDir/FStat
std::vector<uint8_t> EncodePathRequest(Type _type, uint32_t _id, std::string_view _path);     // Stat/LStat/OpenDir/...
std::vector<uint8_t> EncodeRead(uint32_t _id, std::string_view _handle, uint64_t _offset, uint32_t _length);
std::vector<uint8_t>
EncodeWrite(uint32_t _id, std::string_view _handle, uint64_t _offset, std::span<const uint8_t> _data);
std::vector<uint8_t> EncodePathAttrsRequest(Type _type, uint32_t _id, std::string_view _path, const Attributes &_a);
std::vector<uint8_t> EncodeTwoPathsRequest(Type _type, uint32_t _id, std::string_view _path1, std::string_view _path2);
std::vector<uint8_t> EncodeExtended(uint32_t _id, std::string_view _name, std::span<const std::string_view> _strings);

// Replies. Each function takes the body of a packet of the corresponding type.
struct VersionInfo {
    uint32_t version = 0;
    std::vector<std::pair<std::string, std::string>> extensions;
    [[nodiscard]] bool HasExtension(std::string_view _name) const noexcept;
};

struct StatusInfo {
    uint32_t code = 0;
    std::string message;
};

struct NameEntry {
    std::string filename;
    std::string longname;
    Attributes attrs;
};

// Reply of the limits@openssh.com extension.
struct Limits {
    uint64_t max_packet_length = 0;
    uint64_t max_read_length = 0;
    uint64_t max_write_length = 0;
    uint64_t max_open_handles = 0;
};

std::optional<VersionInfo> DecodeVersion(const Packet &_packet);
std::optional<StatusInfo> DecodeStatus(std::span<const uint8_t> _body); // the message is optional on old servers
std::optional<std::string> DecodeHandle(std::span<const uint8_t> _body);
std::optional<std::string_view> DecodeData(std::span<const uint8_t> _body);
std::optional<std::vector<NameEntry>> DecodeName(std::span<const uint8_t> _body);
std::optional<Attributes> DecodeAttrs(std::span<const uint8_t> _body);
std::optional<FSStat> DecodeStatVFS(std::span<const uint8_t> _body);
std::optional<Limits> DecodeLimits(std::span<const uint8_t> _body);

} // namespace nc::vfs::sftp::proto
