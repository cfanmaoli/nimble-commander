// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <Utility/Pinyin.h>
#include <algorithm>
#include <cctype>
#include <ranges>
#include <unordered_map>

namespace nc::utility {

namespace {

constexpr size_t g_MaxCompactCacheEntries = 8192;
constexpr size_t g_MaxPreservingCacheEntries = 4096;

bool BuildCompactInitials(NSString *_text, PinyinInitials &_out) noexcept
{
    _out.text.clear();
    _out.sources.clear();
    if( _text == nil )
        return false;

    bool any_ideograph = false;
    const NSUInteger len = _text.length;
    NSUInteger idx = 0;
    while( idx < len ) {
        const unichar c = [_text characterAtIndex:idx];
        if( !IsIdeograph(static_cast<char16_t>(c)) ) {
            if( (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ) {
                _out.text += static_cast<char>(std::tolower(static_cast<int>(c)));
                _out.sources.push_back(static_cast<unsigned>(idx));
            }
            ++idx;
            continue;
        }

        NSUInteger end = idx;
        while( end < len && IsIdeograph(static_cast<char16_t>([_text characterAtIndex:end])) )
            ++end;
        const NSUInteger run_len = end - idx;

        NSString *const run = [_text substringWithRange:NSMakeRange(idx, run_len)];
        NSMutableString *const latin = [run mutableCopy];
        const bool transliterated =
            CFStringTransform((__bridge CFMutableStringRef)latin, nullptr, kCFStringTransformToLatin, false) &&
            CFStringTransform(
                (__bridge CFMutableStringRef)latin, nullptr, kCFStringTransformStripCombiningMarks, false);
        if( transliterated ) {
            any_ideograph = true;
            NSArray<NSString *> *const syllables = [[latin lowercaseString] componentsSeparatedByString:@" "];
            for( NSUInteger i = 0; i < syllables.count; ++i ) {
                NSString *const syllable = syllables[i];
                if( syllable.length == 0 )
                    continue;
                const unichar first = [syllable characterAtIndex:0];
                if( first >= 'a' && first <= 'z' ) {
                    _out.text += static_cast<char>(first);
                    _out.sources.push_back(static_cast<unsigned>(idx + std::min(i, run_len - 1)));
                }
            }
        }
        idx = end;
    }
    return any_ideograph;
}

} // namespace

bool IsAsciiLetters(std::string_view _text) noexcept
{
    if( _text.empty() )
        return false;
    return std::ranges::all_of(_text, [](char _c) { return (_c >= 'a' && _c <= 'z') || (_c >= 'A' && _c <= 'Z'); });
}

bool IsAsciiLetters(NSString *_text) noexcept
{
    if( _text == nil || _text.length == 0 )
        return false;
    const NSUInteger len = _text.length;
    for( NSUInteger i = 0; i < len; ++i ) {
        const unichar c = [_text characterAtIndex:i];
        if( !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) )
            return false;
    }
    return true;
}

bool IsPinyinQuery(std::u16string_view _folded) noexcept
{
    if( _folded.empty() )
        return false;
    bool has_ascii_letter = false;
    for( const char16_t c : _folded ) {
        if( c >= 0x80 )
            return false;
        if( c >= u'a' && c <= u'z' )
            has_ascii_letter = true;
    }
    return has_ascii_letter;
}

std::u16string PinyinInitialsPreservingNonIdeographs(std::u16string_view _folded)
{
    if( !std::ranges::any_of(_folded, IsIdeograph) )
        return {};

    [[clang::no_destroy]] static thread_local std::unordered_map<std::u16string, std::u16string> cache;
    std::u16string key{_folded};
    if( const auto it = cache.find(key); it != cache.end() )
        return it->second;
    if( cache.size() >= g_MaxPreservingCacheEntries )
        cache.clear();

    std::u16string out;
    out.reserve(_folded.size());
    bool any_transliterated = false;

    const size_t len = _folded.size();
    size_t idx = 0;
    while( idx < len ) {
        if( !IsIdeograph(_folded[idx]) ) {
            out.push_back(_folded[idx]);
            ++idx;
            continue;
        }

        size_t end = idx;
        while( end < len && IsIdeograph(_folded[end]) )
            ++end;

        NSString *const run = [NSString stringWithCharacters:reinterpret_cast<const unichar *>(_folded.data() + idx)
                                                      length:end - idx];
        NSMutableString *const latin = [run mutableCopy];
        const bool ok =
            CFStringTransform((__bridge CFMutableStringRef)latin, nullptr, kCFStringTransformToLatin, false) &&
            CFStringTransform(
                (__bridge CFMutableStringRef)latin, nullptr, kCFStringTransformStripCombiningMarks, false);
        if( ok ) {
            NSArray<NSString *> *const syllables = [[latin lowercaseString] componentsSeparatedByString:@" "];
            for( NSString *syllable in syllables ) {
                if( syllable.length == 0 )
                    continue;
                const unichar first = [syllable characterAtIndex:0];
                if( first >= 'a' && first <= 'z' ) {
                    out.push_back(static_cast<char16_t>(first));
                    any_transliterated = true;
                }
            }
        }
        idx = end;
    }

    if( !any_transliterated )
        out.clear();
    cache.emplace(std::move(key), out);
    return out;
}

const PinyinInitials &PinyinInitialsWithSources(NSString *_text) noexcept
{
    [[clang::no_destroy]] static thread_local std::unordered_map<std::string, PinyinInitials> cache;
    const char *const utf8 = _text != nil ? _text.UTF8String : nullptr;
    std::string key = utf8 != nullptr ? utf8 : "";
    if( const auto it = cache.find(key); it != cache.end() )
        return it->second;
    if( cache.size() >= g_MaxCompactCacheEntries )
        cache.clear();
    PinyinInitials value;
    if( !BuildCompactInitials(_text, value) )
        value = PinyinInitials{};
    return cache.emplace(std::move(key), std::move(value)).first->second;
}

std::string PinyinInitialsForText(NSString *_text) noexcept
{
    return PinyinInitialsWithSources(_text).text;
}

} // namespace nc::utility
