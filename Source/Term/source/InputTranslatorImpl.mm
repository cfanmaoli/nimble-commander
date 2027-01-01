// Copyright (C) 2015-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "InputTranslatorImpl.h"
#include "Terminal.h"
#include "TerminalInternal.h"

#include <Base/KeyCodes.h>
#include <IOKit/hidsystem/IOLLEvent.h>
#include <ghostty/vt.h>

#include <algorithm>
#include <array>
#include <cassert>
#include <cmath>
#include <string>
#include <string_view>

namespace nc::term {

using namespace nc::base::keycodes;

static_assert(sizeof(InputTranslator::MouseEvent) == 6);

namespace {

GhosttyKey MacKeyCodeToGhosttyKey(uint16_t _keycode) noexcept
{
    switch( _keycode ) {
        // Letters
        case kVK_ANSI_A:
            return GHOSTTY_KEY_A;
        case kVK_ANSI_B:
            return GHOSTTY_KEY_B;
        case kVK_ANSI_C:
            return GHOSTTY_KEY_C;
        case kVK_ANSI_D:
            return GHOSTTY_KEY_D;
        case kVK_ANSI_E:
            return GHOSTTY_KEY_E;
        case kVK_ANSI_F:
            return GHOSTTY_KEY_F;
        case kVK_ANSI_G:
            return GHOSTTY_KEY_G;
        case kVK_ANSI_H:
            return GHOSTTY_KEY_H;
        case kVK_ANSI_I:
            return GHOSTTY_KEY_I;
        case kVK_ANSI_J:
            return GHOSTTY_KEY_J;
        case kVK_ANSI_K:
            return GHOSTTY_KEY_K;
        case kVK_ANSI_L:
            return GHOSTTY_KEY_L;
        case kVK_ANSI_M:
            return GHOSTTY_KEY_M;
        case kVK_ANSI_N:
            return GHOSTTY_KEY_N;
        case kVK_ANSI_O:
            return GHOSTTY_KEY_O;
        case kVK_ANSI_P:
            return GHOSTTY_KEY_P;
        case kVK_ANSI_Q:
            return GHOSTTY_KEY_Q;
        case kVK_ANSI_R:
            return GHOSTTY_KEY_R;
        case kVK_ANSI_S:
            return GHOSTTY_KEY_S;
        case kVK_ANSI_T:
            return GHOSTTY_KEY_T;
        case kVK_ANSI_U:
            return GHOSTTY_KEY_U;
        case kVK_ANSI_V:
            return GHOSTTY_KEY_V;
        case kVK_ANSI_W:
            return GHOSTTY_KEY_W;
        case kVK_ANSI_X:
            return GHOSTTY_KEY_X;
        case kVK_ANSI_Y:
            return GHOSTTY_KEY_Y;
        case kVK_ANSI_Z:
            return GHOSTTY_KEY_Z;

        // Digits
        case kVK_ANSI_0:
            return GHOSTTY_KEY_DIGIT_0;
        case kVK_ANSI_1:
            return GHOSTTY_KEY_DIGIT_1;
        case kVK_ANSI_2:
            return GHOSTTY_KEY_DIGIT_2;
        case kVK_ANSI_3:
            return GHOSTTY_KEY_DIGIT_3;
        case kVK_ANSI_4:
            return GHOSTTY_KEY_DIGIT_4;
        case kVK_ANSI_5:
            return GHOSTTY_KEY_DIGIT_5;
        case kVK_ANSI_6:
            return GHOSTTY_KEY_DIGIT_6;
        case kVK_ANSI_7:
            return GHOSTTY_KEY_DIGIT_7;
        case kVK_ANSI_8:
            return GHOSTTY_KEY_DIGIT_8;
        case kVK_ANSI_9:
            return GHOSTTY_KEY_DIGIT_9;

        // Punctuation
        case kVK_ANSI_Grave:
            return GHOSTTY_KEY_BACKQUOTE;
        case kVK_ANSI_Minus:
            return GHOSTTY_KEY_MINUS;
        case kVK_ANSI_Equal:
            return GHOSTTY_KEY_EQUAL;
        case kVK_ANSI_LeftBracket:
            return GHOSTTY_KEY_BRACKET_LEFT;
        case kVK_ANSI_RightBracket:
            return GHOSTTY_KEY_BRACKET_RIGHT;
        case kVK_ANSI_Backslash:
            return GHOSTTY_KEY_BACKSLASH;
        case kVK_ANSI_Semicolon:
            return GHOSTTY_KEY_SEMICOLON;
        case kVK_ANSI_Quote:
            return GHOSTTY_KEY_QUOTE;
        case kVK_ANSI_Comma:
            return GHOSTTY_KEY_COMMA;
        case kVK_ANSI_Period:
            return GHOSTTY_KEY_PERIOD;
        case kVK_ANSI_Slash:
            return GHOSTTY_KEY_SLASH;
        case kVK_ISO_Section:
            return GHOSTTY_KEY_INTL_BACKSLASH;
        case kVK_JIS_Yen:
            return GHOSTTY_KEY_INTL_YEN;
        case kVK_JIS_Underscore:
            return GHOSTTY_KEY_INTL_RO;

        // Functional keys
        case kVK_Return:
            return GHOSTTY_KEY_ENTER;
        case kVK_Tab:
            return GHOSTTY_KEY_TAB;
        case kVK_Space:
            return GHOSTTY_KEY_SPACE;
        case kVK_Delete:
            return GHOSTTY_KEY_BACKSPACE;
        case kVK_Escape:
            return GHOSTTY_KEY_ESCAPE;
        case kVK_CapsLock:
            return GHOSTTY_KEY_CAPS_LOCK;
        case kVK_Shift:
            return GHOSTTY_KEY_SHIFT_LEFT;
        case kVK_RightShift:
            return GHOSTTY_KEY_SHIFT_RIGHT;
        case kVK_Control:
            return GHOSTTY_KEY_CONTROL_LEFT;
        case kVK_RightControl:
            return GHOSTTY_KEY_CONTROL_RIGHT;
        case kVK_Option:
            return GHOSTTY_KEY_ALT_LEFT;
        case kVK_RightOption:
            return GHOSTTY_KEY_ALT_RIGHT;
        case kVK_Command:
            return GHOSTTY_KEY_META_LEFT;
        case kVK_RightCommand:
            return GHOSTTY_KEY_META_RIGHT;
        case kVK_Function:
            return GHOSTTY_KEY_FN;

        // Control & navigation pad
        case kVK_ForwardDelete:
            return GHOSTTY_KEY_DELETE;
        case kVK_Home:
            return GHOSTTY_KEY_HOME;
        case kVK_End:
            return GHOSTTY_KEY_END;
        case kVK_PageUp:
            return GHOSTTY_KEY_PAGE_UP;
        case kVK_PageDown:
            return GHOSTTY_KEY_PAGE_DOWN;
        case kVK_Help:
            return GHOSTTY_KEY_INSERT;
        case kVK_UpArrow:
            return GHOSTTY_KEY_ARROW_UP;
        case kVK_DownArrow:
            return GHOSTTY_KEY_ARROW_DOWN;
        case kVK_LeftArrow:
            return GHOSTTY_KEY_ARROW_LEFT;
        case kVK_RightArrow:
            return GHOSTTY_KEY_ARROW_RIGHT;

        // Function keys
        case kVK_F1:
            return GHOSTTY_KEY_F1;
        case kVK_F2:
            return GHOSTTY_KEY_F2;
        case kVK_F3:
            return GHOSTTY_KEY_F3;
        case kVK_F4:
            return GHOSTTY_KEY_F4;
        case kVK_F5:
            return GHOSTTY_KEY_F5;
        case kVK_F6:
            return GHOSTTY_KEY_F6;
        case kVK_F7:
            return GHOSTTY_KEY_F7;
        case kVK_F8:
            return GHOSTTY_KEY_F8;
        case kVK_F9:
            return GHOSTTY_KEY_F9;
        case kVK_F10:
            return GHOSTTY_KEY_F10;
        case kVK_F11:
            return GHOSTTY_KEY_F11;
        case kVK_F12:
            return GHOSTTY_KEY_F12;
        case kVK_F13:
            return GHOSTTY_KEY_F13;
        case kVK_F14:
            return GHOSTTY_KEY_F14;
        case kVK_F15:
            return GHOSTTY_KEY_F15;
        case kVK_F16:
            return GHOSTTY_KEY_F16;
        case kVK_F17:
            return GHOSTTY_KEY_F17;
        case kVK_F18:
            return GHOSTTY_KEY_F18;
        case kVK_F19:
            return GHOSTTY_KEY_F19;
        case kVK_F20:
            return GHOSTTY_KEY_F20;

        // Numpad
        case kVK_ANSI_Keypad0:
            return GHOSTTY_KEY_NUMPAD_0;
        case kVK_ANSI_Keypad1:
            return GHOSTTY_KEY_NUMPAD_1;
        case kVK_ANSI_Keypad2:
            return GHOSTTY_KEY_NUMPAD_2;
        case kVK_ANSI_Keypad3:
            return GHOSTTY_KEY_NUMPAD_3;
        case kVK_ANSI_Keypad4:
            return GHOSTTY_KEY_NUMPAD_4;
        case kVK_ANSI_Keypad5:
            return GHOSTTY_KEY_NUMPAD_5;
        case kVK_ANSI_Keypad6:
            return GHOSTTY_KEY_NUMPAD_6;
        case kVK_ANSI_Keypad7:
            return GHOSTTY_KEY_NUMPAD_7;
        case kVK_ANSI_Keypad8:
            return GHOSTTY_KEY_NUMPAD_8;
        case kVK_ANSI_Keypad9:
            return GHOSTTY_KEY_NUMPAD_9;
        case kVK_ANSI_KeypadDecimal:
            return GHOSTTY_KEY_NUMPAD_DECIMAL;
        case kVK_ANSI_KeypadMultiply:
            return GHOSTTY_KEY_NUMPAD_MULTIPLY;
        case kVK_ANSI_KeypadPlus:
            return GHOSTTY_KEY_NUMPAD_ADD;
        case kVK_ANSI_KeypadClear:
            return GHOSTTY_KEY_NUM_LOCK;
        case kVK_ANSI_KeypadDivide:
            return GHOSTTY_KEY_NUMPAD_DIVIDE;
        case kVK_ANSI_KeypadEnter:
            return GHOSTTY_KEY_NUMPAD_ENTER;
        case kVK_ANSI_KeypadMinus:
            return GHOSTTY_KEY_NUMPAD_SUBTRACT;
        case kVK_ANSI_KeypadEquals:
            return GHOSTTY_KEY_NUMPAD_EQUAL;
        case kVK_JIS_KeypadComma:
            return GHOSTTY_KEY_NUMPAD_COMMA;
        default:
            return GHOSTTY_KEY_UNIDENTIFIED;
    }
}

GhosttyKey FunctionCharToGhosttyKey(uint16_t _ch) noexcept
{
    switch( _ch ) {
        case NSUpArrowFunctionKey:
            return GHOSTTY_KEY_ARROW_UP;
        case NSDownArrowFunctionKey:
            return GHOSTTY_KEY_ARROW_DOWN;
        case NSLeftArrowFunctionKey:
            return GHOSTTY_KEY_ARROW_LEFT;
        case NSRightArrowFunctionKey:
            return GHOSTTY_KEY_ARROW_RIGHT;
        case NSF1FunctionKey:
            return GHOSTTY_KEY_F1;
        case NSF2FunctionKey:
            return GHOSTTY_KEY_F2;
        case NSF3FunctionKey:
            return GHOSTTY_KEY_F3;
        case NSF4FunctionKey:
            return GHOSTTY_KEY_F4;
        case NSF5FunctionKey:
            return GHOSTTY_KEY_F5;
        case NSF6FunctionKey:
            return GHOSTTY_KEY_F6;
        case NSF7FunctionKey:
            return GHOSTTY_KEY_F7;
        case NSF8FunctionKey:
            return GHOSTTY_KEY_F8;
        case NSF9FunctionKey:
            return GHOSTTY_KEY_F9;
        case NSF10FunctionKey:
            return GHOSTTY_KEY_F10;
        case NSF11FunctionKey:
            return GHOSTTY_KEY_F11;
        case NSF12FunctionKey:
            return GHOSTTY_KEY_F12;
        case NSF13FunctionKey:
            return GHOSTTY_KEY_F13;
        case NSF14FunctionKey:
            return GHOSTTY_KEY_F14;
        case NSF15FunctionKey:
            return GHOSTTY_KEY_F15;
        case NSF16FunctionKey:
            return GHOSTTY_KEY_F16;
        case NSF17FunctionKey:
            return GHOSTTY_KEY_F17;
        case NSF18FunctionKey:
            return GHOSTTY_KEY_F18;
        case NSF19FunctionKey:
            return GHOSTTY_KEY_F19;
        case NSF20FunctionKey:
            return GHOSTTY_KEY_F20;
        case NSHomeFunctionKey:
            return GHOSTTY_KEY_HOME;
        case NSEndFunctionKey:
            return GHOSTTY_KEY_END;
        case NSPageUpFunctionKey:
            return GHOSTTY_KEY_PAGE_UP;
        case NSPageDownFunctionKey:
            return GHOSTTY_KEY_PAGE_DOWN;
        case NSInsertFunctionKey:
            return GHOSTTY_KEY_INSERT;
        case NSDeleteFunctionKey:
            return GHOSTTY_KEY_DELETE;
        default:
            return GHOSTTY_KEY_UNIDENTIFIED;
    }
}

bool IsNonTextKey(GhosttyKey _key) noexcept
{
    switch( _key ) {
        case GHOSTTY_KEY_ENTER:
        case GHOSTTY_KEY_TAB:
        case GHOSTTY_KEY_BACKSPACE:
        case GHOSTTY_KEY_ESCAPE:
        case GHOSTTY_KEY_DELETE:
        case GHOSTTY_KEY_INSERT:
        case GHOSTTY_KEY_HOME:
        case GHOSTTY_KEY_END:
        case GHOSTTY_KEY_PAGE_UP:
        case GHOSTTY_KEY_PAGE_DOWN:
        case GHOSTTY_KEY_HELP:
        case GHOSTTY_KEY_ARROW_UP:
        case GHOSTTY_KEY_ARROW_DOWN:
        case GHOSTTY_KEY_ARROW_LEFT:
        case GHOSTTY_KEY_ARROW_RIGHT:
        case GHOSTTY_KEY_F1:
        case GHOSTTY_KEY_F2:
        case GHOSTTY_KEY_F3:
        case GHOSTTY_KEY_F4:
        case GHOSTTY_KEY_F5:
        case GHOSTTY_KEY_F6:
        case GHOSTTY_KEY_F7:
        case GHOSTTY_KEY_F8:
        case GHOSTTY_KEY_F9:
        case GHOSTTY_KEY_F10:
        case GHOSTTY_KEY_F11:
        case GHOSTTY_KEY_F12:
        case GHOSTTY_KEY_F13:
        case GHOSTTY_KEY_F14:
        case GHOSTTY_KEY_F15:
        case GHOSTTY_KEY_F16:
        case GHOSTTY_KEY_F17:
        case GHOSTTY_KEY_F18:
        case GHOSTTY_KEY_F19:
        case GHOSTTY_KEY_F20:
        case GHOSTTY_KEY_F21:
        case GHOSTTY_KEY_F22:
        case GHOSTTY_KEY_F23:
        case GHOSTTY_KEY_F24:
        case GHOSTTY_KEY_F25:
        case GHOSTTY_KEY_SHIFT_LEFT:
        case GHOSTTY_KEY_SHIFT_RIGHT:
        case GHOSTTY_KEY_CONTROL_LEFT:
        case GHOSTTY_KEY_CONTROL_RIGHT:
        case GHOSTTY_KEY_ALT_LEFT:
        case GHOSTTY_KEY_ALT_RIGHT:
        case GHOSTTY_KEY_META_LEFT:
        case GHOSTTY_KEY_META_RIGHT:
        case GHOSTTY_KEY_CAPS_LOCK:
        case GHOSTTY_KEY_NUM_LOCK:
        case GHOSTTY_KEY_FN:
        case GHOSTTY_KEY_NUMPAD_ENTER:
            return true;
        default:
            return false;
    }
}

bool IsControlOrPUA(uint32_t _cp) noexcept
{
    return _cp < 0x20 || _cp == 0x7F || (_cp >= 0xF700 && _cp <= 0xF8FF);
}

uint32_t FirstCodepoint(NSString *_str) noexcept
{
    if( !_str || _str.length == 0 )
        return 0;
    const unichar c0 = [_str characterAtIndex:0];
    if( c0 >= 0xD800 && c0 <= 0xDBFF && _str.length >= 2 ) {
        const unichar c1 = [_str characterAtIndex:1];
        if( c1 >= 0xDC00 && c1 <= 0xDFFF )
            return 0x10000U + ((static_cast<uint32_t>(c0 - 0xD800) << 10) | static_cast<uint32_t>(c1 - 0xDC00));
    }
    return c0;
}

GhosttyMods NSEventModsToGhosttyMods(NSEventModifierFlags _flags) noexcept
{
    GhosttyMods mods = 0;
    if( _flags & NSEventModifierFlagShift ) {
        mods |= GHOSTTY_MODS_SHIFT;
        if( _flags & NX_DEVICERSHIFTKEYMASK )
            mods |= GHOSTTY_MODS_SHIFT_SIDE;
    }
    if( _flags & NSEventModifierFlagControl ) {
        mods |= GHOSTTY_MODS_CTRL;
        if( _flags & NX_DEVICERCTLKEYMASK )
            mods |= GHOSTTY_MODS_CTRL_SIDE;
    }
    if( _flags & NSEventModifierFlagOption ) {
        mods |= GHOSTTY_MODS_ALT;
        if( _flags & NX_DEVICERALTKEYMASK )
            mods |= GHOSTTY_MODS_ALT_SIDE;
    }
    if( _flags & NSEventModifierFlagCommand ) {
        mods |= GHOSTTY_MODS_SUPER;
        if( _flags & NX_DEVICERCMDKEYMASK )
            mods |= GHOSTTY_MODS_SUPER_SIDE;
    }
    if( _flags & NSEventModifierFlagCapsLock )
        mods |= GHOSTTY_MODS_CAPS_LOCK;
    return mods;
}

std::string EncodeStandaloneKey(GhosttyKeyEncoder _encoder, GhosttyKeyEvent _event)
{
    std::array<uint8_t, 128> stack_buf{};
    size_t written = 0;
    const auto rc = ghostty_key_encoder_encode(_encoder, _event, stack_buf.data(), stack_buf.size(), &written);
    if( rc == GHOSTTY_SUCCESS )
        return {reinterpret_cast<const char *>(stack_buf.data()), written};
    if( rc == GHOSTTY_OUT_OF_SPACE && written > 0 ) {
        std::string out(written, '\0');
        if( ghostty_key_encoder_encode(
                _encoder, _event, reinterpret_cast<uint8_t *>(out.data()), out.size(), &written) == GHOSTTY_SUCCESS ) {
            out.resize(written);
            return out;
        }
    }
    return {};
}

std::string EncodeStandaloneMouse(GhosttyMouseEncoder _encoder, GhosttyMouseEvent _event)
{
    std::array<uint8_t, 64> stack_buf{};
    size_t written = 0;
    const auto rc = ghostty_mouse_encoder_encode(_encoder, _event, stack_buf.data(), stack_buf.size(), &written);
    if( rc == GHOSTTY_SUCCESS )
        return {reinterpret_cast<const char *>(stack_buf.data()), written};
    if( rc == GHOSTTY_OUT_OF_SPACE && written > 0 ) {
        std::string out(written, '\0');
        if( ghostty_mouse_encoder_encode(
                _encoder, _event, reinterpret_cast<uint8_t *>(out.data()), out.size(), &written) == GHOSTTY_SUCCESS ) {
            out.resize(written);
            return out;
        }
    }
    return {};
}

void PopulateGhosttyMouseEvent(GhosttyMouseEvent _dst,
                               InputTranslator::MouseEvent::Type _type,
                               float _x,
                               float _y,
                               bool _shift,
                               bool _alt,
                               bool _control,
                               bool &_out_any_button_pressed) noexcept
{
    using Type = InputTranslator::MouseEvent::Type;
    _out_any_button_pressed = false;
    switch( _type ) {
        case Type::LDown:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_PRESS);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_LEFT);
            _out_any_button_pressed = true;
            break;
        case Type::MDown:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_PRESS);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_MIDDLE);
            _out_any_button_pressed = true;
            break;
        case Type::RDown:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_PRESS);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_RIGHT);
            _out_any_button_pressed = true;
            break;
        case Type::LUp:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_RELEASE);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_LEFT);
            break;
        case Type::MUp:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_RELEASE);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_MIDDLE);
            break;
        case Type::RUp:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_RELEASE);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_RIGHT);
            break;
        case Type::LDrag:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_MOTION);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_LEFT);
            _out_any_button_pressed = true;
            break;
        case Type::MDrag:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_MOTION);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_MIDDLE);
            _out_any_button_pressed = true;
            break;
        case Type::RDrag:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_MOTION);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_RIGHT);
            _out_any_button_pressed = true;
            break;
        case Type::Motion:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_MOTION);
            ghostty_mouse_event_clear_button(_dst);
            break;
        case Type::WheelUp:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_PRESS);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_FOUR);
            break;
        case Type::WheelDown:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_PRESS);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_FIVE);
            break;
        case Type::WheelLeft:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_PRESS);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_SIX);
            break;
        case Type::WheelRight:
            ghostty_mouse_event_set_action(_dst, GHOSTTY_MOUSE_ACTION_PRESS);
            ghostty_mouse_event_set_button(_dst, GHOSTTY_MOUSE_BUTTON_SEVEN);
            break;
    }

    GhosttyMods mods = 0;
    if( _shift )
        mods |= GHOSTTY_MODS_SHIFT;
    if( _alt )
        mods |= GHOSTTY_MODS_ALT;
    if( _control )
        mods |= GHOSTTY_MODS_CTRL;
    ghostty_mouse_event_set_mods(_dst, mods);
    ghostty_mouse_event_set_position(_dst, GhosttyMousePosition{.x = _x, .y = _y});
}

} // namespace

struct InputTranslatorImpl::Impl {
    GhosttyKeyEncoder key_encoder = nullptr;
    GhosttyMouseEncoder mouse_encoder = nullptr;

    ~Impl()
    {
        if( mouse_encoder )
            ghostty_mouse_encoder_free(mouse_encoder);
        if( key_encoder )
            ghostty_key_encoder_free(key_encoder);
    }

    void ProcessKeyEvent(NSEvent *_event,
                         GhosttyKeyAction _action,
                         Terminal *_terminal,
                         const InputTranslator::Output &_output,
                         const std::function<void(std::string_view)> &_emit) const;
};

InputTranslatorImpl::InputTranslatorImpl() : m_Impl(std::make_unique<Impl>())
{
    const auto key_rc = ghostty_key_encoder_new(nullptr, &m_Impl->key_encoder);
    assert(key_rc == GHOSTTY_SUCCESS && m_Impl->key_encoder != nullptr);
    (void)key_rc;

    const auto mouse_rc = ghostty_mouse_encoder_new(nullptr, &m_Impl->mouse_encoder);
    assert(mouse_rc == GHOSTTY_SUCCESS && m_Impl->mouse_encoder != nullptr);
    (void)mouse_rc;

    const GhosttyOptionAsAlt opt_as_alt = GHOSTTY_OPTION_AS_ALT_FALSE;
    ghostty_key_encoder_set(m_Impl->key_encoder, GHOSTTY_KEY_ENCODER_OPT_MACOS_OPTION_AS_ALT, &opt_as_alt);

    SetMouseReportingMode(m_ReportingMode);
}

InputTranslatorImpl::~InputTranslatorImpl() = default;

void InputTranslatorImpl::SetOuput(Output _output)
{
    m_Output = std::move(_output);
}

void InputTranslatorImpl::AttachToTerminal(Terminal *_terminal)
{
    m_Terminal = _terminal;
}

void InputTranslatorImpl::Emit(std::string_view _bytes)
{
    if( !_bytes.empty() && m_Output )
        m_Output(Bytes(reinterpret_cast<const std::byte *>(_bytes.data()), _bytes.size()));
}

void InputTranslatorImpl::ProcessKeyDown(NSEvent *_event)
{
    assert(_event);
    const GhosttyKeyAction action = _event.ARepeat ? GHOSTTY_KEY_ACTION_REPEAT : GHOSTTY_KEY_ACTION_PRESS;
    m_Impl->ProcessKeyEvent(_event, action, m_Terminal, m_Output, [this](std::string_view _bytes) { Emit(_bytes); });
}

void InputTranslatorImpl::ProcessKeyUp(NSEvent *_event)
{
    assert(_event);
    m_Impl->ProcessKeyEvent(
        _event, GHOSTTY_KEY_ACTION_RELEASE, m_Terminal, m_Output, [this](std::string_view _bytes) { Emit(_bytes); });
}

void InputTranslatorImpl::Impl::ProcessKeyEvent(NSEvent *_event,
                                                GhosttyKeyAction _action,
                                                Terminal *_terminal,
                                                const InputTranslator::Output &_output,
                                                const std::function<void(std::string_view)> &_emit) const
{
    if( !_output )
        return;
    assert(_event);

    const NSEventModifierFlags flags = _event.modifierFlags;
    const GhosttyMods mods = NSEventModsToGhosttyMods(flags);

    GhosttyKey key = MacKeyCodeToGhosttyKey(_event.keyCode);

    NSString *const chars_ignoring = _event.charactersIgnoringModifiers;
    if( chars_ignoring.length == 1 ) {
        const unichar u = [chars_ignoring characterAtIndex:0];
        if( const GhosttyKey fn_key = FunctionCharToGhosttyKey(u); fn_key != GHOSTTY_KEY_UNIDENTIFIED )
            key = fn_key;
        else if( u == '\t' && key == GHOSTTY_KEY_A )
            key = GHOSTTY_KEY_TAB;
        else if( (u == '\r' || u == '\n') && key == GHOSTTY_KEY_A )
            key = GHOSTTY_KEY_ENTER;
        else if( u == 0x1B && key == GHOSTTY_KEY_A )
            key = GHOSTTY_KEY_ESCAPE;
        else if( u == 0x7F && key == GHOSTTY_KEY_A )
            key = GHOSTTY_KEY_BACKSPACE;
    }

    // Determine unshifted codepoint (charactersByApplyingModifiers:0 returns nil for synthetic NSEvents).
    NSString *const unshifted_str = [_event charactersByApplyingModifiers:0];
    uint32_t unshifted_cp = FirstCodepoint(unshifted_str);
    if( unshifted_cp == 0 || IsControlOrPUA(unshifted_cp) ) {
        const uint32_t fallback_cp = FirstCodepoint(chars_ignoring);
        if( fallback_cp != 0 && !IsControlOrPUA(fallback_cp) ) {
            if( fallback_cp >= 'A' && fallback_cp <= 'Z' )
                unshifted_cp = fallback_cp - 'A' + 'a';
            else
                unshifted_cp = fallback_cp;
        }
        else {
            unshifted_cp = 0;
        }
    }

    // Determine UTF-8 text and consumed modifiers.
    std::string utf8_text;
    GhosttyMods consumed_mods = 0;
    if( !IsNonTextKey(key) ) {
        NSString *text_str = nil;
        const bool has_ctrl_or_cmd = (flags & (NSEventModifierFlagControl | NSEventModifierFlagCommand)) != 0;
        if( has_ctrl_or_cmd ) {
            const NSEventModifierFlags text_flags = flags & ~(NSEventModifierFlagControl | NSEventModifierFlagCommand);
            text_str = [_event charactersByApplyingModifiers:text_flags];
            if( !text_str || text_str.length == 0 || IsControlOrPUA(FirstCodepoint(text_str)) )
                text_str = chars_ignoring;
        }
        else {
            text_str = _event.characters;
        }

        const uint32_t first_cp = FirstCodepoint(text_str);
        if( text_str.length > 0 && !IsControlOrPUA(first_cp) ) {
            if( const char *cstr = text_str.UTF8String )
                utf8_text = cstr;

            if( flags & NSEventModifierFlagShift ) {
                const NSEventModifierFlags no_shift =
                    flags & ~(NSEventModifierFlagShift | NSEventModifierFlagControl | NSEventModifierFlagCommand);
                NSString *const without_shift = [_event charactersByApplyingModifiers:no_shift];
                if( without_shift == nil || ![without_shift isEqualToString:text_str] )
                    consumed_mods |= GHOSTTY_MODS_SHIFT;
            }
            if( flags & NSEventModifierFlagOption ) {
                const NSEventModifierFlags no_opt =
                    flags & ~(NSEventModifierFlagOption | NSEventModifierFlagControl | NSEventModifierFlagCommand);
                NSString *const without_opt = [_event charactersByApplyingModifiers:no_opt];
                if( without_opt != nil && ![without_opt isEqualToString:text_str] )
                    consumed_mods |= GHOSTTY_MODS_ALT;
            }
        }
    }

    GhosttyKeyEvent key_event = nullptr;
    if( ghostty_key_event_new(nullptr, &key_event) != GHOSTTY_SUCCESS || !key_event )
        return;

    ghostty_key_event_set_action(key_event, _action);
    ghostty_key_event_set_key(key_event, key);
    ghostty_key_event_set_mods(key_event, mods);
    ghostty_key_event_set_consumed_mods(key_event, consumed_mods);
    ghostty_key_event_set_unshifted_codepoint(key_event, unshifted_cp);
    if( !utf8_text.empty() ) {
        const GhosttyString s{
            .ptr = reinterpret_cast<const uint8_t *>(utf8_text.data()),
            .len = utf8_text.size(),
        };
        ghostty_key_event_set_utf8(key_event, s);
    }

    std::string encoded;
    // Fail closed if an attached terminal cannot report its Kitty keyboard flags; standalone
    // translation (no attached terminal) operates in legacy mode.
    bool kitty_disabled = true;
    if( _terminal ) {
        auto result =
            TerminalBackendAccess::EncodeKeyEventWithFlags(*_terminal, key_event, GHOSTTY_OPTION_AS_ALT_FALSE);
        encoded = std::move(result.bytes);
        kitty_disabled = result.kitty_flags.has_value() && *result.kitty_flags == GHOSTTY_KITTY_KEY_DISABLED;
    }
    else {
        encoded = EncodeStandaloneKey(key_encoder, key_event);
    }

    ghostty_key_event_free(key_event);

    // libghostty-vt emits fixterms CSI-u sequences for Ctrl+[, Ctrl+I, Ctrl+M, and Ctrl+@ even when
    // Kitty keyboard protocol is disabled. Map those back to traditional C0 control bytes in legacy
    // mode so bash/zsh/vim/ssh work as expected while modern Kitty-protocol apps still receive CSI-u.
    if( kitty_disabled && (_action == GHOSTTY_KEY_ACTION_PRESS || _action == GHOSTTY_KEY_ACTION_REPEAT) ) {
        if( encoded == "\x1B[91;5u" )
            encoded = "\x1B";
        else if( encoded == "\x1B[105;5u" )
            encoded = "\x09";
        else if( encoded == "\x1B[109;5u" )
            encoded = "\x0D";
        else if( encoded == "\x1B[64;5u" )
            encoded.assign(1, '\0');

        // Default zsh binds ESC b / ESC f (not ESC[1;3D / ESC[1;3C) to word movement. Match macOS
        // Terminal.app when Option is the sole modifier on Left/Right arrow press or repeat outside
        // Kitty keyboard protocol.
        constexpr NSEventModifierFlags kWordMoveMask = NSEventModifierFlagOption | NSEventModifierFlagControl |
                                                       NSEventModifierFlagCommand | NSEventModifierFlagShift;
        const bool option_only = (flags & kWordMoveMask) == NSEventModifierFlagOption;
        if( option_only ) {
            if( (_event.keyCode == kVK_LeftArrow || key == GHOSTTY_KEY_ARROW_LEFT) &&
                (encoded == "\x1B[1;3D" || encoded == "\x1B[D" || encoded == "\x1BOD") )
                encoded = "\033b";
            else if( (_event.keyCode == kVK_RightArrow || key == GHOSTTY_KEY_ARROW_RIGHT) &&
                     (encoded == "\x1B[1;3C" || encoded == "\x1B[C" || encoded == "\x1BOC") )
                encoded = "\033f";
        }
    }

    _emit(encoded);
}

void InputTranslatorImpl::ProcessTextInput(NSString *_str)
{
    if( !_str || _str.length == 0 )
        return;

    if( const char *utf8 = _str.UTF8String )
        Emit(utf8);
}

void InputTranslatorImpl::ProcessMouseEvent(MouseEvent _event)
{
    if( !m_Output )
        return;

    const float clamped_x = static_cast<float>(std::max<int>(0, _event.x));
    const float clamped_y = static_cast<float>(std::max<int>(0, _event.y));
    const uint32_t min_cols = static_cast<uint32_t>(std::max<int>(1, _event.x + 1));
    const uint32_t min_rows = static_cast<uint32_t>(std::max<int>(1, _event.y + 1));

    PixelMouseEvent px;
    px.x = clamped_x;
    px.y = clamped_y;
    px.cell_width = 1;
    px.cell_height = 1;
    px.screen_width = m_Terminal ? std::max<uint32_t>(static_cast<uint32_t>(m_Terminal->Width()), min_cols) : min_cols;
    px.screen_height =
        m_Terminal ? std::max<uint32_t>(static_cast<uint32_t>(m_Terminal->Height()), min_rows) : min_rows;
    px.type = _event.type;
    px.shift = _event.shift;
    px.alt = _event.alt;
    px.control = _event.control;
    ProcessPixelMouseEvent(px);
}

void InputTranslatorImpl::ProcessPixelMouseEvent(PixelMouseEvent _event)
{
    if( !m_Output )
        return;

    GhosttyMouseEvent ev = nullptr;
    if( ghostty_mouse_event_new(nullptr, &ev) != GHOSTTY_SUCCESS || !ev )
        return;

    bool any_button_pressed = false;
    PopulateGhosttyMouseEvent(
        ev, _event.type, _event.x, _event.y, _event.shift, _event.alt, _event.control, any_button_pressed);

    auto size = GHOSTTY_INIT_SIZED(GhosttyMouseEncoderSize);
    size.cell_width = std::max<uint32_t>(1, _event.cell_width);
    size.cell_height = std::max<uint32_t>(1, _event.cell_height);
    size.screen_width = std::max<uint32_t>(size.cell_width, _event.screen_width);
    size.screen_height = std::max<uint32_t>(size.cell_height, _event.screen_height);

    std::string encoded;
    if( m_Terminal ) {
        encoded = TerminalBackendAccess::EncodeMouseEvent(*m_Terminal, ev, size, any_button_pressed);
    }
    else {
        ghostty_mouse_encoder_set(m_Impl->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size);
        ghostty_mouse_encoder_set(
            m_Impl->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &any_button_pressed);
        encoded = EncodeStandaloneMouse(m_Impl->mouse_encoder, ev);
    }

    ghostty_mouse_event_free(ev);
    Emit(encoded);
}

void InputTranslatorImpl::ProcessPaste(std::string_view _utf8)
{
    if( _utf8.empty() )
        return;

    if( m_Terminal ) {
        Emit(m_Terminal->EncodePaste(_utf8));
        return;
    }

    std::string mutable_data(_utf8);
    size_t needed = 0;
    const auto query_rc =
        ghostty_paste_encode(mutable_data.data(), mutable_data.size(), m_BracketedPaste, nullptr, 0, &needed);
    if( query_rc != GHOSTTY_OUT_OF_SPACE || needed == 0 )
        return;

    std::string out(needed, '\0');
    size_t written = 0;
    if( ghostty_paste_encode(mutable_data.data(),
                             mutable_data.size(),
                             m_BracketedPaste,
                             reinterpret_cast<uint8_t *>(out.data()),
                             out.size(),
                             &written) == GHOSTTY_SUCCESS ) {
        out.resize(written);
        Emit(out);
    }
}

void InputTranslatorImpl::ProcessFocus(bool _focused)
{
    if( !m_Terminal )
        return;
    Emit(m_Terminal->EncodeFocus(_focused));
}

void InputTranslatorImpl::ProcessAlternateScroll(int _delta_lines)
{
    if( !m_Terminal || _delta_lines == 0 )
        return;
    if( !m_Terminal->IsAlternateScreen() || m_Terminal->HasMouseTracking() || !m_Terminal->AlternateScrollEnabled() )
        return;

    GhosttyKeyEvent key_event = nullptr;
    if( ghostty_key_event_new(nullptr, &key_event) != GHOSTTY_SUCCESS || !key_event )
        return;

    ghostty_key_event_set_action(key_event, GHOSTTY_KEY_ACTION_PRESS);
    ghostty_key_event_set_key(key_event, _delta_lines > 0 ? GHOSTTY_KEY_ARROW_UP : GHOSTTY_KEY_ARROW_DOWN);
    const std::string seq = TerminalBackendAccess::EncodeKeyEvent(*m_Terminal, key_event, GHOSTTY_OPTION_AS_ALT_FALSE);
    ghostty_key_event_free(key_event);

    if( seq.empty() )
        return;

    const int count = std::min(std::abs(_delta_lines), 64);
    std::string batch;
    batch.reserve(seq.size() * static_cast<size_t>(count));
    for( int i = 0; i < count; ++i )
        batch += seq;
    Emit(batch);
}

void InputTranslatorImpl::SetApplicationCursorKeys(bool _enabled)
{
    m_ApplicationCursorKeys = _enabled;
    ghostty_key_encoder_set(
        m_Impl->key_encoder, GHOSTTY_KEY_ENCODER_OPT_CURSOR_KEY_APPLICATION, &m_ApplicationCursorKeys);
}

void InputTranslatorImpl::SetBracketedPaste(bool _bracketed)
{
    m_BracketedPaste = _bracketed;
}

void InputTranslatorImpl::SetMouseReportingMode(MouseReportingMode _mode)
{
    m_ReportingMode = _mode;
    GhosttyMouseTrackingMode tracking = GHOSTTY_MOUSE_TRACKING_ANY;
    GhosttyMouseFormat format = GHOSTTY_MOUSE_FORMAT_X10;
    switch( m_ReportingMode ) {
        case MouseReportingMode::X10:
            tracking = GHOSTTY_MOUSE_TRACKING_X10;
            format = GHOSTTY_MOUSE_FORMAT_X10;
            break;
        case MouseReportingMode::Normal:
            tracking = GHOSTTY_MOUSE_TRACKING_ANY;
            format = GHOSTTY_MOUSE_FORMAT_X10;
            break;
        case MouseReportingMode::UTF8:
            tracking = GHOSTTY_MOUSE_TRACKING_ANY;
            format = GHOSTTY_MOUSE_FORMAT_UTF8;
            break;
        case MouseReportingMode::SGR:
            tracking = GHOSTTY_MOUSE_TRACKING_ANY;
            format = GHOSTTY_MOUSE_FORMAT_SGR;
            break;
    }
    ghostty_mouse_encoder_set(m_Impl->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_EVENT, &tracking);
    ghostty_mouse_encoder_set(m_Impl->mouse_encoder, GHOSTTY_MOUSE_ENCODER_OPT_FORMAT, &format);
}

} // namespace nc::term
