// Copyright (C) 2017-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelDataFilter.h"
#include <Base/CFPtr.h>
#include <Base/CFStackAllocator.h>
#include <Utility/Pinyin.h>
#include <Utility/StringExtras.h>
#include <VFS/VFS.h>
#include <algorithm>
#include <array>
#include <cctype>
#include <memory_resource>
#include <nc_ripgrep.h>
#include <string>
#include <unordered_map>
#include <vector>

namespace nc::panel::data {

static_assert(sizeof(TextualFilter) == 10);
static_assert(sizeof(HardFilter) == 11);

bool TextualFilter::operator==(const TextualFilter &_r) const noexcept
{
    if( type != _r.type )
        return false;

    if( text == nil && _r.text != nil )
        return false;

    if( text != nil && _r.text == nil )
        return false;

    if( text == nil && _r.text == nil )
        return true;

    return [text isEqualToString:_r.text]; // no decomposion here
}

bool TextualFilter::operator!=(const TextualFilter &_r) const noexcept
{
    return !(*this == _r);
}

TextualFilter::Where TextualFilter::WhereFromInt(int _v) noexcept
{
    if( _v >= 0 && _v <= Regex )
        return Where(_v);
    return Anywhere;
}

TextualFilter TextualFilter::NoFilter() noexcept
{
    TextualFilter filter;
    filter.type = Anywhere;
    filter.text = nil;
    filter.ignore_dot_dot = true;
    return filter;
}

bool TextualFilter::IsValidItem(const VFSListingItem &_item) const
{
    QuickSearchHighlight hl;
    return IsValidItem(_item, hl);
}

static bool FuzzySearchSatisfiable(CFStringRef _hay,
                                   size_t _hay_len,
                                   size_t _hay_start,
                                   NSString *_needle,
                                   size_t _needle_start) noexcept
{
    const base::CFStackAllocator alloc;
    const auto needle_len = _needle.length;

    size_t pos = _hay_start;
    for( size_t idx = _needle_start; idx < needle_len; ++idx ) {
        const UniChar c = [_needle characterAtIndex:idx];
        const auto cs =
            base::CFPtr<CFStringRef>::adopt(CFStringCreateWithCharactersNoCopy(alloc, &c, 1, kCFAllocatorNull));
        CFRange result = {.location = 0, .length = 0};
        const bool found = CFStringFindWithOptions(
            _hay, cs.get(), CFRangeMake(pos, _hay_len - pos), kCFCompareCaseInsensitive, &result);
        if( !found )
            return false; // cannot be satisfied - filename doesn't contain a sparse sequence of chars from text
        pos = result.location + 1;
    }
    return true;
}

std::optional<QuickSearchHighlight> FuzzySearch(NSString *_filename, NSString *_text) noexcept
{
    assert(_filename != nil);
    assert(_text != nil);

    const base::CFPtr<CFStringRef> cf_filename =
        base::CFPtr<CFStringRef>::adopt(static_cast<CFStringRef>(CFBridgingRetain(_filename)));

    const auto filename_len = _filename.length;

    // 1st - check satisfiability in general
    if( !FuzzySearchSatisfiable(cf_filename.get(), filename_len, 0, _text, 0) )
        return {};

    // 2nd - now start to greadily look for longest substrings - O(n^2)
    std::array<char, 16384> mem_buffer;
    std::pmr::monotonic_buffer_resource mem_resource(mem_buffer.data(), mem_buffer.size());
    std::pmr::vector<QuickSearchHighlight::Range> found(&mem_resource);
    unsigned long filename_pos = 0;
    NSString *text = _text;
    while( true ) {
        const size_t text_length = text.length;
        if( text_length == 0 ) {
            break; // done.
        }

        for( size_t length = text_length; true; --length ) {
            if( length == 0 ) {
                return {}; // invalid case?
            }

            const NSRange result = [_filename rangeOfString:[text substringToIndex:length]
                                                    options:NSCaseInsensitiveSearch
                                                      range:NSMakeRange(filename_pos, filename_len - filename_pos)];
            if( result.length == 0 ) {
                continue; // cannot found a substring this long
            }

            // found one, check that the whole criterion is still satisfiable
            if( !FuzzySearchSatisfiable(
                    cf_filename.get(), filename_len, result.location + result.length, text, length) ) {
                continue; // too greedy - the rest of the criterion is not satisfiable
            }

            // ok, seems legit, memorize and carry on with the leftovers
            found.push_back({.offset = result.location, .length = result.length});
            filename_pos = result.location + result.length;
            text = [text substringFromIndex:result.length];
            break;
        }
    }

    return QuickSearchHighlight({found.data(), found.size()}); // might discard some results here
}

namespace {

// Ideographs are the only thing transliteration can contribute; scanning UTF-16 directly avoids
// false positives on European/Cyrillic/Emoji names (which contain bytes >= 0x80 but no ideographs).
bool MayHaveIdeographs(NSString *_name) noexcept
{
    if( _name == nil )
        return false;
    const NSUInteger len = _name.length;
    if( len == 0 )
        return false;
    const CFStringRef cf = (__bridge CFStringRef)_name;
    if( const UniChar *const ptr = CFStringGetCharactersPtr(cf) ) {
        for( NSUInteger i = 0; i < len; ++i ) {
            if( nc::utility::IsIdeograph(static_cast<char16_t>(ptr[i])) )
                return true;
        }
        return false;
    }
    UniChar buf[128];
    for( NSUInteger pos = 0; pos < len; pos += 128 ) {
        const NSUInteger chunk = std::min<NSUInteger>(128, len - pos);
        CFStringGetCharacters(cf, CFRangeMake(static_cast<CFIndex>(pos), static_cast<CFIndex>(chunk)), buf);
        for( NSUInteger i = 0; i < chunk; ++i ) {
            if( nc::utility::IsIdeograph(static_cast<char16_t>(buf[i])) )
                return true;
        }
    }
    return false;
}

std::optional<QuickSearchHighlight> PinyinInitialsSearchWithLowerNeedle(NSString *_name,
                                                                        std::string_view _lower_needle,
                                                                        TextualFilter::Where _type) noexcept
{
    if( _lower_needle.empty() )
        return std::nullopt;
    const nc::utility::PinyinInitials &initials = nc::utility::PinyinInitialsWithSources(_name);
    if( initials.text.empty() )
        return std::nullopt;

    size_t begin = std::string::npos;
    if( _type == TextualFilter::Where::Fuzzy ) {
        size_t pos = 0;
        for( const char c : _lower_needle ) {
            const size_t found = initials.text.find(c, pos);
            if( found == std::string::npos )
                return std::nullopt;
            if( begin == std::string::npos )
                begin = found;
            pos = found + 1;
        }
        if( begin == std::string::npos )
            return std::nullopt;
        const size_t last = pos - 1;
        QuickSearchHighlight::Range range{.offset = initials.sources[begin],
                                          .length = initials.sources[last] + 1 - initials.sources[begin]};
        return QuickSearchHighlight({&range, 1});
    }

    if( _type == TextualFilter::Where::Beginning || _type == TextualFilter::Where::BeginningOrEnding ) {
        if( initials.text.starts_with(_lower_needle) )
            begin = 0;
    }
    if( begin == std::string::npos &&
        (_type == TextualFilter::Where::Ending || _type == TextualFilter::Where::BeginningOrEnding) ) {
        if( initials.text.size() >= _lower_needle.size() && initials.text.ends_with(_lower_needle) )
            begin = initials.text.size() - _lower_needle.size();
    }
    if( begin == std::string::npos && _type == TextualFilter::Where::Anywhere )
        begin = initials.text.find(_lower_needle);

    if( begin == std::string::npos )
        return std::nullopt;

    QuickSearchHighlight::Range range{.offset = initials.sources[begin],
                                      .length = initials.sources[begin + _lower_needle.size() - 1] + 1 -
                                                initials.sources[begin]};
    return QuickSearchHighlight({&range, 1});
}

} // namespace

std::string PinyinInitialsForName(NSString *_name) noexcept
{
    return nc::utility::PinyinInitialsForText(_name);
}

std::optional<QuickSearchHighlight>
PinyinInitialsSearch(NSString *_name, NSString *_text, TextualFilter::Where _type) noexcept
{
    if( !nc::utility::IsAsciiLetters(_text) )
        return std::nullopt;

    const char *const needle_utf8 = _text.UTF8String;
    if( needle_utf8 == nullptr )
        return std::nullopt;
    std::string needle{needle_utf8};
    std::ranges::transform(
        needle, needle.begin(), [](unsigned char _c) { return static_cast<char>(std::tolower(_c)); });

    return PinyinInitialsSearchWithLowerNeedle(_name, needle, _type);
}

namespace {

struct CompiledRegex {
    std::shared_ptr<const nc_rg_regex> expression; // null when the pattern doesn't compile (yet)
};

// Patterns would be recompiled on every keystroke otherwise - and the filter walks the whole listing.
CompiledRegex &CachedRegex(NSString *_pattern) noexcept
{
    [[clang::no_destroy]] static thread_local std::unordered_map<std::string, CompiledRegex> cache;
    const char *const utf8 = _pattern.UTF8String;
    std::string key = utf8 != nullptr ? utf8 : "";
    if( const auto it = cache.find(key); it != cache.end() )
        return it->second;
    if( cache.size() >= 2048 )
        cache.clear();
    CompiledRegex value;
    if( nc_rg_regex_t *const raw = nc_rg_regex_compile(key.data(), key.size(), false) ) {
        value.expression = std::shared_ptr<const nc_rg_regex>{
            raw, [](const nc_rg_regex *_re) noexcept { nc_rg_regex_free(const_cast<nc_rg_regex_t *>(_re)); }};
    }
    return cache.emplace(std::move(key), std::move(value)).first->second;
}

bool IsPureAscii(std::string_view _sv) noexcept
{
    for( const char ch : _sv ) {
        if( static_cast<unsigned char>(ch) >= 0x80U )
            return false;
    }
    return true;
}

inline unsigned char AsciiLower(unsigned char _c) noexcept
{
    return (static_cast<unsigned>(_c - 'A') <= ('Z' - 'A')) ? static_cast<unsigned char>(_c | 0x20U) : _c;
}

bool TryExtractPureAsciiNeedle(NSString *_text, char *_out_buf, size_t _cap, size_t &_out_len) noexcept
{
    const NSUInteger utf16_len = _text.length;
    if( utf16_len == 0 || utf16_len >= _cap )
        return false;
    if( const char *cptr = CFStringGetCStringPtr((__bridge CFStringRef)_text, kCFStringEncodingASCII) ) {
        for( NSUInteger i = 0; i != utf16_len; ++i ) {
            const auto b = static_cast<unsigned char>(cptr[i]);
            if( b >= 0x80U )
                return false;
            _out_buf[i] = static_cast<char>(AsciiLower(b));
        }
        _out_len = utf16_len;
        return true;
    }
    NSUInteger used = 0;
    if( ![_text getBytes:_out_buf
                 maxLength:_cap
                usedLength:&used
                  encoding:NSASCIIStringEncoding
                   options:0
                     range:NSMakeRange(0, utf16_len)
            remainingRange:nullptr] ||
        used != utf16_len ) {
        return false;
    }
    for( size_t i = 0; i != used; ++i )
        _out_buf[i] = static_cast<char>(AsciiLower(static_cast<unsigned char>(_out_buf[i])));
    _out_len = used;
    return true;
}

bool AsciiEqualsLowered(std::string_view _hay, std::string_view _lower_needle) noexcept
{
    if( _hay.size() < _lower_needle.size() )
        return false;
    for( size_t i = 0; i != _lower_needle.size(); ++i ) {
        if( AsciiLower(static_cast<unsigned char>(_hay[i])) != static_cast<unsigned char>(_lower_needle[i]) )
            return false;
    }
    return true;
}

size_t AsciiFindLowered(std::string_view _hay, std::string_view _lower_needle) noexcept
{
    if( _hay.size() < _lower_needle.size() )
        return std::string_view::npos;
    const unsigned char first = static_cast<unsigned char>(_lower_needle[0]);
    const size_t last = _hay.size() - _lower_needle.size();
    const std::string_view needle_tail = _lower_needle.substr(1);
    for( size_t i = 0; i <= last; ++i ) {
        if( AsciiLower(static_cast<unsigned char>(_hay[i])) == first &&
            AsciiEqualsLowered(_hay.substr(i + 1, needle_tail.size()), needle_tail) ) {
            return i;
        }
    }
    return std::string_view::npos;
}

bool AsciiFuzzySatisfiable(std::string_view _hay,
                           size_t _hay_start,
                           std::string_view _lower_needle,
                           size_t _needle_start) noexcept
{
    size_t pos = _hay_start;
    const size_t hay_len = _hay.size();
    const size_t needle_len = _lower_needle.size();
    for( size_t idx = _needle_start; idx < needle_len; ++idx ) {
        const unsigned char target = static_cast<unsigned char>(_lower_needle[idx]);
        while( pos < hay_len && AsciiLower(static_cast<unsigned char>(_hay[pos])) != target )
            ++pos;
        if( pos >= hay_len )
            return false;
        ++pos;
    }
    return true;
}

std::optional<QuickSearchHighlight> AsciiFuzzySearch(std::string_view _hay, std::string_view _lower_needle) noexcept
{
    if( !AsciiFuzzySatisfiable(_hay, 0, _lower_needle, 0) )
        return std::nullopt;

    std::array<QuickSearchHighlight::Range, QuickSearchHighlight::max_len> ranges;
    size_t range_count = 0;
    size_t hay_pos = 0;
    std::string_view rem = _lower_needle;

    while( !rem.empty() ) {
        bool matched_step = false;
        for( size_t length = rem.size(); length > 0; --length ) {
            const size_t rel = AsciiFindLowered(_hay.substr(hay_pos), rem.substr(0, length));
            if( rel == std::string_view::npos )
                continue;
            const size_t abs_pos = hay_pos + rel;
            if( !AsciiFuzzySatisfiable(_hay, abs_pos + length, rem, length) )
                continue;
            if( range_count < ranges.size() )
                ranges[range_count++] = {.offset = abs_pos, .length = length};
            hay_pos = abs_pos + length;
            rem.remove_prefix(length);
            matched_step = true;
            break;
        }
        if( !matched_step )
            return std::nullopt;
    }

    return QuickSearchHighlight({ranges.data(), range_count});
}

} // namespace

static std::optional<QuickSearchHighlight> RegexSearchUtf8WithCompiled(std::string_view _utf8,
                                                                       const nc_rg_regex *_expression) noexcept
{
    if( _expression == nullptr )
        return std::nullopt;

    std::array<nc_rg_match_t, QuickSearchHighlight::max_len> raw{};
    const size_t match_count = nc_rg_regex_find_all(_expression, _utf8.data(), _utf8.size(), raw.data(), raw.size());
    if( match_count == 0 )
        return std::nullopt;

    std::array<QuickSearchHighlight::Range, QuickSearchHighlight::max_len> ranges{};
    size_t count = 0;

    if( IsPureAscii(_utf8) ) {
        for( size_t i = 0; i < match_count; ++i ) {
            if( raw[i].len == 0 )
                continue;
            ranges[count++] = {.offset = static_cast<size_t>(raw[i].offset), .length = static_cast<size_t>(raw[i].len)};
        }
    }
    else {
        size_t byte_pos = 0;
        size_t utf16_pos = 0;
        auto advance_to = [&](size_t _target_byte) noexcept {
            const size_t limit = std::min(_target_byte, _utf8.size());
            while( byte_pos < limit ) {
                const auto b = static_cast<unsigned char>(_utf8[byte_pos]);
                if( b < 0x80U ) {
                    ++byte_pos;
                    ++utf16_pos;
                }
                else if( (b & 0xE0U) == 0xC0U ) {
                    byte_pos += std::min<size_t>(2, limit - byte_pos);
                    ++utf16_pos;
                }
                else if( (b & 0xF0U) == 0xE0U ) {
                    byte_pos += std::min<size_t>(3, limit - byte_pos);
                    ++utf16_pos;
                }
                else if( (b & 0xF8U) == 0xF0U ) {
                    const size_t avail = _utf8.size() - byte_pos;
                    byte_pos += std::min<size_t>(4, limit - byte_pos);
                    utf16_pos += (avail >= 4) ? 2 : 1;
                }
                else {
                    ++byte_pos;
                }
            }
        };

        for( size_t i = 0; i < match_count; ++i ) {
            if( raw[i].len == 0 )
                continue;
            advance_to(static_cast<size_t>(raw[i].offset));
            const size_t start16 = utf16_pos;
            advance_to(static_cast<size_t>(raw[i].offset + raw[i].len));
            if( utf16_pos > start16 )
                ranges[count++] = {.offset = start16, .length = utf16_pos - start16};
        }
    }

    if( count == 0 )
        return std::nullopt;
    return QuickSearchHighlight({ranges.data(), count});
}

std::optional<QuickSearchHighlight> RegexSearch(NSString *_name, NSString *_text) noexcept
{
    if( _text.length == 0 )
        return QuickSearchHighlight{}; // an empty expression matches everything
    if( _name == nil )
        return std::nullopt;
    const char *const utf8 = _name.UTF8String;
    if( utf8 == nullptr )
        return std::nullopt;

    return RegexSearchUtf8WithCompiled(std::string_view{utf8}, CachedRegex(_text).expression.get());
}

PreparedTextualFilter::PreparedTextualFilter(const TextualFilter &_filter) noexcept : filter(_filter)
{
    if( filter.text != nil ) {
        text_utf16_len = filter.text.length;
        if( text_utf16_len > 0 ) {
            if( filter.type == TextualFilter::Regex ) {
                compiled_regex = CachedRegex(filter.text).expression;
            }
            else {
                has_ascii_needle =
                    TryExtractPureAsciiNeedle(filter.text, lower_needle, sizeof(lower_needle), needle_len);
                if( has_ascii_needle ) {
                    query_is_ascii_letters = nc::utility::IsAsciiLetters(std::string_view{lower_needle, needle_len});
                }
                else {
                    query_is_ascii_letters = nc::utility::IsAsciiLetters(filter.text);
                }
            }
        }
    }
}

static bool MatchPreparedTextualFilter(const PreparedTextualFilter &_prepared,
                                       std::string_view _raw_disp,
                                       bool _has_extension,
                                       const VFSListing *_listing,
                                       unsigned _listing_index,
                                       QuickSearchHighlight &_found_range)
{
    const auto &filter = _prepared.filter;
    const size_t textlen = _prepared.text_utf16_len;
    if( textlen == 0 )
        return true; // will return true on any item with @"" filter

    // A regular expression is matched directly against UTF-8 bytes without allocating NSString:
    // the length pre-check and the pinyin shortcut are both meaningless for it.
    if( filter.type == TextualFilter::Regex ) {
        if( auto res = RegexSearchUtf8WithCompiled(_raw_disp, _prepared.compiled_regex.get()) ) {
            _found_range = *res;
            return true;
        }
        return false;
    }

    // Fast path for pure-ASCII filenames & queries (Anywhere / Beginning / Ending / BeginningOrEnding / Fuzzy):
    // uses the pre-extracted lowercase needle directly on the UTF-8 string_view without materializing
    // CFString/NSString.
    if( _prepared.has_ascii_needle && IsPureAscii(_raw_disp) ) {
        const size_t needle_len = _prepared.needle_len;
        if( needle_len > _raw_disp.size() )
            return false;
        const std::string_view needle_view{_prepared.lower_needle, needle_len};
        if( filter.type == TextualFilter::Fuzzy ) {
            if( auto res = AsciiFuzzySearch(_raw_disp, needle_view) ) {
                _found_range = *res;
                return true;
            }
            return false;
        }
        if( filter.type == TextualFilter::Anywhere ) {
            const size_t pos = AsciiFindLowered(_raw_disp, needle_view);
            if( pos == std::string_view::npos )
                return false;
            const QuickSearchHighlight::Range hl{.offset = pos, .length = needle_len};
            _found_range = QuickSearchHighlight({&hl, 1});
            return true;
        }
        if( filter.type == TextualFilter::Beginning ) {
            if( !AsciiEqualsLowered(_raw_disp.substr(0, needle_len), needle_view) )
                return false;
            const QuickSearchHighlight::Range hl{.offset = 0, .length = needle_len};
            _found_range = QuickSearchHighlight({&hl, 1});
            return true;
        }
        if( filter.type == TextualFilter::Ending || filter.type == TextualFilter::BeginningOrEnding ) {
            if( filter.type == TextualFilter::BeginningOrEnding &&
                AsciiEqualsLowered(_raw_disp.substr(0, needle_len), needle_view) ) {
                const QuickSearchHighlight::Range hl{.offset = 0, .length = needle_len};
                _found_range = QuickSearchHighlight({&hl, 1});
                return true;
            }
            if( _has_extension ) {
                const size_t dot_pos = _raw_disp.rfind('.');
                if( dot_pos != std::string_view::npos && dot_pos > needle_len ) {
                    const size_t cand = dot_pos - needle_len;
                    if( AsciiEqualsLowered(_raw_disp.substr(cand, needle_len), needle_view) ) {
                        const QuickSearchHighlight::Range hl{.offset = cand, .length = needle_len};
                        _found_range = QuickSearchHighlight({&hl, 1});
                        return true;
                    }
                }
            }
            const size_t end_cand = _raw_disp.size() - needle_len;
            if( AsciiEqualsLowered(_raw_disp.substr(end_cand, needle_len), needle_view) ) {
                const QuickSearchHighlight::Range hl{.offset = end_cand, .length = needle_len};
                _found_range = QuickSearchHighlight({&hl, 1});
                return true;
            }
            return false;
        }
    }

    // Only materialize DisplayFilenameCF() on the non-ASCII slow path so pure-ASCII listings
    // never permanently allocate CFStringRefs during QuickSearch.
    NSString *const name = _listing != nullptr ? (__bridge NSString *)_listing->DisplayFilenameCF(_listing_index)
                                               : [[NSString alloc] initWithBytes:_raw_disp.data()
                                                                          length:_raw_disp.size()
                                                                        encoding:NSUTF8StringEncoding];
    if( name == nil )
        return false;
    NSString *const text = filter.text;
    const auto type = filter.type;

    const auto namelen = name.length;

    // A name carrying ideographs can also be reached through the initials of its transliteration,
    // so that "下载" answers to "xz" - the literal comparison below knows nothing about that.
    if( _prepared.query_is_ascii_letters && MayHaveIdeographs(name) ) {
        auto pinyin = _prepared.has_ascii_needle
                          ? PinyinInitialsSearchWithLowerNeedle(
                                name, std::string_view{_prepared.lower_needle, _prepared.needle_len}, type)
                          : PinyinInitialsSearch(name, text, type);
        if( pinyin ) {
            _found_range = *pinyin;
            return true;
        }
    }

    if( textlen > namelen )
        return false; // unsatisfiable by definition

    if( type == TextualFilter::Anywhere ) {
        const NSRange result = [name rangeOfString:text options:NSCaseInsensitiveSearch];
        if( result.length == 0 )
            return false;

        QuickSearchHighlight::Range hlrange;
        hlrange.offset = result.location;
        hlrange.length = result.length;
        _found_range = QuickSearchHighlight({&hlrange, 1});
        return true;
    }
    else if( type == TextualFilter::Beginning ) {
        const NSRange result = [name rangeOfString:text options:NSCaseInsensitiveSearch | NSAnchoredSearch];

        if( result.length == 0 )
            return false;

        QuickSearchHighlight::Range hlrange;
        hlrange.offset = result.location;
        hlrange.length = result.length;
        _found_range = QuickSearchHighlight({&hlrange, 1});
        return true;
    }
    else if( type == TextualFilter::Ending || type == TextualFilter::BeginningOrEnding ) {
        if( type == TextualFilter::BeginningOrEnding ) { // look at beginning
            const NSRange result = [name rangeOfString:text options:NSCaseInsensitiveSearch | NSAnchoredSearch];
            if( result.length != 0 ) {
                QuickSearchHighlight::Range hlrange;
                hlrange.offset = result.location;
                hlrange.length = result.length;
                _found_range = QuickSearchHighlight({&hlrange, 1});
                return true;
            }
        }

        if( _has_extension ) {
            // slow path here - look before extension
            const NSRange dotrange = [name rangeOfString:@"." options:NSBackwardsSearch];
            if( dotrange.length != 0 && dotrange.location > textlen ) {
                const NSRange result =
                    [name rangeOfString:text
                                options:NSCaseInsensitiveSearch | NSAnchoredSearch | NSBackwardsSearch
                                  range:NSMakeRange(dotrange.location - textlen, textlen)];
                if( result.length != 0 ) {
                    QuickSearchHighlight::Range hlrange;
                    hlrange.offset = result.location;
                    hlrange.length = result.length;
                    _found_range = QuickSearchHighlight({&hlrange, 1});
                    return true;
                }
            }
        }

        // look at the end at last
        const NSRange result = [name rangeOfString:text
                                           options:NSCaseInsensitiveSearch | NSAnchoredSearch | NSBackwardsSearch];
        if( result.length != 0 ) {
            QuickSearchHighlight::Range hlrange;
            hlrange.offset = result.location;
            hlrange.length = result.length;
            _found_range = QuickSearchHighlight({&hlrange, 1});
            return true;
        }
        else
            return false;
    }
    else if( type == TextualFilter::Fuzzy ) {
        if( auto res = FuzzySearch(name, text) ) {
            _found_range = *res;
            return true;
        }
        else {
            return false;
        }
    }
    return false;
}

bool PreparedTextualFilter::IsValidListingItem(const VFSListing &_listing,
                                               unsigned _index,
                                               QuickSearchHighlight &_found_range) const
{
    _found_range = {};

    if( text_utf16_len == 0 )
        return true; // nothing to filter with - just say yes

    if( filter.ignore_dot_dot && _listing.IsDotDot(_index) )
        return true; // never filter out the Holy Dot-Dot directory!

    const std::string_view disp =
        _listing.HasAnyDisplayFilenames() ? _listing.DisplayFilename(_index) : _listing.Filename(_index);
    return MatchPreparedTextualFilter(*this, disp, _listing.HasExtension(_index), &_listing, _index, _found_range);
}

bool PreparedTextualFilter::IsValidItem(const VFSListingItem &_item, QuickSearchHighlight &_found_range) const
{
    if( !_item ) {
        _found_range = {};
        return filter.text == nil || text_utf16_len == 0;
    }
    return IsValidListingItem(*_item.Listing(), _item.Index(), _found_range);
}

bool PreparedTextualFilter::IsValidName(std::string_view _utf8_name,
                                        bool _has_extension,
                                        QuickSearchHighlight &_found_range) const
{
    _found_range = {};

    if( text_utf16_len == 0 )
        return true;

    return MatchPreparedTextualFilter(*this, _utf8_name, _has_extension, nullptr, 0, _found_range);
}

bool TextualFilter::IsValidItem(const VFSListingItem &_item, QuickSearchHighlight &_found_range) const
{
    return PreparedTextualFilter{*this}.IsValidItem(_item, _found_range);
}

void TextualFilter::OnPanelDataLoad()
{
    if( clear_on_new_listing )
        text = nil;
}

bool TextualFilter::IsFiltering() const noexcept
{
    return text != nil && text.length > 0;
}

//////////////////////////////////////////////////////////////////////////////////////////////////////
// HardFilter
//////////////////////////////////////////////////////////////////////////////////////////////////////

bool HardFilter::IsValidItem(const VFSListingItem &_item, QuickSearchHighlight &_found_range) const
{
    if( !show_hidden && _item.IsHidden() )
        return false;

    return text.IsValidItem(_item, _found_range);
}

bool HardFilter::IsFiltering() const noexcept
{
    return !show_hidden || text.IsFiltering();
}

} // namespace nc::panel::data
