// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/ExtensionsWhitelistImpl.h>
#include <algorithm>
#include <string>
#include <string_view>

namespace nc::vfsicon {

namespace {

constexpr size_t g_MaxWhitelistCacheSize = 16384;

std::string_view LowercaseAsciiToBuffer(std::string_view _str, char (&_stack_buf)[64], std::string &_heap_buf)
{
    char *dst = _stack_buf;
    if( _str.size() > sizeof(_stack_buf) ) {
        _heap_buf.resize(_str.size());
        dst = _heap_buf.data();
    }
    for( size_t i = 0; i != _str.size(); ++i ) {
        const char c = _str[i];
        dst[i] = (c >= 'A' && c <= 'Z') ? static_cast<char>(c + ('a' - 'A')) : c;
    }
    return std::string_view{dst, _str.size()};
}

} // namespace

ExtensionsWhitelistImpl::ExtensionsWhitelistImpl(const nc::utility::UTIDB &_uti_db,
                                                 const std::vector<std::string> &_allowed_utis)
    : m_UTIDB(_uti_db), m_Allowed_UTIs(_allowed_utis)
{
}

ExtensionsWhitelistImpl::~ExtensionsWhitelistImpl() = default;

bool ExtensionsWhitelistImpl::AllowExtension(std::string_view _extension) const
{
    char stack_buf[64];
    std::string heap_buf;
    const std::string_view key = LowercaseAsciiToBuffer(_extension, stack_buf, heap_buf);
    {
        const std::lock_guard lock{m_WhitelistLock};
        if( const auto it = m_Whitelist.find(key); it != m_Whitelist.end() )
            return it->second;
    }

    const auto uti = m_UTIDB.UTIForExtension(key);
    const bool allow = std::ranges::any_of(m_Allowed_UTIs, [&](const auto &allowed_uti) {
        return uti == allowed_uti || m_UTIDB.ConformsTo(uti, allowed_uti);
    });

    {
        const std::lock_guard lock{m_WhitelistLock};
        if( m_Whitelist.size() >= g_MaxWhitelistCacheSize )
            m_Whitelist.clear();
        m_Whitelist.insert_or_assign(std::string{key}, allow);
    }
    return allow;
}

} // namespace nc::vfsicon
