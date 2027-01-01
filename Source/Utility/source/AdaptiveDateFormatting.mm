// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "AdaptiveDateFormatting.h"
#include <Cocoa/Cocoa.h>
#include <Base/spinlock.h>
#include <ankerl/unordered_dense.h>
#include <algorithm>
#include <atomic>
#include <cstdint>
#include <ctime>
#include <utility>

// Finder (10.12) heuristics for min column width:
// Font Size  Long  Medium  Short  Tiny
//    10      166     124    108   >0
//    11      179     132    116   >0
//    12      190     141    122   >0
//    13      202     148    129   >0
//    14      213     156    136   >0
//    15      225     165    143   >0
//    16      236     172    150   >0
// intepolation scale:
//                 ~=/1.35 ~=/1.15

namespace nc::utility {

namespace {
namespace adaptive_date_detail {

constexpr size_t kMaxCacheEntries = 512;

std::atomic<uint64_t> g_CacheGen{1};
std::atomic<uint64_t> g_FormatterGen{1};

void EnsureNotificationsRegistered()
{
    [[clang::no_destroy]] static const bool registered = [] {
        NSNotificationCenter *const center = NSNotificationCenter.defaultCenter;
        [center addObserverForName:NSCalendarDayChangedNotification
                            object:nil
                             queue:nil
                        usingBlock:^([[maybe_unused]] NSNotification *_note) {
                          g_CacheGen.fetch_add(1, std::memory_order_release);
                        }];
        [center addObserverForName:NSSystemTimeZoneDidChangeNotification
                            object:nil
                             queue:nil
                        usingBlock:^([[maybe_unused]] NSNotification *_note) {
                          g_FormatterGen.fetch_add(1, std::memory_order_release);
                          g_CacheGen.fetch_add(1, std::memory_order_release);
                        }];
        [center addObserverForName:NSCurrentLocaleDidChangeNotification
                            object:nil
                             queue:nil
                        usingBlock:^([[maybe_unused]] NSNotification *_note) {
                          g_FormatterGen.fetch_add(1, std::memory_order_release);
                          g_CacheGen.fetch_add(1, std::memory_order_release);
                        }];
        return true;
    }();
    (void)registered;
}

int64_t MinuteBucket(time_t _time) noexcept
{
    const auto t = static_cast<int64_t>(_time);
    const int64_t q = t / 60;
    const int64_t r = t % 60;
    return (r < 0) ? (q - 1) : q;
}

bool ComputeTimeFormatIsDayFirst()
{
    // month is first otherwise
    @autoreleasepool {
        // a very-very nasty code here - trying to parse
        // Unicode Technical Standard #35 stuff in a quite naive way
        NSDateFormatter *const dateFormatter = [NSDateFormatter new];
        dateFormatter.dateStyle = NSDateFormatterShortStyle;

        NSString *const format = dateFormatter.dateFormat;
        const char *const s = format.UTF8String;
        if( s == nullptr )
            return true;

        const char *m = strstr(s, "MM");
        if( m == nullptr )
            m = strstr(s, "M");

        const char *d = strstr(s, "dd");
        if( d == nullptr )
            d = strstr(s, "d");

        if( m < d )
            return false;
        return true;
    }
}

struct DayBoundsState {
    spinlock lock;
    time_t start = 0;
    time_t end = 0;
    uint64_t cache_gen = 0;
    uint64_t fmt_gen = 0;
};

std::pair<time_t, time_t> CurrentTodayBounds(uint64_t &_out_cache_gen, uint64_t &_out_fmt_gen)
{
    EnsureNotificationsRegistered();
    [[clang::no_destroy]] static DayBoundsState state;
    const time_t now = std::time(nullptr);
    const uint64_t cur_cache_gen = g_CacheGen.load(std::memory_order_acquire);
    const uint64_t cur_fmt_gen = g_FormatterGen.load(std::memory_order_acquire);
    bool need_tzset = false;
    {
        const std::lock_guard guard{state.lock};
        if( state.cache_gen == cur_cache_gen && state.fmt_gen == cur_fmt_gen && now >= state.start &&
            now < state.end ) {
            _out_cache_gen = cur_cache_gen;
            _out_fmt_gen = cur_fmt_gen;
            return {state.start, state.end};
        }
        need_tzset = (state.fmt_gen != cur_fmt_gen);
    }

    if( need_tzset )
        tzset();

    time_t new_start = 0;
    time_t new_end = 0;
    @autoreleasepool {
        NSCalendar *const cal = NSCalendar.currentCalendar;
        NSDate *start_of_today = nil;
        NSTimeInterval duration = 0;
        if( [cal rangeOfUnit:NSCalendarUnitDay startDate:&start_of_today interval:&duration forDate:[NSDate date]] &&
            start_of_today != nil && duration > 0 ) {
            new_start = static_cast<time_t>(start_of_today.timeIntervalSince1970);
            new_end = static_cast<time_t>(start_of_today.timeIntervalSince1970 + duration);
        }
    }

    const std::lock_guard guard{state.lock};
    if( cur_fmt_gen > state.fmt_gen || (cur_fmt_gen == state.fmt_gen && cur_cache_gen >= state.cache_gen) ) {
        uint64_t committed_cache_gen = std::max(state.cache_gen, cur_cache_gen);
        if( state.start != new_start || state.end != new_end ) {
            if( state.cache_gen != 0 )
                committed_cache_gen = g_CacheGen.fetch_add(1, std::memory_order_acq_rel) + 1;
            state.start = new_start;
            state.end = new_end;
        }
        state.cache_gen = committed_cache_gen;
        state.fmt_gen = cur_fmt_gen;
    }
    _out_cache_gen = state.cache_gen;
    _out_fmt_gen = state.fmt_gen;
    return {state.start, state.end};
}

struct OrthodoxState {
    spinlock lock;
    ankerl::unordered_dense::map<int64_t, NSString *> cache;
    uint64_t cache_gen = 0;
    uint64_t formatter_gen = 0;
    bool day_first = true;
};

NSString *FormatOrthodox(time_t _time)
{
    EnsureNotificationsRegistered();
    [[clang::no_destroy]] static OrthodoxState state;
    const uint64_t cur_cache_gen = g_CacheGen.load(std::memory_order_acquire);
    const uint64_t cur_fmt_gen = g_FormatterGen.load(std::memory_order_acquire);
    // Bypass minute-bucket caching for pre-1970 timestamps to avoid historical LMT sub-minute offset aliasing.
    const bool use_cache = (_time >= 0);
    const int64_t bucket = use_cache ? MinuteBucket(_time) : 0;

    bool day_first = true;
    bool needs_fmt_refresh = false;
    {
        const std::lock_guard guard{state.lock};
        if( cur_cache_gen > state.cache_gen ) {
            state.cache.clear();
            state.cache_gen = cur_cache_gen;
        }
        if( cur_fmt_gen > state.formatter_gen ) {
            needs_fmt_refresh = true;
        }
        else {
            if( use_cache && cur_cache_gen == state.cache_gen && cur_fmt_gen == state.formatter_gen ) {
                if( const auto it = state.cache.find(bucket); it != state.cache.end() )
                    return it->second;
            }
            day_first = state.day_first;
        }
    }

    if( needs_fmt_refresh ) {
        tzset();
        day_first = ComputeTimeFormatIsDayFirst();
        const std::lock_guard guard{state.lock};
        if( cur_fmt_gen > state.formatter_gen ) {
            state.day_first = day_first;
            state.formatter_gen = cur_fmt_gen;
            state.cache.clear();
            state.cache_gen = std::max(state.cache_gen, cur_cache_gen);
        }
        else {
            day_first = state.day_first;
        }
    }

    struct tm tm_val{};
    if( localtime_r(&_time, &tm_val) == nullptr )
        return nil;

    const int day = tm_val.tm_mday;
    const int month = tm_val.tm_mon + 1;
    int year = static_cast<int>((static_cast<int64_t>(tm_val.tm_year) + 1900) % 100);
    if( year < 0 )
        year += 100;
    const int hour = tm_val.tm_hour;
    const int minute = tm_val.tm_min;

    const int first = day_first ? day : month;
    const int second = day_first ? month : day;

    char buf[16];
    buf[0] = static_cast<char>('0' + ((first / 10) % 10));
    buf[1] = static_cast<char>('0' + (first % 10));
    buf[2] = '/';
    buf[3] = static_cast<char>('0' + ((second / 10) % 10));
    buf[4] = static_cast<char>('0' + (second % 10));
    buf[5] = '/';
    buf[6] = static_cast<char>('0' + (year / 10));
    buf[7] = static_cast<char>('0' + (year % 10));
    buf[8] = ' ';
    buf[9] = static_cast<char>('0' + ((hour / 10) % 10));
    buf[10] = static_cast<char>('0' + (hour % 10));
    buf[11] = ':';
    buf[12] = static_cast<char>('0' + ((minute / 10) % 10));
    buf[13] = static_cast<char>('0' + (minute % 10));

    NSString *const formatted = [[NSString alloc] initWithBytes:buf length:14 encoding:NSASCIIStringEncoding];
    if( use_cache && formatted != nil ) {
        const std::lock_guard guard{state.lock};
        if( state.cache_gen == cur_cache_gen && state.formatter_gen == cur_fmt_gen ) {
            if( state.cache.size() >= kMaxCacheEntries )
                state.cache.clear();
            state.cache.emplace(bucket, formatted);
        }
    }
    return formatted;
}

// disclaimer: CFDateFormatter is not thread safe, even for read-only usage, thus using spinlocks
// to control access.
struct CachedCFDateFormatter {
    spinlock lock;
    CFDateFormatterRef formatter = nullptr;
    ankerl::unordered_dense::map<int64_t, NSString *> cache;
    uint64_t cache_gen = 0;
    uint64_t formatter_gen = 0;
    CFDateFormatterStyle date_style;
    CFDateFormatterStyle time_style;

    CachedCFDateFormatter(CFDateFormatterStyle _date_style, CFDateFormatterStyle _time_style) noexcept
        : date_style(_date_style), time_style(_time_style)
    {
    }

    NSString *Format(time_t _time, int64_t _bucket, bool _use_cache, uint64_t _cur_cache_gen, uint64_t _cur_fmt_gen)
    {
        const std::lock_guard guard{lock};
        const bool stale = (_cur_cache_gen < cache_gen) || (_cur_fmt_gen < formatter_gen);
        if( _cur_cache_gen > cache_gen ) {
            cache.clear();
            cache_gen = _cur_cache_gen;
        }
        if( _cur_fmt_gen > formatter_gen || formatter == nullptr ) {
            if( formatter != nullptr )
                CFRelease(formatter);
            const CFLocaleRef locale = CFLocaleCopyCurrent();
            formatter = CFDateFormatterCreate(kCFAllocatorDefault, locale, date_style, time_style);
            CFRelease(locale);
            CFDateFormatterSetProperty(formatter, kCFDateFormatterDoesRelativeDateFormattingKey, kCFBooleanTrue);
            cache.clear();
            cache_gen = std::max(cache_gen, _cur_cache_gen);
            formatter_gen = std::max(formatter_gen, _cur_fmt_gen);
        }
        const bool can_cache = _use_cache && !stale;
        if( can_cache ) {
            if( const auto it = cache.find(_bucket); it != cache.end() )
                return it->second;
        }

        const auto abs_time = static_cast<double>(_time) - kCFAbsoluteTimeIntervalSince1970;
        const CFStringRef str = CFDateFormatterCreateStringWithAbsoluteTime(nullptr, formatter, abs_time);
        NSString *const result = static_cast<NSString *>(CFBridgingRelease(str));
        if( can_cache && result != nil ) {
            if( cache.size() >= kMaxCacheEntries )
                cache.clear();
            cache.emplace(_bucket, result);
        }
        return result;
    }
};

NSString *FormatLong(time_t _time)
{
    uint64_t cache_gen = 0;
    uint64_t fmt_gen = 0;
    (void)CurrentTodayBounds(cache_gen, fmt_gen);
    [[clang::no_destroy]] static CachedCFDateFormatter formatter{kCFDateFormatterLongStyle, kCFDateFormatterShortStyle};
    const bool use_cache = (_time >= 0);
    return formatter.Format(_time, use_cache ? MinuteBucket(_time) : 0, use_cache, cache_gen, fmt_gen);
}

NSString *FormatMedium(time_t _time)
{
    uint64_t cache_gen = 0;
    uint64_t fmt_gen = 0;
    (void)CurrentTodayBounds(cache_gen, fmt_gen);
    [[clang::no_destroy]] static CachedCFDateFormatter formatter{kCFDateFormatterMediumStyle,
                                                                 kCFDateFormatterShortStyle};
    const bool use_cache = (_time >= 0);
    return formatter.Format(_time, use_cache ? MinuteBucket(_time) : 0, use_cache, cache_gen, fmt_gen);
}

NSString *FormatShort(time_t _time)
{
    uint64_t cache_gen = 0;
    uint64_t fmt_gen = 0;
    (void)CurrentTodayBounds(cache_gen, fmt_gen);
    [[clang::no_destroy]] static CachedCFDateFormatter formatter{kCFDateFormatterShortStyle,
                                                                 kCFDateFormatterShortStyle};
    const bool use_cache = (_time >= 0);
    return formatter.Format(_time, use_cache ? MinuteBucket(_time) : 0, use_cache, cache_gen, fmt_gen);
}

NSString *FormatTiny(time_t _time)
{
    uint64_t cache_gen = 0;
    uint64_t fmt_gen = 0;
    const auto [today_start, tomorrow_start] = CurrentTodayBounds(cache_gen, fmt_gen);
    const bool is_today = (_time >= today_start && _time < tomorrow_start);
    const bool use_cache = (_time >= 0);

    if( is_today ) {
        [[clang::no_destroy]] static CachedCFDateFormatter today_formatter{kCFDateFormatterNoStyle,
                                                                           kCFDateFormatterShortStyle};
        return today_formatter.Format(_time, use_cache ? MinuteBucket(_time) : 0, use_cache, cache_gen, fmt_gen);
    }

    [[clang::no_destroy]] static CachedCFDateFormatter general_formatter{kCFDateFormatterShortStyle,
                                                                         kCFDateFormatterNoStyle};
    struct tm tm_val{};
    if( use_cache && localtime_r(&_time, &tm_val) != nullptr ) {
        const int64_t day_bucket = (static_cast<int64_t>(tm_val.tm_year) << 16) |
                                   (static_cast<int64_t>(tm_val.tm_mon) << 8) | static_cast<int64_t>(tm_val.tm_mday);
        return general_formatter.Format(_time, day_bucket, true, cache_gen, fmt_gen);
    }
    return general_formatter.Format(_time, 0, false, cache_gen, fmt_gen);
}

} // namespace adaptive_date_detail
} // namespace

AdaptiveDateFormatting::Style AdaptiveDateFormatting::StyleForWidthHardcodedLikeFinder(int _width, int _font_size)
{
    if( _font_size <= 10 ) {
        if( _width >= 166 )
            return Style::Long;
        else if( _width >= 124 )
            return Style::Medium;
        else if( _width >= 108 )
            return Style::Short;
        else
            return Style::Tiny;
    }
    else if( _font_size == 11 ) {
        if( _width >= 179 )
            return Style::Long;
        else if( _width >= 132 )
            return Style::Medium;
        else if( _width >= 116 )
            return Style::Short;
        else
            return Style::Tiny;
    }
    else if( _font_size == 12 ) {
        if( _width >= 190 )
            return Style::Long;
        else if( _width >= 141 )
            return Style::Medium;
        else if( _width >= 122 )
            return Style::Short;
        else
            return Style::Tiny;
    }
    else if( _font_size == 13 ) {
        if( _width >= 202 )
            return Style::Long;
        else if( _width >= 148 )
            return Style::Medium;
        else if( _width >= 129 )
            return Style::Short;
        else
            return Style::Tiny;
    }
    else if( _font_size == 14 ) {
        if( _width >= 213 )
            return Style::Long;
        else if( _width >= 156 )
            return Style::Medium;
        else if( _width >= 136 )
            return Style::Short;
        else
            return Style::Tiny;
    }
    else if( _font_size == 15 ) {
        if( _width >= 225 )
            return Style::Long;
        else if( _width >= 165 )
            return Style::Medium;
        else if( _width >= 143 )
            return Style::Short;
        else
            return Style::Tiny;
    }
    else if( _font_size == 16 ) {
        if( _width >= 236 )
            return Style::Long;
        else if( _width >= 172 )
            return Style::Medium;
        else if( _width >= 150 )
            return Style::Short;
        else
            return Style::Tiny;
    }
    else {
        // do some magic calculations here...

        //    15      225     165    143   >0
        //    16      236     172    150   >0
        // intepolation scale:
        //                 ~=/1.35 ~=/1.15
        const auto s = 236. / 16.;
        const auto v = s * _font_size;
        if( _width >= v )
            return Style::Long;
        else if( _width >= v / 1.35 )
            return Style::Medium;
        else if( _width >= v / (1.35 * 1.15) )
            return Style::Short;
        else
            return Style::Tiny;
    }
}

NSString *AdaptiveDateFormatting::Format(Style _style, time_t _time)
{
    switch( _style ) {
        case Style::Long:
            return adaptive_date_detail::FormatLong(_time);
        case Style::Medium:
            return adaptive_date_detail::FormatMedium(_time);
        case Style::Short:
            return adaptive_date_detail::FormatShort(_time);
        case Style::Tiny:
            return adaptive_date_detail::FormatTiny(_time);
        default:
            return adaptive_date_detail::FormatOrthodox(_time);
    }
}

AdaptiveDateFormatting::Style AdaptiveDateFormatting::SuitableStyleForWidth(int _width, NSFont *_font)
{
    return StyleForWidthHardcodedLikeFinder(_width, static_cast<int>(_font.pointSize));
}

} // namespace nc::utility
