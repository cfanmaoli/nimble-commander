// Copyright (C) 2019-2021 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <CoreFoundation/CoreFoundation.h>
#include <memory>
#include <assert.h>

namespace nc::viewer {

class TextModeWorkingSet
{
public:
    struct Source {
        const char16_t *unprocessed_characters = nullptr;
        const int *mapping_to_byte_offsets = nullptr;
        int characters_number = 0;
        long bytes_offset = 0;
        int bytes_length = 0;
    };

    // Zero-copy source backed by an immutable owner (e.g. DataBackend::DecodedBuffer).
    // mapping_to_byte_offsets_with_sentinel must have length (characters_number + 1) with
    // element [characters_number] == bytes_length. Characters are copied on write only if
    // CleanUnicodeControlSymbols needs to modify any character.
    struct SharedSource {
        std::shared_ptr<const void> owner;
        const char16_t *unprocessed_characters = nullptr;
        const int *mapping_to_byte_offsets_with_sentinel = nullptr;
        int characters_number = 0;
        long bytes_offset = 0;
        int bytes_length = 0;
    };

    TextModeWorkingSet(const Source &_source);
    explicit TextModeWorkingSet(SharedSource _source);
    TextModeWorkingSet(const TextModeWorkingSet &) = delete;
    ~TextModeWorkingSet();
    void operator=(const TextModeWorkingSet &) = delete;

    [[nodiscard]] const char16_t *Characters() const noexcept;

    /** Returns the number of UTF16 characters covered by this set. */
    [[nodiscard]] int Length() const noexcept;
    [[nodiscard]] CFStringRef String() const noexcept;

    [[nodiscard]] int ToLocalByteOffset(int _character_index) const;   // may be OutOfBounds by 1
    [[nodiscard]] long ToGlobalByteOffset(int _character_index) const; // may be OutOfBounds by 1
    [[nodiscard]] const int *CharactersByteOffsets() const noexcept;

    /**
     * Returns an index of a character that is located at the specified local byte offset.
     * If _local_byte_offset points before any characters - will return -1
     * if _local_byte_offset points after any characters - will return Length().
     */
    [[nodiscard]] int ToLocalCharIndex(int _local_byte_offset) const noexcept;

    /**
     * Converts global bytes range into local byte indices.
     * Does trim in the process - output is guaranteed to be either valid or {kCFNotFound, 0}.
     */
    [[nodiscard]] CFRange ToLocalBytesRange(CFRange _global_bytes_range) const noexcept;

    /** Returns the position of the working set within the file. */
    [[nodiscard]] long GlobalOffset() const noexcept;

    /** Returns the number of bytes covered by the working set.  */
    [[nodiscard]] int BytesLength() const noexcept;

private:
    /**
     * Optional shared owner keeping zero-copy backing buffers alive.
     */
    std::shared_ptr<const void> m_SharedOwner;

    /**
     * Owned UTF16 characters (allocated only for raw Source or copy-on-write control cleaning).
     */
    std::unique_ptr<char16_t[]> m_OwnedCharacters;

    /**
     * Owned mapping of character index to byte offset (allocated only for raw Source).
     */
    std::unique_ptr<int[]> m_OwnedToByteIndices;

    /**
     * Active pointers (either into m_Owned* or into m_SharedOwner's immutable buffer).
     */
    const char16_t *m_Characters = nullptr;
    const int *m_ToByteIndices = nullptr;

    /**
     * Number of characters, i.e. size of m_Characters and m_ToByteIndices.
     */
    int m_CharactersNumber = 0;

    /**
     * Offset of this working set(window) from the beginning of the file in bytes.
     */
    long m_WorkingSetOffset = 0;

    /**
     * Size of this working set in bytes.
     */
    int m_WorkingSetSize = 0;

    /**
     * CoreFoundation string without ownership - it maps to m_Characters.
     */
    CFStringRef m_String = nullptr;
};

inline const char16_t *TextModeWorkingSet::Characters() const noexcept
{
    return m_Characters;
}

inline int TextModeWorkingSet::Length() const noexcept
{
    return m_CharactersNumber;
}

inline CFStringRef TextModeWorkingSet::String() const noexcept
{
    return m_String;
}

inline long TextModeWorkingSet::GlobalOffset() const noexcept
{
    return m_WorkingSetOffset;
}

inline const int *TextModeWorkingSet::CharactersByteOffsets() const noexcept
{
    return m_ToByteIndices;
}

inline int TextModeWorkingSet::BytesLength() const noexcept
{
    return m_WorkingSetSize;
}

class DataBackend;

[[nodiscard]] std::shared_ptr<const TextModeWorkingSet> MakeEmptyWorkingSet();
[[nodiscard]] std::shared_ptr<const TextModeWorkingSet> BuildWorkingSetForBackendState(const DataBackend &_backend);

} // namespace nc::viewer
