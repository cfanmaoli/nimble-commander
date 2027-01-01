// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ActionShortcut.h"
#include <cwctype>
#include <vector>
#include <unordered_map>
#include <ankerl/unordered_dense.h>
#include <Base/KeyCodes.h>
#include <Base/ToLower.h>
#include <array>

namespace nc::utility {

static_assert(sizeof(ActionShortcut) == 4);
static_assert(std::is_trivially_copyable_v<ActionShortcut>);
static_assert(std::is_trivially_destructible_v<ActionShortcut>);
static_assert(std::is_trivially_copy_assignable_v<ActionShortcut>);

ActionShortcut::EventData::EventData(unsigned short _chmod,
                                     unsigned short _chunmod,
                                     unsigned short _kc,
                                     unsigned long _mods) noexcept
    : char_with_modifiers(_chmod), char_without_modifiers(_chunmod), key_code(_kc), modifiers(_mods)
{
}

ActionShortcut::EventData::EventData(NSEvent *_event) noexcept
{
    assert(_event != nil);
    assert(_event.type == NSEventTypeKeyDown);

    const auto chars_with_mods = _event.characters;
    char_with_modifiers = chars_with_mods.length > 0 ? [chars_with_mods characterAtIndex:0] : 0;

    const auto chars_without_mods = _event.charactersIgnoringModifiers;
    char_without_modifiers = chars_without_mods.length > 0 ? [chars_without_mods characterAtIndex:0] : 0;

    key_code = _event.keyCode;
    modifiers = _event.modifierFlags;
}

namespace {
namespace action_shortcut_detail {

bool DecodeFirstUTF8CodeUnit(std::string_view _s, uint16_t &_out) noexcept
{
    if( _s.empty() )
        return false;
    const auto b0 = static_cast<unsigned char>(_s[0]);
    if( b0 < 0x80 ) {
        _out = b0;
        return true;
    }
    if( (b0 & 0xE0) == 0xC0 ) {
        if( _s.size() < 2 )
            return false;
        const auto b1 = static_cast<unsigned char>(_s[1]);
        if( (b1 & 0xC0) != 0x80 )
            return false;
        const uint32_t cp = (static_cast<uint32_t>(b0 & 0x1F) << 6) | static_cast<uint32_t>(b1 & 0x3F);
        if( cp < 0x80 )
            return false;
        _out = static_cast<uint16_t>(cp);
        return true;
    }
    if( (b0 & 0xF0) == 0xE0 ) {
        if( _s.size() < 3 )
            return false;
        const auto b1 = static_cast<unsigned char>(_s[1]);
        const auto b2 = static_cast<unsigned char>(_s[2]);
        if( (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 )
            return false;
        const uint32_t cp = (static_cast<uint32_t>(b0 & 0x0F) << 12) | (static_cast<uint32_t>(b1 & 0x3F) << 6) |
                            static_cast<uint32_t>(b2 & 0x3F);
        if( cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF) )
            return false;
        _out = static_cast<uint16_t>(cp);
        return true;
    }
    if( (b0 & 0xF8) == 0xF0 ) {
        if( _s.size() < 4 )
            return false;
        const auto b1 = static_cast<unsigned char>(_s[1]);
        const auto b2 = static_cast<unsigned char>(_s[2]);
        const auto b3 = static_cast<unsigned char>(_s[3]);
        if( (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80 )
            return false;
        const uint32_t cp = (static_cast<uint32_t>(b0 & 0x07) << 18) | (static_cast<uint32_t>(b1 & 0x3F) << 12) |
                            (static_cast<uint32_t>(b2 & 0x3F) << 6) | static_cast<uint32_t>(b3 & 0x3F);
        if( cp < 0x10000 || cp > 0x10FFFF )
            return false;
        _out = static_cast<uint16_t>(0xD800 + ((cp - 0x10000) >> 10));
        return true;
    }
    return false;
}

const ankerl::unordered_dense::map<uint32_t, NSString *> &UnicodeToNiceStringMap() noexcept
{
    [[clang::no_destroy]] static const ankerl::unordered_dense::map<uint32_t, NSString *> map = {
        {NSLeftArrowFunctionKey, @"←"},        //
        {NSRightArrowFunctionKey, @"→"},       //
        {NSDownArrowFunctionKey, @"↓"},        //
        {NSUpArrowFunctionKey, @"↑"},          //
        {NSF1FunctionKey, @"F1"},              //
        {NSF2FunctionKey, @"F2"},              //
        {NSF3FunctionKey, @"F3"},              //
        {NSF4FunctionKey, @"F4"},              //
        {NSF5FunctionKey, @"F5"},              //
        {NSF6FunctionKey, @"F6"},              //
        {NSF7FunctionKey, @"F7"},              //
        {NSF8FunctionKey, @"F8"},              //
        {NSF9FunctionKey, @"F9"},              //
        {NSF10FunctionKey, @"F10"},            //
        {NSF11FunctionKey, @"F11"},            //
        {NSF12FunctionKey, @"F12"},            //
        {NSF13FunctionKey, @"F13"},            //
        {NSF14FunctionKey, @"F14"},            //
        {NSF15FunctionKey, @"F15"},            //
        {NSF16FunctionKey, @"F16"},            //
        {NSF17FunctionKey, @"F17"},            //
        {NSF18FunctionKey, @"F18"},            //
        {NSF19FunctionKey, @"F19"},            //
        {0x2326, @"⌦"},                        //
        {0x7F28, @"⌦"},                        // Legacy typo preserved for existing Config.json entries
        {NSDeleteFunctionKey, @"⌦"},           // Forward Delete (0xF728)
        {'\r', @"↩"},                          //
        {0x3, @"⌅"},                           //
        {NSTabCharacter, @"⇥"},                //
        {0x2423, @"Space"},                    //
        {0x0020, @"Space"},                    //
        {NSBackspaceCharacter, @"⌫"},          //
        {NSDeleteCharacter, @"⌫"},             //
        {NSClearDisplayFunctionKey, @"Clear"}, //
        {0x1B, @"⎋"},                          //
        {NSHomeFunctionKey, @"↖"},             //
        {NSPageUpFunctionKey, @"⇞"},           //
        {NSEndFunctionKey, @"↘"},              //
        {NSPageDownFunctionKey, @"⇟"},         //
        {NSHelpFunctionKey, @"Help"}           //
    };
    return map;
}

} // namespace action_shortcut_detail
} // namespace

ActionShortcut::ActionShortcut(std::string_view _from) noexcept : ActionShortcut()
{
    constexpr std::string_view kShift = "\xE2\x87\xA7";  // ⇧
    constexpr std::string_view kOption = "\xE2\x8C\xA5"; // ⌥
    constexpr std::string_view kCmd = "\xE2\x8C\x98";    // ⌘

    uint64_t mod_flags = 0;
    while( !_from.empty() ) {
        if( _from.starts_with(kShift) ) {
            mod_flags |= NSEventModifierFlagShift;
            _from.remove_prefix(kShift.size());
        }
        else if( _from.front() == '^' ) {
            mod_flags |= NSEventModifierFlagControl;
            _from.remove_prefix(1);
        }
        else if( _from.starts_with(kOption) ) {
            mod_flags |= NSEventModifierFlagOption;
            _from.remove_prefix(kOption.size());
        }
        else if( _from.starts_with(kCmd) ) {
            mod_flags |= NSEventModifierFlagCommand;
            _from.remove_prefix(kCmd.size());
        }
        else {
            if( _from == "\\r" )
                unicode = '\r';
            else if( _from == "\\t" )
                unicode = '\t';
            else {
                uint16_t first_cu = 0;
                if( action_shortcut_detail::DecodeFirstUTF8CodeUnit(_from, first_cu) ) {
                    const uint16_t ch = static_cast<uint16_t>(std::towlower(first_cu));
                    // Normalize legacy persisted NSBackspaceCharacter (0x08) to NSDeleteCharacter (0x7F)
                    // so saved configs match recorded ⌘⌫ shortcuts.
                    unicode = (ch == NSBackspaceCharacter) ? NSDeleteCharacter : ch;
                }
            }
            break;
        }
    }
    modifiers = mod_flags;
}

ActionShortcut::ActionShortcut(uint16_t _unicode, unsigned long long _modif) noexcept : unicode(_unicode), modifiers(0)
{
    uint64_t mod_flags = 0;
    if( _modif & NSEventModifierFlagShift )
        mod_flags |= NSEventModifierFlagShift;
    if( _modif & NSEventModifierFlagControl )
        mod_flags |= NSEventModifierFlagControl;
    if( _modif & NSEventModifierFlagOption )
        mod_flags |= NSEventModifierFlagOption;
    if( _modif & NSEventModifierFlagCommand )
        mod_flags |= NSEventModifierFlagCommand;
    modifiers = mod_flags;
}

ActionShortcut::ActionShortcut(const EventData &_event) noexcept
{
    // Exclude CapsLock/NumPad/Func from our decision process - our hotkeys don't support these modifiers.
    constexpr auto mask =
        NSEventModifierFlagDeviceIndependentFlagsMask &
        (~NSEventModifierFlagCapsLock & ~NSEventModifierFlagNumericPad & ~NSEventModifierFlagFunction);
    modifiers = NSEventModifierFlagsHolder{_event.modifiers & mask};

    // When the shift modifier is present, characters are shown as UPPERCASE even when explicitly asked to provide them
    // without modifiers. Explicitly remove this by lowercasing the input character.
    unicode = nc::base::g_ToLower[_event.char_without_modifiers];
}

ActionShortcut::operator bool() const noexcept
{
    return unicode != 0;
}

std::string ActionShortcut::ToPersString() const noexcept
{
    std::string result;
    result.reserve(16);
    if( modifiers & NSEventModifierFlagShift )
        result += "\xE2\x87\xA7"; // ⇧
    if( modifiers & NSEventModifierFlagControl )
        result += '^';
    if( modifiers & NSEventModifierFlagOption )
        result += "\xE2\x8C\xA5"; // ⌥
    if( modifiers & NSEventModifierFlagCommand )
        result += "\xE2\x8C\x98"; // ⌘

    if( unicode == '\r' )
        result += "\\r";
    else if( unicode == '\t' )
        result += "\\t";
    else if( unicode < 0x80 ) {
        result += static_cast<char>(unicode);
    }
    else if( unicode < 0x800 ) {
        result += static_cast<char>(0xC0 | (unicode >> 6));
        result += static_cast<char>(0x80 | (unicode & 0x3F));
    }
    else {
        result += static_cast<char>(0xE0 | (unicode >> 12));
        result += static_cast<char>(0x80 | ((unicode >> 6) & 0x3F));
        result += static_cast<char>(0x80 | (unicode & 0x3F));
    }

    return result;
}

NSString *ActionShortcut::Key() const noexcept
{
    if( !*this )
        return @"";
    if( NSString *const key = [NSString stringWithCharacters:&unicode length:1] )
        return key;
    return @"";
}

static NSString *StringForModifierFlags(uint64_t flags)
{
    UniChar modChars[4]; // We only look for 4 flags
    unsigned int charCount = 0;
    // These are in the same order as the menu manager shows them
    if( flags & NSEventModifierFlagControl )
        modChars[charCount++] = static_cast<UniChar>(0x2303);
    if( flags & NSEventModifierFlagOption )
        modChars[charCount++] = static_cast<UniChar>(0x2325);
    if( flags & NSEventModifierFlagShift )
        modChars[charCount++] = static_cast<UniChar>(0x21E7);
    if( flags & NSEventModifierFlagCommand )
        modChars[charCount++] = static_cast<UniChar>(0x2318);
    if( charCount == 0 )
        return @"";

    return [NSString stringWithCharacters:modChars length:charCount];
}

NSString *ActionShortcut::PrettyString() const noexcept
{
    if( !*this )
        return @"";

    const auto &nice_map = action_shortcut_detail::UnicodeToNiceStringMap();
    NSString *vis_key;
    if( const auto it = nice_map.find(unicode); it != std::end(nice_map) )
        vis_key = it->second;
    else
        vis_key = Key().uppercaseString;

    if( modifiers.is_empty() )
        return vis_key;
    else
        return [NSString stringWithFormat:@"%@%@", StringForModifierFlags(modifiers), vis_key];
}

namespace {

bool MenuKeyCodeAllowsNoModifiers(const uint16_t _key_code) noexcept
{
    using namespace nc::base::keycodes;
    switch( _key_code ) {
        case kVK_F1:
        case kVK_F2:
        case kVK_F3:
        case kVK_F4:
        case kVK_F5:
        case kVK_F6:
        case kVK_F7:
        case kVK_F8:
        case kVK_F9:
        case kVK_F10:
        case kVK_F11:
        case kVK_F12:
        case kVK_F13:
        case kVK_F14:
        case kVK_F15:
        case kVK_F16:
        case kVK_F17:
        case kVK_F18:
        case kVK_F19:
        case kVK_Home:
        case kVK_End:
        case kVK_PageUp:
        case kVK_PageDown:
        case kVK_Return:
        case kVK_ANSI_KeypadEnter:
            return true;
        default:
            return false;
    }
}

uint16_t FixedUnicodeForKeyCode(const uint16_t _key_code) noexcept
{
    using namespace nc::base::keycodes;
    switch( _key_code ) {
        case kVK_LeftArrow:
            return NSLeftArrowFunctionKey;
        case kVK_RightArrow:
            return NSRightArrowFunctionKey;
        case kVK_DownArrow:
            return NSDownArrowFunctionKey;
        case kVK_UpArrow:
            return NSUpArrowFunctionKey;
        case kVK_F1:
            return NSF1FunctionKey;
        case kVK_F2:
            return NSF2FunctionKey;
        case kVK_F3:
            return NSF3FunctionKey;
        case kVK_F4:
            return NSF4FunctionKey;
        case kVK_F5:
            return NSF5FunctionKey;
        case kVK_F6:
            return NSF6FunctionKey;
        case kVK_F7:
            return NSF7FunctionKey;
        case kVK_F8:
            return NSF8FunctionKey;
        case kVK_F9:
            return NSF9FunctionKey;
        case kVK_F10:
            return NSF10FunctionKey;
        case kVK_F11:
            return NSF11FunctionKey;
        case kVK_F12:
            return NSF12FunctionKey;
        case kVK_F13:
            return NSF13FunctionKey;
        case kVK_F14:
            return NSF14FunctionKey;
        case kVK_F15:
            return NSF15FunctionKey;
        case kVK_F16:
            return NSF16FunctionKey;
        case kVK_F17:
            return NSF17FunctionKey;
        case kVK_F18:
            return NSF18FunctionKey;
        case kVK_F19:
            return NSF19FunctionKey;
        case kVK_ForwardDelete:
            return NSDeleteFunctionKey;
        case kVK_Return:
            return '\r';
        case kVK_ANSI_KeypadEnter:
            return 0x0003;
        case kVK_Tab:
            return '\t';
        case kVK_Space:
            return 0x0020;
        case kVK_Delete:
            return 0x007F;
        case kVK_ANSI_KeypadClear:
            return NSClearDisplayFunctionKey;
        case kVK_Escape:
            return 0x001B;
        case kVK_Home:
            return NSHomeFunctionKey;
        case kVK_PageUp:
            return NSPageUpFunctionKey;
        case kVK_End:
            return NSEndFunctionKey;
        case kVK_PageDown:
            return NSPageDownFunctionKey;
        case kVK_Help:
            return NSHelpFunctionKey;
        case kVK_ANSI_KeypadDecimal:
            return '.';
        case kVK_ANSI_KeypadMultiply:
            return '*';
        case kVK_ANSI_KeypadPlus:
            return '+';
        case kVK_ANSI_KeypadDivide:
            return '/';
        case kVK_ANSI_KeypadMinus:
            return '-';
        case kVK_ANSI_KeypadEquals:
            return '=';
        case kVK_ANSI_Keypad0:
            return '0';
        case kVK_ANSI_Keypad1:
            return '1';
        case kVK_ANSI_Keypad2:
            return '2';
        case kVK_ANSI_Keypad3:
            return '3';
        case kVK_ANSI_Keypad4:
            return '4';
        case kVK_ANSI_Keypad5:
            return '5';
        case kVK_ANSI_Keypad6:
            return '6';
        case kVK_ANSI_Keypad7:
            return '7';
        case kVK_ANSI_Keypad8:
            return '8';
        case kVK_ANSI_Keypad9:
            return '9';
        default:
            return 0;
    }
}

bool IsPrintableMenuChar(const uint16_t _ch) noexcept
{
    static NSCharacterSet *const valid_chars = [] {
        NSMutableCharacterSet *const set = [NSMutableCharacterSet new];
        [set formUnionWithCharacterSet:NSCharacterSet.alphanumericCharacterSet];
        [set formUnionWithCharacterSet:NSCharacterSet.punctuationCharacterSet];
        [set formUnionWithCharacterSet:NSCharacterSet.symbolCharacterSet];
        return [set copy];
    }();
    return [valid_chars characterIsMember:_ch];
}

} // namespace

ShortcutRecordResult ActionShortcut::RecordKeyInput(const uint16_t _key_code,
                                                    const uint64_t _modifiers,
                                                    const std::u16string_view _chars_ignoring_modifiers,
                                                    const std::u16string_view _chars_unmodified,
                                                    const bool _is_menu_hotkey) noexcept
{
    using namespace nc::base::keycodes;
    constexpr uint64_t all_mods =
        NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl | NSEventModifierFlagShift;
    const uint64_t clean_mods = _modifiers & all_mods;

    if( _key_code == kVK_Tab ) {
        if( clean_mods == 0 || clean_mods == NSEventModifierFlagShift || clean_mods == NSEventModifierFlagCommand ||
            clean_mods == (NSEventModifierFlagCommand | NSEventModifierFlagShift) ) {
            return {.disposition = ShortcutRecordDisposition::Bypass, .shortcut = {}};
        }
    }
    if( (_key_code == kVK_ANSI_Q || _key_code == kVK_ANSI_W) && clean_mods == NSEventModifierFlagCommand ) {
        return {.disposition = ShortcutRecordDisposition::Bypass, .shortcut = {}};
    }
    if( _key_code == kVK_Escape && clean_mods == 0 ) {
        return {.disposition = ShortcutRecordDisposition::Cancel, .shortcut = {}};
    }

    if( _is_menu_hotkey && !MenuKeyCodeAllowsNoModifiers(_key_code) ) {
        if( clean_mods == 0 || (_key_code & 0xFF00U) != 0 )
            return {.disposition = ShortcutRecordDisposition::Reject, .shortcut = {}};
    }

    uint16_t unicode = 0;
    if( _is_menu_hotkey ) {
        unicode = FixedUnicodeForKeyCode(_key_code);
        if( unicode == 0 ) {
            const std::u16string_view src = !_chars_unmodified.empty() ? _chars_unmodified : _chars_ignoring_modifiers;
            if( src.size() != 1 )
                return {.disposition = ShortcutRecordDisposition::Reject, .shortcut = {}};
            const uint16_t ch = static_cast<uint16_t>(src.front());
            if( !IsPrintableMenuChar(ch) )
                return {.disposition = ShortcutRecordDisposition::Reject, .shortcut = {}};
            unicode = nc::base::g_ToLower[ch];
        }
    }
    else {
        if( _chars_ignoring_modifiers.size() == 1 ) {
            unicode = nc::base::g_ToLower[static_cast<uint16_t>(_chars_ignoring_modifiers.front())];
        }
        else {
            unicode = FixedUnicodeForKeyCode(_key_code);
        }
        if( unicode == 0 )
            return {.disposition = ShortcutRecordDisposition::Reject, .shortcut = {}};
    }

    return {.disposition = ShortcutRecordDisposition::Recorded, .shortcut = ActionShortcut{unicode, clean_mods}};
}

ShortcutRecordResult ActionShortcut::RecordKeyEvent(NSEvent *_event, const bool _is_menu_hotkey) noexcept
{
    if( _event == nil )
        return {.disposition = ShortcutRecordDisposition::Reject, .shortcut = {}};

    auto to_u16 = [](NSString *_str, std::array<char16_t, 4> &_buf) -> std::u16string_view {
        if( _str == nil || _str.length == 0 || _str.length > _buf.size() )
            return {};
        [_str getCharacters:reinterpret_cast<unichar *>(_buf.data()) range:NSMakeRange(0, _str.length)];
        return {_buf.data(), _str.length};
    };

    std::array<char16_t, 4> ignoring_buf{};
    std::array<char16_t, 4> unmodified_buf{};
    const std::u16string_view chars_ignoring = to_u16(_event.charactersIgnoringModifiers, ignoring_buf);
    const std::u16string_view chars_unmodified = to_u16([_event charactersByApplyingModifiers:0], unmodified_buf);

    return RecordKeyInput(_event.keyCode, _event.modifierFlags, chars_ignoring, chars_unmodified, _is_menu_hotkey);
}

} // namespace nc::utility

size_t std::hash<nc::utility::ActionShortcut>::operator()(const nc::utility::ActionShortcut &_ac) const noexcept
{
    return static_cast<size_t>(_ac.unicode) | (static_cast<size_t>(_ac.modifiers.flags) << 16);
}

@implementation NSMenuItem (ActionShortcutSupport)

- (void)nc_setKeyEquivalentWithShortcut:(nc::utility::ActionShortcut)_shortcut
{
    // https://developer.apple.com/documentation/appkit/nsmenuitem/1514842-keyequivalent?language=objc
    // If you want to specify the Backspace key as the key equivalent for a menu item, use a single character string
    // with NSBackspaceCharacter (defined in NSText.h as 0x08) and for the Forward Delete key, use NSDeleteCharacter
    // (defined in NSText.h as 0x7F). Note that these are not the same characters you get from an NSEvent key-down event
    // when pressing those keys.
    if( _shortcut.unicode == 0x007F ) {
        [self setKeyEquivalent:@"\u0008"]; // NSBackspaceCharacter
        [self setKeyEquivalentModifierMask:_shortcut.modifiers];
        return;
    }
    if( _shortcut.unicode == 0x7F28 || _shortcut.unicode == NSDeleteFunctionKey ) {
        [self setKeyEquivalent:@"\u007f"]; // NSDeleteCharacter
        [self setKeyEquivalentModifierMask:_shortcut.modifiers];
        return;
    }
    [self setKeyEquivalent:_shortcut.Key()];
    [self setKeyEquivalentModifierMask:_shortcut.modifiers];
}

@end
