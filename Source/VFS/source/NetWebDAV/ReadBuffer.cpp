// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ReadBuffer.h"
#include <algorithm>
#include <cassert>
#include <cstdlib>
#include <limits>

namespace nc::vfs::webdav {

ReadBuffer::ReadBuffer() = default;

ReadBuffer::~ReadBuffer()
{
    free(m_Bytes);
}

bool ReadBuffer::Empty() const noexcept
{
    return m_Head == m_Size;
}

size_t ReadBuffer::Size() const noexcept
{
    return m_Size - m_Head;
}

void ReadBuffer::Grow(size_t _min_capacity) noexcept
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

void ReadBuffer::PushBack(const void *_data, size_t _size) noexcept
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

size_t ReadBuffer::Write(void *_buffer, size_t _size, size_t _nmemb, void *_userp)
{
    ReadBuffer &buffer = *static_cast<ReadBuffer *>(_userp);
    const size_t total_bytes = _size * _nmemb;
    buffer.PushBack(_buffer, total_bytes);
    return total_bytes;
}

size_t ReadBuffer::Read(void *_buffer, size_t _bytes) noexcept
{
    const size_t to_read = std::min(Size(), _bytes);
    if( to_read == 0 )
        return 0;
    std::memcpy(_buffer, m_Bytes + m_Head, to_read);
    PopFront(to_read);
    return to_read;
}

std::string ReadBuffer::ReadAllAsString()
{
    if( Empty() )
        return {};
    std::string output(reinterpret_cast<const char *>(m_Bytes + m_Head), Size());
    Clear();
    return output;
}

void ReadBuffer::PopFront(size_t _size) noexcept
{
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

size_t ReadBuffer::Discard(size_t _bytes) noexcept
{
    const size_t to_discard = std::min(Size(), _bytes);
    PopFront(to_discard);
    return to_discard;
}

void ReadBuffer::Clear()
{
    m_Head = 0;
    m_Size = 0;
}
} // namespace nc::vfs::webdav
