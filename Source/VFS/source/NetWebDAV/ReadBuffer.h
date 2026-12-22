// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <stddef.h>
#include <stdint.h>
#include <string>

namespace nc::vfs::webdav {

class ReadBuffer
{
public:
    ReadBuffer();
    ReadBuffer(const ReadBuffer &) = delete;
    ~ReadBuffer();
    void operator=(const ReadBuffer &) = delete;

    [[nodiscard]] bool Empty() const noexcept;
    [[nodiscard]] size_t Size() const noexcept;

    void Clear();
    size_t Read(void *_buffer, size_t _bytes) noexcept;
    std::string ReadAllAsString();
    size_t Discard(size_t _bytes) noexcept;
    static size_t Write(void *_buffer, size_t _size, size_t _nmemb, void *_userp);

private:
    void Grow(size_t _min_capacity) noexcept;
    void PushBack(const void *_data, size_t _size) noexcept;
    void PopFront(size_t _size) noexcept;

    static constexpr size_t m_DefaultCapacity = 32768;
    uint8_t *m_Bytes = nullptr;
    size_t m_Head = 0;
    size_t m_Size = 0;
    size_t m_Capacity = 0;
};

} // namespace nc::vfs::webdav
