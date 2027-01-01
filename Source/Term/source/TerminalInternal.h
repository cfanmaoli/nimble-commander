// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include "Terminal.h"
#include <ghostty/vt.h>

#include <optional>
#include <string>

namespace nc::term {

struct CellStyleSummary {
    GhosttyStyle style{};
    bool has_text = false;
    GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
};

struct EncodedKeyResult {
    std::string bytes;
    std::optional<GhosttyKittyKeyFlags> kitty_flags;
};

struct PreparedRenderFrame {
    bool ok = false;
    bool reverse_video = false;
    int64_t viewport_offset = 0;
    uint64_t total_rows = 0;
    uint64_t viewport_rows = 0;
    bool viewport_active = true;
};

struct TerminalBackendAccess {
    static bool UpdateRenderState(const Terminal &_term, GhosttyRenderState _render_state);
    static PreparedRenderFrame
    PrepareRenderFrame(Terminal &_term, GhosttyRenderState _render_state, int64_t _desired_top_row);
    static std::optional<GhosttyKittyKeyFlags> KittyKeyboardFlags(const Terminal &_term) noexcept;
    static std::string EncodeKeyEvent(const Terminal &_term,
                                      GhosttyKeyEvent _event,
                                      GhosttyOptionAsAlt _option_as_alt = GHOSTTY_OPTION_AS_ALT_FALSE);
    static EncodedKeyResult EncodeKeyEventWithFlags(const Terminal &_term,
                                                    GhosttyKeyEvent _event,
                                                    GhosttyOptionAsAlt _option_as_alt = GHOSTTY_OPTION_AS_ALT_FALSE);
    static std::string EncodeMouseEvent(const Terminal &_term,
                                        GhosttyMouseEvent _event,
                                        const GhosttyMouseEncoderSize &_size,
                                        bool _any_button_pressed);
    static CellStyleSummary InspectActiveCell(const Terminal &_term, uint16_t _x, uint16_t _y);
    static void SetMode(Terminal &_term, GhosttyMode _mode, bool _enabled);
    static bool GetMode(const Terminal &_term, GhosttyMode _mode) noexcept;
};

} // namespace nc::term
