// Copyright (C) 2020-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Log.h"

namespace nc::term {

[[clang::no_destroy]] nc::base::SpdLogger Log::m_Logger("term");

std::string FormatRawInput(std::span<const std::byte> _input)
{
    std::string formatted;
    formatted.reserve(_input.size());
    for( const auto c : _input ) {
        const auto byte = static_cast<unsigned char>(c);
        if( byte < 32 || byte == 127 ) {
            constexpr const char h[16] = {
                '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F'};
            formatted += "\\x";
            formatted += h[(byte & 0xF0) >> 4];
            formatted += h[byte & 0xF];
        }
        else {
            formatted += static_cast<char>(byte);
        }
    }
    return formatted;
}

} // namespace nc::term
