// Copyright (C) 2020-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <ColorMap.h>
#include <InputTranslatorImpl.h>
#include <ScrollView.h>
#include <Settings.h>
#include <Task.h>
#include <Terminal.h>
#include <View.h>
#include <Base/KeyCodes.h>
#include <Base/algo.h>
#include <algorithm>
#include <fcntl.h>
#include <unistd.h>
#include "Tests.h"

#define PREFIX "nc::term::InputTranslatorImpl "

namespace InputTranslatorTest {

using namespace nc::term;
using namespace nc::base::keycodes;
using namespace std::string_literals;
using MouseEvent = InputTranslator::MouseEvent;

TEST_CASE(PREFIX "Mouse reporting: X10")
{
    std::string output;
    InputTranslatorImpl it;
    it.SetOuput([&output](std::span<const std::byte> _bytes) {
        output.assign(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
    });
    it.SetMouseReportingMode(InputTranslator::MouseReportingMode::X10);

    MouseEvent event;
    event.type = MouseEvent::LDown;

    auto expect = [&](const std::string &_expected) {
        it.ProcessMouseEvent(event);
        CHECK(output == _expected);
    };

    SECTION("LB down, (0,0)")
    {
        event.type = MouseEvent::LDown;
        event.x = 0;
        event.y = 0;
        expect("\x1B[M !!");
    }
    SECTION("LB up, (0,0)")
    {
        // X10 mode (DECSET 9) is press-only per xterm spec
        event.type = MouseEvent::LUp;
        event.x = 0;
        event.y = 0;
        expect("");
    }
    SECTION("MB down, (0,0)")
    {
        event.type = MouseEvent::MDown;
        event.x = 0;
        event.y = 0;
        expect("\x1B[M!!!");
    }
    SECTION("RB down, (10,20)")
    {
        event.type = MouseEvent::RDown;
        event.x = 10;
        event.y = 20;
        expect("\x1B[M\"+5");
    }
    SECTION("Limits: -1, -1")
    {
        event.x = -1;
        event.y = -1;
        expect("\x1B[M !!");
    }
    SECTION("Limits: 222, 222")
    {
        event.x = 222;
        event.y = 222;
        expect("\x1B[M \xFF\xFF");
    }
    SECTION("Limits: 223, 223")
    {
        // X10 coordinate byte overflows past 222 (222 + 33 = 255) and is dropped per spec
        event.x = 223;
        event.y = 223;
        expect("");
    }
}

TEST_CASE(PREFIX "Mouse reporting: Normal")
{
    std::string output;
    InputTranslatorImpl it;
    it.SetOuput([&output](std::span<const std::byte> _bytes) {
        output.assign(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
    });
    it.SetMouseReportingMode(InputTranslator::MouseReportingMode::Normal);

    MouseEvent event;
    event.type = MouseEvent::LDown;

    auto expect = [&](const std::string &_expected) {
        it.ProcessMouseEvent(event);
        CHECK(output == _expected);
    };

    SECTION("LB down, (0,0)")
    {
        event.type = MouseEvent::LDown;
        expect("\x1B[M !!");
    }
    SECTION("LB up, (0,0)")
    {
        event.type = MouseEvent::LUp;
        expect("\x1B[M#!!");
    }
    SECTION("LB drag, (0,0)")
    {
        event.type = MouseEvent::LDrag;
        expect("\x1B[M@!!");
    }
    SECTION("MB down, (0,0)")
    {
        event.type = MouseEvent::MDown;
        expect("\x1B[M!!!");
    }
    SECTION("MB up, (0,0)")
    {
        event.type = MouseEvent::MUp;
        expect("\x1B[M#!!");
    }
    SECTION("MB drag, (0,0)")
    {
        event.type = MouseEvent::MDrag;
        expect("\x1B[MA!!");
    }
    SECTION("RB down, (10,20)")
    {
        event.type = MouseEvent::RDown;
        event.x = 10;
        event.y = 20;
        expect("\x1B[M\"+5");
    }
    SECTION("RB up, (0,0)")
    {
        event.type = MouseEvent::RUp;
        expect("\x1B[M#!!");
    }
    SECTION("RB drag, (0,0)")
    {
        event.type = MouseEvent::RDrag;
        expect("\x1B[MB!!");
    }
    SECTION("Limits: -1, -1")
    {
        event.x = -1;
        event.y = -1;
        expect("\x1B[M !!");
    }
    SECTION("Limits: 222, 222")
    {
        event.x = 222;
        event.y = 222;
        expect("\x1B[M \xFF\xFF");
    }
    SECTION("Limits: 223, 223")
    {
        // X10 coordinate byte overflows past 222 (222 + 33 = 255) and is dropped per spec
        event.x = 223;
        event.y = 223;
        expect("");
    }
    SECTION("Shift")
    {
        event.shift = true;
        expect("\x1B[M$!!");
    }
    SECTION("Alt")
    {
        event.alt = true;
        expect("\x1B[M(!!");
    }
    SECTION("Control")
    {
        event.control = true;
        expect("\x1B[M0!!");
    }
    SECTION("All")
    {
        event.shift = true;
        event.alt = true;
        event.control = true;
        expect("\x1B[M<!!");
    }
    SECTION("Motion")
    {
        event.type = MouseEvent::Motion;
        expect("\x1B[MC!!");
    }
}

TEST_CASE(PREFIX "Mouse reporting: UTF8")
{
    std::string output;
    InputTranslatorImpl it;
    it.SetOuput([&output](std::span<const std::byte> _bytes) {
        output.assign(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
    });
    it.SetMouseReportingMode(InputTranslator::MouseReportingMode::UTF8);

    MouseEvent event;
    event.type = MouseEvent::LDown;

    auto expect = [&](const std::string &_expected) {
        it.ProcessMouseEvent(event);
        CHECK(output == _expected);
    };

    SECTION("LB down, (0,0)")
    {
        event.type = MouseEvent::LDown;
        expect("\x1B[M !!");
    }
    SECTION("LB up, (0,0)")
    {
        event.type = MouseEvent::LUp;
        expect("\x1B[M#!!");
    }
    SECTION("LB drag, (0,0)")
    {
        event.type = MouseEvent::LDrag;
        expect("\x1B[M@!!");
    }
    SECTION("MB down, (0,0)")
    {
        event.type = MouseEvent::MDown;
        expect("\x1B[M!!!");
    }
    SECTION("MB up, (0,0)")
    {
        event.type = MouseEvent::MUp;
        expect("\x1B[M#!!");
    }
    SECTION("MB drag, (0,0)")
    {
        event.type = MouseEvent::MDrag;
        expect("\x1B[MA!!");
    }
    SECTION("RB down, (10,20)")
    {
        event.type = MouseEvent::RDown;
        event.x = 10;
        event.y = 20;
        expect("\x1B[M\"+5");
    }
    SECTION("RB up, (0,0)")
    {
        event.type = MouseEvent::RUp;
        expect("\x1B[M#!!");
    }
    SECTION("RB drag, (0,0)")
    {
        event.type = MouseEvent::RDrag;
        expect("\x1B[MB!!");
    }
    SECTION("Limits: -1, -1")
    {
        event.x = -1;
        event.y = -1;
        expect("\x1B[M !!");
    }
    SECTION("Limits: 222, 222")
    {
        event.x = 222;
        event.y = 222;
        expect("\x1B[M \xC3\xBF\xC3\xBF");
    }
    SECTION("Limits: 223, 223")
    {
        event.x = 223;
        event.y = 223;
        expect("\x1B[M \xC4\x80\xC4\x80");
    }
    SECTION("Limits: 2014, 2014")
    {
        event.x = 2014;
        event.y = 2014;
        expect("\x1B[M \xDF\xBF\xDF\xBF");
    }
    SECTION("Limits: 2015, 2015")
    {
        // UTF-8 mode encodes 2015 + 33 = U+0800 (\xE0\xA0\x80)
        event.x = 2015;
        event.y = 2015;
        expect("\x1B[M \xE0\xA0\x80\xE0\xA0\x80");
    }
    SECTION("Shift")
    {
        event.shift = true;
        expect("\x1B[M$!!");
    }
    SECTION("Alt")
    {
        event.alt = true;
        expect("\x1B[M(!!");
    }
    SECTION("Control")
    {
        event.control = true;
        expect("\x1B[M0!!");
    }
    SECTION("All")
    {
        event.shift = true;
        event.alt = true;
        event.control = true;
        expect("\x1B[M<!!");
    }
    SECTION("Motion")
    {
        event.type = MouseEvent::Motion;
        expect("\x1B[MC!!");
    }
}

TEST_CASE(PREFIX "Mouse reporting: SGR")
{
    std::string output;
    InputTranslatorImpl it;
    it.SetOuput([&output](std::span<const std::byte> _bytes) {
        output.assign(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
    });
    it.SetMouseReportingMode(InputTranslator::MouseReportingMode::SGR);

    MouseEvent event;
    event.type = MouseEvent::LDown;

    auto expect = [&](const std::string &_expected) {
        it.ProcessMouseEvent(event);
        CHECK(output == _expected);
    };

    SECTION("LB down, (0,0)")
    {
        event.type = MouseEvent::LDown;
        expect("\x1B[<0;1;1M");
    }
    SECTION("LB up, (0,0)")
    {
        event.type = MouseEvent::LUp;
        expect("\x1B[<0;1;1m");
    }
    SECTION("LB drag, (0,0)")
    {
        event.type = MouseEvent::LDrag;
        expect("\x1B[<32;1;1M");
    }
    SECTION("MB down, (0,0)")
    {
        event.type = MouseEvent::MDown;
        expect("\x1B[<1;1;1M");
    }
    SECTION("MB up, (0,0)")
    {
        event.type = MouseEvent::MUp;
        expect("\x1B[<1;1;1m");
    }
    SECTION("MB drag, (0,0)")
    {
        event.type = MouseEvent::MDrag;
        expect("\x1B[<33;1;1M");
    }
    SECTION("RB down, (10,20)")
    {
        event.type = MouseEvent::RDown;
        event.x = 10;
        event.y = 20;
        expect("\x1B[<2;11;21M");
    }
    SECTION("RB up, (0,0)")
    {
        event.type = MouseEvent::RUp;
        expect("\x1B[<2;1;1m");
    }
    SECTION("RB drag, (0,0)")
    {
        event.type = MouseEvent::RDrag;
        expect("\x1B[<34;1;1M");
    }
    SECTION("Limits: -1, -1")
    {
        event.x = -1;
        event.y = -1;
        expect("\x1B[<0;1;1M");
    }
    SECTION("Limits: 2015, 2015")
    {
        event.x = 2015;
        event.y = 2015;
        expect("\x1B[<0;2016;2016M");
    }
    SECTION("Shift")
    {
        event.shift = true;
        expect("\x1B[<4;1;1M");
    }
    SECTION("Alt")
    {
        event.alt = true;
        expect("\x1B[<8;1;1M");
    }
    SECTION("Control")
    {
        event.control = true;
        expect("\x1B[<16;1;1M");
    }
    SECTION("All")
    {
        event.shift = true;
        event.alt = true;
        event.control = true;
        expect("\x1B[<28;1;1M");
    }
    SECTION("Motion")
    {
        event.type = MouseEvent::Motion;
        expect("\x1B[<35;1;1M");
    }
}

TEST_CASE(PREFIX "Pasting")
{
    std::string output;
    InputTranslatorImpl it;
    it.SetOuput([&output](std::span<const std::byte> _bytes) {
        output.append(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
    });
    SECTION("Default")
    {
        it.ProcessPaste("Hello");
        CHECK(output == "Hello");
    }
    SECTION("Not Bracketed")
    {
        it.SetBracketedPaste(false);
        it.ProcessPaste("Hello");
        CHECK(output == "Hello");
    }
    SECTION("Bracketed")
    {
        it.SetBracketedPaste(true);
        it.ProcessPaste("Hello");
        CHECK(output == "\x1B[200~Hello\x1B[201~");
    }
    SECTION("Unbracketed newline converted to CR and ESC sanitized")
    {
        it.SetBracketedPaste(false);
        it.ProcessPaste("a\nb\x1B[201~");
        CHECK(output == "a\rb [201~");
    }
    SECTION("Bracketed ESC injection sanitized")
    {
        it.SetBracketedPaste(true);
        it.ProcessPaste("safe\x1B[201~evil");
        CHECK(output == "\x1B[200~safe [201~evil\x1B[201~");
    }
}

namespace {

NSEvent *MakeKeyEvent(NSEventType _type,
                      unsigned short _keycode,
                      NSString *_chars,
                      NSString *_chars_ignoring,
                      NSEventModifierFlags _mods = 0,
                      BOOL _repeat = NO)
{
    return [NSEvent keyEventWithType:_type
                            location:NSZeroPoint
                       modifierFlags:_mods
                           timestamp:0
                        windowNumber:0
                             context:nil
                          characters:_chars
         charactersIgnoringModifiers:_chars_ignoring
                           isARepeat:_repeat
                             keyCode:_keycode];
}

} // namespace

TEST_CASE(PREFIX "Keyboard encoding via NSEvent")
{
    std::string output;
    InputTranslatorImpl it;
    it.SetOuput([&output](std::span<const std::byte> _bytes) {
        output.assign(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
    });

    SECTION("Plain letter")
    {
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_ANSI_A, @"a", @"a"));
        CHECK(output == "a");
    }
    SECTION("Shifted letter")
    {
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_ANSI_A, @"A", @"A", NSEventModifierFlagShift));
        CHECK(output == "A");
    }
    SECTION("Ctrl+C")
    {
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_ANSI_C, @"\x03", @"c", NSEventModifierFlagControl));
        CHECK(output == "\x03");
    }
    SECTION("Ctrl+Space")
    {
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_Space, @" ", @" ", NSEventModifierFlagControl));
        CHECK(output == std::string("\0", 1));
    }
    SECTION("Ctrl+I and Ctrl+M in legacy mode send Tab and CR")
    {
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_ANSI_I, @"\t", @"i", NSEventModifierFlagControl));
        CHECK(output == "\t");

        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_ANSI_M, @"\r", @"m", NSEventModifierFlagControl));
        CHECK(output == "\r");
    }
    SECTION("Ctrl+punctuation ([, \\, ], ^, _)")
    {
        it.ProcessKeyDown(
            MakeKeyEvent(NSEventTypeKeyDown, kVK_ANSI_LeftBracket, @"\x1B", @"[", NSEventModifierFlagControl));
        CHECK(output == "\x1B");

        it.ProcessKeyDown(
            MakeKeyEvent(NSEventTypeKeyDown, kVK_ANSI_Backslash, @"\x1C", @"\\", NSEventModifierFlagControl));
        CHECK(output == "\x1C");

        it.ProcessKeyDown(
            MakeKeyEvent(NSEventTypeKeyDown, kVK_ANSI_RightBracket, @"\x1D", @"]", NSEventModifierFlagControl));
        CHECK(output == "\x1D");

        it.ProcessKeyDown(MakeKeyEvent(
            NSEventTypeKeyDown, kVK_ANSI_6, @"\x1E", @"^", NSEventModifierFlagControl | NSEventModifierFlagShift));
        CHECK(output == "\x1E");

        it.ProcessKeyDown(MakeKeyEvent(
            NSEventTypeKeyDown, kVK_ANSI_Minus, @"\x1F", @"_", NSEventModifierFlagControl | NSEventModifierFlagShift));
        CHECK(output == "\x1F");
    }
    SECTION("Arrows normal and application cursor keys")
    {
        auto *up = MakeKeyEvent(NSEventTypeKeyDown, kVK_UpArrow, @"\uF700", @"\uF700");
        it.ProcessKeyDown(up);
        CHECK(output == "\x1B[A");

        it.SetApplicationCursorKeys(true);
        it.ProcessKeyDown(up);
        CHECK(output == "\x1BOA");
    }
    SECTION("Modified arrows")
    {
        auto *shift_up = MakeKeyEvent(NSEventTypeKeyDown, kVK_UpArrow, @"\uF700", @"\uF700", NSEventModifierFlagShift);
        it.ProcessKeyDown(shift_up);
        CHECK(output == "\x1B[1;2A");

        auto *ctrl_right =
            MakeKeyEvent(NSEventTypeKeyDown, kVK_RightArrow, @"\uF703", @"\uF703", NSEventModifierFlagControl);
        it.ProcessKeyDown(ctrl_right);
        CHECK(output == "\x1B[1;5C");
    }
    SECTION("Option+Left and Option+Right emit ESC b / ESC f outside Kitty keyboard protocol")
    {
        const NSEventModifierFlags mac_arrow_opt =
            NSEventModifierFlagOption | NSEventModifierFlagNumericPad | NSEventModifierFlagFunction;

        // Press and repeat map to ESC b / ESC f (matches macOS Terminal.app and default zsh word movement).
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_LeftArrow, @"\uF702", @"\uF702", mac_arrow_opt, NO));
        CHECK(output == "\033b");

        output.clear();
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_LeftArrow, @"\uF702", @"\uF702", mac_arrow_opt, YES));
        CHECK(output == "\033b");

        output.clear();
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_RightArrow, @"\uF703", @"\uF703", mac_arrow_opt, NO));
        CHECK(output == "\033f");

        output.clear();
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_RightArrow, @"\uF703", @"\uF703", mac_arrow_opt, YES));
        CHECK(output == "\033f");

        // Also works when DECCKM (application cursor keys) is enabled.
        it.SetApplicationCursorKeys(true);
        output.clear();
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_LeftArrow, @"\uF702", @"\uF702", mac_arrow_opt, NO));
        CHECK(output == "\033b");
        output.clear();
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_RightArrow, @"\uF703", @"\uF703", mac_arrow_opt, NO));
        CHECK(output == "\033f");
        it.SetApplicationCursorKeys(false);

        // Additional modifiers (e.g. Option+Shift+Left) must NOT be rewritten to ESC b.
        output.clear();
        it.ProcessKeyDown(MakeKeyEvent(
            NSEventTypeKeyDown, kVK_LeftArrow, @"\uF702", @"\uF702", mac_arrow_opt | NSEventModifierFlagShift, NO));
        CHECK(output != "\033b");
        CHECK(output == "\x1B[1;4D");

        // KeyUp must not emit ESC b.
        output = "sentinel";
        it.ProcessKeyUp(MakeKeyEvent(NSEventTypeKeyUp, kVK_LeftArrow, @"\uF702", @"\uF702", mac_arrow_opt, NO));
        CHECK(output == "sentinel");
    }
    SECTION("Tab and Shift+Tab")
    {
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_Tab, @"\t", @"\t"));
        CHECK(output == "\t");

        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_Tab, @"\x19", @"\t", NSEventModifierFlagShift));
        CHECK(output == "\x1B[Z");
    }
    SECTION("Function keys F1-F12 and nav keys")
    {
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_F1, @"\uF704", @"\uF704"));
        CHECK(output == "\x1BOP");

        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_F5, @"\uF708", @"\uF708"));
        CHECK(output == "\x1B[15~");

        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_F12, @"\uF70F", @"\uF70F"));
        CHECK(output == "\x1B[24~");

        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_Home, @"\uF729", @"\uF729"));
        CHECK(output == "\x1B[H");

        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_End, @"\uF72B", @"\uF72B"));
        CHECK(output == "\x1B[F");

        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_ForwardDelete, @"\uF728", @"\uF728"));
        CHECK(output == "\x1B[3~");

        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_Delete, @"\x7F", @"\x7F"));
        CHECK(output == "\x7F");

        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_Return, @"\r", @"\r"));
        CHECK(output == "\r");

        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_Escape, @"\x1B", @"\x1B"));
        CHECK(output == "\x1B");
    }
    SECTION("Option key types macOS character by default")
    {
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_ANSI_A, @"å", @"a", NSEventModifierFlagOption));
        CHECK(output == "å");
    }
    SECTION("KeyUp produces nothing in legacy mode")
    {
        output = "sentinel";
        it.ProcessKeyUp(MakeKeyEvent(NSEventTypeKeyUp, kVK_ANSI_A, @"a", @"a"));
        CHECK(output == "sentinel");
    }
}

TEST_CASE(PREFIX "Terminal-attached modes: Kitty keyboard, wheel, SGR-Pixels, focus, alternate scroll")
{
    Terminal term(80, 24);
    std::string output;
    InputTranslatorImpl it;
    it.SetOuput([&output](std::span<const std::byte> _bytes) {
        output.assign(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
    });
    it.AttachToTerminal(&term);

    SECTION("Kitty keyboard protocol disambiguate + release events")
    {
        // Enable disambiguate (1) + report events (2) = 3
        term.Feed("\x1B[>3u");
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_Escape, @"\x1B", @"\x1B"));
        CHECK(output == "\x1B[27u");

        it.ProcessKeyUp(MakeKeyEvent(NSEventTypeKeyUp, kVK_Escape, @"\x1B", @"\x1B"));
        CHECK(output == "\x1B[27;1:3u");

        // In Kitty mode, Ctrl+[ and Ctrl+I send disambiguated CSI-u sequences
        it.ProcessKeyDown(
            MakeKeyEvent(NSEventTypeKeyDown, kVK_ANSI_LeftBracket, @"\x1B", @"[", NSEventModifierFlagControl));
        CHECK(output == "\x1B[91;5u");

        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_ANSI_I, @"\t", @"i", NSEventModifierFlagControl));
        CHECK(output == "\x1B[105;5u");

        // In Kitty mode, Option+Left/Right must NOT be rewritten to ESC b / ESC f.
        const NSEventModifierFlags opt_only =
            NSEventModifierFlagOption | NSEventModifierFlagNumericPad | NSEventModifierFlagFunction;
        output.clear();
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_LeftArrow, @"\uF702", @"\uF702", opt_only));
        CHECK(output != "\033b");
        output.clear();
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_RightArrow, @"\uF703", @"\uF703", opt_only));
        CHECK(output != "\033f");
    }
    SECTION("Option+Left and Option+Right on attached terminal outside Kitty mode")
    {
        const NSEventModifierFlags opt_only =
            NSEventModifierFlagOption | NSEventModifierFlagNumericPad | NSEventModifierFlagFunction;
        output.clear();
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_LeftArrow, @"\uF702", @"\uF702", opt_only));
        CHECK(output == "\033b");

        output.clear();
        it.ProcessKeyDown(MakeKeyEvent(NSEventTypeKeyDown, kVK_RightArrow, @"\uF703", @"\uF703", opt_only));
        CHECK(output == "\033f");
    }
    SECTION("Mouse wheel in SGR mode")
    {
        term.Feed("\x1B[?1000;1006h");
        MouseEvent ev;
        ev.x = 5;
        ev.y = 3;
        ev.type = MouseEvent::WheelUp;
        it.ProcessMouseEvent(ev);
        CHECK(output == "\x1B[<64;6;4M");

        ev.type = MouseEvent::WheelDown;
        it.ProcessMouseEvent(ev);
        CHECK(output == "\x1B[<65;6;4M");
    }
    SECTION("SGR-Pixels mode (1016)")
    {
        term.Feed("\x1B[?1000;1016h");
        InputTranslator::PixelMouseEvent px;
        px.x = 123.f;
        px.y = 45.f;
        px.cell_width = 10;
        px.cell_height = 20;
        px.screen_width = 800;
        px.screen_height = 480;
        px.type = MouseEvent::LDown;
        it.ProcessPixelMouseEvent(px);
        CHECK(output == "\x1B[<0;123;45M");
    }
    SECTION("Focus reporting mode (1004)")
    {
        output.clear();
        it.ProcessFocus(true);
        CHECK(output.empty());

        term.Feed("\x1B[?1004h");
        it.ProcessFocus(true);
        CHECK(output == "\x1B[I");

        it.ProcessFocus(false);
        CHECK(output == "\x1B[O");
    }
    SECTION("Alternate scroll mode (1007)")
    {
        term.Feed("\x1B[?1007h");
        output.clear();
        // On primary screen: does nothing
        it.ProcessAlternateScroll(2);
        CHECK(output.empty());

        // Enter alternate screen
        term.Feed("\x1B[?1049h");
        it.ProcessAlternateScroll(2);
        CHECK(output == "\x1B[A\x1B[A");

        // Enable DECCKM
        term.Feed("\x1B[?1h");
        it.ProcessAlternateScroll(-1);
        CHECK(output == "\x1BOB");
    }
}

TEST_CASE(PREFIX "NCTermView NSTextInputClient IME composition and commit")
{
    Terminal term(80, 24);
    std::string output;
    InputTranslatorImpl it;
    it.SetOuput([&output](std::span<const std::byte> _bytes) {
        output.append(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
    });

    NCTermView *const view = [[NCTermView alloc] initWithFrame:NSMakeRect(0, 0, 800, 480)];
    [view AttachToTerminal:&term];
    [view AttachToInputTranslator:&it];

    REQUIRE([view conformsToProtocol:@protocol(NSTextInputClient)]);
    CHECK(view.hasMarkedText == NO);
    CHECK(view.markedRange.location == NSNotFound);

    SECTION("Marked text composition and CJK commit")
    {
        [view setMarkedText:@"ni'hao" selectedRange:NSMakeRange(6, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
        CHECK(view.hasMarkedText == YES);
        CHECK(view.markedRange.location == 0);
        CHECK(view.markedRange.length == 6);
        CHECK(output.empty());

        [view insertText:@"你好" replacementRange:NSMakeRange(NSNotFound, 0)];
        CHECK(view.hasMarkedText == NO);
        CHECK(view.markedRange.location == NSNotFound);
        CHECK(output == "你好");
    }

    SECTION("Unmark cancels composition without sending output")
    {
        [view setMarkedText:@"zhong" selectedRange:NSMakeRange(5, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
        CHECK(view.hasMarkedText == YES);
        [view unmarkText];
        CHECK(view.hasMarkedText == NO);
        CHECK(output.empty());
    }

    SECTION("Attributed string insertText")
    {
        NSAttributedString *const attr = [[NSAttributedString alloc] initWithString:@"中文测试"];
        [view insertText:attr replacementRange:NSMakeRange(NSNotFound, 0)];
        CHECK(output == "中文测试");
    }
}

TEST_CASE(PREFIX "NCTermView scroll wheel bubbles up in normal mode and captures in mouse/alt-scroll mode")
{
    Terminal term(80, 24);
    std::string output;
    InputTranslatorImpl it;
    it.SetOuput([&output](std::span<const std::byte> _bytes) {
        output.append(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
    });

    NCTermView *const view = [[NCTermView alloc] initWithFrame:NSMakeRect(0, 0, 800, 480)];
    [view AttachToTerminal:&term];
    [view AttachToInputTranslator:&it];

    CGEventRef cg_ev = CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitLine, 1, 2);
    REQUIRE(cg_ev != nullptr);
    NSEvent *const wheel = [NSEvent eventWithCGEvent:cg_ev];
    CFRelease(cg_ev);
    REQUIRE(wheel != nil);

    // Primary screen with no mouse tracking: must NOT consume the wheel event so NSScrollView scrolls
    CHECK([view handleTerminalScrollWheel:wheel] == false);
    CHECK(output.empty());

    // Alternate screen with alternate scroll (Mode 1007): consumes and sends Up arrows
    term.Feed("\x1B[?1049h\x1B[?1007h");
    CHECK([view handleTerminalScrollWheel:wheel] == true);
    CHECK(output == "\x1B[A\x1B[A");

    // Mouse tracking enabled (SGR): consumes and sends two SGR wheel-up reports (button 64)
    output.clear();
    term.Feed("\x1B[?1000;1006h");
    CHECK([view handleTerminalScrollWheel:wheel] == true);
    const auto first = output.find("\x1B[<64;");
    REQUIRE(first == 0);
    const auto second = output.find("\x1B[<64;", 1);
    CHECK(second != std::string::npos);
}

TEST_CASE(PREFIX "NCTermView mouse tracking keeps press/release balanced when Option changes mid-drag")
{
    Terminal term(80, 24);
    std::string output;
    InputTranslatorImpl it;
    it.SetOuput([&output](std::span<const std::byte> _bytes) {
        output.append(reinterpret_cast<const char *>(_bytes.data()), _bytes.size());
    });

    NCTermView *const view = [[NCTermView alloc] initWithFrame:NSMakeRect(0, 0, 800, 480)];
    [view AttachToTerminal:&term];
    [view AttachToInputTranslator:&it];

    // Enable SGR mouse button-event tracking (modes 1002 + 1006)
    term.Feed("\x1B[?1002;1006h");

    const auto make_mouse = [](NSEventType _type, NSEventModifierFlags _mods) {
        return [NSEvent mouseEventWithType:_type
                                  location:NSMakePoint(40, 40)
                             modifierFlags:_mods
                                 timestamp:0
                              windowNumber:0
                                   context:nil
                               eventNumber:1
                                clickCount:1
                                  pressure:1.0f];
    };

    // Press left without Option -> forwarded; pressing Option before release must STILL forward release
    [view mouseDown:make_mouse(NSEventTypeLeftMouseDown, 0)];
    REQUIRE(output.find("\x1B[<0;") == 0);
    REQUIRE(output.find('M') != std::string::npos);

    output.clear();
    [view mouseUp:make_mouse(NSEventTypeLeftMouseUp, NSEventModifierFlagOption)];
    CHECK(output.find("\x1B[<") != std::string::npos);
    CHECK(output.find('m') != std::string::npos);

    // Press right WITH Option -> bypassed; releasing Option before rightMouseUp must NOT emit orphan release
    output.clear();
    [view rightMouseDown:make_mouse(NSEventTypeRightMouseDown, NSEventModifierFlagOption)];
    CHECK(output.empty());
    [view rightMouseUp:make_mouse(NSEventTypeRightMouseUp, 0)];
    CHECK(output.empty());
}

TEST_CASE("nc::term::ColorMap GetRGBColor keeps pointers valid past 4096 colors until TrimRGBCacheIfNeeded")
{
    ColorMap cmap;
    CGColorRef first = cmap.GetRGBColor(RGB8{.r = 1, .g = 2, .b = 3}, false);
    REQUIRE(first != nullptr);

    // Insert 4200 distinct colors in the same frame; `first` must remain valid and not be freed mid-frame.
    for( uint32_t i = 0; i < 4200; ++i ) {
        const RGB8 rgb{
            .r = static_cast<uint8_t>((i >> 8) & 0xFF),
            .g = static_cast<uint8_t>(i & 0xFF),
            .b = static_cast<uint8_t>((i * 7) & 0xFF),
        };
        REQUIRE(cmap.GetRGBColor(rgb, false) != nullptr);
    }

    // Dereferencing `first` via CoreGraphics must still yield the exact original sRGB components.
    const CGFloat *comps = CGColorGetComponents(first);
    REQUIRE(comps != nullptr);
    CHECK(comps[0] == Catch::Approx(1.0 / 255.0));
    CHECK(comps[1] == Catch::Approx(2.0 / 255.0));
    CHECK(comps[2] == Catch::Approx(3.0 / 255.0));

    // Between frames, TrimRGBCacheIfNeeded() safely clears the oversized cache and subsequent lookups work.
    cmap.TrimRGBCacheIfNeeded();
    CGColorRef after_trim = cmap.GetRGBColor(RGB8{.r = 1, .g = 2, .b = 3}, false);
    REQUIRE(after_trim != nullptr);
    CHECK(CGColorGetComponents(after_trim)[0] == Catch::Approx(1.0 / 255.0));
}

namespace {

class MutableTestSettings final : public Settings
{
public:
    explicit MutableTestSettings(NSFont *_font) : m_Font(_font) {}

    void SetFont(NSFont *_font)
    {
        m_Font = _font;
        for( const auto &[_, cb] : m_Observers )
            cb();
    }

    [[nodiscard]] NSFont *Font() const override { return m_Font; }
    [[nodiscard]] NSColor *ForegroundColor() const override { return NSColor.whiteColor; }
    [[nodiscard]] NSColor *BoldForegroundColor() const override { return NSColor.whiteColor; }
    [[nodiscard]] NSColor *BackgroundColor() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *SelectionColor() const override { return NSColor.selectedTextBackgroundColor; }
    [[nodiscard]] NSColor *CursorColor() const override { return NSColor.whiteColor; }
    [[nodiscard]] NSColor *AnsiColor0() const override { return NSColor.blackColor; }
    [[nodiscard]] NSColor *AnsiColor1() const override { return NSColor.redColor; }
    [[nodiscard]] NSColor *AnsiColor2() const override { return NSColor.greenColor; }
    [[nodiscard]] NSColor *AnsiColor3() const override { return NSColor.yellowColor; }
    [[nodiscard]] NSColor *AnsiColor4() const override { return NSColor.blueColor; }
    [[nodiscard]] NSColor *AnsiColor5() const override { return NSColor.magentaColor; }
    [[nodiscard]] NSColor *AnsiColor6() const override { return NSColor.cyanColor; }
    [[nodiscard]] NSColor *AnsiColor7() const override { return NSColor.whiteColor; }
    [[nodiscard]] NSColor *AnsiColor8() const override { return NSColor.darkGrayColor; }
    [[nodiscard]] NSColor *AnsiColor9() const override { return NSColor.redColor; }
    [[nodiscard]] NSColor *AnsiColorA() const override { return NSColor.greenColor; }
    [[nodiscard]] NSColor *AnsiColorB() const override { return NSColor.yellowColor; }
    [[nodiscard]] NSColor *AnsiColorC() const override { return NSColor.blueColor; }
    [[nodiscard]] NSColor *AnsiColorD() const override { return NSColor.magentaColor; }
    [[nodiscard]] NSColor *AnsiColorE() const override { return NSColor.cyanColor; }
    [[nodiscard]] NSColor *AnsiColorF() const override { return NSColor.whiteColor; }
    [[nodiscard]] int MaxFPS() const override { return 60; }
    [[nodiscard]] enum CursorMode CursorMode() const override { return nc::term::CursorMode::BlinkingBlock; }
    [[nodiscard]] bool HideScrollbar() const override { return false; }

    int StartChangesObserving(std::function<void()> _callback) override
    {
        const int ticket = ++m_NextTicket;
        m_Observers.emplace_back(ticket, std::move(_callback));
        return ticket;
    }

    void StopChangesObserving(int _ticket) override
    {
        std::erase_if(m_Observers, [_ticket](const auto &_entry) { return _entry.first == _ticket; });
    }

private:
    NSFont *m_Font;
    int m_NextTicket = 0;
    std::vector<std::pair<int, std::function<void()>>> m_Observers;
};

} // namespace

TEST_CASE("nc::term::NCTermScrollView aligns terminal grid with tiled clipView across resizes and font changes")
{
    @autoreleasepool {
        NSFont *const small_font = [NSFont fontWithName:@"Menlo-Regular" size:13.0]
                                       ?: [NSFont monospacedSystemFontOfSize:13.0 weight:NSFontWeightRegular];
        NSFont *const large_font = [NSFont fontWithName:@"Menlo-Regular" size:18.0]
                                       ?: [NSFont monospacedSystemFontOfSize:18.0 weight:NSFontWeightRegular];
        const auto settings = std::make_shared<MutableTestSettings>(small_font);

        NCTermScrollView *const sv = [[NCTermScrollView alloc] initWithFrame:NSMakeRect(0, 0, 800, 600)
                                                                 attachToTop:true
                                                                    settings:settings];
        const double small_h = sv.view.charHeight;
        REQUIRE(small_h > 0.0);

        // Choose a scroll-view height that fits 40 rows BEFORE g_Insets (top+bottom=4) but only 39 rows AFTER g_Insets.
        const CGFloat tricky_height = (40.0 * small_h) + 2.0;
        [sv setFrameSize:NSMakeSize(800.0, tricky_height)];

        CHECK(sv.terminal.Height() == 39);
        CHECK(sv.contentView.bounds.size.height == Catch::Approx(39.0 * small_h));
        CHECK(sv.view.frame.size.height == Catch::Approx(39.0 * small_h));
        CHECK(sv.contentView.bounds.origin.y == Catch::Approx(0.0));

        // Now switch to a taller font live: NCTermScrollView must detect the metric change even though
        // NCTermView's settings observer fires first, and must keep the top line unclipped at origin.y == 0.
        settings->SetFont(large_font);
        const double large_h = sv.view.charHeight;
        REQUIRE(large_h > small_h);

        const int expected_large_rows = static_cast<int>(std::floor((tricky_height - 4.0) / large_h));
        CHECK(sv.verticalLineScroll == Catch::Approx(large_h));
        CHECK(sv.terminal.Height() == expected_large_rows);
        CHECK(sv.contentView.bounds.size.height == Catch::Approx(expected_large_rows * large_h));
        CHECK(sv.view.frame.size.height == Catch::Approx(expected_large_rows * large_h));
        CHECK(sv.contentView.bounds.origin.y == Catch::Approx(0.0));
    }
}

namespace {

struct TestTaskAccessor : Task {
    using Task::BuildChildEnvEntries;
};

} // namespace

TEST_CASE("nc::term::Task WriteOrQueueAll and BuildChildEnvEntries")
{
    SECTION("WriteOrQueueAll enforces all-or-nothing cap and queues EAGAIN remainders in order")
    {
        int fds[2] = {-1, -1};
        REQUIRE(pipe(fds) == 0);
        const auto close_fds = at_scope_end([&] {
            if( fds[0] >= 0 )
                close(fds[0]);
            if( fds[1] >= 0 )
                close(fds[1]);
        });
        const int fl = fcntl(fds[1], F_GETFL);
        REQUIRE(fl >= 0);
        REQUIRE(fcntl(fds[1], F_SETFL, fl | O_NONBLOCK) == 0);

        std::string pending;
        // Empty write succeeds trivially.
        {
            const auto res = Task::WriteOrQueueAll(fds[1], pending, "", 16);
            CHECK(res.accepted);
            CHECK(res.written_now == 0);
            CHECK_FALSE(res.hard_error);
            CHECK(pending.empty());
        }

        // Oversized write is rejected all-or-nothing (0 bytes written to pipe, pending untouched).
        {
            const std::string too_big(32, 'x');
            const auto res = Task::WriteOrQueueAll(fds[1], pending, too_big, 16);
            CHECK_FALSE(res.accepted);
            CHECK(res.written_now == 0);
            CHECK_FALSE(res.hard_error);
            CHECK(pending.empty());
        }

        // Fill the pipe until EAGAIN, then verify WriteOrQueueAll queues the remainder and preserves FIFO ordering.
        const std::string fill(4096, 'A');
        while( write(fds[1], fill.data(), fill.size()) > 0 ) {
        }
        {
            const auto res = Task::WriteOrQueueAll(fds[1], pending, "first-", 16);
            CHECK(res.accepted);
            CHECK(res.written_now == 0);
            CHECK_FALSE(res.hard_error);
            CHECK(pending == "first-");
        }
        {
            const auto res = Task::WriteOrQueueAll(fds[1], pending, "second", 16);
            CHECK(res.accepted);
            CHECK(res.written_now == 0);
            CHECK(pending == "first-second");
        }
        // Adding 5 more bytes would exceed cap 16 (12 + 5 = 17 > 16): rejected cleanly without partial append.
        {
            const auto res = Task::WriteOrQueueAll(fds[1], pending, "12345", 16);
            CHECK_FALSE(res.accepted);
            CHECK_FALSE(res.hard_error);
            CHECK(pending == "first-second");
        }

        // Invalid fd returns hard_error.
        {
            const auto res = Task::WriteOrQueueAll(-1, pending, "a", 1024);
            CHECK_FALSE(res.accepted);
            CHECK(res.hard_error);
        }
    }

    SECTION("BuildChildEnvEntries merges base/custom overrides, skips invalid keys, and sets HISTCONTROL")
    {
        const std::vector<std::pair<std::string, std::string>> base_env = {
            {"NC_TEST_KEY", "base_val"},
            {"NC_BASE_ONLY", "1"},
        };
        const std::vector<std::pair<std::string, std::string>> custom_env = {
            {"NC_TEST_KEY", "custom_val"},
            {"", "ignored_empty"},
            {"BAD=KEY", "ignored_eq"},
        };

        const auto entries_bash = TestTaskAccessor::BuildChildEnvEntries(base_env, custom_env, true);
        CHECK(std::ranges::find(entries_bash, "NC_TEST_KEY=custom_val") != entries_bash.end());
        CHECK(std::ranges::find(entries_bash, "NC_TEST_KEY=base_val") == entries_bash.end());
        CHECK(std::ranges::find(entries_bash, "NC_BASE_ONLY=1") != entries_bash.end());
        CHECK(std::ranges::find(entries_bash, "HISTCONTROL=ignorespace") != entries_bash.end());
        CHECK(std::ranges::find(entries_bash, "BAD=KEY=ignored_eq") == entries_bash.end());

        const auto entries_non_bash = TestTaskAccessor::BuildChildEnvEntries(base_env, custom_env, false);
        CHECK(std::ranges::find(entries_non_bash, "NC_TEST_KEY=custom_val") != entries_non_bash.end());
    }
}

TEST_CASE(PREFIX "NCTermView renders unstyled, styled, bg-only, and grapheme rows cleanly via PrepareRenderFrame")
{
    Terminal term(30, 6);
    // Row 0: plain unstyled ASCII (row_styled == false fast path)
    // Row 1: consecutive cells sharing identical SGR style (style_id cache hit path)
    // Row 2: background-color-only blank cells (BG_COLOR_RGB content tag path)
    // Row 3: grapheme cluster + wide CJK (row_grapheme path)
    const char *const payload = "Plain ASCII row\r\n"
                                "\x1B[1;38;2;200;100;50mStyledRunStyledRun\x1B[0m\r\n"
                                "\x1B[48;2;10;20;30m     \x1B[0m\r\n"
                                "中👨‍👩‍👧‍👦end\r\n";
    term.Feed(payload);

    NCTermView *const view = [[NCTermView alloc] initWithFrame:NSMakeRect(0, 0, 400, 180)];
    [view AttachToTerminal:&term];
    [view adjustSizes:true];

    // Offscreen full draw + partial-dirty second draw must complete cleanly without crashes or artifacts.
    NSBitmapImageRep *const rep1 = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    REQUIRE(rep1 != nil);
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep1];

    term.Feed("\x1B[1;1HUpdated");
    [view scheduleOutputRefresh];
    const NSRect top_row_rect = NSMakeRect(0, 0, view.bounds.size.width, view.charHeight);
    NSBitmapImageRep *const rep2 = [view bitmapImageRepForCachingDisplayInRect:top_row_rect];
    REQUIRE(rep2 != nil);
    [view cacheDisplayInRect:top_row_rect toBitmapImageRep:rep2];
}

} // namespace InputTranslatorTest

@interface NCTrackingTermView : NCTermView
@property(nonatomic, readonly) const std::vector<NSRect> &recordedInvalidRects;
@property(nonatomic, readonly) int recordedFullInvalidCount;
- (void)clearRecordedInvalidations;
@end

@implementation NCTrackingTermView {
    std::vector<NSRect> m_RecordedInvalidRects;
    int m_RecordedFullInvalidCount;
}

- (const std::vector<NSRect> &)recordedInvalidRects
{
    return m_RecordedInvalidRects;
}

- (int)recordedFullInvalidCount
{
    return m_RecordedFullInvalidCount;
}

- (void)clearRecordedInvalidations
{
    m_RecordedInvalidRects.clear();
    m_RecordedFullInvalidCount = 0;
}

- (void)setNeedsDisplayInRect:(NSRect)_invalid_rect
{
    m_RecordedInvalidRects.push_back(_invalid_rect);
    [super setNeedsDisplayInRect:_invalid_rect];
}

- (void)setNeedsDisplay:(BOOL)_flag
{
    if( _flag )
        ++m_RecordedFullInvalidCount;
    [super setNeedsDisplay:_flag];
}

@end

namespace InputTranslatorTest {

TEST_CASE(PREFIX "Partial drawRect queues uncovered dirty rows and reverse-video changes without redraw loops")
{
    @autoreleasepool {
        Terminal term(30, 8);
        term.Feed("Row0\r\nRow1\r\nRow2\r\nRow3\r\nRow4\r\nRow5\r\nRow6\r\nRow7");

        NCTrackingTermView *const view = [[NCTrackingTermView alloc] initWithFrame:NSMakeRect(0, 0, 400, 200)];
        [view AttachToTerminal:&term];
        [view adjustSizes:true];
        const double row_h = view.charHeight;
        REQUIRE(row_h > 0.0);
        [view setFrameSize:NSMakeSize(400.0, 8.0 * row_h)];

        // Initial full frame establishes baseline m_Last* state.
        NSBitmapImageRep *const full_rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
        REQUIRE(full_rep != nil);
        [view cacheDisplayInRect:view.bounds toBitmapImageRep:full_rep];
        [view clearRecordedInvalidations];

        const auto any_rect_intersects = [&](NSRect _target) {
            for( const NSRect r : view.recordedInvalidRects ) {
                if( NSIntersectsRect(r, _target) )
                    return true;
            }
            return false;
        };

        // Mutate row 5 directly without calling onFPSLimitedFrame, then perform a partial drawRect: on row 0 only.
        term.Feed("\x1B[6;1HRowFiveUpdated");
        const NSRect row0_rect = NSMakeRect(0.0, 0.0, view.bounds.size.width, row_h);
        const NSRect row5_rect = NSMakeRect(0.0, 5.0 * row_h, view.bounds.size.width, row_h);
        NSBitmapImageRep *const row0_rep = [view bitmapImageRepForCachingDisplayInRect:row0_rect];
        REQUIRE(row0_rep != nil);
        [view cacheDisplayInRect:row0_rect toBitmapImageRep:row0_rep];

        // Uncovered dirty row 5 MUST be invalidated; already-drawn row 0 MUST NOT be re-invalidated.
        CHECK(any_rect_intersects(row5_rect));
        CHECK_FALSE(any_rect_intersects(row0_rect));

        // Follow-up partial draw on row 5 with no new mutations must terminate cleanly (no redraw loop).
        [view clearRecordedInvalidations];
        NSBitmapImageRep *const row5_rep = [view bitmapImageRepForCachingDisplayInRect:row5_rect];
        REQUIRE(row5_rep != nil);
        [view cacheDisplayInRect:row5_rect toBitmapImageRep:row5_rep];
        CHECK(view.recordedInvalidRects.empty());
        CHECK(view.recordedFullInvalidCount == 0);

        // If ANOTHER terminal mutation arrives on row 6 before a partial draw on row 5, row 6 is also queued.
        term.Feed("\x1B[7;1HRowSixUpdated");
        const NSRect row6_rect = NSMakeRect(0.0, 6.0 * row_h, view.bounds.size.width, row_h);
        [view clearRecordedInvalidations];
        [view cacheDisplayInRect:row5_rect toBitmapImageRep:row5_rep];
        CHECK(any_rect_intersects(row6_rect));

        // Clean follow-up draw on row 6 terminates with no further invalidation.
        [view clearRecordedInvalidations];
        NSBitmapImageRep *const row6_rep = [view bitmapImageRepForCachingDisplayInRect:row6_rect];
        REQUIRE(row6_rep != nil);
        [view cacheDisplayInRect:row6_rect toBitmapImageRep:row6_rep];
        CHECK(view.recordedInvalidRects.empty());

        // Reverse-video toggle (DECSCNM) during a partial draw queues full visible rect invalidation.
        term.Feed("\x1B[?5h");
        [view clearRecordedInvalidations];
        [view cacheDisplayInRect:row0_rect toBitmapImageRep:row0_rep];
        CHECK(any_rect_intersects(row5_rect));
        CHECK(any_rect_intersects(row6_rect));

        // Drawing full bounds clears everything cleanly with zero further invalidation.
        [view clearRecordedInvalidations];
        [view cacheDisplayInRect:view.bounds toBitmapImageRep:full_rep];
        CHECK(view.recordedInvalidRects.empty());
        CHECK(view.recordedFullInvalidCount == 0);
    }
}

} // namespace InputTranslatorTest

#undef PREFIX
