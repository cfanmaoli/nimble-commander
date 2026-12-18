// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string_view>

namespace nc::viewer::hl {

enum class Style : uint8_t {
    Default = 0,
    Comment = 1,
    Preprocessor = 2,
    Keyword = 3,
    Operator = 4,
    Identifier = 5,
    Number = 6,
    String = 7,
    Type = 8,
    Function = 9,
    Property = 10,
    Constant = 11,
    Escape = 12,
    Punctuation = 13,
    Tag = 14,
    Attribute = 15,
    DiffAdd = 16,
    DiffDelete = 17,
};

inline constexpr size_t kStyleCount = 18;

// Maps a Tree-sitter capture name (e.g. "keyword.return", "function.call", "diff.plus")
// to a semantic Style slot. Returns std::nullopt for internal/helper captures (e.g. "_type", "spell").
[[nodiscard]] std::optional<Style> MapCaptureName(std::string_view _capture) noexcept;

// Maps a JSON style name (e.g. "keyword", "function", "diff_add") to a semantic Style slot.
[[nodiscard]] std::optional<Style> StyleFromName(std::string_view _name) noexcept;

} // namespace nc::viewer::hl
