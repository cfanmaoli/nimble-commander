// Copyright (C) 2015-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#include <chrono>

namespace nc::base {

/** returns relative Mach time in nanoseconds using mach_absolute_time. */
std::chrono::nanoseconds machtime() noexcept;

} // namespace nc::base
