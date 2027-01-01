// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/spinlock.h>

namespace nc {

void spinlock::lock() noexcept
{
    os_unfair_lock_lock(&m_Lock);
}

bool spinlock::try_lock() noexcept
{
    return os_unfair_lock_trylock(&m_Lock);
}

void spinlock::unlock() noexcept
{
    os_unfair_lock_unlock(&m_Lock);
}

} // namespace nc
