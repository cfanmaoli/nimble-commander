// Copyright (C) 2015-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/mach_time.h>
#include <mach/mach_time.h>
#include <mutex>

namespace nc::base {

static uint64_t InitGetTimeInNanoseconds();
static uint64_t (*GetTimeInNanoseconds)() = InitGetTimeInNanoseconds;
static mach_timebase_info_data_t info_data;

static uint64_t GetTimeInNanosecondsScale()
{
    return mach_absolute_time() * info_data.numer / info_data.denom;
}

static uint64_t InitGetTimeInNanoseconds()
{
    static std::once_flag once;
    call_once(once, [] {
        mach_timebase_info(&info_data);
        if( info_data.denom == info_data.numer )
            GetTimeInNanoseconds = &mach_absolute_time;
        else
            GetTimeInNanoseconds = &GetTimeInNanosecondsScale;
    });
    return GetTimeInNanoseconds();
}

std::chrono::nanoseconds machtime() noexcept
{
    return std::chrono::nanoseconds(GetTimeInNanoseconds());
}

} // namespace nc::base
