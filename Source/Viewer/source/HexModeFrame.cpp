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
    auto palette = std::make_shared<RowPalette>(_source);

    auto raw_bytes = std::make_shared<std::vector<std::byte>>();
    if( _source.raw_bytes_begin != nullptr && _source.raw_bytes_end != nullptr &&
        _source.raw_bytes_end > _source.raw_bytes_begin ) {
        raw_bytes->assign(_source.raw_bytes_begin, _source.raw_bytes_end);
    }

    HexModeSplitter::Source splitter_source;
    splitter_source.working_set = _source.working_set.get();
    splitter_source.bytes_per_row = m_BytesPerColumn * m_NumberOfColumns;
    const auto rows = HexModeSplitter::Split(splitter_source);

    auto lazy_source = std::make_shared<Row::LazySource>();
    lazy_source->working_set = m_WorkingSet;
    lazy_source->raw_bytes = std::move(raw_bytes);
    lazy_source->palette = std::move(palette);
    lazy_source->bytes_per_column = m_BytesPerColumn;
    lazy_source->number_of_columns = m_NumberOfColumns;
    lazy_source->digits_in_address = m_DigitsInAddress;
    lazy_source->replace_non_printable_in_snippet = _source.replace_non_printable_in_snippet;
    m_LazySource = std::move(lazy_source);

    const Row::LazySource *const raw_lazy_source = m_LazySource.get();
    m_Rows.reserve(rows.size());
    for( const auto &split : rows ) {
        m_Rows.push_back(Row(std::make_pair(split.chars_start, split.chars_num),
                             std::make_pair(split.string_bytes_start, split.string_bytes_num),
                             std::make_pair(split.row_bytes_start, split.row_bytes_num),
                             raw_lazy_source));
    }
}

HexModeFrame::~HexModeFrame() = default;

std::span<const std::byte> HexModeFrame::RawBytes() const noexcept
{
    if( !m_LazySource || !m_LazySource->raw_bytes )
        return {};
    return {m_LazySource->raw_bytes->data(), m_LazySource->raw_bytes->size()};
}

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

struct HexModeFrame::Row::Materialized {
    /**
     * [0] is a row address
     * [1] is a string representation of this row (snippet)
     * [2...] are hexadecimal columns
     */
    std::vector<base::CFPtr<CFStringRef>> strings;
    std::vector<base::CFPtr<CTLineRef>> lines;
    std::shared_ptr<const RowPalette> palette;
    std::vector<uint8_t> byte_categories;
    std::vector<uint8_t> snippet_dim_flags;
};

void HexModeFrame::Row::InitColumnCount(const LazySource *_source) noexcept
{
    if( _source != nullptr && _source->raw_bytes && _source->bytes_per_column > 0 && m_RowBytesStart >= 0 &&
        m_RowBytesNum > 0 && static_cast<size_t>(m_RowBytesStart) <= _source->raw_bytes->size() &&
        static_cast<size_t>(m_RowBytesNum) <= _source->raw_bytes->size() - static_cast<size_t>(m_RowBytesStart) ) {
        m_BytesPerColumn = _source->bytes_per_column;
        const int needed = (m_RowBytesNum + _source->bytes_per_column - 1) / _source->bytes_per_column;
        m_ColumnsCount = std::min(_source->number_of_columns, needed);
    }
}

HexModeFrame::Row::Row(std::pair<int, int> _chars_indices,
                       [[maybe_unused]] std::pair<int, int> _string_bytes,
                       std::pair<int, int> _row_bytes,
                       std::shared_ptr<const LazySource> _lazy_source)
    : m_LazySourcePtr(_lazy_source.get()), m_OwnedLazySource(std::move(_lazy_source)),
      m_CharsStart(_chars_indices.first), m_CharsNum(_chars_indices.second), m_RowBytesStart(_row_bytes.first),
      m_RowBytesNum(_row_bytes.second)
{
    InitColumnCount(m_LazySourcePtr);
}

HexModeFrame::Row::Row(std::pair<int, int> _chars_indices,
                       [[maybe_unused]] std::pair<int, int> _string_bytes,
                       std::pair<int, int> _row_bytes,
                       const LazySource *_borrowed_lazy_source) noexcept
    : m_LazySourcePtr(_borrowed_lazy_source), m_CharsStart(_chars_indices.first), m_CharsNum(_chars_indices.second),
      m_RowBytesStart(_row_bytes.first), m_RowBytesNum(_row_bytes.second)
{
    InitColumnCount(m_LazySourcePtr);
}

void HexModeFrame::Row::EnsureStrings() const
{
    if( m_Materialized || m_LazySourcePtr == nullptr )
        return;

    const LazySource &src = *m_LazySourcePtr;
    const auto &ws = *src.working_set;
    const std::byte *const raw_begin = src.raw_bytes ? src.raw_bytes->data() : nullptr;
    const int raw_bytes_num = src.raw_bytes ? static_cast<int>(src.raw_bytes->size()) : 0;

    auto mat = std::make_unique<Materialized>();
    mat->strings.reserve(2 + static_cast<size_t>(src.number_of_columns));

    auto address_str = HexModeSplitter::MakeAddressString(
        m_RowBytesStart, ws.GlobalOffset(), src.bytes_per_column * src.number_of_columns, src.digits_in_address);
    mat->strings.emplace_back(std::move(address_str));

    assert(m_CharsStart >= 0 && m_CharsNum >= 0 && m_CharsStart + m_CharsNum <= ws.Length());
    mat->snippet_dim_flags.assign(static_cast<size_t>(m_CharsNum), 0);
    std::vector<UniChar> snippet_buf(static_cast<size_t>(m_CharsNum));
    const char16_t *const ws_chars = ws.Characters();
    const int *const ws_byte_offsets = ws.CharactersByteOffsets();
    for( int i = 0; i < m_CharsNum; ++i ) {
        const int ws_idx = m_CharsStart + i;
        const char16_t ch = ws_chars[ws_idx];
        const int b_start = ws_byte_offsets[ws_idx];
        const int b_end = ws_byte_offsets[ws_idx + 1];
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
            mat->snippet_dim_flags[i] = 1;
        }
        else {
            snippet_buf[i] = static_cast<UniChar>(ch);
        }
    }
    mat->strings.emplace_back(base::CFPtr<CFStringRef>::adopt(
        CFStringCreateWithCharacters(nullptr, snippet_buf.data(), static_cast<CFIndex>(snippet_buf.size()))));

    if( raw_begin != nullptr && m_RowBytesStart >= 0 && m_RowBytesNum > 0 &&
        m_RowBytesStart + m_RowBytesNum <= raw_bytes_num ) {
        mat->byte_categories.reserve(static_cast<size_t>(m_RowBytesNum));
        for( int i = 0; i < m_RowBytesNum; ++i ) {
            mat->byte_categories.emplace_back(static_cast<uint8_t>(ClassifyHexByte(raw_begin[m_RowBytesStart + i])));
        }
        auto bytes_ptr = raw_begin + m_RowBytesStart;
        const auto bytes_end = bytes_ptr + m_RowBytesNum;
        for( int column = 0; column < src.number_of_columns && bytes_ptr < bytes_end; ++column ) {
            const auto to_consume = std::min(src.bytes_per_column, int(bytes_end - bytes_ptr));
            mat->strings.emplace_back(HexModeSplitter::MakeBytesHexString(bytes_ptr, bytes_ptr + to_consume));
            bytes_ptr += to_consume;
        }
    }

    mat->lines.resize(mat->strings.size());
    mat->palette = src.palette;
    m_Materialized = std::move(mat);
    m_LazySourcePtr = nullptr;
    m_OwnedLazySource.reset();
}

HexModeFrame::Row::Row(Row &&) noexcept = default;

HexModeFrame::Row::~Row() = default;

HexModeFrame::Row &HexModeFrame::Row::operator=(Row &&) noexcept = default;

CFStringRef HexModeFrame::Row::AddressString() const noexcept
{
    EnsureStrings();
    return m_Materialized ? m_Materialized->strings[AddressIndex].get() : nullptr;
}

CFStringRef HexModeFrame::Row::SnippetString() const noexcept
{
    EnsureStrings();
    return m_Materialized ? m_Materialized->strings[SnippetIndex].get() : nullptr;
}

CFStringRef HexModeFrame::Row::ColumnString(int _column) const
{
    EnsureStrings();
    if( !m_Materialized )
        throw std::out_of_range("HexModeFrame::Row::ColumnString: uninitialized row");
    return m_Materialized->strings.at(ColumnsBaseIndex + _column).get();
}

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
    if( !m_Materialized )
        return nullptr;
    auto &line = m_Materialized->lines[AddressIndex];
    if( !line && m_Materialized->palette ) {
        line = ToCTLine(m_Materialized->strings[AddressIndex].get(), m_Materialized->palette->address_attrs.get());
    }
    return line.get();
}

CTLineRef HexModeFrame::Row::SnippetLine() const noexcept
{
    EnsureStrings();
    if( !m_Materialized )
        return nullptr;
    auto &line = m_Materialized->lines[SnippetIndex];
    if( !line && m_Materialized->palette ) {
        CFStringRef str = m_Materialized->strings[SnippetIndex].get();
        const CFIndex len = CFStringGetLength(str);
        const auto &palette = m_Materialized->palette;
        const auto &dim_flags = m_Materialized->snippet_dim_flags;
        if( !palette->has_distinct_non_printable_color || dim_flags.empty() || len <= 0 ) {
            line = ToCTLine(str, palette->default_attrs.get());
        }
        else {
            const auto count = std::min(static_cast<size_t>(len), dim_flags.size());
            size_t dim_count = 0;
            for( size_t i = 0; i < count; ++i )
                dim_count += (dim_flags[i] != 0) ? 1 : 0;

            if( dim_count == 0 ) {
                line = ToCTLine(str, palette->default_attrs.get());
            }
            else if( dim_count == static_cast<size_t>(len) ) {
                line = ToCTLine(str, palette->non_printable_attrs.get());
            }
            else {
                const auto base_attr = base::CFPtr<CFAttributedStringRef>::adopt(
                    CFAttributedStringCreate(nullptr, str, palette->default_attrs.get()));
                const auto mut_attr = base::CFPtr<CFMutableAttributedStringRef>::adopt(
                    CFAttributedStringCreateMutableCopy(nullptr, len, base_attr.get()));
                size_t i = 0;
                while( i < count ) {
                    if( dim_flags[i] == 0 ) {
                        ++i;
                        continue;
                    }
                    const size_t run_start = i;
                    while( i < count && dim_flags[i] != 0 )
                        ++i;
                    CFAttributedStringSetAttribute(
                        mut_attr.get(),
                        CFRangeMake(static_cast<CFIndex>(run_start), static_cast<CFIndex>(i - run_start)),
                        kCTForegroundColorAttributeName,
                        palette->non_printable_color.get());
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
    if( !m_Materialized )
        throw std::out_of_range("HexModeFrame::Row::ColumnLine: uninitialized row");
    auto &line = m_Materialized->lines.at(ColumnsBaseIndex + _column);
    if( !line && m_Materialized->palette ) {
        CFStringRef str = m_Materialized->strings[ColumnsBaseIndex + _column].get();
        const int col_start = _column * m_BytesPerColumn;
        const int col_bytes = BytesInColum(_column);
        const auto &palette = m_Materialized->palette;
        const auto &byte_categories = m_Materialized->byte_categories;
        if( !palette->has_distinct_byte_colors || m_BytesPerColumn <= 0 || col_bytes <= 0 ||
            col_start + col_bytes > static_cast<int>(byte_categories.size()) ) {
            line = ToCTLine(str, palette->default_attrs.get());
        }
        else {
            const uint8_t first_cat = byte_categories[col_start];
            bool uniform = true;
            for( int i = 1; i < col_bytes; ++i ) {
                if( byte_categories[col_start + i] != first_cat ) {
                    uniform = false;
                    break;
                }
            }
            if( uniform ) {
                line = ToCTLine(str, palette->AttrsForCategory(static_cast<HexByteCategory>(first_cat)));
            }
            else {
                const CFIndex str_len = CFStringGetLength(str);
                const auto base_attr = base::CFPtr<CFAttributedStringRef>::adopt(
                    CFAttributedStringCreate(nullptr, str, palette->default_attrs.get()));
                const auto mut_attr = base::CFPtr<CFMutableAttributedStringRef>::adopt(
                    CFAttributedStringCreateMutableCopy(nullptr, str_len, base_attr.get()));
                int i = 0;
                while( i < col_bytes ) {
                    const uint8_t cat = byte_categories[col_start + i];
                    const int run_start = i;
                    while( i < col_bytes && byte_categories[col_start + i] == cat )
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
                                                       palette->ColorForCategory(category));
                    }
                }
                line = base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(mut_attr.get()));
            }
        }
    }
    return line.get();
}

} // namespace nc::viewer
