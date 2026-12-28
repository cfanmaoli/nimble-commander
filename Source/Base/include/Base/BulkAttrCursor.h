// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <algorithm>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string_view>
#include <sys/attr.h>
#include <type_traits>

namespace nc::base {

// Safe, bounds-checked, alignment-safe cursor over a single getattrlistbulk() entry's returned fields.
class BulkAttrEntry
{
public:
    BulkAttrEntry() noexcept = default;
    BulkAttrEntry(const char *_fields_begin, const char *_entry_end, attribute_set_t _returned) noexcept
        : m_Field(_fields_begin), m_EntryEnd(_entry_end), m_Returned(_returned)
    {
    }

    [[nodiscard]] const attribute_set_t &Returned() const noexcept { return m_Returned; }
    [[nodiscard]] bool HasCommon(attrgroup_t _flag) const noexcept { return (m_Returned.commonattr & _flag) != 0; }
    [[nodiscard]] bool HasFile(attrgroup_t _flag) const noexcept { return (m_Returned.fileattr & _flag) != 0; }
    [[nodiscard]] bool HasDir(attrgroup_t _flag) const noexcept { return (m_Returned.dirattr & _flag) != 0; }
    [[nodiscard]] bool HasFork(attrgroup_t _flag) const noexcept { return (m_Returned.forkattr & _flag) != 0; }

    // If ATTR_CMN_ERROR is set in Returned().commonattr, consumes its uint32_t errno payload and returns it.
    // Returns 0 when ATTR_CMN_ERROR is absent or carries 0, or EBADMSG if the entry is truncated.
    [[nodiscard]] uint32_t ReadError() noexcept
    {
        if( !HasCommon(ATTR_CMN_ERROR) )
            return 0;
        uint32_t err = 0;
        if( !Read(err) )
            return EBADMSG;
        return err;
    }

    // Reads a trivially-copyable attribute payload of type T via memcpy with overflow-safe bounds check.
    template <typename T>
        requires std::is_trivially_copyable_v<T>
    [[nodiscard]] bool Read(T &_out) noexcept
    {
        if( m_Field == nullptr || m_EntryEnd == nullptr || static_cast<size_t>(m_EntryEnd - m_Field) < sizeof(T) ) {
            return false;
        }
        std::memcpy(&_out, m_Field, sizeof(T));
        m_Field += sizeof(T);
        return true;
    }

    // Reads an attrreference_t string reference and validates offset, length, and NUL-termination within the entry.
    // On failure returns an empty string_view (and sets *_cstr_out = nullptr if provided).
    [[nodiscard]] std::string_view ReadStringRef(const char **_cstr_out = nullptr) noexcept
    {
        if( _cstr_out != nullptr )
            *_cstr_out = nullptr;
        if( m_Field == nullptr || m_EntryEnd == nullptr ||
            static_cast<size_t>(m_EntryEnd - m_Field) < sizeof(attrreference_t) ) {
            return {};
        }

        const char *const ref_base = m_Field;
        attrreference_t ref{};
        std::memcpy(&ref, ref_base, sizeof(ref));
        m_Field += sizeof(ref);

        if( ref.attr_dataoffset < 0 || ref.attr_length == 0 )
            return {};
        const auto offset = static_cast<size_t>(ref.attr_dataoffset);
        const auto avail_from_base = static_cast<size_t>(m_EntryEnd - ref_base);
        if( offset >= avail_from_base )
            return {};

        const char *const str_ptr = ref_base + offset;
        const auto attr_len = static_cast<size_t>(ref.attr_length);
        const size_t avail_from_str = avail_from_base - offset;
        if( attr_len > avail_from_str )
            return {};

        const void *const nul = std::memchr(str_ptr, '\0', attr_len);
        if( nul == nullptr )
            return {};
        const auto str_len = static_cast<size_t>(static_cast<const char *>(nul) - str_ptr);
        if( str_len == 0 )
            return {};
        if( _cstr_out != nullptr )
            *_cstr_out = str_ptr;
        return std::string_view{str_ptr, str_len};
    }

private:
    const char *m_Field = nullptr;
    const char *m_EntryEnd = nullptr;
    attribute_set_t m_Returned{};
};

// Safe iterator over a raw buffer returned by getattrlistbulk().
class BulkAttrBatch
{
public:
    BulkAttrBatch(const char *_buf, size_t _buf_size, int _entry_count) noexcept
        : m_Cursor(_buf), m_BufEnd(_buf != nullptr ? _buf + _buf_size : nullptr),
          m_Remaining(_entry_count > 0 ? _entry_count : 0)
    {
    }

    [[nodiscard]] bool Next(BulkAttrEntry &_out) noexcept
    {
        if( m_Remaining <= 0 || m_Malformed )
            return false;
        if( m_Cursor == nullptr || m_BufEnd == nullptr ||
            static_cast<size_t>(m_BufEnd - m_Cursor) < sizeof(uint32_t) ) {
            m_Malformed = true;
            return false;
        }

        uint32_t length = 0;
        std::memcpy(&length, m_Cursor, sizeof(length));
        constexpr size_t kMinEntrySize = sizeof(uint32_t) + sizeof(attribute_set_t);
        if( length < kMinEntrySize || length > static_cast<size_t>(m_BufEnd - m_Cursor) ) {
            m_Malformed = true;
            return false;
        }

        const char *const entry_end = m_Cursor + length;
        const char *field = m_Cursor + sizeof(uint32_t);
        attribute_set_t returned{};
        std::memcpy(&returned, field, sizeof(returned));
        field += sizeof(returned);

        m_Cursor = entry_end;
        --m_Remaining;
        _out = BulkAttrEntry{field, entry_end, returned};
        return true;
    }

    [[nodiscard]] bool Malformed() const noexcept { return m_Malformed; }

private:
    const char *m_Cursor = nullptr;
    const char *m_BufEnd = nullptr;
    int m_Remaining = 0;
    bool m_Malformed = false;
};

} // namespace nc::base
