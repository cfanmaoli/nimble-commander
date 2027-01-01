// Copyright (C) 2014-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TestEnv.h"
#include <VFS/VFS.h>
#include <VFS/FileWindow.h>
#include <random>

#define PREFIX "nc::vfs::FileWindow "

namespace FileWindowTest {

using namespace nc;
using nc::vfs::FileWindow;

class TestGenericMemReadOnlyFile : public VFSFile
{
public:
    TestGenericMemReadOnlyFile(std::string_view _relative_path,
                               std::shared_ptr<VFSHost> _host,
                               const void *_memory,
                               uint64_t _mem_size,
                               ReadParadigm _behave_as);

    std::expected<void, Error> Open(unsigned long _open_flags, const VFSCancelChecker &_cancel_checker = {}) override;
    bool IsOpened() const override { return m_Opened; }
    std::expected<void, Error> Close() override;

    std::expected<size_t, Error> Read(void *_buf, size_t _size) override;
    std::expected<size_t, nc::Error> ReadAt(off_t _pos, void *_buf, size_t _size) override;
    ReadParadigm GetReadParadigm() const override;
    std::expected<uint64_t, Error> Seek(off_t _off, int _basis) override;
    std::expected<uint64_t, Error> Pos() const override;
    std::expected<uint64_t, Error> Size() const override;
    bool Eof() const override;

private:
    ReadParadigm m_Behaviour;
    const void *const m_Mem;
    const uint64_t m_Size;
    ssize_t m_Pos = 0;
    bool m_Opened = false;
};

TestGenericMemReadOnlyFile::TestGenericMemReadOnlyFile(std::string_view _relative_path,
                                                       std::shared_ptr<VFSHost> _host,
                                                       const void *_memory,
                                                       uint64_t _mem_size,
                                                       ReadParadigm _behave_as)
    : VFSFile(_relative_path, _host), m_Behaviour(_behave_as), m_Mem(_memory), m_Size(_mem_size)
{
}

std::expected<size_t, Error> TestGenericMemReadOnlyFile::Read(void *_buf, size_t _size)
{
    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( _buf == nullptr )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( _size == 0 )
        return 0;

    // we can only deal with cache buffer now, need another branch later
    if( m_Pos == static_cast<ssize_t>(m_Size) )
        return 0;

    const size_t to_read = std::min(static_cast<size_t>(m_Size - m_Pos), _size);
    std::memcpy(_buf, static_cast<const char *>(m_Mem) + m_Pos, to_read);
    m_Pos += to_read;
    assert(m_Pos <= static_cast<ssize_t>(m_Size)); // just a sanity check

    return to_read;
}

std::expected<size_t, nc::Error> TestGenericMemReadOnlyFile::ReadAt(off_t _pos, void *_buf, size_t _size)
{
    if( m_Behaviour < VFSFile::ReadParadigm::Random )
        return std::unexpected(Error{Error::POSIX, ENOTSUP});

    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    // we can only deal with cache buffer now, need another branch later
    if( _pos < 0 || _pos > static_cast<ssize_t>(m_Size) )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const size_t toread = std::min(static_cast<size_t>(m_Size) - static_cast<size_t>(_pos), _size);
    std::memcpy(_buf, static_cast<const char *>(m_Mem) + _pos, toread);
    return toread;
}

std::expected<uint64_t, Error> TestGenericMemReadOnlyFile::Seek(off_t _off, int _basis)
{
    if( m_Behaviour < VFSFile::ReadParadigm::Seek )
        return std::unexpected(Error{Error::POSIX, ENOTSUP});

    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    off_t req_pos = 0;
    if( _basis == VFSFile::Seek_Set )
        req_pos = _off;
    else if( _basis == VFSFile::Seek_End )
        req_pos = m_Size + _off;
    else if( _basis == VFSFile::Seek_Cur )
        req_pos = m_Pos + _off;
    else
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( req_pos < 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( req_pos > static_cast<ssize_t>(m_Size) )
        req_pos = m_Size;
    m_Pos = req_pos;

    return m_Pos;
}

VFSFile::ReadParadigm TestGenericMemReadOnlyFile::GetReadParadigm() const
{
    return m_Behaviour;
}

std::expected<uint64_t, Error> TestGenericMemReadOnlyFile::Pos() const
{
    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    return m_Pos;
}

std::expected<uint64_t, Error> TestGenericMemReadOnlyFile::Size() const
{
    return m_Size;
}

bool TestGenericMemReadOnlyFile::Eof() const
{
    if( !IsOpened() )
        return true;
    return m_Pos == static_cast<ssize_t>(m_Size);
}

std::expected<void, Error> TestGenericMemReadOnlyFile::Open([[maybe_unused]] unsigned long _open_flags,
                                                            [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    m_Opened = true;
    return {};
}

std::expected<void, Error> TestGenericMemReadOnlyFile::Close()
{
    m_Opened = false;
    return {};
}

TEST_CASE(PREFIX "random access")
{
    const auto data_size = 1024 * 1024;
    const std::unique_ptr<uint8_t[]> data(new uint8_t[data_size]);
    for( int i = 0; i < data_size; ++i )
        data[i] = static_cast<unsigned char>(rand() % 256);

    const auto vfs_file =
        std::make_shared<TestGenericMemReadOnlyFile>("", nullptr, data.get(), data_size, VFSFile::ReadParadigm::Random);
    REQUIRE(vfs_file->Open(0));

    FileWindow fw;
    REQUIRE(fw.Attach(vfs_file));

    std::mt19937 mt((std::random_device())());
    std::uniform_int_distribution<size_t> dist(0, fw.FileSize() - fw.WindowSize());

    for( int i = 0; i < 10000; ++i ) {
        const auto pos = dist(mt);
        REQUIRE(fw.MoveWindow(pos));
        const int cmp = memcmp(fw.Window(), &data[pos], fw.WindowSize());
        REQUIRE(cmp == 0);
    }
}

TEST_CASE(PREFIX "sequential access")
{
    const auto data_size = 100 * 1024 * 1024;
    const std::unique_ptr<uint8_t[]> data(new uint8_t[data_size]);
    for( int i = 0; i < data_size; ++i )
        data[i] = static_cast<unsigned char>(rand() % 256);

    const auto vfs_file = std::make_shared<TestGenericMemReadOnlyFile>(
        "", nullptr, data.get(), data_size, VFSFile::ReadParadigm::Sequential);
    REQUIRE(vfs_file->Open(0));

    FileWindow fw;
    REQUIRE(fw.Attach(vfs_file));

    std::mt19937 mt((std::random_device())());
    std::uniform_int_distribution<size_t> dist(0, fw.WindowSize() * 10);

    while( true ) {
        const int cmp = memcmp(fw.Window(), &data[fw.WindowPos()], fw.WindowSize());
        REQUIRE(cmp == 0);

        const auto off = dist(mt);
        const auto pos = fw.WindowPos() + off;
        if( pos > fw.FileSize() - fw.WindowSize() )
            break;

        REQUIRE(fw.MoveWindow(pos));
    }
}

TEST_CASE(PREFIX "seek access")
{
    const auto data_size = 10 * 1024 * 1024;
    const std::unique_ptr<uint8_t[]> data(new uint8_t[data_size]);
    for( int i = 0; i < data_size; ++i )
        data[i] = static_cast<unsigned char>(rand() % 256);

    const auto vfs_file =
        std::make_shared<TestGenericMemReadOnlyFile>("", nullptr, data.get(), data_size, VFSFile::ReadParadigm::Seek);
    REQUIRE(vfs_file->Open(0));

    FileWindow fw;
    REQUIRE(fw.Attach(vfs_file));

    std::mt19937 mt((std::random_device())());
    std::uniform_int_distribution<size_t> dist(0, fw.FileSize() - fw.WindowSize());

    for( int i = 0; i < 10000; ++i ) {
        const auto pos = dist(mt);
        REQUIRE(fw.MoveWindow(pos));
        const int cmp = memcmp(fw.Window(), &data[pos], fw.WindowSize());
        REQUIRE(cmp == 0);
    }
}

TEST_CASE(PREFIX "MoveWindow preserves existing buffer and position when ReadAt fails mid-move")
{
    class TruncatableRandomFile final : public VFSFile
    {
    public:
        TruncatableRandomFile(std::string _data) : VFSFile("/trunc.bin", nullptr), m_Data(std::move(_data)) {}
        std::expected<void, Error> Open(unsigned long /*_open_flags*/,
                                        const VFSCancelChecker & /*_cancel_checker*/ = {}) override
        {
            m_Opened = true;
            return {};
        }
        bool IsOpened() const override { return m_Opened; }
        std::expected<void, Error> Close() override
        {
            m_Opened = false;
            return {};
        }
        ReadParadigm GetReadParadigm() const override { return ReadParadigm::Random; }
        std::expected<uint64_t, Error> Size() const override { return m_ReportedSize; }
        std::expected<size_t, Error> ReadAt(off_t _pos, void *_buf, size_t _size) override
        {
            if( m_FailReads )
                return size_t{0}; // simulate concurrent file truncation returning unexpected EOF
            const size_t avail = (_pos < static_cast<off_t>(m_Data.size()))
                                     ? std::min(_size, m_Data.size() - static_cast<size_t>(_pos))
                                     : 0;
            std::memcpy(_buf, m_Data.data() + _pos, avail);
            return avail;
        }

        std::string m_Data;
        uint64_t m_ReportedSize = 0;
        bool m_Opened = false;
        bool m_FailReads = false;
    };

    std::string content(128, '\0');
    for( size_t i = 0; i < content.size(); ++i )
        content[i] = static_cast<char>('A' + (i % 26));

    auto file = std::make_shared<TruncatableRandomFile>(content);
    file->m_ReportedSize = content.size();
    REQUIRE(file->Open(0));

    FileWindow fw;
    REQUIRE(fw.Attach(file, 32));
    REQUIRE(fw.MoveWindow(16));
    const std::string snapshot_before{static_cast<const char *>(fw.Window()), fw.WindowSize()};
    REQUIRE(snapshot_before == content.substr(16, 32));

    // Simulate sudden truncation during both overlapping forward/backward moves and non-overlapping moves:
    file->m_FailReads = true;
    CHECK_FALSE(fw.MoveWindow(24)); // overlapping forward
    CHECK(fw.WindowPos() == 16);
    CHECK(std::string_view{static_cast<const char *>(fw.Window()), fw.WindowSize()} == snapshot_before);

    CHECK_FALSE(fw.MoveWindow(8)); // overlapping backward
    CHECK(fw.WindowPos() == 16);
    CHECK(std::string_view{static_cast<const char *>(fw.Window()), fw.WindowSize()} == snapshot_before);

    CHECK_FALSE(fw.MoveWindow(80)); // non-overlapping jump
    CHECK(fw.WindowPos() == 16);
    CHECK(std::string_view{static_cast<const char *>(fw.Window()), fw.WindowSize()} == snapshot_before);

    // Attach with invalid window size or failing new file must preserve previous open window cleanly:
    CHECK_FALSE(fw.Attach(file, 0));
    CHECK(fw.FileOpened());
    CHECK(fw.WindowPos() == 16);

    // Attach directly at an initial offset reads the target slice in a single pass:
    file->m_FailReads = false;
    FileWindow fw_offset;
    REQUIRE(fw_offset.Attach(file, 32, 64));
    CHECK(fw_offset.WindowPos() == 64);
    CHECK(std::string_view{static_cast<const char *>(fw_offset.Window()), fw_offset.WindowSize()} ==
          content.substr(64, 32));
}

TEST_CASE(PREFIX "Non-overlapping random moves swap window/scratch buffers and preserve re-attach invariants")
{
    std::string content(4096, '\0');
    for( size_t i = 0; i < content.size(); ++i )
        content[i] = static_cast<char>((i * 37 + 13) & 0xFF);

    const auto file = std::make_shared<TestGenericMemReadOnlyFile>(
        "/swap.bin", nullptr, content.data(), content.size(), VFSFile::ReadParadigm::Random);
    REQUIRE(file->Open(0));

    FileWindow fw;
    REQUIRE(fw.Attach(file, 256, 0));
    const void *const ptr0 = fw.Window();
    CHECK(std::memcmp(fw.Window(), content.data(), 256) == 0);

    // Exact adjacent non-overlapping forward move (offset == WindowPos + WindowSize) swaps buffers.
    REQUIRE(fw.MoveWindow(256));
    const void *const ptr1 = fw.Window();
    CHECK(ptr1 != ptr0);
    CHECK(std::memcmp(fw.Window(), content.data() + 256, 256) == 0);

    // Second non-overlapping move reuses the original buffer via pointer swap (zero reallocation).
    REQUIRE(fw.MoveWindow(1024));
    CHECK(fw.Window() == ptr0);
    CHECK(std::memcmp(fw.Window(), content.data() + 1024, 256) == 0);

    // Exact adjacent non-overlapping backward move (offset + WindowSize == WindowPos) swaps back.
    REQUIRE(fw.MoveWindow(768));
    CHECK(fw.Window() == ptr1);
    CHECK(std::memcmp(fw.Window(), content.data() + 768, 256) == 0);

    // Re-attaching with a smaller window size resets scratch cleanly without corrupting invariants.
    REQUIRE(fw.Attach(file, 64, 0));
    CHECK(fw.WindowSize() == 64);
    REQUIRE(fw.MoveWindow(512));
    CHECK(std::memcmp(fw.Window(), content.data() + 512, 64) == 0);
    REQUIRE(fw.MoveWindow(128));
    CHECK(std::memcmp(fw.Window(), content.data() + 128, 64) == 0);

    // CommitPreparedWindow with a different size followed by non-overlapping moves stays valid.
    auto prepared = FileWindow::PrepareWindowBuffer(file, 128, 2048);
    REQUIRE(prepared);
    fw.CommitPreparedWindow(std::move(*prepared));
    CHECK(fw.WindowSize() == 128);
    CHECK(fw.WindowPos() == 2048);
    CHECK(std::memcmp(fw.Window(), content.data() + 2048, 128) == 0);
    REQUIRE(fw.MoveWindow(3072));
    CHECK(std::memcmp(fw.Window(), content.data() + 3072, 128) == 0);
}

} // namespace FileWindowTest

#undef PREFIX
