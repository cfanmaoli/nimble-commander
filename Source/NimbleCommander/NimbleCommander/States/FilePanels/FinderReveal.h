// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#include <VFS/VFS.h>
#include <span>

namespace nc::panel {

bool CanRevealInFinder(std::span<const VFSListingItem> _items);
void RevealInFinder(std::span<const VFSListingItem> _items);

} // namespace nc::panel
