// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "UnitTests_main.h"
#include <Utility/AdaptiveDateFormatting.h>
#include <atomic>
#include <cstdint>
#include <ctime>
#include <limits>
#include <thread>
#include <vector>

using nc::utility::AdaptiveDateFormatting;

#define PREFIX "nc::utility::AdaptiveDateFormatting "

namespace {

NSString *ReferenceOrthodox(time_t _time)
{
    @autoreleasepool {
        NSDateFormatter *const probe = [NSDateFormatter new];
        probe.dateStyle = NSDateFormatterShortStyle;
        NSString *const fmt = probe.dateFormat;
        const char *const s = fmt.UTF8String;
        const char *m = strstr(s, "MM");
        if( m == nullptr )
            m = strstr(s, "M");
        const char *d = strstr(s, "dd");
        if( d == nullptr )
            d = strstr(s, "d");
        const bool day_first = !(m < d);

        NSDateFormatter *const f = [[NSDateFormatter alloc] init];
        f.dateFormat = day_first ? @"dd/LL/yy HH:mm" : @"LL/dd/yy HH:mm";
        return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:static_cast<double>(_time)]];
    }
}

} // namespace

TEST_CASE(PREFIX "Orthodox matches NSDateFormatter across edge dates and caches minutes")
{
    const time_t now = std::time(nullptr);
    const time_t samples[] = {
        0,          // 1970-01-01 00:00 UTC
        -1,         // 1969-12-31 23:59:59 UTC (negative minute bucket!)
        -60,        // 1969-12-31 23:59:00 UTC
        -61,        // 1969-12-31 23:58:59 UTC
        951825600,  // 2000-02-29 12:00 UTC (leap day)
        1704067199, // 2023-12-31 23:59:59 UTC
        1704067200, // 2024-01-01 00:00:00 UTC
        1719792000, // 2024-07-01 00:00:00 UTC (DST summer)
        now,
        now - 3600,
        now - (time_t{86400} * 10),
    };

    for( const time_t t : samples ) {
        NSString *const expected = ReferenceOrthodox(t);
        NSString *const actual = AdaptiveDateFormatting::Format(AdaptiveDateFormatting::Style::Orthodox, t);
        REQUIRE(actual != nil);
        CHECK([actual isEqualToString:expected]);
        // Second call exercises cache hit
        NSString *const cached = AdaptiveDateFormatting::Format(AdaptiveDateFormatting::Style::Orthodox, t);
        CHECK([cached isEqualToString:expected]);
    }
}

TEST_CASE(PREFIX "Tiny distinguishes today vs non-today at exact midnight boundaries")
{
    NSCalendar *const cal = NSCalendar.currentCalendar;
    NSDate *start_of_today = nil;
    NSTimeInterval duration = 0;
    REQUIRE([cal rangeOfUnit:NSCalendarUnitDay startDate:&start_of_today interval:&duration forDate:[NSDate date]]);
    REQUIRE(start_of_today != nil);
    REQUIRE(duration > 0);

    const auto today_start = static_cast<time_t>(start_of_today.timeIntervalSince1970);
    const auto tomorrow_start = static_cast<time_t>(start_of_today.timeIntervalSince1970 + duration);

    const auto ref_tiny = [&](time_t _t) -> NSString * {
        const bool is_today = [cal isDateInToday:[NSDate dateWithTimeIntervalSince1970:static_cast<double>(_t)]];
        const CFLocaleRef l = CFLocaleCopyCurrent();
        const CFDateFormatterRef f =
            CFDateFormatterCreate(kCFAllocatorDefault,
                                  l,
                                  is_today ? kCFDateFormatterNoStyle : kCFDateFormatterShortStyle,
                                  is_today ? kCFDateFormatterShortStyle : kCFDateFormatterNoStyle);
        CFRelease(l);
        CFDateFormatterSetProperty(f, kCFDateFormatterDoesRelativeDateFormattingKey, kCFBooleanTrue);
        const CFStringRef s = CFDateFormatterCreateStringWithAbsoluteTime(
            nullptr, f, static_cast<double>(_t) - kCFAbsoluteTimeIntervalSince1970);
        CFRelease(f);
        return static_cast<NSString *>(CFBridgingRelease(s));
    };

    const time_t boundary_times[] = {
        today_start - 1,
        today_start,
        today_start + 3661,
        tomorrow_start - 1,
        tomorrow_start,
        today_start - (time_t{86400} * 5),
        today_start - (time_t{86400} * 5) + 43200, // same local day, different hour -> same day bucket
    };

    for( const time_t t : boundary_times ) {
        NSString *const expected = ref_tiny(t);
        NSString *const actual = AdaptiveDateFormatting::Format(AdaptiveDateFormatting::Style::Tiny, t);
        REQUIRE(actual != nil);
        CHECK([actual isEqualToString:expected]);
    }
}

TEST_CASE(PREFIX "All styles format consistently under concurrent access")
{
    const time_t base = std::time(nullptr);
    constexpr int num_threads = 8;
    std::atomic<int> failures{0};
    std::vector<std::thread> threads;
    threads.reserve(num_threads);

    for( int tid = 0; tid < num_threads; ++tid ) {
        threads.emplace_back([&, tid] {
            @autoreleasepool {
                for( int i = 0; i < 64; ++i ) {
                    const time_t t = base - static_cast<time_t>((tid * 17 + i) * 3600);
                    for( const auto style : {AdaptiveDateFormatting::Style::Orthodox,
                                             AdaptiveDateFormatting::Style::Long,
                                             AdaptiveDateFormatting::Style::Medium,
                                             AdaptiveDateFormatting::Style::Short,
                                             AdaptiveDateFormatting::Style::Tiny} ) {
                        NSString *const s = AdaptiveDateFormatting::Format(style, t);
                        if( s == nil || s.length == 0 )
                            failures.fetch_add(1, std::memory_order_relaxed);
                    }
                }
            }
        });
    }
    for( auto &t : threads )
        t.join();

    CHECK(failures.load() == 0);
}

TEST_CASE(PREFIX "Pre-1970 and pre-1900 timestamps avoid LMT sub-minute cache aliasing across all styles")
{
    const auto ref_cf =
        [](CFDateFormatterStyle _date_style, CFDateFormatterStyle _time_style, time_t _t) -> NSString * {
        const CFLocaleRef l = CFLocaleCopyCurrent();
        const CFDateFormatterRef f = CFDateFormatterCreate(kCFAllocatorDefault, l, _date_style, _time_style);
        CFRelease(l);
        CFDateFormatterSetProperty(f, kCFDateFormatterDoesRelativeDateFormattingKey, kCFBooleanTrue);
        const CFStringRef s = CFDateFormatterCreateStringWithAbsoluteTime(
            nullptr, f, static_cast<double>(_t) - kCFAbsoluteTimeIntervalSince1970);
        CFRelease(f);
        return static_cast<NSString *>(CFBridgingRelease(s));
    };

    // Include multiple timestamps within the SAME UTC minute in pre-1900 historical LMT eras
    // (where local mean time offsets often have non-zero seconds, placing t and t+59 in different local minutes).
    const time_t pre_1970_samples[] = {
        -3786825600LL,      // 1850-01-01 00:00:00 UTC
        -3786825600LL + 29, // 1850-01-01 00:00:29 UTC
        -3786825600LL + 59, // 1850-01-01 00:00:59 UTC
        -2825812800LL,      // 1880-06-15 12:00:00 UTC
        -2825812800LL + 29, // 1880-06-15 12:00:29 UTC
        -2825812800LL + 59, // 1880-06-15 12:00:59 UTC
        -2208988860LL,      // 1899-12-31 23:59:00 UTC
        -2208988860LL + 59, // 1899-12-31 23:59:59 UTC
        -60,                // 1969-12-31 23:59:00 UTC
        -1,                 // 1969-12-31 23:59:59 UTC
    };

    for( const time_t t : pre_1970_samples ) {
        NSString *const orthodox = AdaptiveDateFormatting::Format(AdaptiveDateFormatting::Style::Orthodox, t);
        REQUIRE(orthodox != nil);
        CHECK([orthodox isEqualToString:ReferenceOrthodox(t)]);

        NSString *const long_s = AdaptiveDateFormatting::Format(AdaptiveDateFormatting::Style::Long, t);
        REQUIRE(long_s != nil);
        CHECK([long_s isEqualToString:ref_cf(kCFDateFormatterLongStyle, kCFDateFormatterShortStyle, t)]);

        NSString *const med_s = AdaptiveDateFormatting::Format(AdaptiveDateFormatting::Style::Medium, t);
        REQUIRE(med_s != nil);
        CHECK([med_s isEqualToString:ref_cf(kCFDateFormatterMediumStyle, kCFDateFormatterShortStyle, t)]);

        NSString *const short_s = AdaptiveDateFormatting::Format(AdaptiveDateFormatting::Style::Short, t);
        REQUIRE(short_s != nil);
        CHECK([short_s isEqualToString:ref_cf(kCFDateFormatterShortStyle, kCFDateFormatterShortStyle, t)]);

        NSString *const tiny_s = AdaptiveDateFormatting::Format(AdaptiveDateFormatting::Style::Tiny, t);
        REQUIRE(tiny_s != nil);
        CHECK([tiny_s isEqualToString:ref_cf(kCFDateFormatterShortStyle, kCFDateFormatterNoStyle, t)]);
    }
}

TEST_CASE(PREFIX "Far-future timestamps format cleanly without signed tm_year overflow")
{
    const time_t normal_future[] = {
        4102444800LL,   // 2100-01-01 00:00:00 UTC
        253402214400LL, // 9999-12-31 00:00:00 UTC
    };
    for( const time_t t : normal_future ) {
        NSString *const actual = AdaptiveDateFormatting::Format(AdaptiveDateFormatting::Style::Orthodox, t);
        REQUIRE(actual != nil);
        CHECK([actual isEqualToString:ReferenceOrthodox(t)]);
    }

    // Timestamp whose tm_year is within 1900 of INT_MAX (tm_year + 1900 would overflow 32-bit signed int).
    const time_t extreme_future = 67767980000000000LL;
    struct tm tm_val{};
    REQUIRE(localtime_r(&extreme_future, &tm_val) != nullptr);
    REQUIRE(tm_val.tm_year > std::numeric_limits<int>::max() - 1900);

    NSString *const formatted = AdaptiveDateFormatting::Format(AdaptiveDateFormatting::Style::Orthodox, extreme_future);
    REQUIRE(formatted != nil);
    REQUIRE(formatted.length == 14);

    int expected_yy = static_cast<int>((static_cast<int64_t>(tm_val.tm_year) + 1900) % 100);
    if( expected_yy < 0 )
        expected_yy += 100;
    const char *const s = formatted.UTF8String;
    REQUIRE(s != nullptr);
    CHECK(s[2] == '/');
    CHECK(s[5] == '/');
    CHECK(s[6] == static_cast<char>('0' + (expected_yy / 10)));
    CHECK(s[7] == static_cast<char>('0' + (expected_yy % 10)));
    CHECK(s[8] == ' ');
    CHECK(s[11] == ':');
}

#undef PREFIX
