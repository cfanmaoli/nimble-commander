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
#include <sys/param.h>
#include <unistd.h>

namespace nc::vfs::arc {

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
            auto read_exp = host->OpenItemForReading(Path(), VFSFlags::OF_Read);
            if( read_exp ) {
                std::vector<char> buf(65536);
                const auto write_all = [&](const char *_data, size_t _len) -> std::expected<void, Error> {
                    size_t off = 0;
                    while( off < _len ) {
                        const ssize_t w = ::write(fd, _data + off, _len - off);
                        if( w < 0 ) {
                            if( errno == EINTR )
                                continue;
                            return std::unexpected(Error{Error::POSIX, errno});
                        }
                        off += static_cast<size_t>(w);
                    }
                    initial_size += static_cast<ssize_t>(_len);
                    return {};
                };

                if( auto *staged_read = std::get_if<ArchiveHost::StagedReadResult>(&*read_exp) ) {
                    const int src_fd = ::open(staged_read->temp_path.c_str(), O_RDONLY);
                    if( src_fd < 0 ) {
                        const int err = errno;
                        ::close(fd);
                        std::error_code ec;
                        std::filesystem::remove(target.staging_path, ec);
                        return std::unexpected(Error{Error::POSIX, err});
                    }
                    while( true ) {
                        const ssize_t r = ::read(src_fd, buf.data(), buf.size());
                        if( r == 0 )
                            break;
                        if( r < 0 ) {
                            if( errno == EINTR )
                                continue;
                            const int err = errno;
                            ::close(src_fd);
                            ::close(fd);
                            std::error_code ec;
                            std::filesystem::remove(target.staging_path, ec);
                            return std::unexpected(Error{Error::POSIX, err});
                        }
                        if( const auto wrc = write_all(buf.data(), static_cast<size_t>(r)); !wrc ) {
                            ::close(src_fd);
                            ::close(fd);
                            std::error_code ec;
                            std::filesystem::remove(target.staging_path, ec);
                            return wrc;
                        }
                    }
                    ::close(src_fd);
                }
                else if( auto *arc_state = std::get_if<std::unique_ptr<arc::State>>(&*read_exp) ) {
                    auto state = std::move(*arc_state);
                    state->ConsumeEntry();
                    while( true ) {
                        const ssize_t r = archive_read_data(state->Archive(), buf.data(), buf.size());
                        if( r == 0 )
                            break;
                        if( r < 0 ) {
                            const int err = archive_errno(state->Archive());
                            ::close(fd);
                            std::error_code ec;
                            std::filesystem::remove(target.staging_path, ec);
                            return std::unexpected(Error{Error::POSIX, err != 0 ? err : EIO});
                        }
                        if( const auto wrc = write_all(buf.data(), static_cast<size_t>(r)); !wrc ) {
                            ::close(fd);
                            std::error_code ec;
                            std::filesystem::remove(target.staging_path, ec);
                            return wrc;
                        }
                    }
                    host->CommitState(std::move(state));
                }
            }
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
