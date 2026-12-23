// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "WriteBuffer.h"
#include <cstdlib>
#include <algorithm>
#include <cassert>
#include <limits>

namespace nc::vfs::webdav {

WriteBuffer::WriteBuffer() = default;

WriteBuffer::~WriteBuffer()
{
    free(m_Bytes);
}

bool WriteBuffer::Empty() const noexcept
{
    return m_Head == m_Size;
}

size_t WriteBuffer::Size() const noexcept
{
    return m_Size - m_Head;
}

void WriteBuffer::Grow(size_t _min_capacity) noexcept
{
    size_t new_capacity = std::max(m_Capacity, m_DefaultCapacity);
    while( new_capacity < _min_capacity ) {
        if( new_capacity > std::numeric_limits<size_t>::max() / 2 ) {
            new_capacity = _min_capacity;
            break;
        }
        new_capacity *= 2;
    }
    assert(_min_capacity <= new_capacity);
    auto *const new_bytes = static_cast<uint8_t *>(std::realloc(m_Bytes, new_capacity));
    if( new_bytes == nullptr )
        std::abort();
    m_Bytes = new_bytes;
    m_Capacity = new_capacity;
}

void WriteBuffer::PushBack(const void *_data, size_t _size) noexcept
{
    if( _size == 0 )
        return;
    if( _size > std::numeric_limits<size_t>::max() - m_Size )
        std::abort();
    if( _size > m_Capacity - m_Size ) {
        if( m_Head > 0 ) {
            const size_t active = m_Size - m_Head;
            std::memmove(m_Bytes, m_Bytes + m_Head, active);
            m_Head = 0;
            m_Size = active;
        }
        if( _size > m_Capacity - m_Size )
            Grow(m_Size + _size);
    }

    std::memcpy(m_Bytes + m_Size, _data, _size);
    m_Size += _size;
}

void WriteBuffer::PopFront(size_t _size) noexcept
{
    if( _size == 0 )
        return;
    assert(_size <= Size());
    m_Head += _size;
    if( m_Head == m_Size ) {
        m_Head = 0;
        m_Size = 0;
    }
    else if( m_Head >= m_Capacity / 2 && m_Head >= (m_Size - m_Head) ) {
        const size_t active = m_Size - m_Head;
        std::memmove(m_Bytes, m_Bytes + m_Head, active);
        m_Head = 0;
        m_Size = active;
    }
}

void WriteBuffer::Clear() noexcept
{
    m_Head = 0;
    m_Size = 0;
}

void WriteBuffer::Write(const void *_buffer, size_t _bytes) noexcept
{
    assert(_buffer != nullptr);
    PushBack(_buffer, _bytes);
}

size_t WriteBuffer::Discard(size_t _bytes) noexcept
{
    const size_t to_discard = std::min(Size(), _bytes);
    PopFront(to_discard);
    return to_discard;
}

size_t WriteBuffer::ReadCURL(void *_ptr, size_t _elements, size_t _nmemb, void *_data) noexcept
{
    WriteBuffer &buffer = *static_cast<WriteBuffer *>(_data);
    const size_t total_bytes = _elements * _nmemb;
    return buffer.Read(_ptr, total_bytes);
}

size_t WriteBuffer::Read(void *_ptr, size_t _size_bytes) noexcept
{
    const size_t to_read = std::min(Size(), _size_bytes);
    if( to_read == 0 )
        return 0;

    std::memcpy(_ptr, m_Bytes + m_Head, to_read);
    PopFront(to_read);

    return to_read;
}

} // namespace nc::vfs::webdav
