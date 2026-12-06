// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "CursorMode.h"

#include <ghostty/vt.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <mutex>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace nc::term {

class Terminal
{
public:
    using Bytes = std::span<const std::byte>;
    using OutputCallback = std::function<void(Bytes _bytes)>;
    using BellCallback = std::function<void()>;
    using TitleChangedCallback = std::function<void(const std::string &_title)>;
    using RenderHoldCallback = std::function<void(bool _held)>;
    using ResetCallback = std::function<void()>;
    using ClipboardWriteCallback = std::function<void(std::string_view _text)>;
    using ScreenUpdatedCallback = std::function<void()>;

    struct ScrollbarState {
        uint64_t total = 0;
        uint64_t offset = 0;
        uint64_t len = 0;
        bool viewport_active = true;

        bool operator==(const ScrollbarState &) const noexcept = default;
    };

    struct PromptLineSnapshot {
        int cursor_x = 0;
        int cursor_y = 0;
        std::vector<char32_t> tail;
    };

    struct CellStyleSummary {
        GhosttyStyle style{};
        bool has_text = false;
        GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
    };

    static constexpr size_t DefaultScrollbackMaxBytes = 10ULL * 1024ULL * 1024ULL; // 10 MiB

    Terminal(uint16_t _cols, uint16_t _rows);
    Terminal(const Terminal &) = delete;
    Terminal &operator=(const Terminal &) = delete;
    ~Terminal();

    // Feed raw VT bytes from PTY into the terminal emulator.
    // Thread-safe. Effects callbacks (output, bell, title, etc.) are invoked after releasing the internal lock.
    void Feed(Bytes _bytes);
    void Feed(std::string_view _bytes);

    // Resize the terminal grid and pixel cell geometry.
    // Thread-safe.
    void Resize(uint16_t _cols, uint16_t _rows, uint32_t _cell_width_px = 0, uint32_t _cell_height_px = 0);

    // Full terminal reset (RIS).
    void Reset();

    // Configure scrollback byte limit (default 10 MiB).
    void SetScrollbackMaxBytes(size_t _max_bytes);
    void SetResizePullScrollback(bool _pull);

    // Theme & appearance synchronization with libghostty-vt (also used to answer OSC 4/10/11/12 queries).
    void SetForegroundColor(GhosttyColorRgb _color);
    void SetBackgroundColor(GhosttyColorRgb _color);
    void SetCursorColor(GhosttyColorRgb _color);
    void SetPalette(std::span<const GhosttyColorRgb, 256> _palette);
    void SetAnsiColor(uint8_t _index, GhosttyColorRgb _color);
    void SetDefaultCursorMode(CursorMode _mode);
    void SetDarkColorScheme(bool _is_dark);

    // Effect callbacks (all thread-safe to install; invoked outside internal lock).
    void SetOnOutput(OutputCallback _callback);
    void SetOnBell(BellCallback _callback);
    void SetOnTitleChanged(TitleChangedCallback _callback);
    void SetOnRenderHoldChanged(RenderHoldCallback _callback);
    void SetOnReset(ResetCallback _callback);
    void SetOnClipboardWrite(ClipboardWriteCallback _callback);
    void SetOnScreenUpdated(ScreenUpdatedCallback _callback);

    // Two-phase render-state update: acquires internal lock only during begin_update,
    // then finishes end_update lock-free.
    bool UpdateRenderState(GhosttyRenderState _render_state) const;

    // Geometry & state queries (thread-safe).
    [[nodiscard]] int Width() const noexcept;
    [[nodiscard]] int Height() const noexcept;
    [[nodiscard]] int CursorX() const noexcept;
    [[nodiscard]] int CursorY() const noexcept;
    [[nodiscard]] size_t ScrollbackRows() const noexcept;
    [[nodiscard]] size_t TotalRows() const noexcept;
    [[nodiscard]] ScrollbarState GetScrollbar() const noexcept;
    [[nodiscard]] bool IsAlternateScreen() const noexcept;
    [[nodiscard]] bool IsRenderHeld() const noexcept;
    [[nodiscard]] bool VideoReverse() const noexcept;
    [[nodiscard]] bool CursorVisible() const noexcept;
    [[nodiscard]] bool HasMouseTracking() const noexcept;
    [[nodiscard]] bool FocusReportingEnabled() const noexcept;
    [[nodiscard]] bool BracketedPasteEnabled() const noexcept;
    [[nodiscard]] bool ApplicationCursorKeysEnabled() const noexcept;
    [[nodiscard]] bool AlternateScrollEnabled() const noexcept;
    [[nodiscard]] GhosttyKittyKeyFlags KittyKeyboardFlags() const noexcept;
    [[nodiscard]] std::string Title() const;

    // Viewport scrolling (thread-safe).
    void ScrollViewportTop();
    void ScrollViewportBottom();
    void ScrollViewportDelta(intptr_t _delta);
    void ScrollViewportRow(size_t _row);

    // Nimble Commander Overlapped Terminal support (thread-safe).
    // Returns [first_occupied_row, last_occupied_row + 1) on the active screen, or nullopt if blank.
    [[nodiscard]] std::optional<std::pair<int, int>> OccupiedOnScreenLines() const;
    [[nodiscard]] PromptLineSnapshot CapturePromptLineTail() const;
    [[nodiscard]] bool MatchesPromptLineTail(const PromptLineSnapshot &_snapshot) const;

    // Selection & clipboard extraction (thread-safe).
    void ClearSelection();
    [[nodiscard]] bool HasSelection() const;
    bool SelectWordAtViewport(uint16_t _col, uint16_t _row);
    bool SelectLineAtViewport(uint16_t _col, uint16_t _row);
    bool SelectRangeScreen(uint16_t _start_col,
                           uint32_t _start_row,
                           uint16_t _end_col,
                           uint32_t _end_row,
                           bool _rectangle = false);
    bool SelectRangeViewport(uint16_t _start_col,
                             uint16_t _start_row,
                             uint16_t _end_col,
                             uint16_t _end_row,
                             bool _rectangle = false);
    bool SelectAll();
    [[nodiscard]] std::string CopySelectionText() const;

    // Input encoding synced with terminal modes (thread-safe).
    [[nodiscard]] std::string EncodeKeyEvent(GhosttyKeyEvent _event,
                                             GhosttyOptionAsAlt _option_as_alt = GHOSTTY_OPTION_AS_ALT_FALSE) const;
    [[nodiscard]] std::string
    EncodeMouseEvent(GhosttyMouseEvent _event, const GhosttyMouseEncoderSize &_size, bool _any_button_pressed) const;
    [[nodiscard]] std::string EncodePaste(std::string_view _utf8) const;
    [[nodiscard]] std::string EncodeFocus(bool _focused) const;

    // Diagnostics & testing helpers (thread-safe).
    [[nodiscard]] std::string DumpActiveScreenAsASCII() const;
    [[nodiscard]] std::u32string DumpActiveScreenAsUTF32(bool _break_lines = false, bool _pad_wide_tail = false) const;
    [[nodiscard]] std::string FormatPlainText(bool _unwrap = false, bool _trim = true) const;
    [[nodiscard]] CellStyleSummary InspectActiveCell(uint16_t _x, uint16_t _y) const;
    void SetMode(GhosttyMode _mode, bool _enabled);
    [[nodiscard]] bool GetMode(GhosttyMode _mode) const noexcept;

private:
    struct PendingEffects {
        std::vector<std::byte> pty_writes;
        bool bell = false;
        std::optional<std::string> title;
        std::optional<bool> render_hold;
        bool reset = false;
        std::optional<std::string> clipboard_write;
    };

    void FlushEffects(PendingEffects &_effects);

    static void OnWritePty(GhosttyTerminal _term, void *_userdata, const uint8_t *_data, size_t _len);
    static void OnBell(GhosttyTerminal _term, void *_userdata);
    static void OnTitleChanged(GhosttyTerminal _term, void *_userdata);
    static void OnRenderHold(GhosttyTerminal _term, void *_userdata, bool _held);
    static void OnReset(GhosttyTerminal _term, void *_userdata);
    static bool OnSize(GhosttyTerminal _term, void *_userdata, GhosttySizeReportSize *_out_size);
    static GhosttyString OnXtversion(GhosttyTerminal _term, void *_userdata);
    static bool OnColorScheme(GhosttyTerminal _term, void *_userdata, GhosttyColorScheme *_out_scheme);
    static void OnClipboardWrite(GhosttyTerminal _term, void *_userdata, const GhosttyClipboardWrite *_write);

    mutable std::mutex m_Lock;
    GhosttyTerminal m_Terminal = nullptr;
    GhosttyKeyEncoder m_KeyEncoder = nullptr;
    GhosttyMouseEncoder m_MouseEncoder = nullptr;

    uint16_t m_Cols = 80;
    uint16_t m_Rows = 24;
    uint32_t m_CellWidthPx = 0;
    uint32_t m_CellHeightPx = 0;
    bool m_RenderHeld = false;
    bool m_IsDarkScheme = true;
    std::array<GhosttyColorRgb, 256> m_Palette{};

    // Accumulated synchronously inside callbacks while m_Lock is held; flushed immediately after unlock.
    PendingEffects m_Pending;

    OutputCallback m_OnOutput;
    BellCallback m_OnBell;
    TitleChangedCallback m_OnTitleChanged;
    RenderHoldCallback m_OnRenderHoldChanged;
    ResetCallback m_OnReset;
    ClipboardWriteCallback m_OnClipboardWrite;
    ScreenUpdatedCallback m_OnScreenUpdated;
};

} // namespace nc::term
