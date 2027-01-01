// Copyright (C) 2015-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Utility/ExtensionLowercaseComparison.h>
#include <Base/CFStackAllocator.h>
#include <Base/StackAllocator.h>
#include <Base/algo.h>
#include <string_view>
#include <ranges>

namespace nc::utility {

namespace {
namespace ext_lc_detail {

constexpr size_t kMaxCacheEntries = 8192;

bool IsPureAscii(std::string_view _str) noexcept
{
    for( const char ch : _str ) {
        if( static_cast<unsigned char>(ch) >= 0x80 )
            return false;
    }
    return true;
}

char AsciiToLower(unsigned char _c) noexcept
{
    return (_c >= 'A' && _c <= 'Z') ? static_cast<char>(_c + ('a' - 'A')) : static_cast<char>(_c);
}

} // namespace ext_lc_detail
} // namespace

ExtensionLowercaseComparison &ExtensionLowercaseComparison::Instance() noexcept
{
    [[clang::no_destroy]] static ExtensionLowercaseComparison inst;
    return inst;
}

std::string ExtensionLowercaseComparison::ProduceFormCLowercase(std::string_view _string)
{
    if( ext_lc_detail::IsPureAscii(_string) ) {
        std::string out(_string.size(), '\0');
        for( size_t i = 0, n = _string.size(); i != n; ++i )
            out[i] = ext_lc_detail::AsciiToLower(static_cast<unsigned char>(_string[i]));
        return out;
    }

    const base::CFStackAllocator allocator;

    CFStringRef original = CFStringCreateWithBytesNoCopy(allocator,
                                                         reinterpret_cast<const UInt8 *>(_string.data()),
                                                         _string.length(),
                                                         kCFStringEncodingUTF8,
                                                         false,
                                                         kCFAllocatorNull);

    if( !original )
        return {};

    CFMutableStringRef mutable_string = CFStringCreateMutableCopy(allocator, 0, original);
    CFRelease(original);
    if( !mutable_string )
        return {};

    CFStringLowercase(mutable_string, nullptr);
    CFStringNormalize(mutable_string, kCFStringNormalizationFormC);

    char utf8[128];
    long used = 0;
    CFStringGetBytes(mutable_string,
                     CFRangeMake(0, CFStringGetLength(mutable_string)),
                     kCFStringEncodingUTF8,
                     0,
                     false,
                     reinterpret_cast<UInt8 *>(utf8),
                     sizeof(utf8) - 1,
                     &used);
    utf8[used] = 0;

    CFRelease(mutable_string);
    return utf8;
}

std::string ExtensionLowercaseComparison::ExtensionToLowercase(std::string_view _extension)
{
    if( ext_lc_detail::IsPureAscii(_extension) )
        return ProduceFormCLowercase(_extension);

    if( _extension.length() > m_MaxLength )
        // we don't cache long extensions
        return ProduceFormCLowercase(_extension);

    const auto lock = std::lock_guard{m_Lock};
    const auto it = m_Data.find(_extension);
    if( it != std::end(m_Data) )
        return it->second;

    auto cl = ProduceFormCLowercase(_extension);
    if( m_Data.size() >= ext_lc_detail::kMaxCacheEntries )
        m_Data.clear();
    m_Data.emplace(_extension, cl);
    return cl;
}

bool ExtensionLowercaseComparison::Equal(std::string_view _filename_ext, std::string_view _compare_to_formc_lc)
{
    if( _filename_ext.empty() )
        return _compare_to_formc_lc.empty();
    if( _compare_to_formc_lc.empty() )
        return _filename_ext.empty();

    if( _filename_ext.size() == _compare_to_formc_lc.size() ) {
        bool all_ascii = true;
        bool equal = true;
        for( size_t i = 0, n = _filename_ext.size(); i != n; ++i ) {
            const auto c = static_cast<unsigned char>(_filename_ext[i]);
            if( c >= 0x80 ) {
                all_ascii = false;
                break;
            }
            if( equal && ext_lc_detail::AsciiToLower(c) != _compare_to_formc_lc[i] )
                equal = false;
        }
        if( all_ascii )
            return equal;
    }
    else if( ext_lc_detail::IsPureAscii(_filename_ext) ) {
        return false;
    }

    if( _filename_ext.length() <= m_MaxLength ) {
        const auto lock = std::lock_guard{m_Lock};
        const auto it = m_Data.find(_filename_ext);
        if( it != std::end(m_Data) )
            return it->second == _compare_to_formc_lc;
        auto cl = ProduceFormCLowercase(_filename_ext);
        const auto equal = cl == _compare_to_formc_lc;
        if( m_Data.size() >= ext_lc_detail::kMaxCacheEntries )
            m_Data.clear();
        m_Data.emplace(_filename_ext, std::move(cl));
        return equal;
    }
    else {
        const auto cl = ProduceFormCLowercase(_filename_ext);
        return cl == _compare_to_formc_lc;
    }
}

ExtensionsLowercaseList::ExtensionsLowercaseList(std::string_view _comma_separated_list)
{
    auto &i = ExtensionLowercaseComparison::Instance();
    StackAllocator alloc;
    std::pmr::vector<std::string> exts{&alloc};
    for( const auto ext : std::views::split(_comma_separated_list, ',') )
        if( const std::string_view trimmed = base::Trim(std::string_view{ext}); !trimmed.empty() )
            exts.emplace_back(trimmed);
    for( const auto &ext : exts ) {
        if( !ext.empty() )
            m_List.emplace(i.ExtensionToLowercase(ext));
    }
}

bool ExtensionsLowercaseList::contains(std::string_view _extension) const noexcept
{
    if( _extension.empty() )
        return false;

    if( _extension.size() <= 64 ) {
        char buf[64];
        bool all_ascii = true;
        for( size_t i = 0, n = _extension.size(); i != n; ++i ) {
            const auto c = static_cast<unsigned char>(_extension[i]);
            if( c >= 0x80 ) {
                all_ascii = false;
                break;
            }
            buf[i] = ext_lc_detail::AsciiToLower(c);
        }
        if( all_ascii )
            return m_List.contains(std::string_view{buf, _extension.size()});
    }

    return m_List.contains(ExtensionLowercaseComparison::Instance().ExtensionToLowercase(_extension));
}

} // namespace nc::utility
