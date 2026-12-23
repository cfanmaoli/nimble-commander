// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "HexModeFrame.h"
#include "HexModeInspector.h"
#include "HexModeProcessing.h"
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>

namespace nc::viewer {

namespace {

base::CFPtr<CFDictionaryRef> MakeTextAttributes(CGColorRef _color, CTFontRef _font)
{
    const void *keys[2] = {kCTForegroundColorAttributeName, kCTFontAttributeName};
    const void *values[2] = {_color, _font};
    return base::CFPtr<CFDictionaryRef>::adopt(
        CFDictionaryCreate(nullptr, keys, values, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks));
}

bool SameColor(CGColorRef _lhs, CGColorRef _rhs) noexcept
{
    if( _lhs == _rhs )
        return true;
    if( _lhs == nullptr || _rhs == nullptr )
        return false;
    return CFEqual(_lhs, _rhs) != 0;
}

} // namespace

struct HexModeFrame::RowPalette {
    base::CFPtr<CTFontRef> font;
    base::CFPtr<CGColorRef> default_color;
    base::CFPtr<CGColorRef> address_color;
    base::CFPtr<CGColorRef> null_color;
    base::CFPtr<CGColorRef> control_color;
    base::CFPtr<CGColorRef> high_color;
    base::CFPtr<CGColorRef> non_printable_color;
    base::CFPtr<CFDictionaryRef> default_attrs;
    base::CFPtr<CFDictionaryRef> address_attrs;
    base::CFPtr<CFDictionaryRef> null_attrs;
    base::CFPtr<CFDictionaryRef> control_attrs;
    base::CFPtr<CFDictionaryRef> high_attrs;
    base::CFPtr<CFDictionaryRef> non_printable_attrs;
    bool has_distinct_byte_colors = false;
    bool has_distinct_non_printable_color = false;

    explicit RowPalette(const Source &_source)
        : font(_source.font), default_color(_source.foreground_color),
          address_color(_source.address_color != nullptr ? _source.address_color : _source.foreground_color),
          null_color(_source.null_byte_color != nullptr ? _source.null_byte_color : _source.foreground_color),
          control_color(_source.control_byte_color != nullptr ? _source.control_byte_color : _source.foreground_color),
          high_color(_source.high_byte_color != nullptr ? _source.high_byte_color : _source.foreground_color),
          non_printable_color(_source.non_printable_snippet_color != nullptr ? _source.non_printable_snippet_color
                                                                             : _source.foreground_color),
          default_attrs(MakeTextAttributes(default_color.get(), font.get())),
          address_attrs(MakeTextAttributes(address_color.get(), font.get())),
          null_attrs(MakeTextAttributes(null_color.get(), font.get())),
          control_attrs(MakeTextAttributes(control_color.get(), font.get())),
          high_attrs(MakeTextAttributes(high_color.get(), font.get())),
          non_printable_attrs(MakeTextAttributes(non_printable_color.get(), font.get())),
          has_distinct_byte_colors(!SameColor(null_color.get(), default_color.get()) ||
                                   !SameColor(control_color.get(), default_color.get()) ||
                                   !SameColor(high_color.get(), default_color.get())),
          has_distinct_non_printable_color(!SameColor(non_printable_color.get(), default_color.get()))
    {
    }

    [[nodiscard]] CGColorRef ColorForCategory(HexByteCategory _category) const noexcept
    {
        switch( _category ) {
            case HexByteCategory::Null:
                return null_color.get();
            case HexByteCategory::Control:
                return control_color.get();
            case HexByteCategory::HighByte:
                return high_color.get();
            case HexByteCategory::PrintableASCII:
                return default_color.get();
        }
        return default_color.get();
    }

    [[nodiscard]] CFDictionaryRef AttrsForCategory(HexByteCategory _category) const noexcept
    {
        switch( _category ) {
            case HexByteCategory::Null:
                return null_attrs.get();
            case HexByteCategory::Control:
                return control_attrs.get();
            case HexByteCategory::HighByte:
                return high_attrs.get();
            case HexByteCategory::PrintableASCII:
                return default_attrs.get();
        }
        return default_attrs.get();
    }
};

HexModeFrame::HexModeFrame(const Source &_source)
{
    if( _source.bytes_per_column < 1 )
        throw std::invalid_argument("_source.bytes_per_column can't be less than 1");
    if( _source.number_of_columns < 1 )
        throw std::invalid_argument("_source.number_of_columns can't be less than 1");
    if( _source.working_set == nullptr )
        throw std::invalid_argument("_source.working_set can't be nullptr");
    m_BytesPerColumn = _source.bytes_per_column;
    m_NumberOfColumns = _source.number_of_columns;
    m_WorkingSet = _source.working_set;
    m_FontInfo = _source.font_info;
    m_DigitsInAddress = _source.digits_in_address;
    m_Palette = std::make_shared<RowPalette>(_source);

    auto raw_bytes = std::make_shared<std::vector<std::byte>>();
    if( _source.raw_bytes_begin != nullptr && _source.raw_bytes_end != nullptr &&
        _source.raw_bytes_end > _source.raw_bytes_begin ) {
        raw_bytes->assign(_source.raw_bytes_begin, _source.raw_bytes_end);
    }
    m_RawBytes = raw_bytes;

    HexModeSplitter::Source splitter_source;
    splitter_source.working_set = _source.working_set.get();
    splitter_source.bytes_per_row = m_BytesPerColumn * m_NumberOfColumns;
    const auto rows = HexModeSplitter::Split(splitter_source);

    auto lazy_source = std::make_shared<Row::LazySource>();
    lazy_source->working_set = m_WorkingSet;
    lazy_source->raw_bytes = raw_bytes;
    lazy_source->palette = m_Palette;
    lazy_source->bytes_per_column = m_BytesPerColumn;
    lazy_source->number_of_columns = m_NumberOfColumns;
    lazy_source->digits_in_address = m_DigitsInAddress;
    lazy_source->replace_non_printable_in_snippet = _source.replace_non_printable_in_snippet;

    m_Rows.reserve(rows.size());
    for( const auto &split : rows ) {
        m_Rows.emplace_back(std::make_pair(split.chars_start, split.chars_num),
                            std::make_pair(split.string_bytes_start, split.string_bytes_num),
                            std::make_pair(split.row_bytes_start, split.row_bytes_num),
                            lazy_source);
    }
}

HexModeFrame::~HexModeFrame() = default;

int HexModeFrame::FindFloorClosest(const Row *_first, const Row *_last, int _bytes_offset) noexcept
{
    assert(_first != nullptr && _last != nullptr);
    assert(_last >= _first);

    if( _first == _last )
        return -1;

    const auto predicate = [](const Row &_lhs, int _rhs) { return _lhs.BytesStart() < _rhs; };
    const auto lb = std::lower_bound(_first, _last, _bytes_offset, predicate);
    const auto index = static_cast<int>(lb - _first);
    if( lb == _first ) {
        // return the front index
        return 0;
    }
    else if( lb == _last ) {
        // return the last valid index
        return index - 1;
    }
    else {
        if( _first[index].BytesStart() == _bytes_offset ) {
            // if that's an exact hit - return immediately
            return index;
        }
        else {
            // or otherwise return the privous one
            return index - 1;
        }
    }
}

int HexModeFrame::FindClosest(const Row *_first, const Row *_last, int _bytes_offset) noexcept
{
    assert(_first != nullptr && _last != nullptr);
    assert(_last >= _first);

    if( _first == _last )
        return -1;

    const auto predicate = [](const Row &_lhs, int _rhs) { return _lhs.BytesStart() < _rhs; };
    const auto lb = std::lower_bound(_first, _last, _bytes_offset, predicate);
    const auto index = static_cast<int>(lb - _first);
    if( lb == _first ) {
        // return the front index
        return 0;
    }
    else if( lb == _last ) {
        // return the last valid index
        return index - 1;
    }
    else {
        if( _first[index].BytesStart() == _bytes_offset ) {
            // if that's an exact hit - return immediately
            return index;
        }
        else {
            // or check distance with a previous line and choose which is closer
            const auto delta_1 = _first[index].BytesStart() - _bytes_offset;
            const auto delta_2 = _bytes_offset - _first[index - 1].BytesStart();
            if( delta_1 <= delta_2 )
                return index;
            else
                return index - 1;
        }
    }
}

HexModeFrame::Row::Row(std::pair<int, int> _chars_indices, // start index, number of characters
                       std::pair<int, int> _string_bytes,  // start index, number of bytes
                       std::pair<int, int> _row_bytes,     // start index, number of bytes
                       std::vector<base::CFPtr<CFStringRef>> &&_strings,
                       std::vector<base::CFPtr<CTLineRef>> &&_lines,
                       base::CFPtr<CFDictionaryRef> _attributes)
{
    if( _strings.size() < 3 )
        throw std::invalid_argument("HexModeFrame::Row: _strings.size() can't be less than 3");
    if( _lines.size() < 3 )
        throw std::invalid_argument("HexModeFrame::Row: _lines.size() can't be less than 3");

    m_CharsStart = _chars_indices.first;
    m_CharsNum = _chars_indices.second;
    m_StringBytesStart = _string_bytes.first;
    m_StringBytesNum = _string_bytes.second;
    m_RowBytesStart = _row_bytes.first;
    m_RowBytesNum = _row_bytes.second;
    m_ColumnsCount = static_cast<int>(_strings.size()) - ColumnsBaseIndex;
    m_Strings = std::move(_strings);
    m_Lines = std::move(_lines);
    m_Attributes = std::move(_attributes);
}

HexModeFrame::Row::Row(std::pair<int, int> _chars_indices,
                       std::pair<int, int> _string_bytes,
                       std::pair<int, int> _row_bytes,
                       std::shared_ptr<const LazySource> _lazy_source)
    : m_CharsStart(_chars_indices.first), m_CharsNum(_chars_indices.second), m_StringBytesStart(_string_bytes.first),
      m_StringBytesNum(_string_bytes.second), m_RowBytesStart(_row_bytes.first), m_RowBytesNum(_row_bytes.second),
      m_LazySource(std::move(_lazy_source))
{
    if( m_LazySource && m_LazySource->raw_bytes && m_LazySource->bytes_per_column > 0 && m_RowBytesStart >= 0 &&
        m_RowBytesNum > 0 && static_cast<size_t>(m_RowBytesStart) <= m_LazySource->raw_bytes->size() &&
        static_cast<size_t>(m_RowBytesNum) <= m_LazySource->raw_bytes->size() - static_cast<size_t>(m_RowBytesStart) ) {
        const int needed = (m_RowBytesNum + m_LazySource->bytes_per_column - 1) / m_LazySource->bytes_per_column;
        m_ColumnsCount = std::min(m_LazySource->number_of_columns, needed);
    }
}

void HexModeFrame::Row::EnsureStrings() const
{
    if( !m_Strings.empty() || !m_LazySource )
        return;

    const LazySource &src = *m_LazySource;
    const auto &ws = *src.working_set;
    const std::byte *const raw_begin = src.raw_bytes ? src.raw_bytes->data() : nullptr;
    const int raw_bytes_num = src.raw_bytes ? static_cast<int>(src.raw_bytes->size()) : 0;

    std::vector<base::CFPtr<CFStringRef>> strings;
    strings.reserve(2 + static_cast<size_t>(src.number_of_columns));

    auto address_str = HexModeSplitter::MakeAddressString(
        m_RowBytesStart, ws.GlobalOffset(), src.bytes_per_column * src.number_of_columns, src.digits_in_address);
    strings.emplace_back(std::move(address_str));

    assert(m_CharsStart >= 0 && m_CharsNum >= 0 && m_CharsStart + m_CharsNum <= ws.Length());
    std::vector<uint8_t> snippet_dim_flags(static_cast<size_t>(m_CharsNum), 0);
    std::vector<UniChar> snippet_buf(static_cast<size_t>(m_CharsNum));
    const char16_t *const ws_chars = ws.Characters();
    for( int i = 0; i < m_CharsNum; ++i ) {
        const int ws_idx = m_CharsStart + i;
        const char16_t ch = ws_chars[ws_idx];
        const int b_start = ws.ToLocalByteOffset(ws_idx);
        const int b_end = ws.ToLocalByteOffset(ws_idx + 1);
        bool non_printable = false;
        if( b_end - b_start == 1 && b_start >= 0 && b_start < raw_bytes_num && raw_begin != nullptr ) {
            const auto raw_b = std::to_integer<uint8_t>(raw_begin[b_start]);
            if( raw_b < 0x20 || raw_b == 0x7F )
                non_printable = true;
        }
        if( ch < 0x0020 || ch == 0x007F || (ch >= 0x0080 && ch <= 0x009F) || ch == 0xFFFD )
            non_printable = true;

        if( non_printable && src.replace_non_printable_in_snippet ) {
            snippet_buf[i] = static_cast<UniChar>(0x00B7);
            snippet_dim_flags[i] = 1;
        }
        else {
            snippet_buf[i] = static_cast<UniChar>(ch);
        }
    }
    strings.emplace_back(base::CFPtr<CFStringRef>::adopt(
        CFStringCreateWithCharacters(nullptr, snippet_buf.data(), static_cast<CFIndex>(snippet_buf.size()))));

    std::vector<uint8_t> byte_categories;
    if( raw_begin != nullptr && m_RowBytesStart >= 0 && m_RowBytesNum > 0 &&
        m_RowBytesStart + m_RowBytesNum <= raw_bytes_num ) {
        byte_categories.reserve(static_cast<size_t>(m_RowBytesNum));
        for( int i = 0; i < m_RowBytesNum; ++i ) {
            byte_categories.emplace_back(static_cast<uint8_t>(ClassifyHexByte(raw_begin[m_RowBytesStart + i])));
        }
        auto bytes_ptr = raw_begin + m_RowBytesStart;
        const auto bytes_end = bytes_ptr + m_RowBytesNum;
        for( int column = 0; column < src.number_of_columns && bytes_ptr < bytes_end; ++column ) {
            const auto to_consume = std::min(src.bytes_per_column, int(bytes_end - bytes_ptr));
            strings.emplace_back(HexModeSplitter::MakeBytesHexString(bytes_ptr, bytes_ptr + to_consume));
            bytes_ptr += to_consume;
        }
    }

    m_Lines.resize(strings.size());
    m_Strings = std::move(strings);
    m_Palette = src.palette;
    m_ByteCategories = std::move(byte_categories);
    m_SnippetDimFlags = std::move(snippet_dim_flags);
    m_BytesPerColumn = src.bytes_per_column;
    m_LazySource.reset();
}

HexModeFrame::Row::Row(std::pair<int, int> _chars_indices, // start index, number of characters
                       std::pair<int, int> _string_bytes,  // start index, number of bytes
                       std::pair<int, int> _row_bytes,     // start index, number of bytes
                       std::vector<base::CFPtr<CFStringRef>> &&_strings,
                       std::vector<base::CFPtr<CTLineRef>> &&_lines,
                       std::shared_ptr<const RowPalette> _palette,
                       std::vector<uint8_t> &&_byte_categories,
                       std::vector<uint8_t> &&_snippet_dim_flags,
                       int _bytes_per_column)
    : Row(_chars_indices,
          _string_bytes,
          _row_bytes,
          std::move(_strings),
          std::move(_lines),
          _palette ? _palette->default_attrs : base::CFPtr<CFDictionaryRef>{})
{
    m_Palette = std::move(_palette);
    m_ByteCategories = std::move(_byte_categories);
    m_SnippetDimFlags = std::move(_snippet_dim_flags);
    m_BytesPerColumn = _bytes_per_column;
}

HexModeFrame::Row::Row(Row &&) noexcept = default;

HexModeFrame::Row::~Row() = default;

HexModeFrame::Row &HexModeFrame::Row::operator=(Row &&) noexcept = default;

// This lazy computations below are not thread-safe atm, though I don't think that can be
// much of a problem:
// - it's very unlikely that any concurrent code would deal with CoreText stuff
// - in the worst case scenario there will be a leak of a CTLineRef object, which is
//   not an end of the world.
base::CFPtr<CTLineRef> HexModeFrame::ToCTLine(CFStringRef _string, CFDictionaryRef _attributes)
{
    if( _string == nullptr || _attributes == nullptr )
        throw std::invalid_argument("ToCTLine: nullptr argument");
    const auto attr_string =
        base::CFPtr<CFAttributedStringRef>::adopt(CFAttributedStringCreate(nullptr, _string, _attributes));
    return base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(attr_string.get()));
}

CTLineRef HexModeFrame::Row::AddressLine() const noexcept
{
    EnsureStrings();
    auto &line = m_Lines[AddressIndex];
    if( !line ) {
        CFDictionaryRef attrs = m_Palette ? m_Palette->address_attrs.get() : m_Attributes.get();
        line = ToCTLine(m_Strings[AddressIndex].get(), attrs);
    }
    return line.get();
}

CTLineRef HexModeFrame::Row::SnippetLine() const noexcept
{
    EnsureStrings();
    auto &line = m_Lines[SnippetIndex];
    if( !line ) {
        CFStringRef str = m_Strings[SnippetIndex].get();
        const CFIndex len = CFStringGetLength(str);
        if( !m_Palette || !m_Palette->has_distinct_non_printable_color || m_SnippetDimFlags.empty() || len <= 0 ) {
            CFDictionaryRef attrs = m_Palette ? m_Palette->default_attrs.get() : m_Attributes.get();
            line = ToCTLine(str, attrs);
        }
        else {
            const auto count = std::min(static_cast<size_t>(len), m_SnippetDimFlags.size());
            size_t dim_count = 0;
            for( size_t i = 0; i < count; ++i )
                dim_count += (m_SnippetDimFlags[i] != 0) ? 1 : 0;

            if( dim_count == 0 ) {
                line = ToCTLine(str, m_Palette->default_attrs.get());
            }
            else if( dim_count == static_cast<size_t>(len) ) {
                line = ToCTLine(str, m_Palette->non_printable_attrs.get());
            }
            else {
                const auto base_attr = base::CFPtr<CFAttributedStringRef>::adopt(
                    CFAttributedStringCreate(nullptr, str, m_Palette->default_attrs.get()));
                const auto mut_attr = base::CFPtr<CFMutableAttributedStringRef>::adopt(
                    CFAttributedStringCreateMutableCopy(nullptr, len, base_attr.get()));
                size_t i = 0;
                while( i < count ) {
                    if( m_SnippetDimFlags[i] == 0 ) {
                        ++i;
                        continue;
                    }
                    const size_t run_start = i;
                    while( i < count && m_SnippetDimFlags[i] != 0 )
                        ++i;
                    CFAttributedStringSetAttribute(
                        mut_attr.get(),
                        CFRangeMake(static_cast<CFIndex>(run_start), static_cast<CFIndex>(i - run_start)),
                        kCTForegroundColorAttributeName,
                        m_Palette->non_printable_color.get());
                }
                line = base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(mut_attr.get()));
            }
        }
    }
    return line.get();
}

CTLineRef HexModeFrame::Row::ColumnLine(int _column) const
{
    EnsureStrings();
    auto &line = m_Lines.at(ColumnsBaseIndex + _column);
    if( !line ) {
        CFStringRef str = m_Strings[ColumnsBaseIndex + _column].get();
        const int col_start = _column * m_BytesPerColumn;
        const int col_bytes = BytesInColum(_column);
        if( !m_Palette || !m_Palette->has_distinct_byte_colors || m_BytesPerColumn <= 0 || col_bytes <= 0 ||
            col_start + col_bytes > static_cast<int>(m_ByteCategories.size()) ) {
            CFDictionaryRef attrs = m_Palette ? m_Palette->default_attrs.get() : m_Attributes.get();
            line = ToCTLine(str, attrs);
        }
        else {
            const uint8_t first_cat = m_ByteCategories[col_start];
            bool uniform = true;
            for( int i = 1; i < col_bytes; ++i ) {
                if( m_ByteCategories[col_start + i] != first_cat ) {
                    uniform = false;
                    break;
                }
            }
            if( uniform ) {
                line = ToCTLine(str, m_Palette->AttrsForCategory(static_cast<HexByteCategory>(first_cat)));
            }
            else {
                const CFIndex str_len = CFStringGetLength(str);
                const auto base_attr = base::CFPtr<CFAttributedStringRef>::adopt(
                    CFAttributedStringCreate(nullptr, str, m_Palette->default_attrs.get()));
                const auto mut_attr = base::CFPtr<CFMutableAttributedStringRef>::adopt(
                    CFAttributedStringCreateMutableCopy(nullptr, str_len, base_attr.get()));
                int i = 0;
                while( i < col_bytes ) {
                    const uint8_t cat = m_ByteCategories[col_start + i];
                    const int run_start = i;
                    while( i < col_bytes && m_ByteCategories[col_start + i] == cat )
                        ++i;
                    const auto category = static_cast<HexByteCategory>(cat);
                    if( category == HexByteCategory::PrintableASCII )
                        continue;
                    const CFIndex char_start = static_cast<CFIndex>(run_start) * 3;
                    const CFIndex char_len =
                        std::min(str_len - char_start, (static_cast<CFIndex>(i - run_start) * 3) - 1);
                    if( char_len > 0 ) {
                        CFAttributedStringSetAttribute(mut_attr.get(),
                                                       CFRangeMake(char_start, char_len),
                                                       kCTForegroundColorAttributeName,
                                                       m_Palette->ColorForCategory(category));
                    }
                }
                line = base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(mut_attr.get()));
            }
        }
    }
    return line.get();
}

HexModeFrame::RowsBuilder::RowsBuilder(const Source &_source)
    : m_Source{_source}, m_RawBytesNumber{int(_source.raw_bytes_end - _source.raw_bytes_begin)},
      m_Palette{std::make_shared<RowPalette>(_source)}
{
}

HexModeFrame::Row HexModeFrame::RowsBuilder::Build(const std::pair<int, int> _chars_indices,
                                                   const std::pair<int, int> _string_bytes,
                                                   const std::pair<int, int> _row_bytes) const
{
    if( _row_bytes.first < 0 || _row_bytes.second < 0 || _row_bytes.first + _row_bytes.second > m_RawBytesNumber )
        throw std::out_of_range("HexModeFrame::RowsBuilder::Build invalid _row_bytes");

    std::vector<base::CFPtr<CFStringRef>> strings;
    strings.reserve(2 + static_cast<size_t>(m_Source.number_of_columns));

    // AddressIndex = 0
    auto address_str = HexModeSplitter::MakeAddressString(_row_bytes.first,
                                                          m_Source.working_set->GlobalOffset(),
                                                          m_Source.bytes_per_column * m_Source.number_of_columns,
                                                          m_Source.digits_in_address);
    strings.emplace_back(std::move(address_str));

    // SnippetIndex = 1 (strictly 1:1 UTF-16 length with working_set chars)
    const auto &ws = *m_Source.working_set;
    const int chars_start = _chars_indices.first;
    const int chars_num = _chars_indices.second;
    assert(chars_start >= 0 && chars_num >= 0 && chars_start + chars_num <= ws.Length());

    std::vector<uint8_t> snippet_dim_flags(static_cast<size_t>(chars_num), 0);
    std::vector<UniChar> snippet_buf(static_cast<size_t>(chars_num));
    const char16_t *const ws_chars = ws.Characters();
    for( int i = 0; i < chars_num; ++i ) {
        const int ws_idx = chars_start + i;
        const char16_t ch = ws_chars[ws_idx];
        const int b_start = ws.ToLocalByteOffset(ws_idx);
        const int b_end = ws.ToLocalByteOffset(ws_idx + 1);
        bool non_printable = false;
        if( b_end - b_start == 1 && b_start >= 0 && b_start < m_RawBytesNumber ) {
            const auto raw_b = std::to_integer<uint8_t>(m_Source.raw_bytes_begin[b_start]);
            if( raw_b < 0x20 || raw_b == 0x7F )
                non_printable = true;
        }
        if( ch < 0x0020 || ch == 0x007F || (ch >= 0x0080 && ch <= 0x009F) || ch == 0xFFFD )
            non_printable = true;

        if( non_printable && m_Source.replace_non_printable_in_snippet ) {
            snippet_buf[i] = static_cast<UniChar>(0x00B7); // middle dot '·'
            snippet_dim_flags[i] = 1;
        }
        else {
            snippet_buf[i] = static_cast<UniChar>(ch);
        }
    }
    strings.emplace_back(base::CFPtr<CFStringRef>::adopt(
        CFStringCreateWithCharacters(nullptr, snippet_buf.data(), static_cast<CFIndex>(snippet_buf.size()))));

    // Byte categories for semantic coloring of hex columns
    std::vector<uint8_t> byte_categories;
    byte_categories.reserve(static_cast<size_t>(_row_bytes.second));
    for( int i = 0; i < _row_bytes.second; ++i ) {
        byte_categories.emplace_back(
            static_cast<uint8_t>(ClassifyHexByte(m_Source.raw_bytes_begin[_row_bytes.first + i])));
    }

    // ColumnsBaseIndex = 2
    auto bytes_ptr = m_Source.raw_bytes_begin + _row_bytes.first;
    const auto bytes_end = bytes_ptr + _row_bytes.second;
    const auto bytes_per_column = m_Source.bytes_per_column;
    for( int column = 0; column < m_Source.number_of_columns && bytes_ptr < bytes_end; ++column ) {
        const auto to_consume = std::min(bytes_per_column, int(bytes_end - bytes_ptr));
        strings.emplace_back(HexModeSplitter::MakeBytesHexString(bytes_ptr, bytes_ptr + to_consume));
        bytes_ptr += to_consume;
    }

    // make place for future CTLine objects
    std::vector<base::CFPtr<CTLineRef>> lines(strings.size());

    return {_chars_indices,
            _string_bytes,
            _row_bytes,
            std::move(strings),
            std::move(lines),
            m_Palette,
            std::move(byte_categories),
            std::move(snippet_dim_flags),
            m_Source.bytes_per_column};
}

} // namespace nc::viewer
