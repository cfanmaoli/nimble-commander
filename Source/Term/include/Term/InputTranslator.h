// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#ifdef __OBJC__
#include <Cocoa/Cocoa.h>
#else
#include <Utility/NSCppDeclarations.h>
#endif

#include <span>
#include <string_view>
#include <functional>

namespace nc::term {

class Terminal;

class InputTranslator
{
public:
    using Bytes = std::span<const std::byte>;
    using Output = std::function<void(Bytes _bytes)>;
    struct MouseEvent;
    struct PixelMouseEvent;
    enum class MouseReportingMode : uint8_t;
    virtual ~InputTranslator() = default;
    virtual void SetOuput(Output _output) = 0;
    virtual void AttachToTerminal(Terminal *_terminal) = 0;
    virtual void ProcessKeyDown(NSEvent *_event) = 0;
    virtual void ProcessKeyUp(NSEvent *_event) = 0;
    virtual void ProcessTextInput(NSString *_str) = 0;
    virtual void ProcessMouseEvent(MouseEvent _event) = 0;
    virtual void ProcessPixelMouseEvent(PixelMouseEvent _event) = 0;
    virtual void ProcessPaste(std::string_view _utf8) = 0;
    virtual void ProcessFocus(bool _focused) = 0;
    virtual void ProcessAlternateScroll(int _delta_lines) = 0;
    virtual void SetApplicationCursorKeys(bool _enabled) = 0;
    virtual void SetBracketedPaste(bool _bracketed) = 0;
    virtual void SetMouseReportingMode(MouseReportingMode _mode) = 0;
};

struct InputTranslator::MouseEvent {
    enum Type : uint8_t {
        LDown,
        LDrag,
        LUp,
        MDown,
        MDrag,
        MUp,
        RDown,
        RDrag,
        RUp,
        Motion,
        WheelUp,
        WheelDown,
        WheelLeft,
        WheelRight,
    };

    // coordinates are zero-based
    short x = 0;
    short y = 0;
    Type type = LDown;
    bool shift : 1 = false;
    bool alt : 1 = false;
    bool control : 1 = false;
};

struct InputTranslator::PixelMouseEvent {
    float x = 0.f;
    float y = 0.f;
    uint32_t screen_width = 0;
    uint32_t screen_height = 0;
    uint32_t cell_width = 1;
    uint32_t cell_height = 1;
    MouseEvent::Type type = MouseEvent::LDown;
    bool shift = false;
    bool alt = false;
    bool control = false;
};

enum class InputTranslator::MouseReportingMode : uint8_t {
    X10,
    Normal,
    UTF8,
    SGR
};

} // namespace nc::term
