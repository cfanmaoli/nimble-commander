// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
// File-type classification inspired by Das Commander (e-kotov/das-commander).
#pragma once

#include "Modes.h"
#include <cstdint>
#include <optional>
#include <string_view>

namespace nc::viewer {

enum class FileTypeGroup : uint8_t {
    Text,
    Table,
    PDFAndImage,
    DocumentAndMedia,
    Archive,
    Other
};

struct FileTypeModeOptions {
    ViewMode archive_default_mode = ViewMode::Archive;
    std::string_view quicklook_preferred_extensions;
};

// Classifies a file path into a high-level viewer presentation group.
// When _has_syntax_highlighting is true (i.e. matched by a Tree-sitter syntax config),
// source/config formats (including extensions like .ts whose macOS UTI collides with MPEG-2)
// are routed to Text except vector images (.svg), which default to visual QuickLook preview.
[[nodiscard]] FileTypeGroup ClassifyViewerFileType(std::string_view _path,
                                                   bool _has_syntax_highlighting = false) noexcept;

// Returns the preferred initial ViewMode for _path, or std::nullopt when the viewer should
// fall back to content-based text/binary detection (Text vs Hex).
[[nodiscard]] std::optional<ViewMode> DefaultModeForFileType(std::string_view _path,
                                                             bool _has_syntax_highlighting = false,
                                                             const FileTypeModeOptions &_options = {}) noexcept;

} // namespace nc::viewer
