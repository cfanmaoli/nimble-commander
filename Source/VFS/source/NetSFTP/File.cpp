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

    m_Connection = std::move(*conn);
    m_Handle = *handle;
    m_Position = 0;
    m_Size = static_cast<ssize_t>(attrs->size);

    return {};
}

bool File::IsOpened() const
{
    return m_Connection && m_Handle;
}

std::expected<void, Error> File::Close()
{
    std::expected<void, Error> rc;
    if( m_Connection && m_Handle )
        rc = m_Connection->Close(*m_Handle);
    m_Handle.reset();

    if( m_Connection )
        std::dynamic_pointer_cast<SFTPHost>(Host())->ReturnConnection(std::move(m_Connection));

    m_Position = 0;
    m_Size = 0;
    return rc;
}

VFSFile::ReadParadigm File::GetReadParadigm() const
{
    return VFSFile::ReadParadigm::Seek;
}

VFSFile::WriteParadigm File::GetWriteParadigm() const
{
    return VFSFile::WriteParadigm::Seek;
}

std::expected<uint64_t, Error> File::Seek(off_t _off, int _basis)
{
    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    int64_t req = 0;
    if( _basis == VFSFile::Seek_Set )
        req = _off;
    else if( _basis == VFSFile::Seek_Cur )
        req = m_Position + _off;
    else if( _basis == VFSFile::Seek_End )
        req = m_Size + _off;

    if( req < 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    m_Position = req;
    return m_Position;
}

std::expected<size_t, Error> File::Read(void *_buf, size_t _size)
{
    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::expected<size_t, Error> rc = m_Connection->Read(*m_Handle, m_Position, _buf, _size);
    if( !rc )
        return std::unexpected(rc.error());

    m_Position += *rc;
    return *rc;
}

std::expected<size_t, Error> File::Write(const void *_buf, size_t _size)
{
    if( !IsOpened() )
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
    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    return m_Position;
}

std::expected<uint64_t, Error> File::Size() const
{
    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    return m_Size;
}

bool File::Eof() const
{
    if( !IsOpened() ) {
        return true;
    }

    return m_Position >= m_Size;
}

std::expected<size_t, Error> File::PreferredIOSize() const
{
    if( !IsOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( const size_t size = m_Connection->PreferredIOSize(); size != 0 )
        return size;
    return VFSFile::PreferredIOSize();
}

} // namespace nc::vfs::sftp
