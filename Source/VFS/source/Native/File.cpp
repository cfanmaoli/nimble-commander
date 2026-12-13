// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <sys/xattr.h>
#include <Utility/NativeFSManager.h>
#include <RoutedIO/RoutedIO.h>
#include <Base/StackAllocator.h>

#include "File.h"
#include "Host.h"
#include <algorithm>
#include <vector>

namespace nc::vfs::native {

File::File(std::string_view _relative_path, const std::shared_ptr<NativeHost> &_host) : VFSFile(_relative_path, _host)
{
}

File::~File()
{
    std::ignore = Close();
}

std::expected<void, Error> File::Open(unsigned long _open_flags,
                                      [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    auto &io = routedio::RoutedIO::Default;
    const auto fs_info = std::dynamic_pointer_cast<NativeHost>(Host())->NativeFSManager().VolumeFromPath(Path());

    int openflags = O_NONBLOCK | O_CLOEXEC;

    if( (_open_flags & VFSFlags::OF_ShLock) != 0 && fs_info && fs_info->interfaces.file_lock &&
        (_open_flags & VFSFlags::OF_Directory) == 0 )
        openflags |= O_SHLOCK;
    if( (_open_flags & (VFSFlags::OF_Read | VFSFlags::OF_Write)) == (VFSFlags::OF_Read | VFSFlags::OF_Write) )
        openflags |= O_RDWR;
    else if( (_open_flags & VFSFlags::OF_Read) != 0 )
        openflags |= O_RDONLY;
    else if( (_open_flags & VFSFlags::OF_Write) != 0 )
        openflags |= O_WRONLY;

    if( (_open_flags & VFSFlags::OF_Create) != 0 )
        openflags |= O_CREAT;
    if( (_open_flags & VFSFlags::OF_NoExist) != 0 )
        openflags |= O_EXCL;
    if( (_open_flags & VFSFlags::OF_Truncate) != 0 )
        openflags |= O_TRUNC;
    if( (_open_flags & VFSFlags::OF_Append) != 0 )
        openflags |= O_APPEND;
    if( (_open_flags & VFSFlags::OF_Directory) != 0 )
        openflags |= O_DIRECTORY;

    const int mode = static_cast<int>(_open_flags & (S_IRWXU | S_IRWXG | S_IRWXO));

    m_FD = io.open(Path(), openflags, mode);
    if( m_FD < 0 && (openflags & O_SHLOCK) != 0 && (errno == ENOTSUP || errno == EOPNOTSUPP || errno == EINVAL) ) {
        openflags &= ~O_SHLOCK;
        m_FD = io.open(Path(), openflags, mode);
    }
    if( m_FD < 0 ) {
        return std::unexpected(Error{Error::POSIX, errno});
    }

    if( (_open_flags & VFSFlags::OF_Read) != 0 && (_open_flags & VFSFlags::OF_Create) == 0 &&
        (_open_flags & VFSFlags::OF_Directory) == 0 ) {
        struct stat st{};
        if( ::fstat(m_FD, &st) == 0 && (st.st_flags & SF_DATALESS) != 0 ) {
            close(m_FD);
            m_FD = io.open(Path(), openflags & ~O_NONBLOCK, mode);
            if( m_FD < 0 )
                return std::unexpected(Error{Error::POSIX, errno});
        }
    }

    fcntl(m_FD, F_SETFL, fcntl(m_FD, F_GETFL) & ~O_NONBLOCK);

    if( (_open_flags & VFSFlags::OF_NoCache) != 0 )
        fcntl(m_FD, F_NOCACHE, 1);

    m_Position = 0;
    m_OpenFlags = _open_flags;
    if( (_open_flags & VFSFlags::OF_Directory) != 0 ) {
        m_Size = 0;
    }
    else {
        m_Size = lseek(m_FD, 0, SEEK_END);
        if( (_open_flags & VFSFlags::OF_Append) != 0 )
            m_Position = std::max<ssize_t>(m_Size, 0);
        else
            lseek(m_FD, 0, SEEK_SET);
    }

    if( (_open_flags & (VFSFlags::OF_Create | VFSFlags::OF_Truncate)) != 0 )
        if( auto *const native_host = dynamic_cast<NativeHost *>(Host().get()) )
            native_host->NotifyPathMutated(Path());

    return {};
}

bool File::IsOpened() const
{
    return m_FD >= 0;
}

std::expected<void, Error> File::Close()
{
    if( m_FD >= 0 ) {
        const unsigned long flags = m_OpenFlags;
        const int close_rc = routedio::RoutedIO::Default.close(m_FD);
        const int close_errno = errno;
        m_FD = -1;
        m_OpenFlags = 0;
        m_Size = 0;
        m_Position = 0;
        if( (flags & (VFSFlags::OF_Write | VFSFlags::OF_Create | VFSFlags::OF_Truncate)) != 0 )
            if( auto *const native_host = dynamic_cast<NativeHost *>(Host().get()) )
                native_host->NotifyPathMutated(Path());
        if( close_rc != 0 )
            return std::unexpected(Error{Error::POSIX, close_errno});
    }
    return {};
}

std::expected<size_t, Error> File::Read(void *_buf, size_t _size)
{
    if( m_FD < 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( Eof() )
        return 0;

    const ssize_t ret = read(m_FD, _buf, _size);
    if( ret >= 0 ) {
        m_Position += ret;
        return ret;
    }
    return std::unexpected(Error{Error::POSIX, errno});
}

std::expected<size_t, Error> File::ReadAt(off_t _pos, void *_buf, size_t _size)
{
    if( m_FD < 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    const ssize_t ret = pread(m_FD, _buf, _size, _pos);
    if( ret < 0 )
        return std::unexpected(Error{Error::POSIX, errno});
    return static_cast<size_t>(ret);
}

std::expected<uint64_t, Error> File::Seek(off_t _off, int _basis)
{
    if( m_FD < 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const off_t ret = lseek(m_FD, _off, _basis);
    if( ret >= 0 ) {
        m_Position = ret;
        return ret;
    }
    return std::unexpected(Error{Error::POSIX, errno});
}

std::expected<size_t, Error> File::Write(const void *_buf, size_t _size)
{
    if( m_FD < 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const ssize_t ret = write(m_FD, _buf, _size);
    if( ret >= 0 ) {
        m_Size = std::max(m_Position + ret, m_Size);
        m_Position += ret;
        return ret;
    }
    return std::unexpected(Error{Error::POSIX, errno});
}

VFSFile::ReadParadigm File::GetReadParadigm() const
{
    if( m_FD < 0 ) // on not-opened files we return maximum possible value
        return VFSFile::ReadParadigm::Random;

    if( m_OpenFlags & VFSFlags::OF_Read )
        return VFSFile::ReadParadigm::Random; // does ANY native filesystem in fact supports random
                                              // read/write?
    return VFSFile::ReadParadigm::NoRead;
}

VFSFile::WriteParadigm File::GetWriteParadigm() const
{
    if( m_FD < 0 ) // on not-opened files we return maximum possible value
        return VFSFile::WriteParadigm::Random;

    if( m_OpenFlags & VFSFlags::OF_Write )
        return VFSFile::WriteParadigm::Random; // does ANY native filesystem in fact supports random
                                               // read/write?
    return VFSFile::WriteParadigm::NoWrite;
}

std::expected<uint64_t, Error> File::Pos() const
{
    if( m_FD < 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    return m_Position;
}

std::expected<uint64_t, Error> File::Size() const
{
    if( m_FD < 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    return m_Size;
}

bool File::Eof() const
{
    if( m_FD < 0 ) {
        return true;
    }
    return m_Position >= m_Size;
}

std::shared_ptr<VFSFile> File::Clone() const
{
    return std::make_shared<File>(Path(), std::dynamic_pointer_cast<VFSNativeHost>(Host()));
}

unsigned File::XAttrCount() const
{
    if( m_FD < 0 )
        return 0;

    const ssize_t bf_sz = flistxattr(m_FD, nullptr, 0, 0);
    if( bf_sz <= 0 ) // on error or if there're no xattrs available for this file
        return 0;

    StackAllocator alloc;
    std::pmr::vector<char> buf(static_cast<size_t>(bf_sz), &alloc);

    const ssize_t ret = flistxattr(m_FD, buf.data(), static_cast<size_t>(bf_sz), 0);
    if( ret < 0 )
        return 0;

    const char *s = buf.data();
    const char *e = buf.data() + ret;
    unsigned count = 0;
    while( s < e ) {
        ++count;
        s += std::string_view{s}.length() + 1;
    }
    return count;
}

void File::XAttrIterateNames(const XAttrIterateNamesCallback &_handler) const
{
    if( m_FD < 0 || !_handler )
        return;

    const ssize_t bf_sz = flistxattr(m_FD, nullptr, 0, 0);
    if( bf_sz <= 0 ) // on error or if there're no xattrs available for this file
        return;

    StackAllocator alloc;
    std::pmr::vector<char> buf(static_cast<size_t>(bf_sz), &alloc);

    const ssize_t ret = flistxattr(m_FD, buf.data(), static_cast<size_t>(bf_sz), 0);
    if( ret < 0 )
        return;

    const char *s = buf.data();
    const char *e = buf.data() + ret;
    while( s < e ) {
        if( !_handler(s) )
            break;

        s += std::string_view{s}.length() + 1;
    }
}

std::expected<size_t, Error> File::XAttrGet(const std::string_view _xattr_name, void *_buffer, size_t _buf_size) const
{
    if( m_FD < 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    StackAllocator alloc;
    const std::pmr::string xattr_name(_xattr_name, &alloc);

    const ssize_t ret = fgetxattr(m_FD, xattr_name.c_str(), _buffer, _buf_size, 0, 0);
    if( ret < 0 )
        return std::unexpected(Error{Error::POSIX, errno});

    return ret;
}

} // namespace nc::vfs::native
