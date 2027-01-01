// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FileMask.h"
#include <nc_ripgrep.h>
#include <Base/CFPtr.h>
#include <Base/CFStackAllocator.h>
#include <Base/algo.h>
#include <algorithm>
#include <optional>
#include <ranges>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/types.h>

namespace nc::utility {

namespace {
namespace file_mask_detail {

enum class NormKind : uint8_t {
    AlreadyNormalized,
    AsciiNeedsLower,
    NonAscii,
};

NormKind ClassifyForNorm(std::string_view _string) noexcept
{
    bool has_upper = false;
    for( const char ch : _string ) {
        const auto c = static_cast<unsigned char>(ch);
        if( c >= 0x80 )
            return NormKind::NonAscii;
        if( c >= 'A' && c <= 'Z' )
            has_upper = true;
    }
    return has_upper ? NormKind::AsciiNeedsLower : NormKind::AlreadyNormalized;
}

char AsciiLower(const unsigned char _c) noexcept
{
    return (_c >= 'A' && _c <= 'Z') ? static_cast<char>(_c + ('a' - 'A')) : static_cast<char>(_c);
}

std::string AsciiLowercaseCopy(std::string_view _s)
{
    std::string out(_s.size(), '\0');
    for( size_t i = 0, n = _s.size(); i != n; ++i )
        out[i] = AsciiLower(static_cast<unsigned char>(_s[i]));
    return out;
}

bool AsciiEqualLower(std::string_view _ascii_name, std::string_view _lower_lit) noexcept
{
    if( _ascii_name.size() != _lower_lit.size() )
        return false;
    for( size_t i = 0, n = _ascii_name.size(); i != n; ++i ) {
        if( AsciiLower(static_cast<unsigned char>(_ascii_name[i])) != _lower_lit[i] )
            return false;
    }
    return true;
}

bool AsciiStartsWithLower(std::string_view _ascii_name, std::string_view _lower_lit) noexcept
{
    if( _ascii_name.size() < _lower_lit.size() )
        return false;
    return AsciiEqualLower(_ascii_name.substr(0, _lower_lit.size()), _lower_lit);
}

bool AsciiEndsWithLower(std::string_view _ascii_name, std::string_view _lower_lit) noexcept
{
    if( _ascii_name.size() < _lower_lit.size() )
        return false;
    return AsciiEqualLower(_ascii_name.substr(_ascii_name.size() - _lower_lit.size()), _lower_lit);
}

bool AsciiContainsLower(std::string_view _ascii_name, std::string_view _lower_lit) noexcept
{
    if( _lower_lit.empty() )
        return true;
    if( _ascii_name.size() < _lower_lit.size() )
        return false;
    const char first = _lower_lit[0];
    const size_t limit = _ascii_name.size() - _lower_lit.size();
    for( size_t i = 0; i <= limit; ++i ) {
        if( AsciiLower(static_cast<unsigned char>(_ascii_name[i])) == first ) {
            bool match = true;
            for( size_t j = 1; j < _lower_lit.size(); ++j ) {
                if( AsciiLower(static_cast<unsigned char>(_ascii_name[i + j])) != _lower_lit[j] ) {
                    match = false;
                    break;
                }
            }
            if( match )
                return true;
        }
    }
    return false;
}

std::string RegexEscape(std::string_view _string_to_escape)
{
    // Do not escape "?" and "*": WildcardToRegex() turns them into wildcard operators afterwards.
    static constexpr std::string_view special = R"(.^$|()[]{}+\)";
    std::string result;
    result.reserve(_string_to_escape.size() * 2);
    for( const char c : _string_to_escape ) {
        if( special.contains(c) )
            result += '\\';
        result += c;
    }
    return result;
}

std::string WildcardToRegex(std::string_view _raw_mask)
{
    std::string s = RegexEscape(_raw_mask);
    s = base::ReplaceAll(s, '*', ".*");
    s = base::ReplaceAll(s, '?', ".");
    return s;
}

} // namespace file_mask_detail
} // namespace

class InplaceFormCLowercaseString
{
public:
    InplaceFormCLowercaseString(std::string_view _string) noexcept;
    [[nodiscard]] std::string_view str() const noexcept;

private:
    char m_Buf[4096]; // strings longer than this will be truncated and possibly not matched.
    std::string_view m_View;
};

InplaceFormCLowercaseString::InplaceFormCLowercaseString(std::string_view _string) noexcept
{
    const auto kind = file_mask_detail::ClassifyForNorm(_string);
    if( kind == file_mask_detail::NormKind::AlreadyNormalized ) {
        m_View = _string; // using the original string! The characters are not copied.
        return;
    }
    if( kind == file_mask_detail::NormKind::AsciiNeedsLower ) {
        const size_t len = std::min(_string.size(), sizeof(m_Buf));
        for( size_t i = 0; i != len; ++i )
            m_Buf[i] = file_mask_detail::AsciiLower(static_cast<unsigned char>(_string[i]));
        m_View = {m_Buf, len};
        return;
    }

    using base::CFPtr;
    const base::CFStackAllocator allocator;

    const auto original =
        CFPtr<CFStringRef>::adopt(CFStringCreateWithBytesNoCopy(allocator,
                                                                reinterpret_cast<const UInt8 *>(_string.data()),
                                                                _string.length(),
                                                                kCFStringEncodingUTF8,
                                                                false,
                                                                kCFAllocatorNull));

    if( !original )
        return;

    const auto mutable_string =
        CFPtr<CFMutableStringRef>::adopt(CFStringCreateMutableCopy(allocator, 0, original.get()));
    if( !mutable_string )
        return;

    CFStringLowercase(mutable_string.get(), nullptr);
    CFStringNormalize(mutable_string.get(), kCFStringNormalizationFormC);

    long characters_used = 0;
    CFStringGetBytes(mutable_string.get(),
                     CFRangeMake(0, CFStringGetLength(mutable_string.get())),
                     kCFStringEncodingUTF8,
                     0,
                     false,
                     reinterpret_cast<UInt8 *>(m_Buf),
                     sizeof(m_Buf),
                     &characters_used);
    m_View = {m_Buf, static_cast<size_t>(characters_used)};
}

std::string_view InplaceFormCLowercaseString::str() const noexcept
{
    return m_View;
}

std::string FileMask::ProduceFormCLowercase(std::string_view _string)
{
    const auto kind = file_mask_detail::ClassifyForNorm(_string);
    if( kind == file_mask_detail::NormKind::AlreadyNormalized )
        return std::string{_string};
    if( kind == file_mask_detail::NormKind::AsciiNeedsLower )
        return file_mask_detail::AsciiLowercaseCopy(_string);

    const base::CFStackAllocator allocator;

    CFStringRef original = CFStringCreateWithBytesNoCopy(allocator,
                                                         reinterpret_cast<const UInt8 *>(_string.data()),
                                                         _string.length(),
                                                         kCFStringEncodingUTF8,
                                                         false,
                                                         kCFAllocatorNull);

    if( !original )
        return "";

    CFMutableStringRef mutable_string = CFStringCreateMutableCopy(allocator, 0, original);
    CFRelease(original);
    if( !mutable_string )
        return "";

    CFStringLowercase(mutable_string, nullptr);
    CFStringNormalize(mutable_string, kCFStringNormalizationFormC);

    char utf8[MAXPATHLEN];
    long used = 0;
    CFStringGetBytes(mutable_string,
                     CFRangeMake(0, CFStringGetLength(mutable_string)),
                     kCFStringEncodingUTF8,
                     0,
                     false,
                     reinterpret_cast<UInt8 *>(utf8),
                     MAXPATHLEN - 1,
                     &used);
    utf8[used] = 0;

    CFRelease(mutable_string);
    return utf8;
}

FileMask::FileMask() noexcept = default;

static std::shared_ptr<const nc_rg_regex> CompileFullRegex(std::string_view _pattern)
{
    nc_rg_regex_t *const raw = nc_rg_regex_compile_full(_pattern.data(), _pattern.size());
    if( raw == nullptr )
        return nullptr;
    return {raw, [](const nc_rg_regex *_re) noexcept { nc_rg_regex_free(const_cast<nc_rg_regex_t *>(_re)); }};
}

FileMask::FileMask(const std::string_view _mask, const Type _type) : m_Mask(_mask)
{
    if( _mask.empty() )
        return;

    if( _type == Type::Mask ) {
        for( const auto mask_part : std::views::split(_mask, ',') ) {
            const std::string_view raw = base::Trim(std::string_view{mask_part});
            if( raw.empty() )
                continue;

            bool ascii_simple = true;
            for( const char ch : raw ) {
                const auto c = static_cast<unsigned char>(ch);
                if( c >= 0x80 || c == '?' || c == '\n' ) {
                    ascii_simple = false;
                    break;
                }
            }

            if( ascii_simple ) {
                size_t lead_stars = 0;
                while( lead_stars < raw.size() && raw[lead_stars] == '*' )
                    ++lead_stars;

                if( lead_stars == raw.size() ) {
                    m_Masks.emplace_back(MatchAll{});
                    continue;
                }

                size_t trail_stars = 0;
                while( trail_stars < raw.size() && raw[raw.size() - 1 - trail_stars] == '*' )
                    ++trail_stars;

                const std::string_view core = raw.substr(lead_stars, raw.size() - lead_stars - trail_stars);
                if( !core.contains('*') ) {
                    std::string lower = file_mask_detail::AsciiLowercaseCopy(core);
                    if( lead_stars > 0 && trail_stars > 0 )
                        m_Masks.emplace_back(SubstringMask{std::move(lower)});
                    else if( lead_stars > 0 )
                        m_Masks.emplace_back(SuffixMask{std::move(lower)});
                    else if( trail_stars > 0 )
                        m_Masks.emplace_back(PrefixMask{std::move(lower)});
                    else
                        m_Masks.emplace_back(ExactMask{std::move(lower)});
                    continue;
                }
            }

            const std::string regex_str = file_mask_detail::WildcardToRegex(raw);
            const std::string normalized = ProduceFormCLowercase(regex_str);
            if( auto regex = CompileFullRegex(normalized) )
                m_Masks.emplace_back(std::move(regex));
        }
    }

    if( _type == Type::RegEx ) {
        const std::string normalized = ProduceFormCLowercase(_mask);
        if( auto regex = CompileFullRegex(normalized) )
            m_Masks.emplace_back(std::move(regex));
    }
}

bool FileMask::Validate(const std::string_view _mask, const Type _type)
{
    if( _type == Type::RegEx ) {
        const std::string normalized = ProduceFormCLowercase(_mask);
        return CompileFullRegex(normalized) != nullptr;
    }
    return true;
}

bool FileMask::MatchName(std::string_view _name) const noexcept
{
    if( m_Masks.empty() || _name.empty() )
        return false;

    bool has_non_ascii = false;
    bool has_newline = false;
    for( const char ch : _name ) {
        const auto c = static_cast<unsigned char>(ch);
        if( c >= 0x80 ) {
            has_non_ascii = true;
            break;
        }
        if( c == '\n' )
            has_newline = true;
    }

    std::optional<InplaceFormCLowercaseString> normalized_name;
    const auto get_normalized = [&]() noexcept -> std::string_view {
        if( !normalized_name )
            normalized_name.emplace(_name);
        return normalized_name->str();
    };

    for( const auto &m : m_Masks ) {
        if( std::holds_alternative<MatchAll>(m) ) {
            if( has_non_ascii ? (_name.find('\n') == std::string_view::npos) : !has_newline )
                return true;
        }
        else if( const auto *const suffix = std::get_if<SuffixMask>(&m) ) {
            if( !has_non_ascii ) {
                if( !has_newline && file_mask_detail::AsciiEndsWithLower(_name, suffix->literal) )
                    return true;
            }
            else {
                const std::string_view norm = get_normalized();
                if( norm.find('\n') == std::string_view::npos && norm.ends_with(suffix->literal) )
                    return true;
            }
        }
        else if( const auto *const prefix = std::get_if<PrefixMask>(&m) ) {
            if( !has_non_ascii ) {
                if( !has_newline && file_mask_detail::AsciiStartsWithLower(_name, prefix->literal) )
                    return true;
            }
            else {
                const std::string_view norm = get_normalized();
                if( norm.find('\n') == std::string_view::npos && norm.starts_with(prefix->literal) )
                    return true;
            }
        }
        else if( const auto *const substr = std::get_if<SubstringMask>(&m) ) {
            if( !has_non_ascii ) {
                if( !has_newline && file_mask_detail::AsciiContainsLower(_name, substr->literal) )
                    return true;
            }
            else {
                const std::string_view norm = get_normalized();
                if( norm.find('\n') == std::string_view::npos && norm.find(substr->literal) != std::string_view::npos )
                    return true;
            }
        }
        else if( const auto *const exact = std::get_if<ExactMask>(&m) ) {
            if( !has_non_ascii ) {
                if( !has_newline && file_mask_detail::AsciiEqualLower(_name, exact->literal) )
                    return true;
            }
            else {
                const std::string_view norm = get_normalized();
                if( norm == exact->literal )
                    return true;
            }
        }
        else if( const auto *const re = std::get_if<std::shared_ptr<const nc_rg_regex>>(&m) ) {
            const std::string_view norm = get_normalized();
            if( nc_rg_regex_is_match(re->get(), norm.data(), norm.size()) )
                return true;
        }
    }
    return false;
}

bool FileMask::IsWildCard(const std::string &_mask)
{
    return std::ranges::any_of(_mask, [](char c) { return c == '*' || c == '?'; });
}

static std::string ToWildCard(const std::string &_mask, const bool _for_extension)
{
    if( _mask.empty() )
        return "";

    std::vector<std::string> sub_masks;
    for( const auto mask : std::views::split(std::string_view{_mask}, ',') )
        if( const auto trimmed = base::Trim(std::string_view{mask}); !trimmed.empty() )
            sub_masks.emplace_back(trimmed);

    std::string result;
    for( auto &s : sub_masks ) {
        if( FileMask::IsWildCard(s) ) {
            // just use this part as it is
            if( !result.empty() )
                result += ", ";
            result += s;
        }
        else if( !s.empty() ) {

            if( !result.empty() )
                result += ", ";

            if( _for_extension ) {
                // currently simply append "*." prefix and "*" suffix
                result += '*';
                if( s[0] != '.' )
                    result += '.';
                result += s;
            }
            else {
                // currently simply append "*" prefix and "*" suffix
                result += '*';
                result += s;
                result += '*';
            }
        }
    }
    return result;
}

std::string FileMask::ToExtensionWildCard(const std::string &_mask)
{
    return ToWildCard(_mask, true);
}

std::string FileMask::ToFilenameWildCard(const std::string &_mask)
{
    return ToWildCard(_mask, false);
}

const std::string &FileMask::Mask() const noexcept
{
    return m_Mask;
}

bool FileMask::IsEmpty() const noexcept
{
    return m_Masks.empty();
}

bool FileMask::IsMatchAll() const noexcept
{
    return std::ranges::any_of(m_Masks,
                               [](const ExtFilter &_f) noexcept { return std::holds_alternative<MatchAll>(_f); });
}

bool FileMask::operator==(const FileMask &_rhs) const noexcept
{
    return m_Mask == _rhs.m_Mask;
}

bool FileMask::operator!=(const FileMask &_rhs) const noexcept
{
    return !(*this == _rhs);
}

} // namespace nc::utility
