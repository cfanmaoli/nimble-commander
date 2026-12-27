// Copyright (C) 2019-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/ExtensionsWhitelistImpl.h>
#include <algorithm>

namespace nc::vfsicon {

namespace {

constexpr size_t g_MaxWhitelistCacheSize = 16384;

std::string LowercaseAscii(std::string_view _str)
{
    std::string out(_str);
    for( char &c : out ) {
        if( c >= 'A' && c <= 'Z' )
            c = static_cast<char>(c + ('a' - 'A'));
    }
    return out;
}

} // namespace

ExtensionsWhitelistImpl::ExtensionsWhitelistImpl(const nc::utility::UTIDB &_uti_db,
                                                 const std::vector<std::string> &_allowed_utis)
    : m_UTIDB(_uti_db), m_Allowed_UTIs(_allowed_utis)
{
}

ExtensionsWhitelistImpl::~ExtensionsWhitelistImpl() = default;

bool ExtensionsWhitelistImpl::AllowExtension(const std::string &_extension) const
{
    const std::string key = LowercaseAscii(_extension);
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
        m_Whitelist[key] = allow;
    }
    return allow;
}

} // namespace nc::vfsicon
