// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FakeHelper.h"
#include "../source/RoutedIOInterfaces.h"
#include <catch2/catch_all.hpp>
#include <cerrno>
#include <climits>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <filesystem>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

#define PREFIX "nc::routedio::PosixIOInterfaceRouted "

using namespace nc::routedio;
using namespace nc::routedio::tests;

namespace {

// Routes the escalations to an in-process FakeHelper instead of the launchd-managed daemon.
class TestRouted : public PosixIOInterfaceRouted
{
public:
    explicit TestRouted(FakeHelper *_helper) : PosixIOInterfaceRouted(RoutedIO::Instance())
    {
        if( _helper ) {
            m_Connection = _helper->Connect();
            xpc_connection_set_event_handler(m_Connection,
                                             ^(xpc_object_t){
                                             });
            xpc_connection_resume(m_Connection);
        }
    }
    ~TestRouted() override
    {
        if( m_Connection ) {
            xpc_connection_cancel(m_Connection);
            xpc_release(m_Connection);
        }
    }
    TestRouted(const TestRouted &) = delete;
    TestRouted &operator=(const TestRouted &) = delete;

protected:
    xpc_connection_t Connection() override { return m_Connection; }

private:
    xpc_connection_t m_Connection = nullptr;
};

// A temporary directory with a subdirectory that the current user cannot traverse, so that any
// direct access below it fails with EACCES and must be escalated.
struct Sandbox {
    Sandbox()
    {
        char tmpl[] = "/tmp/nc_routedio_ut.XXXXXX";
        REQUIRE(mkdtemp(tmpl) != nullptr);
        root = tmpl;
        locked = root / "locked";
        REQUIRE(::mkdir(locked.c_str(), 0700) == 0);
        REQUIRE(::close(::open((locked / "file").c_str(), O_CREAT | O_WRONLY, 0600)) == 0);
        REQUIRE(::chmod(locked.c_str(), 0) == 0);
    }
    ~Sandbox()
    {
        ::chmod(locked.c_str(), 0700);
        std::error_code ec;
        std::filesystem::remove_all(root, ec);
    }
    Sandbox(const Sandbox &) = delete;
    Sandbox &operator=(const Sandbox &) = delete;
    std::filesystem::path root;
    std::filesystem::path locked;
};

bool RunningAsRoot()
{
    return ::geteuid() == 0;
}

} // namespace

TEST_CASE(PREFIX "direct access that succeeds never contacts the helper")
{
    FakeHelper helper;
    TestRouted io{&helper};
    const Sandbox sb;

    struct stat st;
    CHECK(io.stat(sb.root.c_str(), &st) == 0);
    CHECK(io.mkdir((sb.root / "dir").c_str(), 0755) == 0);
    CHECK(io.rmdir((sb.root / "dir").c_str()) == 0);
    CHECK(helper.Received().empty());
}

TEST_CASE(PREFIX "errors other than EACCES/EPERM are not escalated")
{
    FakeHelper helper;
    TestRouted io{&helper};
    const Sandbox sb;

    struct stat st;
    errno = 0;
    CHECK(io.stat((sb.root / "missing").c_str(), &st) == -1);
    CHECK(errno == ENOENT);
    errno = 0;
    CHECK(io.mkdir(sb.root.c_str(), 0755) == -1);
    CHECK(errno == EEXIST);
    CHECK(helper.Received().empty());
}

TEST_CASE(PREFIX "EACCES escalates stat to the helper")
{
    if( RunningAsRoot() )
        SKIP("root bypasses the permission checks this test relies on");
    FakeHelper helper;
    std::string requested_path;
    helper.SetOperationHandler([&](const std::string &_op, xpc_object_t _request, xpc_object_t _reply) {
        if( _op == "stat" ) {
            requested_path = xpc_dictionary_get_string(_request, "path");
            struct stat st = {};
            st.st_size = 4242;
            xpc_dictionary_set_data(_reply, "st", &st, sizeof(st));
        }
        return true;
    });
    TestRouted io{&helper};
    const Sandbox sb;
    const auto path = sb.locked / "file";

    struct stat st = {};
    REQUIRE(io.stat(path.c_str(), &st) == 0);
    CHECK(st.st_size == 4242);
    CHECK(requested_path == path.native());
    CHECK(helper.Received() == std::vector<std::string>{"stat"});
}

TEST_CASE(PREFIX "EACCES escalates open and returns the descriptor passed by the helper")
{
    if( RunningAsRoot() )
        SKIP("root bypasses the permission checks this test relies on");
    const Sandbox sb;
    const auto readable = sb.root / "readable";
    {
        const int fd = ::open(readable.c_str(), O_CREAT | O_WRONLY, 0600);
        REQUIRE(fd >= 0);
        REQUIRE(::write(fd, "hello", 5) == 5);
        ::close(fd);
    }

    FakeHelper helper;
    int64_t requested_flags = -1;
    helper.SetOperationHandler([&](const std::string &_op, xpc_object_t _request, xpc_object_t _reply) {
        if( _op == "open" ) {
            requested_flags = xpc_dictionary_get_int64(_request, "flags");
            const int fd = ::open(readable.c_str(), O_RDONLY);
            xpc_dictionary_set_fd(_reply, "fd", fd);
            ::close(fd);
        }
        return true;
    });
    TestRouted io{&helper};

    const int fd = io.open((sb.locked / "file").c_str(), O_RDONLY, 0);
    REQUIRE(fd >= 0);
    char buf[8] = {};
    CHECK(::read(fd, buf, sizeof(buf)) == 5);
    CHECK(std::string(buf) == "hello");
    ::close(fd);
    CHECK(requested_flags == O_RDONLY);
}

TEST_CASE(PREFIX "an error reported by the helper is propagated via errno")
{
    if( RunningAsRoot() )
        SKIP("root bypasses the permission checks this test relies on");
    FakeHelper helper;
    helper.SetOperationHandler([](const std::string &, xpc_object_t, xpc_object_t _reply) {
        xpc_dictionary_set_int64(_reply, "error", EROFS);
        return true;
    });
    TestRouted io{&helper};
    const Sandbox sb;

    errno = 0;
    CHECK(io.unlink((sb.locked / "file").c_str()) == -1);
    CHECK(errno == EROFS);
    CHECK(helper.Received() == std::vector<std::string>{"unlink"});
}

TEST_CASE(PREFIX "a dropped helper connection falls back to the original error")
{
    if( RunningAsRoot() )
        SKIP("root bypasses the permission checks this test relies on");
    FakeHelper helper;
    helper.SetMode(FakeHelper::Mode::Drop);
    TestRouted io{&helper};
    const Sandbox sb;

    struct stat st;
    errno = 0;
    CHECK(io.stat((sb.locked / "file").c_str(), &st) == -1);
    CHECK(errno == EACCES);
}

TEST_CASE(PREFIX "without a helper connection the original error is returned")
{
    if( RunningAsRoot() )
        SKIP("root bypasses the permission checks this test relies on");
    TestRouted io{nullptr};
    const Sandbox sb;

    struct stat st;
    errno = 0;
    CHECK(io.stat((sb.locked / "file").c_str(), &st) == -1);
    CHECK(errno == EACCES);
    errno = 0;
    CHECK(io.open((sb.locked / "file").c_str(), O_RDONLY, 0) == -1);
    CHECK(errno == EACCES);
}

TEST_CASE(PREFIX "escalated requests carry the expected parameters")
{
    if( RunningAsRoot() )
        SKIP("root bypasses the permission checks this test relies on");
    FakeHelper helper;
    std::vector<std::string> log;
    helper.SetOperationHandler([&](const std::string &_op, xpc_object_t _request, xpc_object_t _reply) {
        std::string entry = _op;
        for( const char *key : {"path", "oldpath", "newpath", "value", "exist", "newnode"} )
            if( const char *v = xpc_dictionary_get_string(_request, key) )
                entry += std::string(" ") + key + "=" + std::filesystem::path(v).filename().native();
        for( const char *key : {"mode", "flags", "uid", "gid"} )
            if( xpc_dictionary_get_value(_request, key) )
                entry += std::string(" ") + key + "=" + std::to_string(xpc_dictionary_get_int64(_request, key));
        log.push_back(entry);
        xpc_dictionary_set_bool(_reply, "ok", true);
        return true;
    });
    TestRouted io{&helper};
    const Sandbox sb;
    const auto p = [&](const char *_name) { return (sb.locked / _name).native(); };

    CHECK(io.mkdir(p("d").c_str(), 0751) == 0);
    CHECK(io.rmdir(p("d").c_str()) == 0);
    CHECK(io.unlink(p("file").c_str()) == 0);
    CHECK(io.rename(p("a").c_str(), p("b").c_str()) == 0);
    CHECK(io.chmod(p("file").c_str(), 0640) == 0);
    CHECK(io.lchmod(p("file").c_str(), 0600) == 0);
    CHECK(io.lchown(p("file").c_str(), 501, 20) == 0);
    CHECK(io.symlink("target", p("lnk").c_str()) == 0);
    CHECK(io.link(p("file").c_str(), p("hard").c_str()) == 0);

    const std::string uid = std::to_string(::getuid());
    const std::vector<std::string> expected = {
        "mkdir path=d mode=489",
        // a directory created by root is handed back to the user
        "chown path=d uid=" + uid + " gid=" + std::to_string(static_cast<gid_t>(-1)),
        "rmdir path=d",
        "unlink path=file",
        "rename oldpath=a newpath=b",
        "chmod path=file mode=416",
        "lchmod path=file mode=384",
        "lchown path=file uid=501 gid=20",
        "symlink path=lnk value=target",
        "link exist=file newnode=hard",
    };
    CHECK(log == expected);
}
