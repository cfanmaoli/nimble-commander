// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFS/FileWindow.h>
#include <cassert>

namespace nc::vfs {

FileWindow::FileWindow(const std::shared_ptr<VFSFile> &_file, int _window_size, size_t _initial_offset)
{
    const std::expected<void, Error> rc = Attach(_file, _window_size, _initial_offset);
    if( !rc )
        throw ErrorException{rc.error()};
}

bool FileWindow::FileOpened() const
{
    return m_Window != nullptr && m_File != nullptr;
}

std::expected<void, Error>
FileWindow::Attach(const std::shared_ptr<VFSFile> &_file, int _window_size, size_t _initial_offset)
{
    if( !_file || !_file->IsOpened() || _window_size <= 0 )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( _file->GetReadParadigm() == VFSFile::ReadParadigm::NoRead )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    const std::expected<uint64_t, Error> file_size = _file->Size();
    if( !file_size )
        return std::unexpected(file_size.error());

    const size_t window_size = std::min<uint64_t>(*file_size, static_cast<uint64_t>(_window_size));
    const size_t max_offset = *file_size > window_size ? static_cast<size_t>(*file_size - window_size) : size_t{0};
    const size_t start_offset = std::min(_initial_offset, max_offset);
    auto window = std::make_unique<uint8_t[]>(window_size);

    // Keep previous state intact if Attach() fails on an already-opened FileWindow.
    std::shared_ptr<VFSFile> prev_file = std::move(m_File);
    m_File = _file;
    std::expected<void, Error> ret;
    if( m_File->GetReadParadigm() == VFSFile::ReadParadigm::Random ) {
        ret = ReadFileWindowRandomPart(start_offset, window.get(), window_size);
    }
    else if( m_File->GetReadParadigm() == VFSFile::ReadParadigm::Seek && start_offset > 0 ) {
        const auto seek_rc = m_File->Seek(static_cast<off_t>(start_offset), VFSFile::Seek_Set);
        ret = seek_rc ? ReadFileWindowSeqPart(window.get(), window_size) : std::unexpected(seek_rc.error());
    }
    else {
        if( start_offset > 0 ) {
            ret = m_File->Skip(start_offset);
            if( ret )
                ret = ReadFileWindowSeqPart(window.get(), window_size);
        }
        else {
            ret = ReadFileWindowSeqPart(window.get(), window_size);
        }
    }
    if( !ret ) {
        m_File = std::move(prev_file);
        return std::unexpected(ret.error());
    }

    if( m_ScratchSize != window_size ) {
        m_Scratch.reset();
        m_ScratchSize = 0;
    }
    m_WindowSize = window_size;
    m_Window = std::move(window);
    m_WindowPos = start_offset;

    return {};
}

void FileWindow::CloseFile()
{
    m_File.reset();
    m_Window.reset();
    m_Scratch.reset();
    m_ScratchSize = 0;
    m_WindowPos = std::numeric_limits<size_t>::max();
    m_WindowSize = std::numeric_limits<size_t>::max();
}

uint8_t *FileWindow::EnsureScratch(size_t _min_size)
{
    if( _min_size == 0 )
        return nullptr;
    if( m_ScratchSize < _min_size ) {
        m_Scratch = std::make_unique<uint8_t[]>(_min_size);
        m_ScratchSize = _min_size;
    }
    return m_Scratch.get();
}

std::expected<void, Error> FileWindow::ReadFileWindowRandomPart(size_t _file_offset, uint8_t *_dst, size_t _len)
{
    size_t done = 0;
    while( done < _len ) {
        const std::expected<size_t, Error> readret =
            m_File->ReadAt(static_cast<off_t>(_file_offset) + static_cast<off_t>(done), _dst + done, _len - done);
        if( !readret )
            return std::unexpected(readret.error());
        if( *readret == 0 )
            return std::unexpected(Error{Error::POSIX, EIO});
        done += *readret;
    }
    return {};
}

std::expected<void, Error> FileWindow::ReadFileWindowSeqPart(uint8_t *_dst, size_t _len)
{
    size_t done = 0;
    while( done < _len ) {
        const std::expected<size_t, Error> readret = m_File->Read(_dst + done, _len - done);
        if( !readret )
            return std::unexpected(readret.error());
        if( *readret == 0 )
            return std::unexpected(Error{Error::POSIX, EIO});
        done += *readret;
    }
    return {};
}

std::expected<void, Error> FileWindow::MoveWindow(size_t _offset)
{
    if( !FileOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    if( _offset == m_WindowPos )
        return {};

    const std::expected<uint64_t, Error> file_size = m_File->Size();
    if( !file_size )
        return std::unexpected(file_size.error());

    if( _offset > *file_size || m_WindowSize > *file_size - _offset )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    switch( m_File->GetReadParadigm() ) {
        case VFSFile::ReadParadigm::Random:
            return DoMoveWindowRandom(_offset);
        case VFSFile::ReadParadigm::Seek:
            return DoMoveWindowSeek(_offset);
        case VFSFile::ReadParadigm::Sequential:
            return DoMoveWindowSeqential(_offset);
        case VFSFile::ReadParadigm::NoRead:
            return std::unexpected(Error{Error::POSIX, EINVAL});
    }

    return std::unexpected(Error{Error::POSIX, EINVAL});
}

std::expected<FileWindow::PreparedWindow, Error>
FileWindow::PrepareWindowBuffer(const VFSFilePtr &_file, size_t _window_size, size_t _offset)
{
    if( !_file || !_file->IsOpened() || _window_size == std::numeric_limits<size_t>::max() )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    if( _file->GetReadParadigm() != VFSFile::ReadParadigm::Random )
        return std::unexpected(Error{Error::POSIX, EOPNOTSUPP});

    const std::expected<uint64_t, Error> file_size = _file->Size();
    if( !file_size )
        return std::unexpected(file_size.error());

    if( _offset > *file_size || _window_size > *file_size - _offset )
        return std::unexpected(Error{Error::POSIX, EINVAL});

    PreparedWindow prepared;
    prepared.size = _window_size;
    prepared.pos = _offset;
    prepared.data = std::make_unique<uint8_t[]>(_window_size);

    size_t done = 0;
    while( done < _window_size ) {
        const std::expected<size_t, Error> readret = _file->ReadAt(
            static_cast<off_t>(_offset) + static_cast<off_t>(done), prepared.data.get() + done, _window_size - done);
        if( !readret )
            return std::unexpected(readret.error());
        if( *readret == 0 )
            return std::unexpected(Error{Error::POSIX, EIO});
        done += *readret;
    }
    return prepared;
}

std::expected<FileWindow::PreparedWindow, Error> FileWindow::PrepareWindowBuffer(size_t _offset) const
{
    if( !FileOpened() )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    return PrepareWindowBuffer(m_File, m_WindowSize, _offset);
}

void FileWindow::CommitPreparedWindow(PreparedWindow &&_prepared) noexcept
{
    if( _prepared.data == nullptr )
        return;
    if( m_ScratchSize != _prepared.size ) {
        m_Scratch.reset();
        m_ScratchSize = 0;
    }
    m_Window = std::move(_prepared.data);
    m_WindowSize = _prepared.size;
    m_WindowPos = _prepared.pos;
}

std::expected<void, Error> FileWindow::DoMoveWindowRandom(size_t _offset)
{
    // Validate the incoming disk read into temporary storage BEFORE mutating m_Window or m_WindowPos,
    // so concurrent file truncation or I/O errors leave the existing window completely intact.
    if( _offset >= m_WindowPos && _offset < m_WindowPos + m_WindowSize ) {
        const size_t shift = _offset - m_WindowPos;
        const size_t keep = m_WindowSize - shift;
        uint8_t *const delta = EnsureScratch(shift);
        if( shift > 0 ) {
            if( const auto rc = ReadFileWindowRandomPart(_offset + keep, delta, shift); !rc )
                return rc;
        }

        std::memmove(m_Window.get(), m_Window.get() + shift, keep);
        if( shift > 0 )
            std::memcpy(m_Window.get() + keep, delta, shift);
        m_WindowPos = _offset;
        return {};
    }
    else if( _offset < m_WindowPos && _offset + m_WindowSize > m_WindowPos ) {
        const size_t shift = m_WindowPos - _offset;
        const size_t keep = m_WindowSize - shift;
        uint8_t *const delta = EnsureScratch(shift);
        if( const auto rc = ReadFileWindowRandomPart(_offset, delta, shift); !rc )
            return rc;

        std::memmove(m_Window.get() + shift, m_Window.get(), keep);
        std::memcpy(m_Window.get(), delta, shift);
        m_WindowPos = _offset;
        return {};
    }
    else {
        uint8_t *const fresh = EnsureScratch(m_WindowSize);
        if( const auto rc = ReadFileWindowRandomPart(_offset, fresh, m_WindowSize); !rc )
            return rc;

        if( m_Scratch != nullptr && m_ScratchSize == m_WindowSize )
            std::swap(m_Window, m_Scratch);
        else
            std::memcpy(m_Window.get(), fresh, m_WindowSize);
        m_WindowPos = _offset;
        return {};
    }
}

std::expected<void, Error> FileWindow::DoMoveWindowSeek(size_t _offset)
{
    const std::expected<uint64_t, Error> ret = m_File->Seek(_offset, VFSFile::Seek_Set);
    if( !ret )
        return std::unexpected(ret.error());

    uint8_t *const fresh = EnsureScratch(m_WindowSize);
    if( const auto read_rc = ReadFileWindowSeqPart(fresh, m_WindowSize); !read_rc )
        return read_rc;

    if( m_Scratch != nullptr && m_ScratchSize == m_WindowSize )
        std::swap(m_Window, m_Scratch);
    else
        std::memcpy(m_Window.get(), fresh, m_WindowSize);
    m_WindowPos = _offset;
    return {};
}

std::expected<void, Error> FileWindow::DoMoveWindowSeqential(size_t _offset)
{
    // check for possible variants
    if( _offset >= m_WindowPos && _offset < m_WindowPos + m_WindowSize ) {
        const size_t shift = _offset - m_WindowPos;
        const size_t keep = m_WindowSize - shift;
        uint8_t *const delta = EnsureScratch(shift);
        if( shift > 0 ) {
            if( const auto ret = ReadFileWindowSeqPart(delta, shift); !ret )
                return ret;
        }

        std::memmove(m_Window.get(), m_Window.get() + shift, keep);
        if( shift > 0 )
            std::memcpy(m_Window.get() + keep, delta, shift);
        m_WindowPos = _offset;
        return {};
    }
    else if( _offset >= m_WindowPos ) {
        // need to move forward
        const std::expected<uint64_t, Error> pos = m_File->Pos();
        if( !pos )
            return std::unexpected(pos.error());

        assert(*pos <= _offset);
        const size_t to_skip = _offset - *pos;

        if( to_skip > 0 ) {
            if( const std::expected<void, nc::Error> ret = m_File->Skip(to_skip); !ret )
                return ret;
        }

        uint8_t *const fresh = EnsureScratch(m_WindowSize);
        if( const auto read_rc = ReadFileWindowSeqPart(fresh, m_WindowSize); !read_rc )
            return read_rc;

        if( m_Scratch != nullptr && m_ScratchSize == m_WindowSize )
            std::swap(m_Window, m_Scratch);
        else
            std::memcpy(m_Window.get(), fresh, m_WindowSize);
        m_WindowPos = _offset;
        return {};
    }
    else // invalid case - moving back was requested
        return std::unexpected(Error{Error::POSIX, EINVAL});
}

size_t FileWindow::FileSize() const
{
    assert(FileOpened());
    return m_File->Size().value_or(0);
}

const void *FileWindow::Window() const
{
    assert(FileOpened());
    return m_Window.get();
}

size_t FileWindow::WindowSize() const
{
    assert(FileOpened());
    return m_WindowSize;
}

size_t FileWindow::WindowPos() const
{
    assert(FileOpened());
    return m_WindowPos;
}

const VFSFilePtr &FileWindow::File() const
{
    return m_File;
}

} // namespace nc::vfs
