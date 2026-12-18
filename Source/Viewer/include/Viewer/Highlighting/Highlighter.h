// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "LexerSettings.h"
#include "Style.h"
#include <memory>
#include <string_view>
#include <vector>

namespace nc::viewer::hl {

class Highlighter
{
public:
    Highlighter(LexerSettings _settings);
    Highlighter(const Highlighter &) = delete;
    ~Highlighter();
    Highlighter &operator=(const Highlighter &) = delete;

    // Thread-safe: uses a local TSParser and TSQueryCursor per invocation against the immutable compiled TSQuery.
    [[nodiscard]] std::vector<Style> Highlight(std::string_view _text) const;

private:
    struct Impl;
    std::unique_ptr<Impl> m_Impl;
};

} // namespace nc::viewer::hl
