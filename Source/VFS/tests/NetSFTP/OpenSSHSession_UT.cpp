// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "../Tests.h"
#include "../../source/NetSFTP/OpenSSHSession.h"
#include <fstream>
#include <sys/stat.h>

#define PREFIX "nc::vfs::sftp::OpenSSHSession "

namespace SFTPOpenSSHSessionTests {

using nc::vfs::sftp::OpenSSHSession;
using Args = std::vector<std::string>;

[[clang::no_destroy]] static const Args g_Fixed = {"-o",
                                                   "BatchMode=no",
                                                   "-o",
                                                   "ForwardX11=no",
                                                   "-o",
                                                   "ForwardAgent=no",
                                                   "-o",
                                                   "PermitLocalCommand=no",
                                                   "-o",
                                                   "ClearAllForwardings=yes",
                                                   "-o",
                                                   "ControlMaster=no",
                                                   "-o",
                                                   "RemoteCommand=none",
                                                   "-o",
                                                   "RequestTTY=no"};

static Args Concat(Args _a, const Args &_b)
{
    _a.insert(_a.end(), _b.begin(), _b.end());
    return _a;
}

TEST_CASE(PREFIX "a bare destination leaves everything to the ssh config")
{
    OpenSSHSession::Params params;
    params.destination = "my-alias";
    CHECK(OpenSSHSession::BuildArguments(params, nullptr) == Concat(g_Fixed, {"-s", "--", "my-alias", "sftp"}));
}

TEST_CASE(PREFIX "user, port and key are passed only when set")
{
    OpenSSHSession::Params params;
    params.destination = "example.com";
    params.user = "joe";
    params.port = 2222;
    params.keypath = "/Users/joe/.ssh/id_ed25519";
    CHECK(OpenSSHSession::BuildArguments(params, nullptr) == Concat(g_Fixed,
                                                                    {"-l",
                                                                     "joe",
                                                                     "-p",
                                                                     "2222",
                                                                     "-o",
                                                                     "IdentitiesOnly=yes",
                                                                     "-i",
                                                                     "/Users/joe/.ssh/id_ed25519",
                                                                     "-s",
                                                                     "--",
                                                                     "example.com",
                                                                     "sftp"}));
}

TEST_CASE(PREFIX "a command runs without a subsystem and a terminal")
{
    OpenSSHSession::Params params;
    params.destination = "h";
    params.extra_arguments = {"-F", "/tmp/cfg"};
    const std::string command = "uname -s";
    CHECK(OpenSSHSession::BuildArguments(params, &command) ==
          Concat(g_Fixed, {"-F", "/tmp/cfg", "-T", "--", "h", "uname -s"}));
}

TEST_CASE(PREFIX "destinations that would be parsed as options or contain whitespace are rejected")
{
    for( const char *bad : {"", "-oProxyCommand=evil", "host name", "host\nname", "host\tname"} ) {
        OpenSSHSession::Params params;
        params.destination = bad;
        CHECK(!OpenSSHSession::BuildArguments(params, nullptr));
    }
    for( const char *bad : {"-oProxyCommand=evil", "joe doe", "joe\n", "jo\te", "joe\x7F", "\x01joe"} ) {
        OpenSSHSession::Params params;
        params.destination = "host";
        params.user = bad;
        CHECK(!OpenSSHSession::BuildArguments(params, nullptr));
    }
    for( const long bad : {-1L, 65536L, 100000L} ) {
        OpenSSHSession::Params params;
        params.destination = "host";
        params.port = bad;
        CHECK(!OpenSSHSession::BuildArguments(params, nullptr));
    }
    OpenSSHSession::Params params;
    params.destination = "host";
    params.user = "j.o-e_1@corp";
    params.port = 65535;
    CHECK(OpenSSHSession::BuildArguments(params, nullptr));
}

TEST_CASE(PREFIX "chunk sizes fit into the server's limits")
{
    using nc::vfs::sftp::proto::Limits;
    const auto sizes = [](uint64_t _packet, uint64_t _read, uint64_t _write) {
        const auto s = OpenSSHSession::ChunkSizesForLimits(
            Limits{.max_packet_length = _packet, .max_read_length = _read, .max_write_length = _write});
        return std::pair{s.read, s.write};
    };
    using P = std::pair<size_t, size_t>;
    // OpenSSH's sftp-server: 256K packets, 255K reads and writes
    CHECK(sizes(262144, 261120, 261120) == P{261120, 261120});
    // nothing announced
    CHECK(sizes(0, 0, 0) == P{OpenSSHSession::DefaultChunkSize, OpenSSHSession::DefaultChunkSize});
    // generous lengths are capped
    CHECK(sizes(0, 1 << 20, 1 << 20) == P{OpenSSHSession::MaxChunkSize, OpenSSHSession::MaxChunkSize});
    // a packet limit equal to the lengths leaves no room for the headers otherwise
    CHECK(sizes(32768, 32768, 32768) ==
          P{32768 - OpenSSHSession::PacketOverhead, 32768 - OpenSSHSession::PacketOverhead});
    CHECK(sizes(65536, 1 << 20, 16384) == P{65536 - OpenSSHSession::PacketOverhead, 16384});
    // nonsense is ignored
    CHECK(sizes(100, 10, 10) == P{OpenSSHSession::DefaultChunkSize, OpenSSHSession::DefaultChunkSize});
    for( const uint64_t packet : {2048ULL, 4096ULL, 34000ULL, 262144ULL, 1ULL << 40} ) {
        const auto [read, write] = sizes(packet, 1ULL << 30, 1ULL << 30);
        CHECK(read + OpenSSHSession::PacketOverhead <= packet);
        CHECK(write + OpenSSHSession::PacketOverhead <= packet);
    }
}

// A stand-in for ssh: ignores its arguments and speaks just enough SFTP for a session to open a file and read
// it. The first 32K of the file come back fine, any later READ gets a DATA reply that is cut short.
static constexpr std::string_view g_FakeSSHServer = R"(#!/usr/bin/perl
use strict;
binmode STDIN; binmode STDOUT;
sub rd { my $n = shift; my $b = ''; while( length($b) < $n ) { my $r = sysread(STDIN, $b, $n - length($b), length($b)); exit 0 unless $r; } return $b; }
sub reply { my $body = shift; syswrite(STDOUT, pack('N', length($body)) . $body); }
while( 1 ) {
    my $body = rd(unpack('N', rd(4)));
    my $type = ord(substr($body, 0, 1));
    if( $type == 1 ) { reply(pack('CN', 2, 3)); next; }
    my $id = unpack('N', substr($body, 1, 4));
    if( $type == 3 ) { reply(pack('CNN/a*', 102, $id, 'h')); next; }
    if( $type == 5 ) {
        my $hl = unpack('N', substr($body, 5, 4));
        my ($hi, $lo, $len) = unpack('NNN', substr($body, 9 + $hl, 12));
        if( $lo == 0 ) { reply(pack('CNN/a*', 103, $id, 'x' x $len)); }
        else { reply(pack('CNN', 103, $id, 1000000)); }
        next;
    }
    reply(pack('CNNN/a*N/a*', 101, $id, 0, '', ''));
}
)";

TEST_CASE(PREFIX "a garbled reply fails a read even after some data has arrived")
{
    const TestDir dir;
    const std::string fake_ssh = (dir.directory / "fake-ssh").native();
    {
        std::ofstream out{fake_ssh};
        out << g_FakeSSHServer;
    }
    REQUIRE(chmod(fake_ssh.c_str(), 0755) == 0);

    OpenSSHSession::Params params;
    params.ssh_path = fake_ssh;
    params.destination = "fake";
    params.timeout = std::chrono::seconds{10};
    auto session = OpenSSHSession::Connect(params);
    REQUIRE(session);
    const auto handle = (*session)->Open("/file", nc::vfs::sftp::OpenFlags::Read, 0);
    REQUIRE(handle);

    // a single chunk, answered properly
    std::vector<char> buf(2 * OpenSSHSession::DefaultChunkSize);
    const auto first = (*session)->Read(*handle, 0, buf.data(), OpenSSHSession::DefaultChunkSize);
    REQUIRE(first);
    CHECK(*first == OpenSSHSession::DefaultChunkSize);
    CHECK(buf[0] == 'x');
    CHECK((*session)->Alive());

    // two chunks in flight: the first arrives, the second is garbled
    const auto second = (*session)->Read(*handle, 0, buf.data(), buf.size());
    CHECK(!second);
    CHECK(!(*session)->Alive());
}

TEST_CASE(PREFIX "a command's output counts only when ssh exited normally")
{
    const TestDir dir;
    const auto run_with = [&](std::string_view _script) {
        const std::string fake_ssh = (dir.directory / "fake-ssh").native();
        {
            std::ofstream out{fake_ssh, std::ios::trunc};
            out << _script;
        }
        REQUIRE(chmod(fake_ssh.c_str(), 0755) == 0);
        OpenSSHSession::Params params;
        params.ssh_path = fake_ssh;
        params.destination = "fake";
        params.timeout = std::chrono::seconds{10};
        return OpenSSHSession::RunCommand(params, "getent passwd");
    };
    // the remote command's own failure: its output is still the answer
    const auto failed = run_with("#!/bin/sh\nprintf 'root:x:0:0'\nexit 2\n");
    REQUIRE(failed);
    CHECK(*failed == "root:x:0:0");
    // ssh's failure
    CHECK(!run_with("#!/bin/sh\nprintf 'root:x:0:0'\nexit 255\n"));
    // ssh killed mid-way: the output may be cut short
    CHECK(!run_with("#!/bin/sh\nprintf 'root:x:0:0'\nkill -KILL $$\n"));
}

TEST_CASE(PREFIX "ssh diagnostics are mapped to errors")
{
    using nc::vfs::sftp::Errors;
    const auto code = [](std::string_view _stderr) {
        return OpenSSHSession::ErrorCodeForDiagnostics(_stderr, Errors::ssh_exited);
    };
    CHECK(code("ssh: Could not resolve hostname nope: nodename nor servname provided, or not known") ==
          Errors::couldnt_resolve);
    CHECK(code("ssh: connect to host 127.0.0.1 port 1: Connection refused") == Errors::connect_failed);
    CHECK(code("ssh: connect to host 10.1.1.1 port 22: Operation timed out") == Errors::connect_failed);
    CHECK(code("user@host: Permission denied (publickey,password).") == Errors::authentication_failed);
    CHECK(code("Received disconnect from 1.2.3.4 port 22:2: Too many authentication failures") ==
          Errors::authentication_failed);
    CHECK(code("Host key for [127.0.0.1]:9022 has changed and you have requested strict checking.\n"
               "Host key verification failed.") == Errors::host_key_verification_failed);
    CHECK(code("subsystem request failed on channel 0") == Errors::fx_init_failure);
    CHECK(code("") == Errors::ssh_exited);
    CHECK(code("kex_exchange_identification: read: Connection reset by peer") == Errors::connect_failed);
}

} // namespace SFTPOpenSSHSessionTests

#undef PREFIX
