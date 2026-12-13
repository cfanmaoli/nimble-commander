// Copyright (C) 2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Viewer/Highlighting/Document.h>
#include <algorithm>
#include <cassert>
#include <cstdlib>
#include <iostream>

namespace nc::viewer::hl {

static constexpr char g_CR = '\x0D';
static constexpr char g_LF = '\x0A';
static constexpr int g_BaseLevel = 0x400;

static constinit std::array<uint8_t, 256> g_UTF8Lengths = []() {
    std::array<uint8_t, 256> lengths = {};
    for( int i = 0; i < 0x80; ++i ) {
        lengths[i] = 1; // 0xxxxxxx (1 byte)
    }
    for( int i = 0x80; i < 0xC2; ++i ) {
        lengths[i] = 0; // Continuation bytes (invalid leading byte)
    }
    for( int i = 0xC2; i < 0xE0; ++i ) {
        lengths[i] = 2; // 110xxxxx (2 bytes)
    }
    for( int i = 0xE0; i < 0xF0; ++i ) {
        lengths[i] = 3; // 1110xxxx (3 bytes)
    }
    for( int i = 0xF0; i < 0xF5; ++i ) {
        lengths[i] = 4; // 11110xxx (4 bytes)
    }
    for( int i = 0xF5; i <= 0xFF; ++i ) {
        lengths[i] = 0; // Invalid leading byte
    }
    return lengths;
}();

static std::pair<int, int> UTF8Decode(std::string_view _str, Sci_Position _position) noexcept
{
    assert(_position >= 0);
    assert(static_cast<size_t>(_position) < _str.length());

    const uint8_t len = g_UTF8Lengths[static_cast<uint8_t>(_str[_position])];
    switch( len ) {
        case 0:
            return {'\0', 1};
        case 1:
            return {_str[_position], 1};
        case 2:
            if( static_cast<size_t>(_position + 1) < _str.length() ) {
                return {((static_cast<int>(_str[_position]) & 0x1F) << 6) +
                            (static_cast<int>(_str[_position + 1]) & 0x3F),
                        2};
            }
            else {
                return {'\0', 1};
            }
        case 3:
            if( static_cast<size_t>(_position + 2) < _str.length() ) {
                return {((static_cast<int>(_str[_position]) & 0xF) << 12) +
                            ((static_cast<int>(_str[_position + 1]) & 0x3F) << 6) +
                            (static_cast<int>(_str[_position + 2]) & 0x3F),
                        3};
            }
            else {
                return {'\0', 1};
            }
        case 4:
            if( static_cast<size_t>(_position + 3) < _str.length() ) {
                return {((static_cast<int>(_str[_position]) & 0x7) << 18) +
                            ((static_cast<int>(_str[_position + 1]) & 0x3F) << 12) +
                            ((static_cast<int>(_str[_position + 2]) & 0x3F) << 6) +
                            (static_cast<int>(_str[_position + 3]) & 0x3F),
                        4};
            }
            else {
                return {'\0', 1};
            }
        default:
            std::unreachable();
    }
}

Document::Document(const std::string_view _text) : m_Text(_text), m_Styles(_text.length())
{
    m_Lines.push_back(0);
    for( size_t i = 0; i < _text.length(); ++i ) {
        if( _text[i] == g_LF ) {
            if( i < _text.length() - 1 )
                m_Lines.push_back(static_cast<uint32_t>(i + 1));
        }
    }

    m_LineStates.resize(m_Lines.size() + 1);
    m_LineLevels.resize(m_Lines.size(), g_BaseLevel);
}

Document::~Document() = default;

int Document::Version() const noexcept
{
    return Scintilla::dvRelease4;
}

int Document::CodePage() const noexcept
{
    return 65001; // UTF8
}

bool Document::IsDBCSLeadByte(char /*ch*/) const noexcept
{
    return false;
}

char Document::StyleAt(const Sci_Position _position) const noexcept
{
    if( _position < 0 || _position >= static_cast<long>(m_Text.length()) ) {
        return 0;
    }
    return m_Styles[_position];
}

int Document::GetLevel(const Sci_Position _line) const noexcept
{
    return _line >= 0 && static_cast<size_t>(_line) < m_LineLevels.size() ? m_LineLevels[_line] : g_BaseLevel;
}

int Document::SetLevel(const Sci_Position _line, const int _level) noexcept
{
    if( _line >= 0 && static_cast<size_t>(_line) < m_LineLevels.size() ) {
        m_LineLevels[_line] = _level;
        return _level;
    }
    return g_BaseLevel;
}

int Document::GetLineState(const Sci_Position _line) const noexcept
{
    if( _line >= 0 && static_cast<size_t>(_line) < m_LineStates.size() ) {
        return m_LineStates[_line];
    }
    return 0;
}

int Document::SetLineState(const Sci_Position _line, const int _state) noexcept
{
    if( _line >= 0 && static_cast<size_t>(_line) < m_LineStates.size() ) {
        return m_LineStates[_line] = _state;
    }
    return 0;
}

int Document::GetLineIndentation(Sci_Position _line) noexcept
{
    if( _line < 0 || static_cast<size_t>(_line) >= m_Lines.size() )
        return 0;
    const Sci_Position start = LineStart(_line);
    const Sci_Position end = LineEnd(_line);
    int indent = 0;
    constexpr int tab_width = 4;
    for( Sci_Position pos = start; pos < end && static_cast<size_t>(pos) < m_Text.size(); ++pos ) {
        const char ch = m_Text[static_cast<size_t>(pos)];
        if( ch == ' ' ) {
            ++indent;
        }
        else if( ch == '\t' ) {
            indent = ((indent / tab_width) + 1) * tab_width;
        }
        else {
            break;
        }
    }
    return indent;
}

Sci_Position Document::GetRelativePosition(const Sci_Position _position, const Sci_Position _offset) const noexcept
{
    const auto len = static_cast<Sci_Position>(m_Text.size());
    if( _position < 0 || _position > len )
        return -1;
    Sci_Position pos = _position;
    if( _offset > 0 ) {
        for( Sci_Position step = 0; step < _offset; ++step ) {
            if( pos >= len )
                return -1;
            const uint8_t seq = g_UTF8Lengths[static_cast<uint8_t>(m_Text[static_cast<size_t>(pos)])];
            const Sci_Position adv = (seq > 0 && pos + seq <= len) ? static_cast<Sci_Position>(seq) : 1;
            pos += adv;
        }
        return pos;
    }
    if( _offset < 0 ) {
        for( Sci_Position step = 0; step > _offset; --step ) {
            if( pos <= 0 )
                return -1;
            --pos;
            int guard = 0;
            while( pos > 0 && guard < 3 && (static_cast<uint8_t>(m_Text[static_cast<size_t>(pos)]) & 0xC0) == 0x80 ) {
                --pos;
                ++guard;
            }
        }
        return pos;
    }
    return pos;
}

int Document::GetCharacterAndWidth(Sci_Position _position, Sci_Position *_width) const noexcept
{
    if( _position < 0 || static_cast<size_t>(_position) >= m_Text.size() ) {
        if( _width ) {
            *_width = 1;
        }
        return '\0'; // Return NULs before document start and after document end
    }

    const std::pair<int, int> code_len = UTF8Decode(m_Text, _position);
    if( _width )
        *_width = code_len.second;
    return code_len.first;
}

void Document::SetErrorStatus(int /*_status*/) noexcept
{
    // Safe no-op: Lexilla lexers may report non-fatal status codes during recovery.
}

Sci_Position Document::Length() const noexcept
{
    return m_Text.size();
}

void Document::GetCharRange(char *_buffer, Sci_Position _position, Sci_Position _length) const noexcept
{
    if( _buffer == nullptr || _length <= 0 )
        return;
    const auto total = static_cast<Sci_Position>(m_Text.size());
    if( _position < 0 || _position >= total ) {
        std::fill_n(_buffer, _length, '\0');
        return;
    }
    const Sci_Position avail = std::min(_length, total - _position);
    std::copy_n(m_Text.data() + _position, avail, _buffer);
    if( avail < _length )
        std::fill_n(_buffer + avail, _length - avail, '\0');
}

const char *Document::BufferPointer() noexcept
{
    return m_Text.data();
}

Sci_Position Document::LineFromPosition(Sci_Position _pos) const noexcept
{
    // O(log N): return the index of the last line whose start offset is <= _pos.
    if( m_Lines.empty() || _pos <= 0 )
        return 0;
    const auto it = std::ranges::upper_bound(m_Lines, _pos);
    return static_cast<Sci_Position>(std::distance(m_Lines.begin(), it)) - 1;
}

Sci_Position Document::LineStart(Sci_Position _line) const noexcept
{
    // O(1)
    if( _line < 0 ) {
        return 0;
    }
    if( static_cast<size_t>(_line) >= m_Lines.size() ) {
        return m_Text.length();
    }
    return m_Lines[_line];
}

Sci_Position Document::LineEnd(Sci_Position _line) const noexcept
{
    // O(1)
    if( _line < 0 ) {
        return 0;
    }
    if( static_cast<size_t>(_line) + 1 >= m_Lines.size() ) {
        return m_Text.length();
    }
    const long position = static_cast<long>(m_Lines[_line + 1]) - 1;
    if( position > 0 && m_Text[position - 1] == g_CR ) {
        return position - 1;
    }
    return position;
}

void Document::StartStyling(Sci_Position _position) noexcept
{
    m_StylingPosition = std::clamp<Sci_Position>(_position, 0, static_cast<Sci_Position>(m_Styles.size()));
}

bool Document::SetStyleFor(Sci_Position _length, char _style) noexcept
{
    if( _length <= 0 )
        return true;
    const auto total = static_cast<Sci_Position>(m_Styles.size());
    const Sci_Position avail = (m_StylingPosition < total) ? std::min(_length, total - m_StylingPosition) : 0;
    if( avail > 0 )
        std::fill_n(m_Styles.data() + m_StylingPosition, avail, _style);
    m_StylingPosition += avail;
    return avail == _length;
}

bool Document::SetStyles(Sci_Position _length, const char *_styles) noexcept
{
    if( _length <= 0 || _styles == nullptr )
        return true;
    const auto total = static_cast<Sci_Position>(m_Styles.size());
    const Sci_Position avail = (m_StylingPosition < total) ? std::min(_length, total - m_StylingPosition) : 0;
    if( avail > 0 )
        std::copy_n(_styles, avail, m_Styles.data() + m_StylingPosition);
    m_StylingPosition += avail;
    return avail == _length;
}

void Document::DecorationSetCurrentIndicator(int /*_indicator*/) noexcept
{
    // deliberately do nothing
}

void Document::DecorationFillRange(Sci_Position /*_position*/, int /*_value*/, Sci_Position /*_length*/) noexcept
{
    // deliberately do nothing
}

void Document::ChangeLexerState(Sci_Position /*_start*/, Sci_Position /*_end*/) noexcept
{
    // deliberately do nothing
}

std::span<const char> Document::Styles() const noexcept
{
    return m_Styles;
}

} // namespace nc::viewer::hl
