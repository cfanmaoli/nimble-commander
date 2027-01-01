// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Log.h>
#include <Task.h>
#include <Terminal.h>
#include "../source/TerminalInternal.h"
#include "Tests.h"

#include <atomic>
#include <thread>

namespace {

using namespace nc::term;

#define PREFIX "nc::term::Terminal "

TEST_CASE(PREFIX "basic output and cursor movement")
{
    Terminal term(10, 6);
    term.Feed("Hello\r\nWorld");
    CHECK(term.Width() == 10);
    CHECK(term.Height() == 6);
    CHECK(term.CursorX() == 5);
    CHECK(term.CursorY() == 1);
    CHECK(term.DumpActiveScreenAsASCII() == "Hello     "
                                            "World     "
                                            "          "
                                            "          "
                                            "          "
                                            "          ");
}

TEST_CASE(PREFIX "24-bit truecolor and SGR styles")
{
    Terminal term(20, 4);
    term.Feed("\x1b[1;3;4:3;9;38;2;12;34;56;48;2;78;90;123mX\x1b[0m");

    const auto cell = TerminalBackendAccess::InspectActiveCell(term, 0, 0);
    CHECK(cell.has_text == true);
    CHECK((cell.style.flags & GHOSTTY_STYLE_FLAG_BOLD) != 0);
    CHECK((cell.style.flags & GHOSTTY_STYLE_FLAG_ITALIC) != 0);
    CHECK((cell.style.flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH) != 0);
    CHECK(GHOSTTY_STYLE_UNDERLINE(cell.style) == GHOSTTY_SGR_UNDERLINE_CURLY);

    REQUIRE(cell.style.fg_color.tag == GHOSTTY_STYLE_COLOR_RGB);
    CHECK(cell.style.fg_color.value.rgb.r == 12);
    CHECK(cell.style.fg_color.value.rgb.g == 34);
    CHECK(cell.style.fg_color.value.rgb.b == 56);

    REQUIRE(cell.style.bg_color.tag == GHOSTTY_STYLE_COLOR_RGB);
    CHECK(cell.style.bg_color.value.rgb.r == 78);
    CHECK(cell.style.bg_color.value.rgb.g == 90);
    CHECK(cell.style.bg_color.value.rgb.b == 123);
}

TEST_CASE(PREFIX "effects callbacks: write_pty, bell, title, render hold, osc52, reset")
{
    Terminal term(80, 24);
    std::string pty_out;
    int bell_count = 0;
    std::string last_title;
    std::vector<bool> hold_events;
    std::string clipboard_text;
    int reset_count = 0;

    term.SetOnOutput(
        [&](Terminal::Bytes _bytes) { pty_out.append(reinterpret_cast<const char *>(_bytes.data()), _bytes.size()); });
    term.SetOnBell([&] { ++bell_count; });
    term.SetOnTitleChanged([&](const std::string &_t) { last_title = _t; });
    term.SetOnRenderHoldChanged([&](bool _held) { hold_events.push_back(_held); });
    term.SetOnClipboardWrite([&](std::string_view _text) { clipboard_text = std::string(_text); });
    term.SetOnReset([&] { ++reset_count; });

    // Cursor position report (DSR 6)
    term.Feed("\x1b[3;5H\x1b[6n");
    CHECK(pty_out == "\x1b[3;5R");

    // Bell + Title
    term.Feed("\x07\x1b]2;NimbleTerm\x07");
    CHECK(bell_count == 1);
    CHECK(last_title == "NimbleTerm");
    CHECK(term.Title() == "NimbleTerm");

    // Synchronized output (Mode 2026)
    term.Feed("\x1b[?2026h");
    CHECK(term.IsRenderHeld() == true);
    term.Feed("\x1b[?2026l");
    CHECK(term.IsRenderHeld() == false);
    REQUIRE(hold_events.size() == 2);
    CHECK(hold_events[0] == true);
    CHECK(hold_events[1] == false);

    // OSC 52 clipboard write ("hello" -> aGVsbG8=)
    term.Feed("\x1b]52;c;aGVsbG8=\x07");
    CHECK(clipboard_text == "hello");

    // Full reset (RIS)
    term.Feed("\x1b"
              "c");
    CHECK(reset_count == 1);
    CHECK(term.Title().empty());
}

TEST_CASE(PREFIX "scrollback and viewport navigation")
{
    Terminal term(20, 4);
    for( int i = 0; i < 10; ++i ) {
        term.Feed("Line " + std::to_string(i) + "\r\n");
    }

    CHECK(term.ScrollbackRows() > 0);
    const auto sb_bottom = term.GetScrollbar();
    CHECK(sb_bottom.viewport_active == true);
    CHECK(sb_bottom.len == 4);
    CHECK(sb_bottom.total == term.TotalRows());
    CHECK(sb_bottom.offset == sb_bottom.total - sb_bottom.len);

    term.ScrollViewportTop();
    const auto sb_top = term.GetScrollbar();
    CHECK(sb_top.viewport_active == false);
    CHECK(sb_top.offset == 0);

    term.ScrollViewportRow(2);
    CHECK(term.GetScrollbar().offset == 2);

    term.ScrollViewportBottom();
    CHECK(term.GetScrollbar().viewport_active == true);
}

TEST_CASE(PREFIX "resize and reflow")
{
    Terminal term(10, 4);
    term.Feed("0123456789ABCDEF");
    CHECK(term.DumpActiveScreenAsASCII() == "0123456789"
                                            "ABCDEF    "
                                            "          "
                                            "          ");

    // Widening reflows the wrapped line back into one line
    term.Resize(20, 4);
    CHECK(term.Width() == 20);
    CHECK(term.DumpActiveScreenAsASCII() == "0123456789ABCDEF    "
                                            "                    "
                                            "                    "
                                            "                    ");
}

TEST_CASE(PREFIX "Unicode grapheme clusters and CJK width")
{
    Terminal term(10, 2);
    const auto utf8 = u8"中👨‍👩‍👧‍👦A";
    term.Feed(std::string_view(reinterpret_cast<const char *>(utf8), std::char_traits<char8_t>::length(utf8)));

    // '中' (2 cols) + '👨‍👩‍👧‍👦' (2 cols) + 'A' (1 col) = col 5
    CHECK(term.CursorX() == 5);
    CHECK(TerminalBackendAccess::InspectActiveCell(term, 0, 0).wide == GHOSTTY_CELL_WIDE_WIDE);
    CHECK(TerminalBackendAccess::InspectActiveCell(term, 1, 0).wide == GHOSTTY_CELL_WIDE_SPACER_TAIL);
    CHECK(TerminalBackendAccess::InspectActiveCell(term, 2, 0).wide == GHOSTTY_CELL_WIDE_WIDE);
    CHECK(TerminalBackendAccess::InspectActiveCell(term, 3, 0).wide == GHOSTTY_CELL_WIDE_SPACER_TAIL);
    CHECK(TerminalBackendAccess::InspectActiveCell(term, 4, 0).wide == GHOSTTY_CELL_WIDE_NARROW);
}

TEST_CASE(PREFIX "OccupiedOnScreenLines and PromptLineSnapshot for overlapped terminal")
{
    Terminal term(20, 6);
    CHECK(term.OccupiedOnScreenLines() == std::nullopt);

    term.Feed("$ ");
    const auto occ1 = term.OccupiedOnScreenLines();
    REQUIRE(occ1.has_value());
    CHECK(occ1->first == 0);
    CHECK(occ1->second == 1);

    const auto snap = term.CapturePromptLineTail();
    CHECK(snap.cursor_x == 2);
    CHECK(snap.cursor_y == 0);
    CHECK(term.MatchesPromptLineTail(snap) == true);

    // User types 'l'
    term.Feed("l");
    CHECK(term.MatchesPromptLineTail(snap) == false);

    // User backspaces and clears
    term.Feed("\b \b");
    CHECK(term.MatchesPromptLineTail(snap) == true);

    // More output occupies row 3
    term.Feed("\x1b[4;1HOutput");
    const auto occ2 = term.OccupiedOnScreenLines();
    REQUIRE(occ2.has_value());
    CHECK(occ2->first == 0);
    CHECK(occ2->second == 4);
}

TEST_CASE(PREFIX "selection and formatter text copy with unwrap")
{
    Terminal term(10, 4);
    term.Feed("hello_world_long\r\nsecond");

    CHECK(term.HasSelection() == false);
    REQUIRE(term.SelectWordAtViewport(1, 0));
    CHECK(term.HasSelection() == true);
    CHECK(term.CopySelectionText() == "hello_world_long");

    REQUIRE(term.SelectLineAtViewport(0, 2));
    CHECK(term.CopySelectionText() == "second");

    REQUIRE(term.SelectRangeViewport(0, 2, 2, 2));
    CHECK(term.CopySelectionText() == "sec");

    term.ClearSelection();
    CHECK(term.HasSelection() == false);
}

TEST_CASE(PREFIX "input encoding: keys, mouse, paste, focus")
{
    Terminal term(80, 24);

    GhosttyKeyEvent key = nullptr;
    REQUIRE(ghostty_key_event_new(nullptr, &key) == GHOSTTY_SUCCESS);
    ghostty_key_event_set_action(key, GHOSTTY_KEY_ACTION_PRESS);
    ghostty_key_event_set_key(key, GHOSTTY_KEY_ARROW_UP);
    CHECK(TerminalBackendAccess::EncodeKeyEvent(term, key) == "\x1b[A");

    // Enable DECCKM (Application cursor keys)
    term.Feed("\x1b[?1h");
    CHECK(term.ApplicationCursorKeysEnabled() == true);
    CHECK(TerminalBackendAccess::EncodeKeyEvent(term, key) == "\x1bOA");
    ghostty_key_event_free(key);

    // Kitty keyboard flags + atomic EncodeKeyEventWithFlags snapshot consistency
    const auto initial_flags = TerminalBackendAccess::KittyKeyboardFlags(term);
    REQUIRE(initial_flags.has_value());
    CHECK(*initial_flags == GHOSTTY_KITTY_KEY_DISABLED);

    GhosttyKeyEvent esc = nullptr;
    REQUIRE(ghostty_key_event_new(nullptr, &esc) == GHOSTTY_SUCCESS);
    ghostty_key_event_set_action(esc, GHOSTTY_KEY_ACTION_PRESS);
    ghostty_key_event_set_key(esc, GHOSTTY_KEY_ESCAPE);

    const auto legacy_esc = TerminalBackendAccess::EncodeKeyEventWithFlags(term, esc);
    REQUIRE(legacy_esc.kitty_flags.has_value());
    CHECK(*legacy_esc.kitty_flags == GHOSTTY_KITTY_KEY_DISABLED);
    CHECK(legacy_esc.bytes == "\x1b");

    term.Feed("\x1b[>1u");
    const auto kitty_esc = TerminalBackendAccess::EncodeKeyEventWithFlags(term, esc);
    REQUIRE(kitty_esc.kitty_flags.has_value());
    CHECK((*kitty_esc.kitty_flags & GHOSTTY_KITTY_KEY_DISAMBIGUATE) != 0);
    CHECK(kitty_esc.bytes == "\x1b[27u");

    // Concurrent Kitty mode toggling must never yield a mismatched (bytes, kitty_flags) pair.
    std::atomic<bool> stop_toggle{false};
    std::thread toggler([&] {
        for( int i = 0; i < 200; ++i ) {
            term.Feed("\x1b[<u");
            term.Feed("\x1b[>1u");
        }
        term.Feed("\x1b[<u");
        stop_toggle.store(true, std::memory_order_release);
    });
    while( !stop_toggle.load(std::memory_order_acquire) ) {
        const auto snap = TerminalBackendAccess::EncodeKeyEventWithFlags(term, esc);
        REQUIRE(snap.kitty_flags.has_value());
        if( (*snap.kitty_flags & GHOSTTY_KITTY_KEY_DISAMBIGUATE) != 0 )
            CHECK(snap.bytes == "\x1b[27u");
        else
            CHECK(snap.bytes == "\x1b");
    }
    toggler.join();
    ghostty_key_event_free(esc);

    // Paste: unbracketed vs bracketed
    CHECK(term.EncodePaste("abc") == "abc");
    term.Feed("\x1b[?2004h");
    CHECK(term.BracketedPasteEnabled() == true);
    CHECK(term.EncodePaste("abc") == "\x1b[200~abc\x1b[201~");

    // Focus reporting (Mode 1004)
    CHECK(term.EncodeFocus(true).empty());
    term.Feed("\x1b[?1004h");
    CHECK(term.EncodeFocus(true) == "\x1b[I");
    CHECK(term.EncodeFocus(false) == "\x1b[O");

    // Mouse SGR encoding
    term.Feed("\x1b[?1000h\x1b[?1006h");
    CHECK(term.HasMouseTracking() == true);
    GhosttyMouseEvent mev = nullptr;
    REQUIRE(ghostty_mouse_event_new(nullptr, &mev) == GHOSTTY_SUCCESS);
    ghostty_mouse_event_set_action(mev, GHOSTTY_MOUSE_ACTION_PRESS);
    ghostty_mouse_event_set_button(mev, GHOSTTY_MOUSE_BUTTON_LEFT);
    ghostty_mouse_event_set_position(mev, GhosttyMousePosition{.x = 15.f, .y = 25.f});
    auto sz = GHOSTTY_INIT_SIZED(GhosttyMouseEncoderSize);
    sz.screen_width = 800;
    sz.screen_height = 480;
    sz.cell_width = 10;
    sz.cell_height = 20;
    CHECK(TerminalBackendAccess::EncodeMouseEvent(term, mev, sz, true) == "\x1b[<0;2;2M");
    ghostty_mouse_event_free(mev);
}

TEST_CASE(PREFIX "concurrent Feed and UpdateRenderState")
{
    Terminal term(80, 24);
    GhosttyRenderState rs = nullptr;
    REQUIRE(ghostty_render_state_new(nullptr, &rs) == GHOSTTY_SUCCESS);

    std::atomic<bool> done{false};
    std::thread writer([&] {
        for( int i = 0; i < 200; ++i ) {
            term.Feed("Line " + std::to_string(i) + " \x1b[32mOK\x1b[0m\r\n");
        }
        done.store(true, std::memory_order_release);
    });

    int updates = 0;
    while( !done.load(std::memory_order_acquire) ) {
        CHECK(TerminalBackendAccess::UpdateRenderState(term, rs));
        ++updates;
    }
    writer.join();
    CHECK(TerminalBackendAccess::UpdateRenderState(term, rs));
    CHECK(updates >= 0);

    ghostty_render_state_free(rs);
}

TEST_CASE(PREFIX "environment variables and FormatRawInput")
{
    struct TestTask : Task {
        using Task::BuildEnv;
    };
    const auto env = TestTask::BuildEnv();
    auto find_env = [&](std::string_view _key) -> std::string_view {
        for( const auto &[k, v] : env )
            if( k == _key )
                return v;
        return {};
    };
    CHECK(find_env("TERM") == "xterm-256color");
    CHECK(find_env("COLORTERM") == "truecolor");
    CHECK(find_env("TERM_PROGRAM") == "Nimble_Commander");

    const std::string sample = "A\x1B\r\n\x7F";
    const auto bytes = std::as_bytes(std::span<const char>(sample.data(), sample.size()));
    CHECK(FormatRawInput(bytes) == "A\\x1B\\x0D\\x0A\\x7F");
}

TEST_CASE(PREFIX "default alternate scroll and resize pull-scrollback")
{
    Terminal term(20, 4);
    CHECK(term.AlternateScrollEnabled() == true);

    for( int i = 0; i < 8; ++i )
        term.Feed("L" + std::to_string(i) + "\r\n");

    const size_t sb_before = term.ScrollbackRows();
    REQUIRE(sb_before > 0);

    // Growing height with RESIZE_PULL_SCROLLBACK enabled pulls history rows back onto the active screen.
    term.Resize(20, 8);
    CHECK(term.ScrollbackRows() < sb_before);

    // Disabling pull-scrollback keeps scrollback rows unchanged when growing height.
    Terminal no_pull(20, 4);
    no_pull.SetResizePullScrollback(false);
    for( int i = 0; i < 8; ++i )
        no_pull.Feed("L" + std::to_string(i) + "\r\n");
    const size_t sb_no_pull_before = no_pull.ScrollbackRows();
    REQUIRE(sb_no_pull_before > 0);
    no_pull.Resize(20, 8);
    CHECK(no_pull.ScrollbackRows() == sb_no_pull_before);
}

TEST_CASE(PREFIX "PrepareRenderFrame batches reverse video, scroll sync, and partial dirty tracking")
{
    Terminal term(20, 4);
    for( int i = 0; i < 8; ++i )
        term.Feed("Row " + std::to_string(i) + "\r\n");

    GhosttyRenderState rs = nullptr;
    GhosttyRenderStateRowIterator it = nullptr;
    REQUIRE(ghostty_render_state_new(nullptr, &rs) == GHOSTTY_SUCCESS);
    REQUIRE(ghostty_render_state_row_iterator_new(nullptr, &it) == GHOSTTY_SUCCESS);

    const auto cleanup = [&] {
        ghostty_render_state_row_iterator_free(it);
        ghostty_render_state_free(rs);
    };

    // Initial frame at bottom (desired_top_row >= scrollback)
    const int64_t sb_rows = static_cast<int64_t>(term.ScrollbackRows());
    REQUIRE(sb_rows > 0);
    const auto f1 = TerminalBackendAccess::PrepareRenderFrame(term, rs, sb_rows);
    CHECK(f1.ok);
    CHECK_FALSE(f1.reverse_video);
    CHECK(f1.viewport_offset == sb_rows);

    GhosttyRenderStateDirty dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE;
    REQUIRE(ghostty_render_state_get(rs, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty) == GHOSTTY_SUCCESS);
    CHECK(dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE);
    REQUIRE(ghostty_render_state_clean(rs) == GHOSTTY_SUCCESS);

    // Subsequent frame with no output must report DIRTY_FALSE.
    const auto f2 = TerminalBackendAccess::PrepareRenderFrame(term, rs, sb_rows);
    CHECK(f2.ok);
    REQUIRE(ghostty_render_state_get(rs, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty) == GHOSTTY_SUCCESS);
    CHECK(dirty == GHOSTTY_RENDER_STATE_DIRTY_FALSE);

    // Single-line update produces partial dirty tracking (not all rows dirty) and captures reverse video mode.
    term.Feed("\x1b[1;1HHi");
    const auto f3 = TerminalBackendAccess::PrepareRenderFrame(term, rs, sb_rows);
    CHECK(f3.ok);
    REQUIRE(ghostty_render_state_get(rs, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty) == GHOSTTY_SUCCESS);
    CHECK(dirty == GHOSTTY_RENDER_STATE_DIRTY_PARTIAL);
    REQUIRE(ghostty_render_state_get(rs, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, static_cast<void *>(&it)) ==
            GHOSTTY_SUCCESS);
    int dirty_rows = 0;
    uint16_t raw_y = 0;
    while( ghostty_render_state_row_iterator_next_dirty(it, &raw_y) )
        ++dirty_rows;
    CHECK(dirty_rows >= 1);
    CHECK(dirty_rows < 4);
    REQUIRE(ghostty_render_state_clean(rs) == GHOSTTY_SUCCESS);

    // Reverse video DECSCNM (\x1b[?5h) + scroll to top row 0 via desired_top_row.
    term.Feed("\x1b[?5h");
    const auto f4 = TerminalBackendAccess::PrepareRenderFrame(term, rs, 0);
    CHECK(f4.ok);
    CHECK(f4.reverse_video);
    CHECK(f4.viewport_offset == 0);

    cleanup();
}

} // namespace
