// Copyright (C) 2017 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Utility/ByteCountFormatter.h>
#include "PanelViewTypes.h"

#ifdef __OBJC__
@class NSImage;
#endif

namespace nc::panel {

PanelViewFilenameTrimming GetCurrentFilenamesTrimmingMode() noexcept;
ByteCountFormatter::Type GetFileSizeFormat() noexcept;
ByteCountFormatter::Type GetSelectionSizeFormat() noexcept;
#ifdef __OBJC__
NSImage *SymlinkArrowImage() noexcept;
#endif

} // namespace nc::panel
