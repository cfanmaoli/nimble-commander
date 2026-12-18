// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "Style.h"
#include <expected>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>

namespace nc::viewer::hl {

struct LexerSettings {
    std::string name;                 // Tree-sitter grammar key (e.g. "cpp", "swift", "rust")
    std::optional<std::string> query; // Optional custom highlights.scm override
    std::unordered_map<std::string, Style> capture_overrides;
};

[[nodiscard]] std::expected<LexerSettings, std::string> ParseLexerSettings(std::string_view _json) noexcept;

} // namespace nc::viewer::hl
