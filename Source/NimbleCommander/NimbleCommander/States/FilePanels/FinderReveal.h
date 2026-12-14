// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#include <VFS/VFS.h>
#include <span>
#include <string_view>

namespace nc::panel {

inline constexpr size_t kMaxRevealInFinderItems = 200;

// A local ".." points to the enclosing folder, as in panel navigation.
// Returns an empty path for real items, virtual filesystems, or the root.
std::string_view LocalParentForDotDot(const VFSListingItem &_item);
bool CanRevealInFinder(std::span<const VFSListingItem> _items);
void RevealInFinder(std::span<const VFSListingItem> _items);

} // namespace nc::panel
