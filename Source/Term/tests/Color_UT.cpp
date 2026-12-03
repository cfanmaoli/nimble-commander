// Copyright (C) 2022-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Screen.h>
#include <ghostty/vt.h>
#include "Tests.h"
#include <cstring>

namespace {

using namespace nc::term;

// 8-bit - generic mapping
static_assert(Color(255, 0, 0).c == 196);
static_assert(Color(0, 255, 0).c == 46);
static_assert(Color(0, 0, 255).c == 21);
static_assert(Color(255, 255, 0).c == 226);
static_assert(Color(255, 0, 255).c == 201);
static_assert(Color(0, 255, 255).c == 51);

// 8-bit - grayscale mapping
static_assert(Color(0, 0, 0).c == 232);
static_assert(Color(127, 127, 127).c == 243);
static_assert(Color(255, 255, 255).c == 255);

TEST_CASE("libghostty-vt smoke test")
{
    GhosttyTerminal term = nullptr;
    REQUIRE(ghostty_terminal_new(nullptr, &term, 80, 24) == GHOSTTY_SUCCESS);
    REQUIRE(term != nullptr);

    const char *msg = "Hello \x1b[38;2;10;20;30mRGB\x1b[0m!";
    ghostty_terminal_vt_write(term, reinterpret_cast<const uint8_t *>(msg), std::strlen(msg));

    uint16_t cx = 0;
    uint16_t cy = 0;
    REQUIRE(ghostty_terminal_get(term, GHOSTTY_TERMINAL_DATA_CURSOR_X, &cx) == GHOSTTY_SUCCESS);
    REQUIRE(ghostty_terminal_get(term, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &cy) == GHOSTTY_SUCCESS);
    CHECK(cx == 10);
    CHECK(cy == 0);

    GhosttyRenderState rs = nullptr;
    REQUIRE(ghostty_render_state_new(nullptr, &rs) == GHOSTTY_SUCCESS);
    REQUIRE(ghostty_render_state_update(rs, term) == GHOSTTY_SUCCESS);
    ghostty_render_state_free(rs);
    ghostty_terminal_free(term);
}

} // namespace
