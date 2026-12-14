// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "File.h"
#include "SFTPHost.h"
#include <algorithm>

namespace nc::vfs::sftp {

File::File(std::string_view _relative_path, std::shared_ptr<SFTPHost> _host) : VFSFile(_relative_path, _host)
{
}

File::~File()
{
    std::ignore = Close();
}

std::expected<void, Error> File::Open(unsigned long _open_flags, const VFSCancelChecker &_cancel_checker)
{
    if( IsOpened() )
        std::ignore = Close();

    const auto sftp_host = std::dynamic_pointer_cast<SFTPHost>(Host());
    std::expected<std::unique_ptr<Session>, Error> conn = sftp_host->GetConnection(_cancel_checker);
    if( !conn )
        return std::unexpected(conn.error());

    uint32_t sftp_flags = 0;
    if( _open_flags & VFSFlags::OF_Read )
        sftp_flags |= OpenFlags::Read;
    if( _open_flags & VFSFlags::OF_Write )
        sftp_flags |= OpenFlags::Write;
    if( _open_flags & VFSFlags::OF_Append )
        sftp_flags |= OpenFlags::Append;
    if( _open_flags & VFSFlags::OF_Create )
        sftp_flags |= OpenFlags::Create;
    if( _open_flags & VFSFlags::OF_Truncate )
        sftp_flags |= OpenFlags::Truncate;
    if( _open_flags & VFSFlags::OF_NoExist )
        sftp_flags |= OpenFlags::Exclusive;

    const uint32_t mode = _open_flags & (S_IRWXU | S_IRWXG | S_IRWXO);

    std::expected<Handle, Error> handle;
    std::expected<Attributes, Error> attrs;
    {
        const CancelScope cancel_scope(**conn, _cancel_checker);
        handle = (*conn)->Open(Path(), sftp_flags, mode);
        if( !handle ) {
            sftp_host->ReturnConnection(std::move(*conn));
            return std::unexpected(handle.error());
        }

        attrs = (*conn)->FStat(*handle);
        if( !attrs ) {
            std::ignore = (*conn)->Close(*handle);
            sftp_host->ReturnConnection(std::move(*conn));
            return std::unexpected(attrs.error());
        }
    }

    std::unique_ptr<Session> old_conn;
    std::optional<Handle> old_handle;
    {
        const std::lock_guard lock{m_IOLock};
        old_conn = std::move(m_Connection);
        old_handle = m_Handle;
        m_Connection = std::move(*conn);
        m_Handle = *handle;
        m_Position = 0;
        m_Size = static_cast<ssize_t>(
            std::min<uint64_t>(attrs->size, static_cast<uint64_t>(std::numeric_limits<ssize_t>::max())));
    }
    if( old_conn ) {
        if( old_handle )
            std::ignore = old_conn->Close(*old_handle);
        sftp_host->ReturnConnection(std::move(old_conn));
    }

    return {};
}

bool File::IsOpenedUnlocked() const noexcept
{
    return m_Connection && m_Handle;
}

bool File::IsOpened() const
{
    const std::lock_guard lock{m_IOLock};
    return IsOpenedUnlocked();
}

std::expected<void, Error> File::Close()
{
    std::unique_ptr<Session> conn;
    std::optional<Handle> handle;
    {
        const std::lock_guard lock{m_IOLock};
        conn = std::move(m_Connection);
        handle = m_Handle;
        m_Handle.reset();
        m_Position = 0;
        m_Size = 0;
    }

    std::expected<void, Error> rc;
    if( conn && handle )
        rc = conn->Close(*handle);

    if( conn )
        std::dynamic_pointer_cast<SFTPHost>(Host())->ReturnConnection(std::move(conn));

    return rc;
}

VFSFile::ReadParadigm File::GetReadParadigm() const
{
    return VFSFile::ReadParadigm::Random;
}

VFSFile::WriteParadigm File::GetWriteParadigm() const
{
    return VFSFile::WriteParadigm::Seek;
}

std::expected<uint64_t, Error> File::Seek(off_t _off, int _basis)
{
    const std::lock_guard lock{m_IOLock};
    if( !IsOpenedUnlocked() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    int64_t req = 0;
    if( _basis == VFSFile::Seek_Set )
        req = _off;
    else if( _basis == VFSFile::Seek_Cur )
        req = m_Position + _off;
    else if( _basis == VFSFile::Seek_End )
        req = m_Size + _off;
    else
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( req < 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    m_Position = req;
    return m_Position;
}

std::expected<size_t, Error> File::Read(void *_buf, size_t _size)
{
    const std::lock_guard lock{m_IOLock};
    if( !IsOpenedUnlocked() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::expected<size_t, Error> rc = m_Connection->Read(*m_Handle, m_Position, _buf, _size);
    if( !rc )
        return std::unexpected(rc.error());

    m_Position += *rc;
    return *rc;
}

std::expected<size_t, Error> File::ReadAt(off_t _pos, void *_buf, size_t _size)
{
    if( _pos < 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::lock_guard lock{m_IOLock};
    if( !IsOpenedUnlocked() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( _size == 0 )
        return size_t{0};

    const auto rc = m_Connection->Read(*m_Handle, static_cast<uint64_t>(_pos), _buf, _size);
    if( rc && *rc > 0 ) {
        const ssize_t end_pos = static_cast<ssize_t>(_pos) + static_cast<ssize_t>(*rc);
        if( end_pos > m_Size )
            m_Size = end_pos;
    }
    return rc;
}

std::expected<size_t, Error> File::Write(const void *_buf, size_t _size)
{
    const std::lock_guard lock{m_IOLock};
    if( !IsOpenedUnlocked() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::expected<size_t, Error> rc = m_Connection->Write(*m_Handle, m_Position, _buf, _size);
    if( !rc )
        return std::unexpected(rc.error());

    m_Size = std::max(m_Position + static_cast<ssize_t>(*rc), m_Size);
    m_Position += *rc;
    return *rc;
}

std::expected<uint64_t, Error> File::Pos() const
{
    const std::lock_guard lock{m_IOLock};
    if( !IsOpenedUnlocked() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    return m_Position;
}

std::expected<uint64_t, Error> File::Size() const
{
    const std::lock_guard lock{m_IOLock};
    if( !IsOpenedUnlocked() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    return m_Size;
}

bool File::Eof() const
{
    const std::lock_guard lock{m_IOLock};
    if( !IsOpenedUnlocked() ) {
        return true;
    }

    return m_Position >= m_Size;
}

std::expected<size_t, Error> File::PreferredIOSize() const
{
    const std::lock_guard lock{m_IOLock};
    if( !IsOpenedUnlocked() )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( const size_t size = m_Connection->PreferredIOSize(); size != 0 )
        return size;
    return VFSFile::PreferredIOSize();
}

std::shared_ptr<VFSFile> File::Clone() const
{
    return std::make_shared<File>(Path(), std::dynamic_pointer_cast<SFTPHost>(Host()));
}

} // namespace nc::vfs::sftp
