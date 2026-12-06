// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "../Tests.h"
#include "../../source/NetSFTP/Protocol.h"
#include "../../source/NetSFTP/Errors.h"

#define PREFIX "nc::vfs::sftp::proto "

namespace SFTPProtocolTests {

using namespace nc::vfs::sftp;
using namespace nc::vfs::sftp::proto;
using Bytes = std::vector<uint8_t>;

// Builds a wire packet from a type and a raw payload (everything after the type byte).
static Bytes Frame(Type _type, const Bytes &_payload)
{
    const uint32_t length = static_cast<uint32_t>(_payload.size() + 1);
    Bytes b{static_cast<uint8_t>(length >> 24),
            static_cast<uint8_t>(length >> 16),
            static_cast<uint8_t>(length >> 8),
            static_cast<uint8_t>(length),
            static_cast<uint8_t>(_type)};
    b.insert(b.end(), _payload.begin(), _payload.end());
    return b;
}

static Bytes Str(std::string_view _s)
{
    Bytes b{static_cast<uint8_t>(_s.size() >> 24),
            static_cast<uint8_t>(_s.size() >> 16),
            static_cast<uint8_t>(_s.size() >> 8),
            static_cast<uint8_t>(_s.size())};
    b.insert(b.end(), _s.begin(), _s.end());
    return b;
}

static Bytes Cat(std::initializer_list<Bytes> _parts)
{
    Bytes b;
    for( const auto &p : _parts )
        b.insert(b.end(), p.begin(), p.end());
    return b;
}

static Bytes U32(uint32_t _v)
{
    return {static_cast<uint8_t>(_v >> 24),
            static_cast<uint8_t>(_v >> 16),
            static_cast<uint8_t>(_v >> 8),
            static_cast<uint8_t>(_v)};
}

static Bytes U64(uint64_t _v)
{
    return Cat({U32(static_cast<uint32_t>(_v >> 32)), U32(static_cast<uint32_t>(_v))});
}

static Packet Extract(const Bytes &_bytes)
{
    Packet p;
    size_t consumed = 0;
    REQUIRE(ExtractPacket(_bytes, p, consumed) == FrameResult::Ok);
    REQUIRE(consumed == _bytes.size());
    return p;
}

TEST_CASE(PREFIX "status codes match the error codes")
{
    CHECK(static_cast<long>(StatusCode::Eof) == Errors::fx_eof);
    CHECK(static_cast<long>(StatusCode::NoSuchFile) == Errors::fx_no_such_file);
    CHECK(static_cast<long>(StatusCode::PermissionDenied) == Errors::fx_permission_denied);
    CHECK(static_cast<long>(StatusCode::Failure) == Errors::fx_failure);
    CHECK(static_cast<long>(StatusCode::BadMessage) == Errors::fx_bad_message);
    CHECK(static_cast<long>(StatusCode::OpUnsupported) == Errors::fx_op_unsupported);
}

TEST_CASE(PREFIX "init is encoded as specified")
{
    CHECK(EncodeInit(3) == Bytes{0, 0, 0, 5, 1, 0, 0, 0, 3});
}

TEST_CASE(PREFIX "requests are encoded as specified")
{
    SECTION("stat")
    {
        CHECK(EncodePathRequest(Type::Stat, 7, "/a") == Frame(Type::Stat, Cat({U32(7), Str("/a")})));
    }
    SECTION("read")
    {
        CHECK(EncodeRead(0x01020304, "h1", 0x1122334455667788, 32768) ==
              Frame(Type::Read, Cat({U32(0x01020304), Str("h1"), U64(0x1122334455667788), U32(32768)})));
    }
    SECTION("write")
    {
        const Bytes data{'x', 'y', 'z'};
        CHECK(EncodeWrite(9, "hh", 100, data) ==
              Frame(Type::Write, Cat({U32(9), Str("hh"), U64(100), U32(3), Bytes{'x', 'y', 'z'}})));
    }
    SECTION("open with permissions")
    {
        Attributes a;
        a.flags = Attributes::Permissions;
        a.permissions = 0644;
        CHECK(EncodeOpen(1, "/f", OpenFlags::Write | OpenFlags::Create | OpenFlags::Truncate, a) ==
              Frame(Type::Open, Cat({U32(1), Str("/f"), U32(0x1A), U32(Attributes::Permissions), U32(0644)})));
    }
    SECTION("rename")
    {
        CHECK(EncodeTwoPathsRequest(Type::Rename, 5, "/a", "/b") ==
              Frame(Type::Rename, Cat({U32(5), Str("/a"), Str("/b")})));
    }
    SECTION("extended")
    {
        const std::string_view args[] = {"/a", "/b"};
        CHECK(EncodeExtended(6, "posix-rename@openssh.com", args) ==
              Frame(Type::Extended, Cat({U32(6), Str("posix-rename@openssh.com"), Str("/a"), Str("/b")})));
    }
    SECTION("setstat never sends extended attributes")
    {
        Attributes a;
        a.flags = Attributes::AcModTime | Attributes::Extended;
        a.atime = 10;
        a.mtime = 20;
        CHECK(EncodePathAttrsRequest(Type::SetStat, 2, "/x", a) ==
              Frame(Type::SetStat, Cat({U32(2), Str("/x"), U32(Attributes::AcModTime), U32(10), U32(20)})));
    }
}

TEST_CASE(PREFIX "attributes survive a round trip")
{
    const uint32_t all = Attributes::Size | Attributes::UidGid | Attributes::Permissions | Attributes::AcModTime;
    for( uint32_t flags = 0; flags <= all; ++flags ) {
        Attributes a;
        a.flags = flags;
        if( flags & Attributes::Size )
            a.size = 0x123456789ABCULL;
        if( flags & Attributes::UidGid ) {
            a.uid = 501;
            a.gid = 20;
        }
        if( flags & Attributes::Permissions )
            a.permissions = 0100755;
        if( flags & Attributes::AcModTime ) {
            a.atime = 1'700'000'000;
            a.mtime = 1'700'000'001;
        }
        const Packet p = Extract(EncodePathAttrsRequest(Type::SetStat, 1, "/p", a));
        Reader r(p.body);
        REQUIRE(r.String() == "/p");
        CHECK(r.Attrs() == a);
        CHECK(r.Remaining() == 0);
    }
}

TEST_CASE(PREFIX "extended attributes are skipped while decoding")
{
    const Bytes body = Cat(
        {U32(Attributes::Size | Attributes::Extended), U64(42), U32(2), Str("k1"), Str("v1"), Str("k2"), Str("v2")});
    const auto a = DecodeAttrs(body);
    REQUIRE(a);
    CHECK(a->size == 42);
    CHECK(a->flags == (Attributes::Size | Attributes::Extended));
}

TEST_CASE(PREFIX "framing")
{
    const Bytes handle_reply = Frame(Type::Handle, Cat({U32(77), Str("HANDLE")}));
    const Bytes status_reply = Frame(Type::Status, Cat({U32(78), U32(0), Str("Success"), Str("")}));
    const Bytes stream = Cat({handle_reply, status_reply});

    SECTION("two packets in one buffer")
    {
        Packet p;
        size_t consumed = 0;
        REQUIRE(ExtractPacket(stream, p, consumed) == FrameResult::Ok);
        CHECK(p.type == Type::Handle);
        CHECK(p.id == 77);
        CHECK(DecodeHandle(p.body) == "HANDLE");
        REQUIRE(ExtractPacket(std::span(stream).subspan(consumed), p, consumed) == FrameResult::Ok);
        CHECK(p.type == Type::Status);
        CHECK(p.id == 78);
    }
    SECTION("every truncation needs more data")
    {
        for( size_t n = 0; n < handle_reply.size(); ++n ) {
            Packet p;
            size_t consumed = 0;
            CHECK(ExtractPacket(std::span(handle_reply).first(n), p, consumed) == FrameResult::NeedMore);
        }
    }
    SECTION("a huge length is rejected")
    {
        // "This" as the length - what a shell greeting looks like to the client
        const Bytes text{'T', 'h', 'i', 's', ' ', 'i', 's'};
        Packet p;
        size_t consumed = 0;
        CHECK(ExtractPacket(text, p, consumed) == FrameResult::TooLarge);
    }
    SECTION("a too short length is rejected")
    {
        const Bytes bad{0, 0, 0, 2, 101, 0};
        Packet p;
        size_t consumed = 0;
        CHECK(ExtractPacket(bad, p, consumed) == FrameResult::Malformed);
    }
}

TEST_CASE(PREFIX "version with extensions")
{
    const Bytes v = Frame(Type::Version,
                          Cat({U32(3),
                               Str("posix-rename@openssh.com"),
                               Str("1"),
                               Str("statvfs@openssh.com"),
                               Str("2"),
                               Str("limits@openssh.com"),
                               Str("1")}));
    const auto info = DecodeVersion(Extract(v));
    REQUIRE(info);
    CHECK(info->version == 3);
    REQUIRE(info->extensions.size() == 3);
    CHECK(info->extensions[1] == std::pair<std::string, std::string>{"statvfs@openssh.com", "2"});
    CHECK(info->HasExtension("limits@openssh.com"));
    CHECK(!info->HasExtension("hardlink@openssh.com"));

    SECTION("a broken extension list is rejected")
    {
        const Bytes broken = Frame(Type::Version, Cat({U32(3), Str("posix-rename@openssh.com")}));
        CHECK(!DecodeVersion(Extract(broken)));
    }
    SECTION("only a version packet is accepted")
    {
        CHECK(!DecodeVersion(Extract(Frame(Type::Status, Cat({U32(3), U32(0)})))));
    }
}

TEST_CASE(PREFIX "status")
{
    SECTION("with a message")
    {
        const auto s = DecodeStatus(Cat({U32(2), Str("No such file"), Str("en")}));
        REQUIRE(s);
        CHECK(s->code == 2);
        CHECK(s->message == "No such file");
    }
    SECTION("without a message, as sent by old servers")
    {
        const auto s = DecodeStatus(U32(3));
        REQUIRE(s);
        CHECK(s->code == 3);
        CHECK(s->message.empty());
    }
    SECTION("empty")
    {
        CHECK(!DecodeStatus(Bytes{}));
    }
}

TEST_CASE(PREFIX "name")
{
    const Bytes body = Cat({U32(2),
                            Str("file.txt"),
                            Str("-rw-r--r--    1 u g  5 Jan  1 00:00 file.txt"),
                            Cat({U32(Attributes::Size | Attributes::Permissions), U64(5), U32(0100644)}),
                            Str("link"),
                            Str("lrwxrwxrwx    1 u g  4 Jan  1 00:00 link -> file.txt"),
                            Cat({U32(Attributes::Permissions | Attributes::AcModTime), U32(0120777), U32(1), U32(2)})});
    const auto names = DecodeName(body);
    REQUIRE(names);
    REQUIRE(names->size() == 2);
    CHECK((*names)[0].filename == "file.txt");
    CHECK((*names)[0].attrs.size == 5);
    CHECK((*names)[0].attrs.permissions == 0100644);
    CHECK((*names)[1].filename == "link");
    CHECK((*names)[1].attrs.mtime == 2);

    SECTION("a truncated reply is rejected")
    {
        CHECK(!DecodeName(std::span(body).first(body.size() - 1)));
    }
    SECTION("a bogus count is rejected without allocating")
    {
        CHECK(!DecodeName(U32(0xFFFFFFFF)));
    }
}

TEST_CASE(PREFIX "data")
{
    const Bytes body = Str("payload"); // the decoded view points into this buffer
    const auto d = DecodeData(body);
    REQUIRE(d);
    CHECK(*d == "payload");
    CHECK(!DecodeData(Cat({U32(100), Bytes{1, 2, 3}})));
}

TEST_CASE(PREFIX "statvfs extended reply")
{
    const Bytes body = Cat(
        {U64(4096), U64(4096), U64(1000), U64(500), U64(400), U64(100), U64(50), U64(40), U64(7), U64(1), U64(255)});
    const auto st = DecodeStatVFS(body);
    REQUIRE(st);
    CHECK(st->bsize == 4096);
    CHECK(st->blocks == 1000);
    CHECK(st->bavail == 400);
    CHECK(st->namemax == 255);
    CHECK(!DecodeStatVFS(std::span(body).first(body.size() - 8)));
}

TEST_CASE(PREFIX "limits extended reply")
{
    const auto l = DecodeLimits(Cat({U64(262144), U64(261120), U64(261120), U64(0)}));
    REQUIRE(l);
    CHECK(l->max_packet_length == 262144);
    CHECK(l->max_read_length == 261120);
    CHECK(l->max_write_length == 261120);
    CHECK(!DecodeLimits(U64(1)));
}

} // namespace SFTPProtocolTests

#undef PREFIX
