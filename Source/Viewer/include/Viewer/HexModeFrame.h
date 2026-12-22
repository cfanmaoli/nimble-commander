// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "TextModeWorkingSet.h"

#include <Utility/FontExtras.h>
#include <Base/CFPtr.h>
#include <Base/spinlock.h>

#include <memory>
#include <vector>

namespace nc::viewer {

class HexModeFrame
{
public:
    struct Source {
        std::shared_ptr<const TextModeWorkingSet> working_set;
        const std::byte *raw_bytes_begin;
        const std::byte *raw_bytes_end;
        int bytes_per_column = 8;
        int number_of_columns = 2;
        int digits_in_address = 10;
        CTFontRef font = nullptr;
        nc::utility::FontGeometryInfo font_info;
        CGColorRef foreground_color = nullptr;
        CGColorRef address_color = nullptr;
        CGColorRef null_byte_color = nullptr;
        CGColorRef control_byte_color = nullptr;
        CGColorRef high_byte_color = nullptr;
        CGColorRef non_printable_snippet_color = nullptr;
        bool replace_non_printable_in_snippet = true;
    };

    struct RowPalette;
    class Row;
    class RowsBuilder;

    HexModeFrame(const Source &_source);
    HexModeFrame(const HexModeFrame &) = delete;
    HexModeFrame(HexModeFrame &&) = delete;
    ~HexModeFrame();
    HexModeFrame &operator=(const HexModeFrame &) = delete;
    HexModeFrame &operator=(HexModeFrame &&) = delete;

    [[nodiscard]] int BytesPerRow() const noexcept;
    [[nodiscard]] int BytesPerColumn() const noexcept;
    [[nodiscard]] int NumberOfColumns() const noexcept;
    [[nodiscard]] int DigitsInAddress() const noexcept;
    [[nodiscard]] const TextModeWorkingSet &WorkingSet() const noexcept;
    [[nodiscard]] const nc::utility::FontGeometryInfo &FontInfo() const noexcept;

    [[nodiscard]] int NumberOfRows() const noexcept;
    [[nodiscard]] bool Empty() const noexcept;

    [[nodiscard]] const Row &RowAtIndex(int _row_index) const;
    [[nodiscard]] const std::vector<Row> &Rows() const noexcept;

    /**
     * Returns the index of the row which has the closest start byte index to _bytes_offset.
     * The BytesStart() of that row can be either equal or less than _bytes_offset.
     * the _bytes_offset value is meant to be local, i.e. comparable with the data in the lines,
     * not global.
     * Returns -1 if _first == _last.
     */
    static int FindFloorClosest(const Row *_first, const Row *_last, int _bytes_offset) noexcept;
    /** as FindFloorClosest, but the offset can be bigger too. */
    static int FindClosest(const Row *_first, const Row *_last, int _bytes_offset) noexcept;

private:
    static base::CFPtr<CTLineRef> ToCTLine(CFStringRef _string, CFDictionaryRef _attributes);

    std::shared_ptr<const TextModeWorkingSet> m_WorkingSet;
    std::shared_ptr<const std::vector<std::byte>> m_RawBytes;
    std::shared_ptr<const RowPalette> m_Palette;
    std::vector<Row> m_Rows;
    nc::utility::FontGeometryInfo m_FontInfo;
    int m_BytesPerColumn;
    int m_NumberOfColumns;
    int m_DigitsInAddress;
};

class HexModeFrame::Row
{
public:
    struct LazySource {
        std::shared_ptr<const TextModeWorkingSet> working_set;
        std::shared_ptr<const std::vector<std::byte>> raw_bytes;
        std::shared_ptr<const RowPalette> palette;
        int bytes_per_column = 0;
        int number_of_columns = 0;
        int digits_in_address = 0;
        bool replace_non_printable_in_snippet = true;
    };

    Row() noexcept = default;               // not to be used outside HexModeFrame
    Row(std::pair<int, int> _chars_indices, // start index, number of characters
        std::pair<int, int> _string_bytes,  // start index, number of bytes
        std::pair<int, int> _row_bytes,     // start index, number of bytes
        std::vector<base::CFPtr<CFStringRef>> &&_strings,
        std::vector<base::CFPtr<CTLineRef>> &&_lines,
        base::CFPtr<CFDictionaryRef> _attributes = {});
    Row(std::pair<int, int> _chars_indices, // start index, number of characters
        std::pair<int, int> _string_bytes,  // start index, number of bytes
        std::pair<int, int> _row_bytes,     // start index, number of bytes
        std::vector<base::CFPtr<CFStringRef>> &&_strings,
        std::vector<base::CFPtr<CTLineRef>> &&_lines,
        std::shared_ptr<const RowPalette> _palette,
        std::vector<uint8_t> &&_byte_categories,
        std::vector<uint8_t> &&_snippet_dim_flags,
        int _bytes_per_column);
    Row(std::pair<int, int> _chars_indices,
        std::pair<int, int> _string_bytes,
        std::pair<int, int> _row_bytes,
        std::shared_ptr<const LazySource> _lazy_source);
    Row(const Row &) = delete;
    Row(Row &&) noexcept;
    ~Row();
    Row &operator=(const Row &) = delete;
    Row &operator=(Row &&) noexcept;

    CFStringRef AddressString() const noexcept;
    CFStringRef SnippetString() const noexcept;
    CFStringRef ColumnString(int _column) const;

    CTLineRef AddressLine() const noexcept;
    CTLineRef SnippetLine() const noexcept;
    CTLineRef ColumnLine(int _column) const;

    int ColumnsNumber() const noexcept;
    /* Returns amount of bytes represented by the specified column */
    int BytesInColum(int _column) const;

    /** Returns a bytes offset of this row inside a working set */
    int BytesStart() const noexcept;
    /** Returns a number of bytes covered by this row */
    int BytesNum() const noexcept;
    /** Returns a bytes offset of end of this row inside a working set */
    int BytesEnd() const noexcept;

    /** Returns a unicode chars start index inside a working set */
    int CharsStart() const noexcept;
    /** Returns a unicode chars end index inside a working set */
    int CharsEnd() const noexcept;
    /** Returns a numbers of unicode chars covered by this row */
    int CharsNum() const noexcept;

    static constexpr size_t AddressIndex = 0;
    static constexpr size_t SnippetIndex = 1;
    static constexpr size_t ColumnsBaseIndex = 2;

private:
    void EnsureStrings() const;

    /**
     * [0] is a row address
     * [1] is a string representation of this row (snippet)
     * [2...] are hexadecimal columns
     */
    mutable std::vector<base::CFPtr<CFStringRef>> m_Strings;
    mutable std::vector<base::CFPtr<CTLineRef>> m_Lines;
    int m_CharsStart = 0;       // unicode character index of the string start in the working set
    int m_CharsNum = 0;         // amount of unicode characters in the line
    int m_StringBytesStart = 0; // byte index of the string start in the working set
    int m_StringBytesNum = 0;   // amount of bytes occupied by the string
    int m_RowBytesStart = 0;    // byte index of the row start in the working set
    int m_RowBytesNum = 0;      // amount of bytes occupied by the row
    int m_ColumnsCount = 0;
    base::CFPtr<CFDictionaryRef> m_Attributes;
    mutable std::shared_ptr<const RowPalette> m_Palette;
    mutable std::vector<uint8_t> m_ByteCategories;
    mutable std::vector<uint8_t> m_SnippetDimFlags;
    mutable int m_BytesPerColumn = 0;
    mutable std::shared_ptr<const LazySource> m_LazySource;
};

class HexModeFrame::RowsBuilder
{
public:
    RowsBuilder(const Source &_source);

    [[nodiscard]] Row Build(std::pair<int, int> _chars_indices,    // start index, number of characters
                            std::pair<int, int> _string_bytes,     // start index, number of bytes
                            std::pair<int, int> _row_bytes) const; // start index, number of bytes

private:
    const Source &m_Source;
    const int m_RawBytesNumber;
    std::shared_ptr<const RowPalette> m_Palette;
};

inline int HexModeFrame::BytesPerRow() const noexcept
{
    return m_BytesPerColumn * m_NumberOfColumns;
}

inline int HexModeFrame::BytesPerColumn() const noexcept
{
    return m_BytesPerColumn;
}

inline int HexModeFrame::NumberOfColumns() const noexcept
{
    return m_NumberOfColumns;
}

inline int HexModeFrame::DigitsInAddress() const noexcept
{
    return m_DigitsInAddress;
}

inline const TextModeWorkingSet &HexModeFrame::WorkingSet() const noexcept
{
    return *m_WorkingSet;
}

inline int HexModeFrame::NumberOfRows() const noexcept
{
    return static_cast<int>(m_Rows.size());
}

inline bool HexModeFrame::Empty() const noexcept
{
    return m_Rows.empty();
}

inline const HexModeFrame::Row &HexModeFrame::RowAtIndex(int _row_index) const
{
    return m_Rows.at(_row_index);
}

inline const std::vector<HexModeFrame::Row> &HexModeFrame::Rows() const noexcept
{
    return m_Rows;
}

inline const nc::utility::FontGeometryInfo &HexModeFrame::FontInfo() const noexcept
{
    return m_FontInfo;
}

inline CFStringRef HexModeFrame::Row::AddressString() const noexcept
{
    EnsureStrings();
    return m_Strings[AddressIndex].get();
}

inline CFStringRef HexModeFrame::Row::SnippetString() const noexcept
{
    EnsureStrings();
    return m_Strings[SnippetIndex].get();
}

inline CFStringRef HexModeFrame::Row::ColumnString(int _column) const
{
    EnsureStrings();
    return m_Strings.at(ColumnsBaseIndex + _column).get();
}

inline int HexModeFrame::Row::ColumnsNumber() const noexcept
{
    return m_ColumnsCount;
}

inline int HexModeFrame::Row::BytesStart() const noexcept
{
    return m_RowBytesStart;
}

inline int HexModeFrame::Row::BytesNum() const noexcept
{
    return m_RowBytesNum;
}

inline int HexModeFrame::Row::BytesEnd() const noexcept
{
    return m_RowBytesStart + m_RowBytesNum;
}

inline int HexModeFrame::Row::CharsStart() const noexcept
{
    return m_CharsStart;
}

inline int HexModeFrame::Row::CharsNum() const noexcept
{
    return m_CharsNum;
}

inline int HexModeFrame::Row::CharsEnd() const noexcept
{
    return m_CharsStart + m_CharsNum;
}

inline int HexModeFrame::Row::BytesInColum(int _column) const
{
    const auto chars_per_byte = 3;
    return int((CFStringGetLength(ColumnString(_column)) + 1) / chars_per_byte);
}

} // namespace nc::viewer
