// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <Utility/Pinyin.h>
#include <Base/UnorderedUtil.h>
#include <ankerl/unordered_dense.h>
#include <algorithm>
#include <cctype>
#include <list>
#include <ranges>
#include <string_view>

namespace nc::utility {

namespace {

constexpr size_t g_MaxCompactCacheEntries = 32768;
constexpr size_t g_MaxPreservingCacheEntries = 8192;
constexpr size_t g_MaxRunCacheEntries = 65536;

// Bounded LRU cache whose stored values live inside std::list nodes, so references returned
// to callers (e.g. PinyinInitialsWithSources) remain stable across subsequent insertions/evictions.
template <typename Key, typename Value, typename Hash = std::hash<Key>, typename Equal = std::equal_to<Key>>
class ThreadLocalLRU
{
public:
    explicit ThreadLocalLRU(size_t _cap) : m_Cap(_cap) {}

    template <typename LookupKey>
    const Value *Find(const LookupKey &_key) noexcept
    {
        const auto it = m_Index.find(_key);
        if( it == m_Index.end() )
            return nullptr;
        m_Entries.splice(m_Entries.begin(), m_Entries, it->second);
        return &it->second->second;
    }

    const Value &Put(Key _key, Value _value) noexcept
    {
        if( const auto it = m_Index.find(_key); it != m_Index.end() ) {
            it->second->second = std::move(_value);
            m_Entries.splice(m_Entries.begin(), m_Entries, it->second);
            return it->second->second;
        }
        if( m_Entries.size() >= m_Cap ) {
            auto last = std::prev(m_Entries.end());
            m_Index.erase(last->first);
            m_Entries.erase(last);
        }
        m_Entries.emplace_front(std::move(_key), std::move(_value));
        m_Index.emplace(m_Entries.front().first, m_Entries.begin());
        return m_Entries.front().second;
    }

private:
    using ListT = std::list<std::pair<Key, Value>>;
    using IterT = typename ListT::iterator;
    size_t m_Cap;
    ListT m_Entries;
    ankerl::unordered_dense::map<Key, IterT, Hash, Equal> m_Index;
};

struct U16StringHashEqual {
    using is_transparent = void;
    size_t operator()(std::u16string_view _sv) const noexcept { return std::hash<std::u16string_view>{}(_sv); }
    size_t operator()(const std::u16string &_s) const noexcept { return std::hash<std::u16string_view>{}(_s); }
    bool operator()(std::u16string_view _a, std::u16string_view _b) const noexcept { return _a == _b; }
};

bool HasIdeograph(NSString *_text) noexcept
{
    if( _text == nil )
        return false;
    const NSUInteger len = _text.length;
    if( len == 0 )
        return false;
    const CFStringRef cf = (__bridge CFStringRef)_text;
    if( const UniChar *const ptr = CFStringGetCharactersPtr(cf) ) {
        for( NSUInteger i = 0; i < len; ++i ) {
            if( IsIdeograph(static_cast<char16_t>(ptr[i])) )
                return true;
        }
        return false;
    }
    UniChar buf[128];
    for( NSUInteger pos = 0; pos < len; pos += 128 ) {
        const NSUInteger chunk = std::min<NSUInteger>(128, len - pos);
        CFStringGetCharacters(cf, CFRangeMake(static_cast<CFIndex>(pos), static_cast<CFIndex>(chunk)), buf);
        for( NSUInteger i = 0; i < chunk; ++i ) {
            if( IsIdeograph(static_cast<char16_t>(buf[i])) )
                return true;
        }
    }
    return false;
}

const std::string &TransliterateIdeographRunInitials(const char16_t *_data, size_t _len) noexcept
{
    [[clang::no_destroy]] static thread_local ThreadLocalLRU<std::u16string,
                                                             std::string,
                                                             U16StringHashEqual,
                                                             U16StringHashEqual> run_cache{g_MaxRunCacheEntries};
    const std::u16string_view run_sv{_data, _len};
    if( const std::string *const hit = run_cache.Find(run_sv) )
        return *hit;

    std::string initials;
    NSString *const run = [NSString stringWithCharacters:reinterpret_cast<const unichar *>(_data) length:_len];
    NSMutableString *const latin = [run mutableCopy];
    const bool ok =
        CFStringTransform((__bridge CFMutableStringRef)latin, nullptr, kCFStringTransformToLatin, false) &&
        CFStringTransform((__bridge CFMutableStringRef)latin, nullptr, kCFStringTransformStripCombiningMarks, false);
    if( ok ) {
        const NSUInteger latin_len = latin.length;
        initials.reserve(std::min<size_t>(_len, latin_len));
        bool at_word_start = true;
        for( NSUInteger i = 0; i < latin_len; ++i ) {
            unichar ch = [latin characterAtIndex:i];
            if( ch == ' ' ) {
                at_word_start = true;
                continue;
            }
            if( at_word_start ) {
                if( ch >= 'A' && ch <= 'Z' )
                    ch = static_cast<unichar>(ch + ('a' - 'A'));
                if( ch >= 'a' && ch <= 'z' )
                    initials.push_back(static_cast<char>(ch));
                at_word_start = false;
            }
        }
    }
    return run_cache.Put(std::u16string{run_sv}, std::move(initials));
}

bool BuildCompactInitials(NSString *_text, PinyinInitials &_out) noexcept
{
    _out.text.clear();
    _out.sources.clear();
    if( _text == nil )
        return false;

    const NSUInteger len = _text.length;
    if( len == 0 )
        return false;

    std::u16string buf;
    const char16_t *chars = nullptr;
    const CFStringRef cf = (__bridge CFStringRef)_text;
    if( const UniChar *const ptr = CFStringGetCharactersPtr(cf) ) {
        chars = reinterpret_cast<const char16_t *>(ptr);
    }
    else {
        buf.resize(len);
        CFStringGetCharacters(cf, CFRangeMake(0, static_cast<CFIndex>(len)), reinterpret_cast<UniChar *>(buf.data()));
        chars = buf.data();
    }

    bool any_ideograph = false;
    size_t idx = 0;
    while( idx < len ) {
        const char16_t c = chars[idx];
        if( !IsIdeograph(c) ) {
            if( (c >= u'a' && c <= u'z') || (c >= u'A' && c <= u'Z') ) {
                _out.text += static_cast<char>(std::tolower(static_cast<int>(c)));
                _out.sources.push_back(static_cast<unsigned>(idx));
            }
            ++idx;
            continue;
        }

        size_t end = idx;
        while( end < len && IsIdeograph(chars[end]) )
            ++end;
        const size_t run_len = end - idx;
        const std::string &run_initials = TransliterateIdeographRunInitials(chars + idx, run_len);
        if( !run_initials.empty() ) {
            any_ideograph = true;
            for( size_t i = 0; i < run_initials.size(); ++i ) {
                _out.text += run_initials[i];
                _out.sources.push_back(static_cast<unsigned>(idx + std::min(i, run_len - 1)));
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
        if( (c < 'a' || c > 'z') && (c < 'A' || c > 'Z') )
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

    [[clang::no_destroy]] static thread_local ThreadLocalLRU<std::u16string,
                                                             std::u16string,
                                                             U16StringHashEqual,
                                                             U16StringHashEqual> cache{g_MaxPreservingCacheEntries};
    if( const std::u16string *const hit = cache.Find(_folded) )
        return *hit;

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

        const std::string &run_initials = TransliterateIdeographRunInitials(_folded.data() + idx, end - idx);
        for( const char ch : run_initials ) {
            out.push_back(static_cast<char16_t>(ch));
            any_transliterated = true;
        }
        idx = end;
    }

    if( !any_transliterated )
        out.clear();
    return cache.Put(std::u16string{_folded}, std::move(out));
}

const PinyinInitials &PinyinInitialsWithSources(NSString *_text) noexcept
{
    [[clang::no_destroy]] static const PinyinInitials empty{};
    if( _text == nil || _text.length == 0 || !HasIdeograph(_text) )
        return empty;

    [[clang::no_destroy]] static thread_local ThreadLocalLRU<std::string,
                                                             PinyinInitials,
                                                             UnorderedStringHashEqual,
                                                             UnorderedStringHashEqual> cache{g_MaxCompactCacheEntries};
    const char *const utf8 = _text.UTF8String;
    if( utf8 == nullptr )
        return empty;
    const std::string_view key_sv{utf8};
    if( const PinyinInitials *const hit = cache.Find(key_sv) )
        return *hit;

    PinyinInitials value;
    if( !BuildCompactInitials(_text, value) )
        return empty;
    return cache.Put(std::string{key_sv}, std::move(value));
}

std::string PinyinInitialsForText(NSString *_text) noexcept
{
    return PinyinInitialsWithSources(_text).text;
}

} // namespace nc::utility
