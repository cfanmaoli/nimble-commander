// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Terminal.h"
#include "TerminalInternal.h"

#include <algorithm>
#include <array>
#include <cassert>
#include <cstring>

namespace nc::term {

namespace {

constexpr std::string_view g_XtversionString = "Nimble Commander";
constexpr std::string_view g_TerminfoName = "xterm-256color";

void MapCursorMode(CursorMode _mode, GhosttyCursorStyle &_out_style, bool &_out_blink) noexcept
{
    switch( _mode ) {
        case CursorMode::BlinkingBlock:
            _out_style = GHOSTTY_CURSOR_STYLE_BLOCK;
            _out_blink = true;
            break;
        case CursorMode::SteadyBlock:
            _out_style = GHOSTTY_CURSOR_STYLE_BLOCK;
            _out_blink = false;
            break;
        case CursorMode::BlinkingUnderline:
            _out_style = GHOSTTY_CURSOR_STYLE_UNDERLINE;
            _out_blink = true;
            break;
        case CursorMode::SteadyUnderline:
            _out_style = GHOSTTY_CURSOR_STYLE_UNDERLINE;
            _out_blink = false;
            break;
        case CursorMode::BlinkingBar:
            _out_style = GHOSTTY_CURSOR_STYLE_BAR;
            _out_blink = true;
            break;
        case CursorMode::SteadyBar:
            _out_style = GHOSTTY_CURSOR_STYLE_BAR;
            _out_blink = false;
            break;
    }
}

bool CellIsOccupied(const GhosttyGridRef &_ref) noexcept
{
    GhosttyCell cell = 0;
    if( ghostty_grid_ref_cell(&_ref, &cell) != GHOSTTY_SUCCESS )
        return false;
    bool has_text = false;
    if( ghostty_cell_get(cell, GHOSTTY_CELL_DATA_HAS_TEXT, &has_text) == GHOSTTY_SUCCESS && has_text )
        return true;
    uint32_t cp = 0;
    return ghostty_cell_get(cell, GHOSTTY_CELL_DATA_CODEPOINT, &cp) == GHOSTTY_SUCCESS && cp != 0;
}

constexpr GhosttyColorRgb ToGhosttyRGB(RGB8 _color) noexcept
{
    return {.r = _color.r, .g = _color.g, .b = _color.b};
}

std::optional<GhosttyKittyKeyFlags> QueryKittyKeyboardFlags(GhosttyTerminal _terminal) noexcept
{
    if( !_terminal )
        return std::nullopt;
    GhosttyKittyKeyFlags flags = GHOSTTY_KITTY_KEY_DISABLED;
    if( ghostty_terminal_get(_terminal, GHOSTTY_TERMINAL_DATA_KITTY_KEYBOARD_FLAGS, &flags) != GHOSTTY_SUCCESS )
        return std::nullopt;
    return flags;
}

} // namespace

struct Terminal::Impl {
    GhosttyTerminal terminal = nullptr;
    GhosttyKeyEncoder key_encoder = nullptr;
    GhosttyMouseEncoder mouse_encoder = nullptr;
    std::array<GhosttyColorRgb, 256> palette{};

    ~Impl()
    {
        if( mouse_encoder )
            ghostty_mouse_encoder_free(mouse_encoder);
        if( key_encoder )
            ghostty_key_encoder_free(key_encoder);
        if( terminal )
            ghostty_terminal_free(terminal);
    }

    static void OnWritePty(GhosttyTerminal _term, void *_userdata, const uint8_t *_data, size_t _len);
    static void OnBell(GhosttyTerminal _term, void *_userdata);
    static void OnTitleChanged(GhosttyTerminal _term, void *_userdata);
    static void OnRenderHold(GhosttyTerminal _term, void *_userdata, bool _held);
    static void OnReset(GhosttyTerminal _term, void *_userdata);
    static bool OnSize(GhosttyTerminal _term, void *_userdata, GhosttySizeReportSize *_out_size);
    static GhosttyString OnXtversion(GhosttyTerminal _term, void *_userdata);
    static bool OnColorScheme(GhosttyTerminal _term, void *_userdata, GhosttyColorScheme *_out_scheme);
    static void OnClipboardWrite(GhosttyTerminal _term, void *_userdata, const GhosttyClipboardWrite *_write);
};

Terminal::Terminal(uint16_t _cols, uint16_t _rows)
    : m_Impl(std::make_unique<Impl>()), m_Cols(std::max<uint16_t>(_cols, 1)), m_Rows(std::max<uint16_t>(_rows, 1))
{
    ghostty_color_palette_default(m_Impl->palette.data());

    const auto term_rc = ghostty_terminal_new(nullptr, &m_Impl->terminal, m_Cols, m_Rows);
    assert(term_rc == GHOSTTY_SUCCESS && m_Impl->terminal != nullptr);
    (void)term_rc;

    const auto key_rc = ghostty_key_encoder_new(nullptr, &m_Impl->key_encoder);
    assert(key_rc == GHOSTTY_SUCCESS && m_Impl->key_encoder != nullptr);
    (void)key_rc;

    const auto mouse_rc = ghostty_mouse_encoder_new(nullptr, &m_Impl->mouse_encoder);
    assert(mouse_rc == GHOSTTY_SUCCESS && m_Impl->mouse_encoder != nullptr);
    (void)mouse_rc;

    const bool track_last_cell = true;
    ghostty_mouse_encoder_set(m_Impl->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, &track_last_cell);

    // Configure defaults
    const size_t max_bytes = DefaultScrollbackMaxBytes;
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &max_bytes);

    // Disable Kitty graphics image storage until renderer supports drawing images
    const uint64_t zero_img_limit = 0;
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &zero_img_limit);

    // Enable Unicode grapheme cluster mode (mode 2027) and alternate-screen scroll (mode 1007) by default
    GhosttyTerminalModeConfig grapheme_mode{.mode = GHOSTTY_MODE_GRAPHEME_CLUSTER, .value = true};
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &grapheme_mode);

    GhosttyTerminalModeConfig alt_scroll_mode{.mode = GHOSTTY_MODE_MOUSE_ALTERNATE_SCROLL, .value = true};
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_MODE_DEFAULT, &alt_scroll_mode);

    // Pull scrollback rows back into the active screen when the terminal grows taller
    const bool pull_scrollback = true;
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_RESIZE_PULL_SCROLLBACK, &pull_scrollback);

    const GhosttyString terminfo_str{
        .ptr = reinterpret_cast<const uint8_t *>(g_TerminfoName.data()),
        .len = g_TerminfoName.size(),
    };
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_TERMINFO_NAME, &terminfo_str);

    // Install effects callbacks
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_USERDATA, this);
    ghostty_terminal_set(
        m_Impl->terminal, GHOSTTY_TERMINAL_OPT_WRITE_PTY, reinterpret_cast<const void *>(&Terminal::Impl::OnWritePty));
    ghostty_terminal_set(
        m_Impl->terminal, GHOSTTY_TERMINAL_OPT_BELL, reinterpret_cast<const void *>(&Terminal::Impl::OnBell));
    ghostty_terminal_set(m_Impl->terminal,
                         GHOSTTY_TERMINAL_OPT_TITLE_CHANGED,
                         reinterpret_cast<const void *>(&Terminal::Impl::OnTitleChanged));
    ghostty_terminal_set(m_Impl->terminal,
                         GHOSTTY_TERMINAL_OPT_RENDER_HOLD,
                         reinterpret_cast<const void *>(&Terminal::Impl::OnRenderHold));
    ghostty_terminal_set(
        m_Impl->terminal, GHOSTTY_TERMINAL_OPT_RESET, reinterpret_cast<const void *>(&Terminal::Impl::OnReset));
    ghostty_terminal_set(
        m_Impl->terminal, GHOSTTY_TERMINAL_OPT_SIZE, reinterpret_cast<const void *>(&Terminal::Impl::OnSize));
    ghostty_terminal_set(
        m_Impl->terminal, GHOSTTY_TERMINAL_OPT_XTVERSION, reinterpret_cast<const void *>(&Terminal::Impl::OnXtversion));
    ghostty_terminal_set(m_Impl->terminal,
                         GHOSTTY_TERMINAL_OPT_COLOR_SCHEME,
                         reinterpret_cast<const void *>(&Terminal::Impl::OnColorScheme));
    ghostty_terminal_set(m_Impl->terminal,
                         GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE,
                         reinterpret_cast<const void *>(&Terminal::Impl::OnClipboardWrite));
}

Terminal::~Terminal() = default;

void Terminal::Feed(Bytes _bytes)
{
    if( _bytes.empty() )
        return;

    PendingEffects effects;
    ScreenUpdatedCallback on_updated;
    {
        const std::lock_guard lock{m_Lock};
        ghostty_terminal_vt_write(m_Impl->terminal, reinterpret_cast<const uint8_t *>(_bytes.data()), _bytes.size());
        effects = std::exchange(m_Pending, {});
        on_updated = m_OnScreenUpdated;
    }

    FlushEffects(effects);
    if( on_updated )
        on_updated();
}

void Terminal::Feed(std::string_view _bytes)
{
    Feed(Bytes{reinterpret_cast<const std::byte *>(_bytes.data()), _bytes.size()});
}

void Terminal::Resize(uint16_t _cols, uint16_t _rows, uint32_t _cell_width_px, uint32_t _cell_height_px)
{
    const uint16_t cols = std::max<uint16_t>(_cols, 1);
    const uint16_t rows = std::max<uint16_t>(_rows, 1);

    PendingEffects effects;
    {
        const std::lock_guard lock{m_Lock};
        m_Cols = cols;
        m_Rows = rows;
        m_CellWidthPx = _cell_width_px;
        m_CellHeightPx = _cell_height_px;
        ghostty_terminal_resize(m_Impl->terminal, cols, rows, _cell_width_px, _cell_height_px);
        effects = std::exchange(m_Pending, {});
    }

    FlushEffects(effects);
}

void Terminal::Reset()
{
    PendingEffects effects;
    {
        const std::lock_guard lock{m_Lock};
        ghostty_terminal_reset(m_Impl->terminal);
        effects = std::exchange(m_Pending, {});
    }

    FlushEffects(effects);
}

void Terminal::SetScrollbackMaxBytes(size_t _max_bytes)
{
    const std::lock_guard lock{m_Lock};
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &_max_bytes);
}

void Terminal::SetResizePullScrollback(bool _pull)
{
    const std::lock_guard lock{m_Lock};
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_RESIZE_PULL_SCROLLBACK, &_pull);
}

void Terminal::SetForegroundColor(RGB8 _color)
{
    const auto ghostty = ToGhosttyRGB(_color);
    const std::lock_guard lock{m_Lock};
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &ghostty);
}

void Terminal::SetBackgroundColor(RGB8 _color)
{
    const auto ghostty = ToGhosttyRGB(_color);
    const std::lock_guard lock{m_Lock};
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &ghostty);
}

void Terminal::SetCursorColor(RGB8 _color)
{
    const auto ghostty = ToGhosttyRGB(_color);
    const std::lock_guard lock{m_Lock};
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &ghostty);
}

void Terminal::SetPalette(std::span<const RGB8, 256> _palette)
{
    const std::lock_guard lock{m_Lock};
    for( size_t i = 0; i < 256; ++i )
        m_Impl->palette[i] = ToGhosttyRGB(_palette[i]);
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, m_Impl->palette.data());
}

void Terminal::SetAnsiColor(uint8_t _index, RGB8 _color)
{
    const std::lock_guard lock{m_Lock};
    m_Impl->palette[_index] = ToGhosttyRGB(_color);
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, m_Impl->palette.data());
}

void Terminal::SetDefaultCursorMode(CursorMode _mode)
{
    GhosttyCursorStyle style = GHOSTTY_CURSOR_STYLE_BLOCK;
    bool blink = true;
    MapCursorMode(_mode, style, blink);

    const std::lock_guard lock{m_Lock};
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE, &style);
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK, &blink);
}

void Terminal::SetDarkColorScheme(bool _is_dark)
{
    const std::lock_guard lock{m_Lock};
    m_IsDarkScheme = _is_dark;
}

void Terminal::SetOnOutput(OutputCallback _callback)
{
    const std::lock_guard lock{m_Lock};
    m_OnOutput = std::move(_callback);
}

void Terminal::SetOnBell(BellCallback _callback)
{
    const std::lock_guard lock{m_Lock};
    m_OnBell = std::move(_callback);
}

void Terminal::SetOnTitleChanged(TitleChangedCallback _callback)
{
    const std::lock_guard lock{m_Lock};
    m_OnTitleChanged = std::move(_callback);
}

void Terminal::SetOnRenderHoldChanged(RenderHoldCallback _callback)
{
    const std::lock_guard lock{m_Lock};
    m_OnRenderHoldChanged = std::move(_callback);
}

void Terminal::SetOnReset(ResetCallback _callback)
{
    const std::lock_guard lock{m_Lock};
    m_OnReset = std::move(_callback);
}

void Terminal::SetOnClipboardWrite(ClipboardWriteCallback _callback)
{
    const std::lock_guard lock{m_Lock};
    m_OnClipboardWrite = std::move(_callback);
}

void Terminal::SetOnScreenUpdated(ScreenUpdatedCallback _callback)
{
    const std::lock_guard lock{m_Lock};
    m_OnScreenUpdated = std::move(_callback);
}

bool TerminalBackendAccess::UpdateRenderState(const Terminal &_term, GhosttyRenderState _render_state)
{
    if( !_render_state )
        return false;

    GhosttyResult begin_rc = GHOSTTY_INVALID_VALUE;
    {
        const std::lock_guard lock{_term.m_Lock};
        begin_rc = ghostty_render_state_begin_update(_render_state, _term.m_Impl->terminal);
    }
    if( begin_rc != GHOSTTY_SUCCESS )
        return false;

    return ghostty_render_state_end_update(_render_state) == GHOSTTY_SUCCESS;
}

PreparedRenderFrame
TerminalBackendAccess::PrepareRenderFrame(Terminal &_term, GhosttyRenderState _render_state, int64_t _desired_top_row)
{
    PreparedRenderFrame out;
    if( !_render_state )
        return out;

    GhosttyResult begin_rc = GHOSTTY_INVALID_VALUE;
    {
        const std::lock_guard lock{_term.m_Lock};
        GhosttyTerminal terminal = _term.m_Impl->terminal;

        GhosttyTerminalModeConfig rev_cfg{.mode = GHOSTTY_MODE_REVERSE_COLORS, .value = false};
        if( ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_MODE, &rev_cfg) == GHOSTTY_SUCCESS )
            out.reverse_video = rev_cfg.value;

        GhosttyTerminalScrollbar sb{};
        bool active = true;
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &sb);
        ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_VIEWPORT_ACTIVE, &active);

        const uint64_t bsl = sb.total > sb.len ? (sb.total - sb.len) : 0;
        const int64_t clamped_row = std::clamp<int64_t>(_desired_top_row, 0, static_cast<int64_t>(bsl));
        bool scrolled = false;
        if( static_cast<uint64_t>(clamped_row) >= bsl ) {
            if( !active ) {
                GhosttyTerminalScrollViewport behavior{};
                behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM;
                ghostty_terminal_scroll_viewport(terminal, behavior);
                scrolled = true;
            }
        }
        else if( static_cast<uint64_t>(clamped_row) != sb.offset ) {
            GhosttyTerminalScrollViewport behavior{};
            behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW;
            behavior.value.row = static_cast<size_t>(clamped_row);
            ghostty_terminal_scroll_viewport(terminal, behavior);
            scrolled = true;
        }
        if( scrolled ) {
            ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &sb);
            ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_VIEWPORT_ACTIVE, &active);
        }

        out.viewport_offset = static_cast<int64_t>(sb.offset);
        out.total_rows = sb.total;
        out.viewport_rows = sb.len;
        out.viewport_active = active;

        begin_rc = ghostty_render_state_begin_update(_render_state, terminal);
    }

    if( begin_rc != GHOSTTY_SUCCESS )
        return out;

    out.ok = (ghostty_render_state_end_update(_render_state) == GHOSTTY_SUCCESS);
    return out;
}

int Terminal::Width() const noexcept
{
    const std::lock_guard lock{m_Lock};
    uint16_t cols = 0;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_COLS, &cols);
    return static_cast<int>(cols);
}

int Terminal::Height() const noexcept
{
    const std::lock_guard lock{m_Lock};
    uint16_t rows = 0;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows);
    return static_cast<int>(rows);
}

int Terminal::CursorX() const noexcept
{
    const std::lock_guard lock{m_Lock};
    uint16_t x = 0;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &x);
    return static_cast<int>(x);
}

int Terminal::CursorY() const noexcept
{
    const std::lock_guard lock{m_Lock};
    uint16_t y = 0;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &y);
    return static_cast<int>(y);
}

size_t Terminal::ScrollbackRows() const noexcept
{
    const std::lock_guard lock{m_Lock};
    size_t rows = 0;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS, &rows);
    return rows;
}

size_t Terminal::TotalRows() const noexcept
{
    const std::lock_guard lock{m_Lock};
    size_t rows = 0;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_TOTAL_ROWS, &rows);
    return rows;
}

Terminal::ScrollbarState Terminal::GetScrollbar() const noexcept
{
    const std::lock_guard lock{m_Lock};
    GhosttyTerminalScrollbar sb{};
    bool active = true;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &sb);
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_VIEWPORT_ACTIVE, &active);
    return ScrollbarState{
        .total = sb.total,
        .offset = sb.offset,
        .len = sb.len,
        .viewport_active = active,
    };
}

bool Terminal::IsAlternateScreen() const noexcept
{
    const std::lock_guard lock{m_Lock};
    GhosttyTerminalScreen screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen);
    return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE;
}

bool Terminal::IsRenderHeld() const noexcept
{
    const std::lock_guard lock{m_Lock};
    return m_RenderHeld;
}

bool Terminal::VideoReverse() const noexcept
{
    return TerminalBackendAccess::GetMode(*this, GHOSTTY_MODE_REVERSE_COLORS);
}

bool Terminal::CursorVisible() const noexcept
{
    const std::lock_guard lock{m_Lock};
    bool visible = true;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_VISIBLE, &visible);
    return visible;
}

bool Terminal::HasMouseTracking() const noexcept
{
    const std::lock_guard lock{m_Lock};
    bool tracking = false;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &tracking);
    return tracking;
}

bool Terminal::FocusReportingEnabled() const noexcept
{
    return TerminalBackendAccess::GetMode(*this, GHOSTTY_MODE_FOCUS_EVENT);
}

bool Terminal::BracketedPasteEnabled() const noexcept
{
    return TerminalBackendAccess::GetMode(*this, GHOSTTY_MODE_BRACKETED_PASTE);
}

bool Terminal::ApplicationCursorKeysEnabled() const noexcept
{
    return TerminalBackendAccess::GetMode(*this, GHOSTTY_MODE_CURSOR_KEYS);
}

bool Terminal::AlternateScrollEnabled() const noexcept
{
    return TerminalBackendAccess::GetMode(*this, GHOSTTY_MODE_MOUSE_ALTERNATE_SCROLL);
}

std::optional<GhosttyKittyKeyFlags> TerminalBackendAccess::KittyKeyboardFlags(const Terminal &_term) noexcept
{
    const std::lock_guard lock{_term.m_Lock};
    if( !_term.m_Impl )
        return std::nullopt;
    return QueryKittyKeyboardFlags(_term.m_Impl->terminal);
}

std::string Terminal::Title() const
{
    const std::lock_guard lock{m_Lock};
    GhosttyString str{};
    if( ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_TITLE, &str) == GHOSTTY_SUCCESS && str.len > 0 )
        return {reinterpret_cast<const char *>(str.ptr), str.len};
    return {};
}

void Terminal::ScrollViewportTop()
{
    const std::lock_guard lock{m_Lock};
    GhosttyTerminalScrollViewport behavior{};
    behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_TOP;
    ghostty_terminal_scroll_viewport(m_Impl->terminal, behavior);
}

void Terminal::ScrollViewportBottom()
{
    const std::lock_guard lock{m_Lock};
    GhosttyTerminalScrollViewport behavior{};
    behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM;
    ghostty_terminal_scroll_viewport(m_Impl->terminal, behavior);
}

void Terminal::ScrollViewportDelta(intptr_t _delta)
{
    const std::lock_guard lock{m_Lock};
    GhosttyTerminalScrollViewport behavior{};
    behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA;
    behavior.value.delta = _delta;
    ghostty_terminal_scroll_viewport(m_Impl->terminal, behavior);
}

void Terminal::ScrollViewportRow(size_t _row)
{
    const std::lock_guard lock{m_Lock};
    GhosttyTerminalScrollViewport behavior{};
    behavior.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW;
    behavior.value.row = _row;
    ghostty_terminal_scroll_viewport(m_Impl->terminal, behavior);
}

std::optional<std::pair<int, int>> Terminal::OccupiedOnScreenLines() const
{
    const std::lock_guard lock{m_Lock};
    uint16_t cols = 0;
    uint16_t rows = 0;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_COLS, &cols);
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows);

    int first = -1;
    int last = -1;
    for( uint16_t y = 0; y < rows; ++y ) {
        bool row_occupied = false;
        for( uint16_t x = 0; x < cols; ++x ) {
            GhosttyGridRef ref{};
            GhosttyPoint pt{};
            pt.tag = GHOSTTY_POINT_TAG_ACTIVE;
            pt.value.coordinate = {.x = x, .y = y};
            if( ghostty_terminal_grid_ref(m_Impl->terminal, pt, &ref) == GHOSTTY_SUCCESS && CellIsOccupied(ref) ) {
                row_occupied = true;
                break;
            }
        }
        if( row_occupied ) {
            if( first < 0 )
                first = static_cast<int>(y);
            last = static_cast<int>(y);
        }
    }
    if( first < 0 )
        return std::nullopt;
    return std::make_pair(first, last + 1);
}

Terminal::PromptLineSnapshot Terminal::CapturePromptLineTail() const
{
    const std::lock_guard lock{m_Lock};
    uint16_t cols = 0;
    uint16_t rows = 0;
    uint16_t cx = 0;
    uint16_t cy = 0;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_COLS, &cols);
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows);
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &cx);
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &cy);

    PromptLineSnapshot snap;
    snap.cursor_x = static_cast<int>(cx);
    snap.cursor_y = static_cast<int>(cy);
    if( cy >= rows || cx >= cols )
        return snap;

    snap.tail.reserve(cols - cx);
    for( uint16_t x = cx; x < cols; ++x ) {
        GhosttyGridRef ref{};
        GhosttyPoint pt{};
        pt.tag = GHOSTTY_POINT_TAG_ACTIVE;
        pt.value.coordinate = {.x = x, .y = cy};
        uint32_t cp = 0;
        if( ghostty_terminal_grid_ref(m_Impl->terminal, pt, &ref) == GHOSTTY_SUCCESS ) {
            GhosttyCell cell = 0;
            if( ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS )
                ghostty_cell_get(cell, GHOSTTY_CELL_DATA_CODEPOINT, &cp);
        }
        snap.tail.push_back(static_cast<char32_t>(cp));
    }
    return snap;
}

bool Terminal::MatchesPromptLineTail(const PromptLineSnapshot &_snapshot) const
{
    const std::lock_guard lock{m_Lock};
    uint16_t cols = 0;
    uint16_t rows = 0;
    uint16_t cx = 0;
    uint16_t cy = 0;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_COLS, &cols);
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows);
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_X, &cx);
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &cy);

    if( static_cast<int>(cx) != _snapshot.cursor_x || static_cast<int>(cy) != _snapshot.cursor_y )
        return false;
    if( cy >= rows )
        return false;

    const uint16_t start_x = std::min<uint16_t>(cx, cols);
    const size_t tail_len = static_cast<size_t>(cols - start_x);
    const bool compare_orig = (_snapshot.tail.size() == tail_len);

    for( size_t i = 0; i < tail_len; ++i ) {
        GhosttyGridRef ref{};
        GhosttyPoint pt{};
        pt.tag = GHOSTTY_POINT_TAG_ACTIVE;
        pt.value.coordinate = {.x = static_cast<uint16_t>(start_x + i), .y = cy};
        uint32_t cp = 0;
        if( ghostty_terminal_grid_ref(m_Impl->terminal, pt, &ref) == GHOSTTY_SUCCESS ) {
            GhosttyCell cell = 0;
            if( ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS )
                ghostty_cell_get(cell, GHOSTTY_CELL_DATA_CODEPOINT, &cp);
        }
        const auto cur = static_cast<char32_t>(cp);
        if( compare_orig ) {
            const char32_t orig = _snapshot.tail[i];
            const bool cur_blank = (cur == 0 || cur == U' ');
            const bool orig_blank = (orig == 0 || orig == U' ');
            if( cur_blank && orig_blank )
                continue;
            if( cur != orig )
                return false;
        }
        else {
            if( cur != 0 && cur != U' ' )
                return false;
        }
    }
    return true;
}

void Terminal::ClearSelection()
{
    const std::lock_guard lock{m_Lock};
    ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, nullptr);
}

bool Terminal::HasSelection() const
{
    const std::lock_guard lock{m_Lock};
    GhosttySelection sel{};
    return ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_SELECTION, &sel) == GHOSTTY_SUCCESS;
}

bool Terminal::SelectWordAtViewport(uint16_t _col, uint16_t _row)
{
    const std::lock_guard lock{m_Lock};
    GhosttyPoint pt{};
    pt.tag = GHOSTTY_POINT_TAG_VIEWPORT;
    pt.value.coordinate = {.x = _col, .y = _row};
    GhosttyGridRef ref{};
    if( ghostty_terminal_grid_ref(m_Impl->terminal, pt, &ref) != GHOSTTY_SUCCESS )
        return false;

    auto opts = GHOSTTY_INIT_SIZED(GhosttyTerminalSelectWordOptions);
    opts.ref = ref;
    GhosttySelection sel{};
    if( ghostty_terminal_select_word(m_Impl->terminal, &opts, &sel) != GHOSTTY_SUCCESS ) {
        // Fallback to single cell if word selection returns NO_VALUE (e.g. empty cell)
        sel.start = ref;
        sel.end = ref;
        sel.rectangle = false;
    }
    return ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &sel) == GHOSTTY_SUCCESS;
}

bool Terminal::SelectLineAtViewport(uint16_t _col, uint16_t _row)
{
    const std::lock_guard lock{m_Lock};
    GhosttyPoint pt{};
    pt.tag = GHOSTTY_POINT_TAG_VIEWPORT;
    pt.value.coordinate = {.x = _col, .y = _row};
    GhosttyGridRef ref{};
    if( ghostty_terminal_grid_ref(m_Impl->terminal, pt, &ref) != GHOSTTY_SUCCESS )
        return false;

    auto opts = GHOSTTY_INIT_SIZED(GhosttyTerminalSelectLineOptions);
    opts.ref = ref;
    GhosttySelection sel{};
    if( ghostty_terminal_select_line(m_Impl->terminal, &opts, &sel) != GHOSTTY_SUCCESS )
        return false;
    return ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &sel) == GHOSTTY_SUCCESS;
}

bool Terminal::SelectRangeScreen(uint16_t _start_col,
                                 uint32_t _start_row,
                                 uint16_t _end_col,
                                 uint32_t _end_row,
                                 bool _rectangle)
{
    const std::lock_guard lock{m_Lock};
    GhosttyPoint start_pt{};
    start_pt.tag = GHOSTTY_POINT_TAG_SCREEN;
    start_pt.value.coordinate = {.x = _start_col, .y = _start_row};

    GhosttyPoint end_pt{};
    end_pt.tag = GHOSTTY_POINT_TAG_SCREEN;
    end_pt.value.coordinate = {.x = _end_col, .y = _end_row};

    GhosttySelection sel{};
    sel.rectangle = _rectangle;
    if( ghostty_terminal_grid_ref(m_Impl->terminal, start_pt, &sel.start) != GHOSTTY_SUCCESS )
        return false;
    if( ghostty_terminal_grid_ref(m_Impl->terminal, end_pt, &sel.end) != GHOSTTY_SUCCESS )
        return false;
    return ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &sel) == GHOSTTY_SUCCESS;
}

bool Terminal::SelectRangeViewport(uint16_t _start_col,
                                   uint16_t _start_row,
                                   uint16_t _end_col,
                                   uint16_t _end_row,
                                   bool _rectangle)
{
    const std::lock_guard lock{m_Lock};
    GhosttyPoint start_pt{};
    start_pt.tag = GHOSTTY_POINT_TAG_VIEWPORT;
    start_pt.value.coordinate = {.x = _start_col, .y = _start_row};

    GhosttyPoint end_pt{};
    end_pt.tag = GHOSTTY_POINT_TAG_VIEWPORT;
    end_pt.value.coordinate = {.x = _end_col, .y = _end_row};

    GhosttySelection sel{};
    sel.rectangle = _rectangle;
    if( ghostty_terminal_grid_ref(m_Impl->terminal, start_pt, &sel.start) != GHOSTTY_SUCCESS )
        return false;
    if( ghostty_terminal_grid_ref(m_Impl->terminal, end_pt, &sel.end) != GHOSTTY_SUCCESS )
        return false;
    return ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &sel) == GHOSTTY_SUCCESS;
}

bool Terminal::SelectAll()
{
    const std::lock_guard lock{m_Lock};
    GhosttySelection sel{};
    if( ghostty_terminal_select_all(m_Impl->terminal, &sel) != GHOSTTY_SUCCESS )
        return false;
    return ghostty_terminal_set(m_Impl->terminal, GHOSTTY_TERMINAL_OPT_SELECTION, &sel) == GHOSTTY_SUCCESS;
}

std::string Terminal::CopySelectionText() const
{
    const std::lock_guard lock{m_Lock};
    GhosttySelection sel{};
    if( ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_SELECTION, &sel) != GHOSTTY_SUCCESS )
        return {};

    GhosttyFormatter fmt = nullptr;
    if( ghostty_formatter_terminal_new(nullptr, &fmt, m_Impl->terminal) != GHOSTTY_SUCCESS || !fmt )
        return {};

    const GhosttyFormatterFormat emit = GHOSTTY_FORMATTER_FORMAT_PLAIN;
    const bool unwrap = true;
    const bool trim = true;
    ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_EMIT, &emit);
    ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_UNWRAP, &unwrap);
    ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_TRIM, &trim);
    ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_SELECTION, &sel);

    uint8_t *buf = nullptr;
    size_t len = 0;
    std::string out;
    if( ghostty_formatter_format_alloc(fmt, nullptr, &buf, &len) == GHOSTTY_SUCCESS && buf && len > 0 ) {
        out.assign(reinterpret_cast<const char *>(buf), len);
    }
    if( buf )
        ghostty_free(nullptr, buf, len);
    ghostty_formatter_free(fmt);
    return out;
}

EncodedKeyResult TerminalBackendAccess::EncodeKeyEventWithFlags(const Terminal &_term,
                                                                GhosttyKeyEvent _event,
                                                                GhosttyOptionAsAlt _option_as_alt)
{
    EncodedKeyResult result;
    if( !_event )
        return result;

    const std::lock_guard lock{_term.m_Lock};
    if( !_term.m_Impl || !_term.m_Impl->terminal || !_term.m_Impl->key_encoder )
        return result;

    result.kitty_flags = QueryKittyKeyboardFlags(_term.m_Impl->terminal);
    ghostty_key_encoder_set_from_terminal(_term.m_Impl->key_encoder, _term.m_Impl->terminal);
    ghostty_key_encoder_set(_term.m_Impl->key_encoder, GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &_option_as_alt);

    std::array<uint8_t, 128> stack_buf{};
    size_t written = 0;
    const auto rc =
        ghostty_key_encoder_encode(_term.m_Impl->key_encoder, _event, stack_buf.data(), stack_buf.size(), &written);
    if( rc == GHOSTTY_SUCCESS ) {
        result.bytes.assign(reinterpret_cast<const char *>(stack_buf.data()), written);
    }
    else if( rc == GHOSTTY_OUT_OF_SPACE && written > 0 ) {
        std::string out(written, '\0');
        if( ghostty_key_encoder_encode(
                _term.m_Impl->key_encoder, _event, reinterpret_cast<uint8_t *>(out.data()), out.size(), &written) ==
            GHOSTTY_SUCCESS ) {
            out.resize(written);
            result.bytes = std::move(out);
        }
    }
    return result;
}

std::string
TerminalBackendAccess::EncodeKeyEvent(const Terminal &_term, GhosttyKeyEvent _event, GhosttyOptionAsAlt _option_as_alt)
{
    return EncodeKeyEventWithFlags(_term, _event, _option_as_alt).bytes;
}

std::string TerminalBackendAccess::EncodeMouseEvent(const Terminal &_term,
                                                    GhosttyMouseEvent _event,
                                                    const GhosttyMouseEncoderSize &_size,
                                                    bool _any_button_pressed)
{
    if( !_event )
        return {};

    const std::lock_guard lock{_term.m_Lock};
    ghostty_mouse_encoder_set_from_terminal(_term.m_Impl->mouse_encoder, _term.m_Impl->terminal);
    ghostty_mouse_encoder_set(_term.m_Impl->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &_size);
    ghostty_mouse_encoder_set(
        _term.m_Impl->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &_any_button_pressed);

    std::array<uint8_t, 64> stack_buf{};
    size_t written = 0;
    const auto rc =
        ghostty_mouse_encoder_encode(_term.m_Impl->mouse_encoder, _event, stack_buf.data(), stack_buf.size(), &written);
    if( rc == GHOSTTY_SUCCESS )
        return {reinterpret_cast<const char *>(stack_buf.data()), written};
    if( rc == GHOSTTY_OUT_OF_SPACE && written > 0 ) {
        std::string out(written, '\0');
        if( ghostty_mouse_encoder_encode(
                _term.m_Impl->mouse_encoder, _event, reinterpret_cast<uint8_t *>(out.data()), out.size(), &written) ==
            GHOSTTY_SUCCESS ) {
            out.resize(written);
            return out;
        }
    }
    return {};
}

std::string Terminal::EncodePaste(std::string_view _utf8) const
{
    if( _utf8.empty() )
        return {};

    const bool bracketed = BracketedPasteEnabled();
    std::string mutable_data(_utf8);
    size_t needed = 0;
    const auto query_rc =
        ghostty_paste_encode(mutable_data.data(), mutable_data.size(), bracketed, nullptr, 0, &needed);
    if( query_rc == GHOSTTY_SUCCESS )
        return {};
    if( query_rc != GHOSTTY_OUT_OF_SPACE || needed == 0 )
        return {};

    std::string out(needed, '\0');
    size_t written = 0;
    if( ghostty_paste_encode(mutable_data.data(),
                             mutable_data.size(),
                             bracketed,
                             reinterpret_cast<uint8_t *>(out.data()),
                             out.size(),
                             &written) == GHOSTTY_SUCCESS ) {
        out.resize(written);
        return out;
    }
    return {};
}

std::string Terminal::EncodeFocus(bool _focused) const
{
    if( !FocusReportingEnabled() )
        return {};

    std::array<uint8_t, 8> buf{};
    size_t written = 0;
    const auto ev = _focused ? GHOSTTY_FOCUS_GAINED : GHOSTTY_FOCUS_LOST;
    if( ghostty_focus_encode(ev, buf.data(), buf.size(), &written) == GHOSTTY_SUCCESS && written > 0 )
        return {reinterpret_cast<const char *>(buf.data()), written};
    return {};
}

std::string Terminal::DumpActiveScreenAsASCII() const
{
    const std::lock_guard lock{m_Lock};
    uint16_t cols = 0;
    uint16_t rows = 0;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_COLS, &cols);
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows);

    std::string out;
    out.reserve(static_cast<size_t>(cols) * static_cast<size_t>(rows));
    for( uint16_t y = 0; y < rows; ++y ) {
        for( uint16_t x = 0; x < cols; ++x ) {
            GhosttyGridRef ref{};
            GhosttyPoint pt{};
            pt.tag = GHOSTTY_POINT_TAG_ACTIVE;
            pt.value.coordinate = {.x = x, .y = y};
            char ch = ' ';
            if( ghostty_terminal_grid_ref(m_Impl->terminal, pt, &ref) == GHOSTTY_SUCCESS ) {
                GhosttyCell cell = 0;
                if( ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS ) {
                    uint32_t cp = 0;
                    if( ghostty_cell_get(cell, GHOSTTY_CELL_DATA_CODEPOINT, &cp) == GHOSTTY_SUCCESS && cp >= 32 &&
                        cp < 127 ) {
                        ch = static_cast<char>(cp);
                    }
                }
            }
            out.push_back(ch);
        }
    }
    return out;
}

std::u32string Terminal::DumpActiveScreenAsUTF32(bool _break_lines, bool _pad_wide_tail) const
{
    const std::lock_guard lock{m_Lock};
    uint16_t cols = 0;
    uint16_t rows = 0;
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_COLS, &cols);
    ghostty_terminal_get(m_Impl->terminal, GHOSTTY_TERMINAL_DATA_ROWS, &rows);

    std::u32string out;
    out.reserve(static_cast<size_t>(cols) * static_cast<size_t>(rows));
    std::array<uint32_t, 16> stack_cps{};
    std::vector<uint32_t> heap_cps;

    for( uint16_t y = 0; y < rows; ++y ) {
        if( _break_lines && y > 0 )
            out.push_back(U'\n');
        for( uint16_t x = 0; x < cols; ++x ) {
            GhosttyGridRef ref{};
            GhosttyPoint pt{};
            pt.tag = GHOSTTY_POINT_TAG_ACTIVE;
            pt.value.coordinate = {.x = x, .y = y};
            if( ghostty_terminal_grid_ref(m_Impl->terminal, pt, &ref) != GHOSTTY_SUCCESS ) {
                out.push_back(U' ');
                continue;
            }
            GhosttyCell cell = 0;
            if( ghostty_grid_ref_cell(&ref, &cell) != GHOSTTY_SUCCESS ) {
                out.push_back(U' ');
                continue;
            }
            GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
            ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &wide);
            if( wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ) {
                if( _pad_wide_tail )
                    out.push_back(U' ');
                continue;
            }
            if( wide == GHOSTTY_CELL_WIDE_SPACER_HEAD ) {
                out.push_back(U' ');
                continue;
            }

            size_t count = 0;
            const auto rc = ghostty_grid_ref_graphemes(&ref, stack_cps.data(), stack_cps.size(), &count);
            if( rc == GHOSTTY_SUCCESS ) {
                if( count == 0 ) {
                    out.push_back(U' ');
                }
                else {
                    for( size_t i = 0; i < count; ++i )
                        out.push_back(static_cast<char32_t>(stack_cps[i]));
                }
            }
            else if( rc == GHOSTTY_OUT_OF_SPACE && count > 0 ) {
                heap_cps.resize(count);
                if( ghostty_grid_ref_graphemes(&ref, heap_cps.data(), heap_cps.size(), &count) == GHOSTTY_SUCCESS ) {
                    for( size_t i = 0; i < count; ++i )
                        out.push_back(static_cast<char32_t>(heap_cps[i]));
                }
            }
            else {
                out.push_back(U' ');
            }
        }
    }
    return out;
}

std::string Terminal::FormatPlainText(bool _unwrap, bool _trim) const
{
    const std::lock_guard lock{m_Lock};
    GhosttyFormatter fmt = nullptr;
    if( ghostty_formatter_terminal_new(nullptr, &fmt, m_Impl->terminal) != GHOSTTY_SUCCESS || !fmt )
        return {};

    const GhosttyFormatterFormat emit = GHOSTTY_FORMATTER_FORMAT_PLAIN;
    ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_EMIT, &emit);
    ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_UNWRAP, &_unwrap);
    ghostty_formatter_set(fmt, GHOSTTY_FORMATTER_OPT_TRIM, &_trim);

    uint8_t *buf = nullptr;
    size_t len = 0;
    std::string out;
    if( ghostty_formatter_format_alloc(fmt, nullptr, &buf, &len) == GHOSTTY_SUCCESS && buf && len > 0 ) {
        out.assign(reinterpret_cast<const char *>(buf), len);
    }
    if( buf )
        ghostty_free(nullptr, buf, len);
    ghostty_formatter_free(fmt);
    return out;
}

CellStyleSummary TerminalBackendAccess::InspectActiveCell(const Terminal &_term, uint16_t _x, uint16_t _y)
{
    const std::lock_guard lock{_term.m_Lock};
    CellStyleSummary summary;
    GhosttyPoint pt{};
    pt.tag = GHOSTTY_POINT_TAG_ACTIVE;
    pt.value.coordinate = {.x = _x, .y = _y};
    GhosttyGridRef ref{};
    if( ghostty_terminal_grid_ref(_term.m_Impl->terminal, pt, &ref) != GHOSTTY_SUCCESS )
        return summary;

    GhosttyCell cell = 0;
    if( ghostty_grid_ref_cell(&ref, &cell) == GHOSTTY_SUCCESS ) {
        ghostty_cell_get(cell, GHOSTTY_CELL_DATA_HAS_TEXT, &summary.has_text);
        ghostty_cell_get(cell, GHOSTTY_CELL_DATA_WIDE, &summary.wide);
    }
    ghostty_grid_ref_style(&ref, &summary.style);
    return summary;
}

void TerminalBackendAccess::SetMode(Terminal &_term, GhosttyMode _mode, bool _enabled)
{
    const std::lock_guard lock{_term.m_Lock};
    GhosttyTerminalModeConfig cfg{.mode = _mode, .value = _enabled};
    ghostty_terminal_set(_term.m_Impl->terminal, GHOSTTY_TERMINAL_OPT_MODE, &cfg);
}

bool TerminalBackendAccess::GetMode(const Terminal &_term, GhosttyMode _mode) noexcept
{
    const std::lock_guard lock{_term.m_Lock};
    GhosttyTerminalModeConfig cfg{.mode = _mode, .value = false};
    if( ghostty_terminal_get(_term.m_Impl->terminal, GHOSTTY_TERMINAL_DATA_MODE, &cfg) == GHOSTTY_SUCCESS )
        return cfg.value;
    return false;
}

void Terminal::FlushEffects(PendingEffects &_effects)
{
    if( _effects.IsEmpty() )
        return;

    OutputCallback on_output;
    BellCallback on_bell;
    TitleChangedCallback on_title;
    RenderHoldCallback on_render_hold;
    ResetCallback on_reset;
    ClipboardWriteCallback on_clipboard;
    {
        const std::lock_guard lock{m_Lock};
        if( !_effects.pty_writes.empty() )
            on_output = m_OnOutput;
        if( _effects.bell )
            on_bell = m_OnBell;
        if( _effects.title )
            on_title = m_OnTitleChanged;
        if( _effects.render_hold )
            on_render_hold = m_OnRenderHoldChanged;
        if( _effects.reset )
            on_reset = m_OnReset;
        if( _effects.clipboard_write )
            on_clipboard = m_OnClipboardWrite;
    }

    if( on_output )
        on_output(_effects.pty_writes);
    if( on_bell )
        on_bell();
    if( on_title && _effects.title )
        on_title(*_effects.title);
    if( on_render_hold && _effects.render_hold )
        on_render_hold(*_effects.render_hold);
    if( on_reset )
        on_reset();
    if( on_clipboard && _effects.clipboard_write )
        on_clipboard(*_effects.clipboard_write);
}

void Terminal::Impl::OnWritePty(GhosttyTerminal /*_term*/, void *_userdata, const uint8_t *_data, size_t _len)
{
    if( !_userdata || !_data || _len == 0 )
        return;
    try {
        auto *self = static_cast<Terminal *>(_userdata);
        const auto *begin = reinterpret_cast<const std::byte *>(_data);
        self->m_Pending.pty_writes.insert(self->m_Pending.pty_writes.end(), begin, begin + _len);
    } catch( ... ) {
    }
}

void Terminal::Impl::OnBell(GhosttyTerminal /*_term*/, void *_userdata)
{
    if( !_userdata )
        return;
    auto *self = static_cast<Terminal *>(_userdata);
    self->m_Pending.bell = true;
}

void Terminal::Impl::OnTitleChanged(GhosttyTerminal _term, void *_userdata)
{
    if( !_userdata )
        return;
    try {
        auto *self = static_cast<Terminal *>(_userdata);
        GhosttyString str{};
        if( ghostty_terminal_get(_term, GHOSTTY_TERMINAL_DATA_TITLE, &str) == GHOSTTY_SUCCESS ) {
            self->m_Pending.title = (str.ptr != nullptr && str.len > 0)
                                        ? std::string(reinterpret_cast<const char *>(str.ptr), str.len)
                                        : std::string{};
        }
    } catch( ... ) {
    }
}

void Terminal::Impl::OnRenderHold(GhosttyTerminal /*_term*/, void *_userdata, bool _held)
{
    if( !_userdata )
        return;
    auto *self = static_cast<Terminal *>(_userdata);
    self->m_RenderHeld = _held;
    self->m_Pending.render_hold = _held;
}

void Terminal::Impl::OnReset(GhosttyTerminal /*_term*/, void *_userdata)
{
    if( !_userdata )
        return;
    try {
        auto *self = static_cast<Terminal *>(_userdata);
        self->m_Pending.reset = true;
        self->m_Pending.title = std::string{};
    } catch( ... ) {
    }
}

bool Terminal::Impl::OnSize(GhosttyTerminal /*_term*/, void *_userdata, GhosttySizeReportSize *_out_size)
{
    if( !_userdata || !_out_size )
        return false;
    auto *self = static_cast<Terminal *>(_userdata);
    _out_size->rows = self->m_Rows;
    _out_size->columns = self->m_Cols;
    _out_size->cell_width = self->m_CellWidthPx;
    _out_size->cell_height = self->m_CellHeightPx;
    return true;
}

GhosttyString Terminal::Impl::OnXtversion(GhosttyTerminal /*_term*/, void * /*_userdata*/)
{
    return GhosttyString{
        .ptr = reinterpret_cast<const uint8_t *>(g_XtversionString.data()),
        .len = g_XtversionString.size(),
    };
}

bool Terminal::Impl::OnColorScheme(GhosttyTerminal /*_term*/, void *_userdata, GhosttyColorScheme *_out_scheme)
{
    if( !_userdata || !_out_scheme )
        return false;
    auto *self = static_cast<Terminal *>(_userdata);
    *_out_scheme = self->m_IsDarkScheme ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT;
    return true;
}

void Terminal::Impl::OnClipboardWrite(GhosttyTerminal /*_term*/, void *_userdata, const GhosttyClipboardWrite *_write)
{
    if( !_userdata || !_write )
        return;
    auto reply = GHOSTTY_INIT_SIZED(GhosttyClipboardWriteReply);
    reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED;
    try {
        auto *self = static_cast<Terminal *>(_userdata);
        if( !self->m_OnClipboardWrite ) {
            if( _write->reply )
                _write->reply(_write, &reply);
            return;
        }

        if( _write->contents_len == 0 || _write->contents == nullptr ) {
            self->m_Pending.clipboard_write = std::string{};
            reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS;
        }
        else {
            bool found_text = false;
            for( size_t i = 0; i < _write->contents_len; ++i ) {
                const auto &c = _write->contents[i];
                const std::string_view mime =
                    (c.mime.ptr != nullptr && c.mime.len > 0)
                        ? std::string_view(reinterpret_cast<const char *>(c.mime.ptr), c.mime.len)
                        : std::string_view{};
                if( mime.starts_with("text/plain") || mime.empty() ) {
                    self->m_Pending.clipboard_write =
                        (c.data.ptr != nullptr && c.data.len > 0)
                            ? std::string(reinterpret_cast<const char *>(c.data.ptr), c.data.len)
                            : std::string{};
                    found_text = true;
                    break;
                }
            }
            reply.result =
                found_text ? GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS : GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED;
        }
    } catch( ... ) {
        reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED;
    }
    if( _write->reply )
        _write->reply(_write, &reply);
}

} // namespace nc::term
