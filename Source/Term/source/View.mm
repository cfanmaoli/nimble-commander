// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "View.h"
#include <Utility/HexadecimalColor.h>
#include <Utility/FontCache.h>
#include <Utility/FontExtras.h>
#include <Utility/NSView+Sugar.h>
#include <Utility/BlinkScheduler.h>
#include <Utility/NSEventModifierFlagsHolder.h>
#include <Base/algo.h>
#include "OrthodoxMonospace.h"
#include "Terminal.h"
#include "TerminalInternal.h"
#include "Settings.h"
#include "CTCache.h"
#include "ColorMap.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstring>
#include <memory_resource>
#include <utility>
#include <vector>

using namespace nc;
using namespace nc::term;

[[clang::no_destroy]] static CTCacheRegistry g_CacheRegistry;

namespace {

constexpr RGB8 FromGhosttyRGB(GhosttyColorRgb _c) noexcept
{
    return {.r = _c.r, .g = _c.g, .b = _c.b};
}

constexpr GhosttyColorRgb ToGhosttyRGB(RGB8 _c) noexcept
{
    return {.r = _c.r, .g = _c.g, .b = _c.b};
}

struct LazyLineRectFiller {
    LazyLineRectFiller(CGContextRef _ctx, double _origin_x, double _origin_y, double _cell_width, double _cell_height)
        : origin_x(_origin_x), origin_y(_origin_y), cell_width(_cell_width), cell_height(_cell_height), ctx(_ctx)
    {
    }

    ~LazyLineRectFiller() { flush(); }

    void draw(CGColorRef _clr, int _x_pos)
    {
        if( clr == nullptr ) {
            clr = _clr;
            start = end = _x_pos;
        }
        else if( clr != _clr || end + 1 != _x_pos ) {
            flush();
            clr = _clr;
            start = end = _x_pos;
        }
        else {
            end = _x_pos;
        }
    }

    void flush()
    {
        if( clr ) {
            CGContextSetFillColorWithColor(ctx, clr);
            const auto rc =
                CGRectMake(origin_x + (start * cell_width), origin_y, (end - start + 1) * cell_width, cell_height);
            CGContextFillRect(ctx, rc);
            clr = nullptr;
        }
    }

private:
    CGColorRef clr = nullptr;
    int start = 0;
    int end = 0;
    double origin_x;
    double origin_y;
    double cell_width;
    double cell_height;
    CGContextRef ctx;
};

struct CellRenderInfo {
    uint32_t codepoint = 0;
    uint32_t grapheme_len = 0;
    uint32_t grapheme_offset = 0;
    // Populated for grapheme cells and non-ASCII single-codepoint cells (codepoint >= 0x80).
    // ASCII (< 0x80) is never double-wide and empty/spacer cells (codepoint == 0) are gated by has_text.
    GhosttyCellWide wide = GHOSTTY_CELL_WIDE_NARROW;
    GhosttyStyle style{};
    GhosttyColorRgb bg_rgb{};
    GhosttyColorRgb fg_rgb{};
    bool has_bg = false;
    bool has_fg = false;
    bool has_text = false;
};

bool SameStyleColor(const GhosttyStyleColor &_a, const GhosttyStyleColor &_b) noexcept
{
    if( _a.tag != _b.tag )
        return false;
    switch( _a.tag ) {
        case GHOSTTY_STYLE_COLOR_NONE:
            return true;
        case GHOSTTY_STYLE_COLOR_PALETTE:
            return _a.value.palette == _b.value.palette;
        case GHOSTTY_STYLE_COLOR_RGB:
            return _a.value.rgb.r == _b.value.rgb.r && _a.value.rgb.g == _b.value.rgb.g &&
                   _a.value.rgb.b == _b.value.rgb.b;
        default:
            return false;
    }
}

bool SameRunStyle(const CellRenderInfo &_a, const CellRenderInfo &_b) noexcept
{
    if( _a.has_fg != _b.has_fg )
        return false;
    if( _a.has_fg && (_a.fg_rgb.r != _b.fg_rgb.r || _a.fg_rgb.g != _b.fg_rgb.g || _a.fg_rgb.b != _b.fg_rgb.b) )
        return false;
    if( _a.has_bg != _b.has_bg )
        return false;
    if( _a.has_bg && (_a.bg_rgb.r != _b.bg_rgb.r || _a.bg_rgb.g != _b.bg_rgb.g || _a.bg_rgb.b != _b.bg_rgb.b) )
        return false;
    return _a.style.flags == _b.style.flags && SameStyleColor(_a.style.fg_color, _b.style.fg_color) &&
           SameStyleColor(_a.style.bg_color, _b.style.bg_color) &&
           SameStyleColor(_a.style.underline_color, _b.style.underline_color);
}

void DrawUnderline(CGContextRef _ctx,
                   int _underline_style,
                   CGColorRef _color,
                   double _x,
                   double _y_bottom,
                   double _width)
{
    if( _underline_style == GHOSTTY_SGR_UNDERLINE_NONE || _width <= 0.0 )
        return;

    CGContextSaveGState(_ctx);
    switch( _underline_style ) {
        case GHOSTTY_SGR_UNDERLINE_SINGLE: {
            CGContextSetFillColorWithColor(_ctx, _color);
            CGContextFillRect(_ctx, CGRectMake(_x, _y_bottom - 1.5, _width, 1.0));
            break;
        }
        case GHOSTTY_SGR_UNDERLINE_DOUBLE: {
            CGContextSetFillColorWithColor(_ctx, _color);
            CGContextFillRect(_ctx, CGRectMake(_x, _y_bottom - 3.0, _width, 1.0));
            CGContextFillRect(_ctx, CGRectMake(_x, _y_bottom - 1.0, _width, 1.0));
            break;
        }
        case GHOSTTY_SGR_UNDERLINE_CURLY: {
            CGContextSetStrokeColorWithColor(_ctx, _color);
            CGContextSetLineWidth(_ctx, 1.0);
            CGContextSetShouldAntialias(_ctx, true);
            const double wave_w = 4.0;
            const double amp = 1.2;
            const double cy = _y_bottom - 1.5;
            CGContextBeginPath(_ctx);
            CGContextMoveToPoint(_ctx, _x, cy);
            for( double dx = 0.0; dx < _width; dx += wave_w ) {
                const double seg = std::min(wave_w, _width - dx);
                CGContextAddQuadCurveToPoint(_ctx, _x + dx + (seg * 0.25), cy - amp, _x + dx + (seg * 0.5), cy);
                if( seg > wave_w * 0.5 ) {
                    CGContextAddQuadCurveToPoint(_ctx, _x + dx + (seg * 0.75), cy + amp, _x + dx + seg, cy);
                }
            }
            CGContextStrokePath(_ctx);
            break;
        }
        case GHOSTTY_SGR_UNDERLINE_DOTTED: {
            CGContextSetStrokeColorWithColor(_ctx, _color);
            CGContextSetLineWidth(_ctx, 1.0);
            const CGFloat dash[2] = {1.5, 2.0};
            CGContextSetLineDash(_ctx, 0.0, dash, 2);
            CGContextBeginPath(_ctx);
            CGContextMoveToPoint(_ctx, _x, _y_bottom - 1.0);
            CGContextAddLineToPoint(_ctx, _x + _width, _y_bottom - 1.0);
            CGContextStrokePath(_ctx);
            break;
        }
        case GHOSTTY_SGR_UNDERLINE_DASHED: {
            CGContextSetStrokeColorWithColor(_ctx, _color);
            CGContextSetLineWidth(_ctx, 1.0);
            const CGFloat dash[2] = {4.0, 2.5};
            CGContextSetLineDash(_ctx, 0.0, dash, 2);
            CGContextBeginPath(_ctx);
            CGContextMoveToPoint(_ctx, _x, _y_bottom - 1.0);
            CGContextAddLineToPoint(_ctx, _x + _width, _y_bottom - 1.0);
            CGContextStrokePath(_ctx);
            break;
        }
        default:
            break;
    }
    CGContextRestoreGState(_ctx);
}

constexpr InputTranslator::MouseEvent::Type NSEventTypeToMouseEventType(NSEventType _type) noexcept
{
    using MouseEvent = InputTranslator::MouseEvent;
    switch( _type ) {
        case NSEventTypeLeftMouseDown:
            return MouseEvent::LDown;
        case NSEventTypeLeftMouseDragged:
            return MouseEvent::LDrag;
        case NSEventTypeLeftMouseUp:
            return MouseEvent::LUp;
        case NSEventTypeOtherMouseDown:
            return MouseEvent::MDown;
        case NSEventTypeOtherMouseDragged:
            return MouseEvent::MDrag;
        case NSEventTypeOtherMouseUp:
            return MouseEvent::MUp;
        case NSEventTypeRightMouseDown:
            return MouseEvent::RDown;
        case NSEventTypeRightMouseDragged:
            return MouseEvent::RDrag;
        case NSEventTypeRightMouseUp:
            return MouseEvent::RUp;
        case NSEventTypeMouseMoved:
            return MouseEvent::Motion;
        default:
            return MouseEvent::LDown;
    }
}

constexpr uint8_t g_MouseButtonLeftBit = 1U << 0;
constexpr uint8_t g_MouseButtonRightBit = 1U << 1;
constexpr uint8_t g_MouseButtonOtherBit = 1U << 2;

static NSRect ClampedVisibleRect(NSView *_view) noexcept
{
    return NSIntersectionRect(_view.visibleRect, _view.bounds);
}

static int64_t SafeRowIndexFloor(double _y, double _font_height) noexcept
{
    if( !std::isfinite(_y) || !std::isfinite(_font_height) || _font_height <= 0.0 )
        return 0;
    const double scaled = std::floor(_y / _font_height);
    if( !std::isfinite(scaled) )
        return 0;
    constexpr double kLimit = static_cast<double>(std::numeric_limits<int32_t>::max());
    return static_cast<int64_t>(std::clamp(scaled, -kLimit, kLimit));
}

static int64_t SafeRowIndexCeil(double _y, double _font_height) noexcept
{
    if( !std::isfinite(_y) || !std::isfinite(_font_height) || _font_height <= 0.0 )
        return 0;
    const double scaled = std::ceil(_y / _font_height);
    if( !std::isfinite(scaled) )
        return 0;
    constexpr double kLimit = static_cast<double>(std::numeric_limits<int32_t>::max());
    return static_cast<int64_t>(std::clamp(scaled, -kLimit, kLimit));
}

} // namespace

@interface NCTermView ()
- (void)onFPSLimitedFrame;
@end

@interface NCTermFrameTrigger : NSView
- (instancetype)initWithOwner:(NCTermView *)_owner;
@end

@implementation NCTermFrameTrigger {
    __weak NCTermView *m_Owner;
}

- (instancetype)initWithOwner:(NCTermView *)_owner
{
    self = [super initWithFrame:NSZeroRect];
    if( self ) {
        m_Owner = _owner;
    }
    return self;
}

- (void)setNeedsDisplay:(BOOL)_flag
{
    if( _flag )
        [m_Owner onFPSLimitedFrame];
}

- (void)setNeedsDisplay
{
    [m_Owner onFPSLimitedFrame];
}

@end

@implementation NCTermView {
    Terminal *m_Terminal;
    InputTranslator *m_InputTranslator;

    GhosttyRenderState m_RenderState;
    GhosttyRenderStateRowIterator m_RowIterator;
    GhosttyRenderStateRowCells m_RowCells;

    int m_LastScreenFullHeight;
    bool m_IsFirstResponder;
    bool m_IsFocused;
    bool m_AllowCursorBlinking;
    bool m_CursorShouldBlink;
    bool m_TerminalCursorBlinking;
    bool m_HasVisibleBlinkingSpaces;
    CursorMode m_DefaultCursorMode;

    NCTermFrameTrigger *m_FrameTrigger;
    FPSLimitedDrawer *m_FPS;
    std::atomic_bool m_PendingAdjustSizes;
    bool m_PendingBlinkTick;
    bool m_NeedsFullRedraw;
    bool m_HasRenderedFrame;
    bool m_HasPreparedFrame;
    int64_t m_PreparedDesiredRow;
    PreparedRenderFrame m_PreparedFrame;
    int64_t m_LastViewportOffset;
    bool m_LastReverseVideo;
    GhosttyRenderStateCursor m_LastCursor;
    std::vector<CellRenderInfo> m_RowCellsBuf;
    std::vector<uint32_t> m_RowGraphemesBuf;

    NSSize m_IntrinsicSize;
    utility::BlinkScheduler m_BlinkScheduler;
    NSFont *m_Font;
    NSFont *m_BoldFont;
    NSFont *m_ItalicFont;
    NSFont *m_BoldItalicFont;
    std::shared_ptr<CTCache> m_FontCache;
    std::shared_ptr<CTCache> m_BoldFontCache;
    std::shared_ptr<CTCache> m_ItalicFontCache;
    std::shared_ptr<CTCache> m_BoldItalicFontCache;
    ColorMap m_Colors;
    std::shared_ptr<Settings> m_Settings;
    int m_SettingsNotificationTicket;
    NSTrackingArea *m_MouseMovedTrackingArea;
    double m_ScrollWheelAccumulatorY;
    double m_ScrollWheelAccumulatorX;
    NSMutableAttributedString *m_MarkedText;
    NSRange m_MarkedSelectedRange;
    bool m_KeyTextAccumulatorActive;
    NSMutableArray<NSString *> *m_KeyTextAccumulator;
    uint8_t m_ForwardedMouseButtons;
}

@synthesize fpsDrawer = m_FPS;

- (id)initWithFrame:(NSRect)frame
{
    self = [super initWithFrame:frame];
    if( self ) {
        m_Terminal = nullptr;
        m_InputTranslator = nullptr;
        m_RenderState = nullptr;
        m_RowIterator = nullptr;
        m_RowCells = nullptr;

        ghostty_render_state_new(nullptr, &m_RenderState);
        ghostty_render_state_row_iterator_new(nullptr, &m_RowIterator);
        ghostty_render_state_row_cells_new(nullptr, &m_RowCells);
        if( m_RenderState ) {
            const GhosttyRenderStateOverscan overscan{.above = 1, .below = 1};
            ghostty_render_state_set(m_RenderState, GHOSTTY_RENDER_STATE_OPT_OVERSCAN, &overscan);
        }

        m_AllowCursorBlinking = true;
        m_IsFirstResponder = false;
        m_IsFocused = false;
        m_CursorShouldBlink = false;
        m_TerminalCursorBlinking = true;
        m_HasVisibleBlinkingSpaces = false;
        m_PendingAdjustSizes.store(false, std::memory_order_relaxed);
        m_PendingBlinkTick = false;
        m_NeedsFullRedraw = true;
        m_HasRenderedFrame = false;
        m_HasPreparedFrame = false;
        m_PreparedDesiredRow = 0;
        m_LastViewportOffset = 0;
        m_LastReverseVideo = false;
        m_LastCursor = GHOSTTY_INIT_SIZED(GhosttyRenderStateCursor);
        m_ForwardedMouseButtons = 0;
        m_SettingsNotificationTicket = 0;
        m_DefaultCursorMode = CursorMode::BlinkingBlock;
        m_MouseMovedTrackingArea = nil;
        m_ScrollWheelAccumulatorY = 0.0;
        m_ScrollWheelAccumulatorX = 0.0;
        m_MarkedText = [[NSMutableAttributedString alloc] init];
        m_MarkedSelectedRange = NSMakeRange(0, 0);
        m_KeyTextAccumulatorActive = false;
        m_KeyTextAccumulator = [[NSMutableArray alloc] init];

        __weak NCTermView *weak_self = self;
        m_BlinkScheduler = utility::BlinkScheduler([weak_self] {
            if( const auto me = weak_self ) {
                me->m_PendingBlinkTick = true;
                [me->m_FPS invalidate];
            }
        });
        m_LastScreenFullHeight = 0;
        m_FrameTrigger = [[NCTermFrameTrigger alloc] initWithOwner:self];
        m_FPS = [[FPSLimitedDrawer alloc] initWithView:m_FrameTrigger];
        m_FPS.fps = 60;
        m_IntrinsicSize = NSMakeSize(NSViewNoIntrinsicMetric, frame.size.height);
        self.settings = DefaultSettings::SharedDefaultSettings();
    }
    return self;
}

- (void)dealloc
{
    if( m_Settings )
        m_Settings->StopChangesObserving(m_SettingsNotificationTicket);
    [NSNotificationCenter.defaultCenter removeObserver:self];
    if( m_RowCells )
        ghostty_render_state_row_cells_free(m_RowCells);
    if( m_RowIterator )
        ghostty_render_state_row_iterator_free(m_RowIterator);
    if( m_RenderState )
        ghostty_render_state_free(m_RenderState);
}

- (void)viewWillMoveToWindow:(NSWindow *)_wnd
{
    static const auto notify = NSNotificationCenter.defaultCenter;
    if( self.window ) {
        [notify removeObserver:self name:NSWindowDidBecomeKeyNotification object:nil];
        [notify removeObserver:self name:NSWindowDidResignKeyNotification object:nil];
    }
    if( _wnd ) {
        [notify addObserver:self
                   selector:@selector(viewStatusDidChange)
                       name:NSWindowDidBecomeKeyNotification
                     object:_wnd];
        [notify addObserver:self
                   selector:@selector(viewStatusDidChange)
                       name:NSWindowDidResignKeyNotification
                     object:_wnd];
    }
    else {
        m_IsFirstResponder = false;
        [self viewStatusDidChange];
    }
}

- (BOOL)isFlipped
{
    return YES;
}

- (BOOL)acceptsFirstResponder
{
    return YES;
}

- (BOOL)becomeFirstResponder
{
    m_IsFirstResponder = true;
    [self viewStatusDidChange];
    return YES;
}

- (BOOL)resignFirstResponder
{
    m_IsFirstResponder = false;
    m_ForwardedMouseButtons = 0;
    if( m_MarkedText.length > 0 ) {
        [self.inputContext discardMarkedText];
        [self unmarkText];
    }
    [self viewStatusDidChange];
    return YES;
}

- (BOOL)isOpaque
{
    return YES;
}

- (void)syncThemeToTerminal
{
    if( !m_Terminal )
        return;

    const auto fg = ColorMap::ToRGB(self.foregroundColor);
    const auto bg = ColorMap::ToRGB(self.backgroundColor);
    const auto cur = ColorMap::ToRGB(self.cursorColor);
    m_Terminal->SetForegroundColor(fg);
    m_Terminal->SetBackgroundColor(bg);
    m_Terminal->SetCursorColor(cur);
    const auto palette = m_Colors.BuildPalette();
    m_Terminal->SetPalette(palette);
    const auto ghostty_bg = ToGhosttyRGB(bg);
    m_Terminal->SetDarkColorScheme(ghostty_color_perceived_luminance(&ghostty_bg) <= 0.5);
    m_Terminal->SetDefaultCursorMode(m_DefaultCursorMode);
}

- (void)AttachToTerminal:(nc::term::Terminal *)_terminal
{
    m_Terminal = _terminal;
    m_ForwardedMouseButtons = 0;
    m_NeedsFullRedraw = true;
    m_HasRenderedFrame = false;
    m_HasPreparedFrame = false;
    if( m_InputTranslator )
        m_InputTranslator->AttachToTerminal(m_Terminal);
    [self syncThemeToTerminal];
}

- (void)AttachToInputTranslator:(nc::term::InputTranslator *)_input_translator
{
    m_InputTranslator = _input_translator;
    if( m_InputTranslator )
        m_InputTranslator->AttachToTerminal(m_Terminal);
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if( m_MouseMovedTrackingArea ) {
        [self removeTrackingArea:m_MouseMovedTrackingArea];
        m_MouseMovedTrackingArea = nil;
    }
    const NSTrackingAreaOptions opts =
        NSTrackingMouseMoved | NSTrackingCursorUpdate | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect;
    m_MouseMovedTrackingArea = [[NSTrackingArea alloc] initWithRect:NSZeroRect options:opts owner:self userInfo:nil];
    [self addTrackingArea:m_MouseMovedTrackingArea];
}

- (void)cursorUpdate:(NSEvent *)_event
{
    if( [self shouldForwardMouseToTerminalForEvent:_event] )
        [NSCursor.arrowCursor set];
    else
        [NSCursor.IBeamCursor set];
}

- (void)setAllowCursorBlinking:(bool)allowCursorBlinking
{
    m_AllowCursorBlinking = allowCursorBlinking;
    [self updateBlinkSheduling];
}

- (bool)allowCursorBlinking
{
    return m_AllowCursorBlinking;
}

- (double)charWidth
{
    return m_FontCache->Width();
}

- (double)charHeight
{
    return m_FontCache->Height();
}

- (void)keyDown:(NSEvent *)event
{
    if( !m_InputTranslator )
        return;

    const bool had_marked_text = m_MarkedText.length > 0;
    const NSEventModifierFlags mods = event.modifierFlags;
    const bool bypass_ime =
        !had_marked_text && ((mods & (NSEventModifierFlagControl | NSEventModifierFlagCommand)) != 0);

    if( bypass_ime ) {
        if( m_Terminal && m_Terminal->HasSelection() ) {
            m_Terminal->ClearSelection();
            m_NeedsFullRedraw = true;
            m_HasPreparedFrame = false;
        }
        m_InputTranslator->ProcessKeyDown(event);
        if( m_Terminal )
            m_Terminal->ScrollViewportBottom();
        [self scrollToBottom];
        return;
    }

    [m_KeyTextAccumulator removeAllObjects];
    m_KeyTextAccumulatorActive = true;
    [self interpretKeyEvents:@[event]];
    m_KeyTextAccumulatorActive = false;

    // 1. IME is currently composing (preedit active) — keep waiting for commit and redraw preedit.
    if( m_MarkedText.length > 0 ) {
        if( m_Terminal ) {
            m_Terminal->ClearSelection();
            m_Terminal->ScrollViewportBottom();
        }
        [self scrollToBottom];
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        [self setNeedsDisplay:YES];
        return;
    }

    // 2. IME committed text via insertText:replacementRange:.
    if( m_KeyTextAccumulator.count > 0 ) {
        if( m_Terminal && m_Terminal->HasSelection() ) {
            m_Terminal->ClearSelection();
            m_NeedsFullRedraw = true;
            m_HasPreparedFrame = false;
        }

        // When not finishing an IME composition and the committed string is a plain single ASCII
        // character matching the event, let ProcessKeyDown handle it so Kitty keyboard protocol and
        // key modifiers work seamlessly; otherwise emit the committed UTF-8 text directly (CJK,
        // full-width punctuation, dead-key compositions, multi-char IME output).
        bool use_key_encoder = false;
        if( !had_marked_text && m_KeyTextAccumulator.count == 1 ) {
            NSString *const text = m_KeyTextAccumulator[0];
            if( text.length == 1 ) {
                const unichar ch = [text characterAtIndex:0];
                if( ch >= 0x20 && ch < 0x7F && [text isEqualToString:event.characters] )
                    use_key_encoder = true;
            }
        }

        if( use_key_encoder ) {
            m_InputTranslator->ProcessKeyDown(event);
        }
        else {
            for( NSString *text in m_KeyTextAccumulator )
                m_InputTranslator->ProcessTextInput(text);
        }

        [m_KeyTextAccumulator removeAllObjects];
        if( m_Terminal )
            m_Terminal->ScrollViewportBottom();
        [self scrollToBottom];
        if( had_marked_text ) {
            m_NeedsFullRedraw = true;
            m_HasPreparedFrame = false;
            [self setNeedsDisplay:YES];
        }
        return;
    }

    // 3. IME canceled or cleared active preedit (e.g. Escape or Backspace on last preedit char).
    if( had_marked_text ) {
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        [self setNeedsDisplay:YES];
        return;
    }

    // 4. Non-text / control / navigation / function key (Enter, Tab, Arrows, F1-F12, Backspace, Escape).
    NSString *const character = event.charactersIgnoringModifiers;
    if( character.length == 1 && m_Terminal && m_Terminal->HasSelection() ) {
        m_Terminal->ClearSelection();
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
    }

    m_InputTranslator->ProcessKeyDown(event);
    if( m_Terminal )
        m_Terminal->ScrollViewportBottom();
    [self scrollToBottom];
}

- (void)keyUp:(NSEvent *)event
{
    if( m_MarkedText.length > 0 )
        return;
    if( m_InputTranslator )
        m_InputTranslator->ProcessKeyUp(event);
}

#pragma mark - NSTextInputClient

- (void)doCommandBySelector:(SEL) [[maybe_unused]] selector
{
    // Intentionally empty: unhandled navigation/control selectors fall back to ProcessKeyDown in keyDown:.
}

- (void)insertText:(id)string replacementRange:(NSRange) [[maybe_unused]] replacementRange
{
    NSString *const plain = [string isKindOfClass:NSAttributedString.class] ? [string string] : string;
    [m_MarkedText.mutableString setString:@""];
    m_MarkedSelectedRange = NSMakeRange(0, 0);

    if( ![plain isKindOfClass:NSString.class] || plain.length == 0 ) {
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        [self setNeedsDisplay:YES];
        return;
    }

    if( m_KeyTextAccumulatorActive ) {
        [m_KeyTextAccumulator addObject:[plain copy]];
        return;
    }

    // Out-of-band text insertion (e.g. macOS Emoji & Symbols picker, Dictation, IME candidate click).
    if( m_Terminal )
        m_Terminal->ClearSelection();
    if( m_InputTranslator )
        m_InputTranslator->ProcessTextInput(plain);
    if( m_Terminal )
        m_Terminal->ScrollViewportBottom();
    [self scrollToBottom];
    m_NeedsFullRedraw = true;
    m_HasPreparedFrame = false;
    [self setNeedsDisplay:YES];
}

- (void)setMarkedText:(id)string
        selectedRange:(NSRange)selectedRange
     replacementRange:(NSRange) [[maybe_unused]] replacementRange
{
    if( [string isKindOfClass:NSAttributedString.class] )
        [m_MarkedText setAttributedString:string];
    else if( [string isKindOfClass:NSString.class] )
        [m_MarkedText.mutableString setString:string];
    else
        [m_MarkedText.mutableString setString:@""];

    m_MarkedSelectedRange = selectedRange;
    m_NeedsFullRedraw = true;
    m_HasPreparedFrame = false;
    [self setNeedsDisplay:YES];
}

- (void)unmarkText
{
    if( m_MarkedText.length > 0 ) {
        [m_MarkedText.mutableString setString:@""];
        m_MarkedSelectedRange = NSMakeRange(0, 0);
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        [self setNeedsDisplay:YES];
    }
}

- (NSRange)selectedRange
{
    if( m_MarkedText.length > 0 )
        return m_MarkedSelectedRange;
    return NSMakeRange(NSNotFound, 0);
}

- (NSRange)markedRange
{
    if( m_MarkedText.length > 0 )
        return NSMakeRange(0, m_MarkedText.length);
    return NSMakeRange(NSNotFound, 0);
}

- (BOOL)hasMarkedText
{
    return m_MarkedText.length > 0;
}

- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange) [[maybe_unused]] range
                                                actualRange:(NSRangePointer) [[maybe_unused]] actualRange
{
    return nil;
}

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText
{
    return @[NSUnderlineStyleAttributeName, NSUnderlineColorAttributeName, NSMarkedClauseSegmentAttributeName];
}

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange
{
    if( actualRange )
        *actualRange = range;
    if( !self.window || !m_Terminal )
        return NSZeroRect;

    const double font_width = m_FontCache->Width();
    const double font_height = m_FontCache->Height();
    const int cx = m_Terminal->CursorX();
    const int cy = m_Terminal->CursorY();
    const size_t scrollback = m_Terminal->ScrollbackRows();
    const NSRect local_rect = NSMakeRect(static_cast<double>(cx) * font_width,
                                         static_cast<double>(scrollback + static_cast<size_t>(cy)) * font_height,
                                         font_width,
                                         font_height);
    const NSRect win_rect = [self convertRect:local_rect toView:nil];
    return [self.window convertRectToScreen:win_rect];
}

- (NSUInteger)characterIndexForPoint:(NSPoint) [[maybe_unused]] point
{
    return 0;
}

- (NSSize)intrinsicContentSize
{
    return m_IntrinsicSize;
}

- (int)fullScreenLinesHeight
{
    if( !m_Terminal )
        return 0;

    return static_cast<int>(m_Terminal->TotalRows());
}

- (void)scheduleOutputRefresh
{
    m_PendingAdjustSizes.store(true, std::memory_order_release);
    [m_FPS invalidate];
}

- (void)onFPSLimitedFrame
{
    const bool do_adjust = m_PendingAdjustSizes.exchange(false, std::memory_order_acq_rel);
    const bool blink_tick = std::exchange(m_PendingBlinkTick, false);

    if( do_adjust )
        [self adjustSizes:false];

    if( !m_Terminal || !m_RenderState || !m_RowIterator || !m_RowCells ) {
        m_HasPreparedFrame = false;
        m_NeedsFullRedraw = true;
        [self setNeedsDisplay:YES];
        return;
    }

    const double font_height = m_FontCache->Height();
    const double font_width = m_FontCache->Width();
    if( font_height <= 0.0 || font_width <= 0.0 ) {
        m_HasPreparedFrame = false;
        m_NeedsFullRedraw = true;
        [self setNeedsDisplay:YES];
        return;
    }

    const NSRect vis = ClampedVisibleRect(self);
    const NSRect effective_vis = !NSIsEmptyRect(vis) ? vis : self.bounds;
    const int64_t desired_row = SafeRowIndexFloor(effective_vis.origin.y, font_height);
    const auto prep = TerminalBackendAccess::PrepareRenderFrame(*m_Terminal, m_RenderState, desired_row);
    if( !prep.ok ) {
        m_HasPreparedFrame = false;
        m_NeedsFullRedraw = true;
        [self setNeedsDisplay:YES];
        return;
    }

    m_PreparedFrame = prep;
    m_PreparedDesiredRow = desired_row;
    m_HasPreparedFrame = true;

    GhosttyRenderStateDirty dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL;
    ghostty_render_state_get(m_RenderState, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty);

    auto cursor = GHOSTTY_INIT_SIZED(GhosttyRenderStateCursor);
    ghostty_render_state_get(m_RenderState, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor);

    const bool scroll_changed = !m_HasRenderedFrame || (prep.viewport_offset != m_LastViewportOffset) ||
                                (prep.reverse_video != m_LastReverseVideo);
    const bool cursor_changed =
        !m_HasRenderedFrame || (cursor.visible != m_LastCursor.visible) ||
        (cursor.viewport_has_value != m_LastCursor.viewport_has_value) ||
        (cursor.viewport_has_value &&
         (cursor.viewport_x != m_LastCursor.viewport_x || cursor.viewport_y != m_LastCursor.viewport_y ||
          cursor.visual_style != m_LastCursor.visual_style || cursor.blinking != m_LastCursor.blinking));

    const bool need_full = m_NeedsFullRedraw || scroll_changed || (dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL) ||
                           (m_MarkedText.length > 0) || (blink_tick && m_HasVisibleBlinkingSpaces);

    if( need_full ) {
        if( !NSIsEmptyRect(vis) )
            [self setNeedsDisplayInRect:vis];
        else
            [self setNeedsDisplay:YES];
        return;
    }

    bool invalidated_any = false;
    const double view_w = self.bounds.size.width;
    if( dirty == GHOSTTY_RENDER_STATE_DIRTY_PARTIAL &&
        ghostty_render_state_get(m_RenderState,
                                 GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                                 static_cast<void *>(&m_RowIterator)) == GHOSTTY_SUCCESS ) {
        uint16_t raw_idx = 0;
        bool has_run = false;
        int64_t run_start = 0;
        int64_t run_end = 0;
        while( ghostty_render_state_row_iterator_next_dirty(m_RowIterator, &raw_idx) ) {
            int32_t vy = 0;
            ghostty_render_state_row_get(m_RowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_VIEWPORT_Y, &vy);
            const int64_t abs_y = prep.viewport_offset + static_cast<int64_t>(vy);
            if( abs_y < 0 )
                continue;
            if( !has_run ) {
                has_run = true;
                run_start = abs_y;
                run_end = abs_y;
            }
            else if( abs_y == run_end + 1 ) {
                run_end = abs_y;
            }
            else {
                [self setNeedsDisplayInRect:NSMakeRect(0.0,
                                                       static_cast<double>(run_start) * font_height,
                                                       view_w,
                                                       static_cast<double>(run_end - run_start + 1) * font_height)];
                invalidated_any = true;
                run_start = abs_y;
                run_end = abs_y;
            }
        }
        if( has_run ) {
            [self setNeedsDisplayInRect:NSMakeRect(0.0,
                                                   static_cast<double>(run_start) * font_height,
                                                   view_w,
                                                   static_cast<double>(run_end - run_start + 1) * font_height)];
            invalidated_any = true;
        }
    }

    if( cursor_changed || blink_tick ) {
        if( m_HasRenderedFrame && m_LastCursor.visible && m_LastCursor.viewport_has_value ) {
            const double ox = std::max(0.0, static_cast<double>(m_LastCursor.viewport_x) * font_width - 2.0);
            const double oy =
                static_cast<double>(m_LastViewportOffset + static_cast<int64_t>(m_LastCursor.viewport_y)) * font_height;
            [self setNeedsDisplayInRect:NSMakeRect(ox, oy, font_width * 2.0 + 4.0, font_height)];
            invalidated_any = true;
        }
        if( cursor.visible && cursor.viewport_has_value ) {
            const double nx = std::max(0.0, static_cast<double>(cursor.viewport_x) * font_width - 2.0);
            const double ny =
                static_cast<double>(prep.viewport_offset + static_cast<int64_t>(cursor.viewport_y)) * font_height;
            [self setNeedsDisplayInRect:NSMakeRect(nx, ny, font_width * 2.0 + 4.0, font_height)];
            invalidated_any = true;
        }
    }

    if( !invalidated_any )
        m_HasPreparedFrame = false;
}

- (bool)isScrolledToBottom
{
    auto *const scrollview = self.enclosingScrollView;
    auto *const clipview = scrollview.contentView;
    if( !scrollview || !clipview )
        return true;
    const auto content_h = clipview.bounds.size.height;
    const auto doc_h = self.frame.size.height;
    if( doc_h <= content_h + 0.5 )
        return true;
    const auto vis = self.visibleRect;
    return (vis.origin.y + vis.size.height) >= (doc_h - (m_FontCache->Height() * 0.5));
}

- (void)adjustSizes:(bool)_mandatory
{
    const bool was_at_bottom = _mandatory || [self isScrolledToBottom];
    const int full_lines_height = self.fullScreenLinesHeight;
    if( full_lines_height == m_LastScreenFullHeight && !_mandatory )
        return;

    m_LastScreenFullHeight = full_lines_height;
    const auto full_lines_height_px = full_lines_height * m_FontCache->Height();
    if( _mandatory || std::abs(m_IntrinsicSize.height - full_lines_height_px) > 0.01 ) {
        m_IntrinsicSize = NSMakeSize(NSViewNoIntrinsicMetric, full_lines_height_px);
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        [self invalidateIntrinsicContentSize];
        [self.enclosingScrollView.contentView layoutSubtreeIfNeeded];
    }
    if( was_at_bottom )
        [self scrollToBottom];
}

- (void)scrollToBottom
{
    auto *const scrollview = self.enclosingScrollView;
    auto *const clipview = scrollview.contentView;
    if( !scrollview || !clipview )
        return;

    const auto h1 = self.frame.size.height;
    const auto h2 = clipview.bounds.size.height;
    const CGFloat target_y = (h1 > h2 && self.superview.isFlipped) ? (h1 - h2) : 0.0;
    if( std::abs(clipview.bounds.origin.y - target_y) > 0.01 ) {
        [clipview scrollToPoint:NSMakePoint(0, target_y)];
        [scrollview reflectScrolledClipView:clipview];
    }
}

- (void)drawRect:(NSRect)dirtyRect
{
    [super drawRect:dirtyRect];

    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(context);
    auto restore_gstate = at_scope_end([=] { CGContextRestoreGState(context); });

    const auto fill_fallback_bg = [&](bool _reverse) {
        const CGColorRef fallback_bg =
            m_Colors.GetSpecialColor(_reverse ? ColorMap::Special::Foreground : ColorMap::Special::Background);
        CGContextSetFillColorWithColor(context, fallback_bg);
        CGContextFillRect(context, NSRectToCGRect(dirtyRect));
    };

    if( !m_Terminal || !m_RenderState || !m_RowIterator || !m_RowCells ) {
        fill_fallback_bg(false);
        return;
    }

    const double font_height = m_FontCache->Height();
    const double font_width = m_FontCache->Width();
    if( font_height <= 0.0 || font_width <= 0.0 ) {
        fill_fallback_bg(false);
        return;
    }

    const NSRect vis_rect = ClampedVisibleRect(self);
    const NSRect effective_vis = !NSIsEmptyRect(vis_rect) ? vis_rect : self.bounds;
    const int64_t desired_row = SafeRowIndexFloor(effective_vis.origin.y, font_height);
    const bool used_prepared_frame = m_HasPreparedFrame && (m_PreparedDesiredRow == desired_row);
    PreparedRenderFrame prep;
    if( used_prepared_frame ) {
        prep = m_PreparedFrame;
        m_HasPreparedFrame = false;
    }
    else {
        m_HasPreparedFrame = false;
        prep = TerminalBackendAccess::PrepareRenderFrame(*m_Terminal, m_RenderState, desired_row);
    }
    if( !prep.ok ) {
        fill_fallback_bg(prep.reverse_video);
        return;
    }

    const bool reverse_video = prep.reverse_video;
    const int64_t viewport_offset = prep.viewport_offset;

    m_Colors.TrimRGBCacheIfNeeded();

    auto rs_colors = GHOSTTY_INIT_SIZED(GhosttyRenderStateColors);
    const bool has_rs_colors =
        ghostty_render_state_get(m_RenderState, GHOSTTY_RENDER_STATE_DATA_COLORS, &rs_colors) == GHOSTTY_SUCCESS;

    CGColorRef default_bg =
        has_rs_colors
            ? m_Colors.GetRGBColor(FromGhosttyRGB(reverse_video ? rs_colors.foreground : rs_colors.background), false)
            : m_Colors.GetSpecialColor(reverse_video ? ColorMap::Special::Foreground : ColorMap::Special::Background);
    CGColorRef default_fg =
        has_rs_colors
            ? m_Colors.GetRGBColor(FromGhosttyRGB(reverse_video ? rs_colors.background : rs_colors.foreground), false)
            : m_Colors.GetSpecialColor(reverse_video ? ColorMap::Special::Background : ColorMap::Special::Foreground);

    // Single background clear for dirtyRect (no duplicate fill).
    CGContextSetFillColorWithColor(context, default_bg);
    CGContextFillRect(context, NSRectToCGRect(dirtyRect));

    auto cursor = GHOSTTY_INIT_SIZED(GhosttyRenderStateCursor);
    ghostty_render_state_get(m_RenderState, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor);

    uint16_t rs_cols = 0;
    ghostty_render_state_get(m_RenderState, GHOSTTY_RENDER_STATE_DATA_COLS, &rs_cols);

    const int64_t line_start = static_cast<int64_t>(std::floor(dirtyRect.origin.y / font_height));
    const int64_t line_end =
        static_cast<int64_t>(std::ceil((dirtyRect.origin.y + dirtyRect.size.height) / font_height));

    SetParamsForUserReadableText(context);
    CGContextSetShouldSmoothFonts(context, true);

    bool any_blinking_cells = false;
    if( m_RowCellsBuf.capacity() < rs_cols )
        m_RowCellsBuf.reserve(rs_cols);

    if( ghostty_render_state_get(m_RenderState,
                                 GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                                 static_cast<void *>(&m_RowIterator)) == GHOSTTY_SUCCESS ) {
        while( ghostty_render_state_row_iterator_next(m_RowIterator) ) {
            int32_t vy = 0;
            ghostty_render_state_row_get(m_RowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_VIEWPORT_Y, &vy);
            const int64_t abs_y = viewport_offset + static_cast<int64_t>(vy);
            if( abs_y < line_start || abs_y >= line_end )
                continue;

            m_RowCellsBuf.clear();
            m_RowGraphemesBuf.clear();

            GhosttyRow raw_row = 0;
            bool row_styled = true;
            bool row_grapheme = true;
            if( ghostty_render_state_row_get(m_RowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_RAW, &raw_row) ==
                GHOSTTY_SUCCESS ) {
                ghostty_row_get(raw_row, GHOSTTY_ROW_DATA_STYLED, &row_styled);
                ghostty_row_get(raw_row, GHOSTTY_ROW_DATA_GRAPHEME, &row_grapheme);
            }

            if( ghostty_render_state_row_get(m_RowIterator,
                                             GHOSTTY_RENDER_STATE_ROW_DATA_CELLS,
                                             static_cast<void *>(&m_RowCells)) != GHOSTTY_SUCCESS )
                continue;

            // Per-row style cache keyed by style_id across consecutive identically-styled cells.
            bool has_cached_style = false;
            GhosttyStyleId cached_style_id = 0;
            GhosttyStyle cached_style{};
            bool cached_has_bg = false;
            GhosttyColorRgb cached_bg_rgb{};
            bool cached_has_fg = false;
            GhosttyColorRgb cached_fg_rgb{};

            while( ghostty_render_state_row_cells_next(m_RowCells) ) {
                CellRenderInfo info{};
                GhosttyCell raw_cell = 0;
                ghostty_render_state_row_cells_get(m_RowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw_cell);

                GhosttyCellContentTag content_tag = GHOSTTY_CELL_CONTENT_CODEPOINT;
                ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_CONTENT_TAG, &content_tag);

                if( content_tag == GHOSTTY_CELL_CONTENT_CODEPOINT ) {
                    ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_CODEPOINT, &info.codepoint);
                    info.has_text = (info.codepoint != 0);
                    // Only non-ASCII codepoints can be double-wide; empty/spacer cells (codepoint == 0)
                    // are already skipped via has_text == false.
                    if( info.codepoint >= 0x80 )
                        ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_WIDE, &info.wide);

                    if( row_styled ) {
                        GhosttyStyleId style_id = 0;
                        ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_STYLE_ID, &style_id);
                        if( style_id != 0 ) {
                            if( has_cached_style && style_id == cached_style_id ) {
                                info.style = cached_style;
                                info.has_bg = cached_has_bg;
                                info.bg_rgb = cached_bg_rgb;
                                info.has_fg = cached_has_fg;
                                info.fg_rgb = cached_fg_rgb;
                            }
                            else {
                                ghostty_render_state_row_cells_get(
                                    m_RowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &cached_style);
                                cached_has_bg =
                                    (ghostty_render_state_row_cells_get(m_RowCells,
                                                                        GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR,
                                                                        &cached_bg_rgb) == GHOSTTY_SUCCESS);
                                cached_has_fg =
                                    (ghostty_render_state_row_cells_get(m_RowCells,
                                                                        GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR,
                                                                        &cached_fg_rgb) == GHOSTTY_SUCCESS);
                                cached_style_id = style_id;
                                has_cached_style = true;
                                info.style = cached_style;
                                info.has_bg = cached_has_bg;
                                info.bg_rgb = cached_bg_rgb;
                                info.has_fg = cached_has_fg;
                                info.fg_rgb = cached_fg_rgb;
                                if( cached_style.flags & GHOSTTY_STYLE_FLAG_BLINK )
                                    any_blinking_cells = true;
                            }
                        }
                    }
                }
                else if( content_tag == GHOSTTY_CELL_CONTENT_CODEPOINT_GRAPHEME ) {
                    ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_CODEPOINT, &info.codepoint);
                    ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_WIDE, &info.wide);
                    info.has_text = (info.codepoint != 0);

                    if( row_styled ) {
                        GhosttyStyleId style_id = 0;
                        ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_STYLE_ID, &style_id);
                        if( style_id != 0 ) {
                            if( has_cached_style && style_id == cached_style_id ) {
                                info.style = cached_style;
                                info.has_bg = cached_has_bg;
                                info.bg_rgb = cached_bg_rgb;
                                info.has_fg = cached_has_fg;
                                info.fg_rgb = cached_fg_rgb;
                            }
                            else {
                                ghostty_render_state_row_cells_get(
                                    m_RowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &cached_style);
                                cached_has_bg =
                                    (ghostty_render_state_row_cells_get(m_RowCells,
                                                                        GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR,
                                                                        &cached_bg_rgb) == GHOSTTY_SUCCESS);
                                cached_has_fg =
                                    (ghostty_render_state_row_cells_get(m_RowCells,
                                                                        GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR,
                                                                        &cached_fg_rgb) == GHOSTTY_SUCCESS);
                                cached_style_id = style_id;
                                has_cached_style = true;
                                info.style = cached_style;
                                info.has_bg = cached_has_bg;
                                info.bg_rgb = cached_bg_rgb;
                                info.has_fg = cached_has_fg;
                                info.fg_rgb = cached_fg_rgb;
                                if( cached_style.flags & GHOSTTY_STYLE_FLAG_BLINK )
                                    any_blinking_cells = true;
                            }
                        }
                    }

                    if( row_grapheme && info.has_text ) {
                        uint32_t glen = 0;
                        ghostty_render_state_row_cells_get(
                            m_RowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &glen);
                        if( glen > 1 ) {
                            info.grapheme_offset = static_cast<uint32_t>(m_RowGraphemesBuf.size());
                            m_RowGraphemesBuf.resize(info.grapheme_offset + glen);
                            GhosttyCodepointBuffer gbuf{
                                .ptr = m_RowGraphemesBuf.data() + info.grapheme_offset,
                                .cap = glen,
                                .len = 0,
                            };
                            if( ghostty_render_state_row_cells_get(m_RowCells,
                                                                   GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF,
                                                                   &gbuf) == GHOSTTY_SUCCESS &&
                                gbuf.len > 0 ) {
                                info.grapheme_len = static_cast<uint32_t>(gbuf.len);
                                m_RowGraphemesBuf.resize(info.grapheme_offset + info.grapheme_len);
                            }
                            else {
                                m_RowGraphemesBuf.resize(info.grapheme_offset);
                            }
                        }
                    }
                }
                else {
                    // Background-color-only cell (BG_COLOR_PALETTE or BG_COLOR_RGB): no text, bg from content tag.
                    info.has_text = false;
                    info.codepoint = 0;
                    if( ghostty_render_state_row_cells_get(m_RowCells,
                                                           GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR,
                                                           &info.bg_rgb) == GHOSTTY_SUCCESS ) {
                        info.has_bg = true;
                    }
                    if( row_styled ) {
                        GhosttyStyleId style_id = 0;
                        ghostty_cell_get(raw_cell, GHOSTTY_CELL_DATA_STYLE_ID, &style_id);
                        if( style_id != 0 ) {
                            ghostty_render_state_row_cells_get(
                                m_RowCells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &info.style);
                            if( info.style.flags & GHOSTTY_STYLE_FLAG_BLINK )
                                any_blinking_cells = true;
                            if( ghostty_render_state_row_cells_get(m_RowCells,
                                                                   GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR,
                                                                   &info.fg_rgb) == GHOSTTY_SUCCESS ) {
                                info.has_fg = true;
                            }
                        }
                    }
                }

                m_RowCellsBuf.push_back(info);
            }

            auto row_sel = GHOSTTY_INIT_SIZED(GhosttyRenderStateRowSelection);
            const bool has_row_sel =
                ghostty_render_state_row_get(m_RowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_SELECTION, &row_sel) ==
                GHOSTTY_SUCCESS;

            const bool cursor_on_row =
                cursor.visible && cursor.viewport_has_value && (static_cast<int32_t>(cursor.viewport_y) == vy);

            [self drawRowCells:m_RowCellsBuf
                     graphemes:m_RowGraphemesBuf
                           atY:abs_y
                       context:context
                     defaultBg:default_bg
                     defaultFg:default_fg
                  reverseVideo:reverse_video
                      rsColors:has_rs_colors ? &rs_colors : nullptr
                     selection:has_row_sel ? &row_sel : nullptr
                        cursor:cursor_on_row ? &cursor : nullptr];
        }
    }

    const int64_t vis_line_start = SafeRowIndexFloor(effective_vis.origin.y, font_height);
    const int64_t vis_line_end = SafeRowIndexCeil(effective_vis.origin.y + effective_vis.size.height, font_height);
    const bool covers_visible = !NSIsEmptyRect(effective_vis) && (dirtyRect.origin.x <= effective_vis.origin.x + 0.5) &&
                                (NSMaxX(dirtyRect) >= NSMaxX(effective_vis) - 0.5) &&
                                (line_start <= vis_line_start && line_end >= vis_line_end);

    bool queued_full_redraw = false;
    if( !used_prepared_frame && !covers_visible ) {
        // PrepareRenderFrame just consumed libghostty-vt's dirty state while this drawRect: only
        // painted dirtyRect. Inspect dirty/scroll/reverse-video/cursor state against prior m_Last*
        // before advancing m_Last* and cleaning m_RenderState, so uncovered dirty regions are queued
        // for redraw without losing mutations or triggering a redraw loop.
        GhosttyRenderStateDirty dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL;
        ghostty_render_state_get(m_RenderState, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty);

        const bool scroll_changed =
            !m_HasRenderedFrame || (viewport_offset != m_LastViewportOffset) || (reverse_video != m_LastReverseVideo);
        const bool cursor_changed =
            !m_HasRenderedFrame || (cursor.visible != m_LastCursor.visible) ||
            (cursor.viewport_has_value != m_LastCursor.viewport_has_value) ||
            (cursor.viewport_has_value &&
             (cursor.viewport_x != m_LastCursor.viewport_x || cursor.viewport_y != m_LastCursor.viewport_y ||
              cursor.visual_style != m_LastCursor.visual_style || cursor.blinking != m_LastCursor.blinking));

        const bool need_full = m_NeedsFullRedraw || scroll_changed || (dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL);

        const auto rect_covered_by_dirty = [&](NSRect _rect) noexcept -> bool {
            const NSRect clipped = !NSIsEmptyRect(effective_vis) ? NSIntersectionRect(_rect, effective_vis) : _rect;
            if( NSIsEmptyRect(clipped) )
                return true;
            return clipped.origin.x >= dirtyRect.origin.x - 0.5 && NSMaxX(clipped) <= NSMaxX(dirtyRect) + 0.5 &&
                   clipped.origin.y >= dirtyRect.origin.y - 0.5 && NSMaxY(clipped) <= NSMaxY(dirtyRect) + 0.5;
        };

        if( need_full ) {
            if( !NSIsEmptyRect(vis_rect) )
                [self setNeedsDisplayInRect:vis_rect];
            else
                [self setNeedsDisplay:YES];
            queued_full_redraw = true;
        }
        else {
            const double view_w = self.bounds.size.width;
            if( dirty == GHOSTTY_RENDER_STATE_DIRTY_PARTIAL &&
                ghostty_render_state_get(m_RenderState,
                                         GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR,
                                         static_cast<void *>(&m_RowIterator)) == GHOSTTY_SUCCESS ) {
                uint16_t raw_idx = 0;
                bool has_run = false;
                int64_t run_start = 0;
                int64_t run_end = 0;
                const auto flush_run = [&] {
                    if( !has_run )
                        return;
                    const NSRect r = NSMakeRect(0.0,
                                                static_cast<double>(run_start) * font_height,
                                                view_w,
                                                static_cast<double>(run_end - run_start + 1) * font_height);
                    [self setNeedsDisplayInRect:r];
                    has_run = false;
                };
                while( ghostty_render_state_row_iterator_next_dirty(m_RowIterator, &raw_idx) ) {
                    int32_t vy = 0;
                    ghostty_render_state_row_get(m_RowIterator, GHOSTTY_RENDER_STATE_ROW_DATA_VIEWPORT_Y, &vy);
                    const int64_t abs_y = viewport_offset + static_cast<int64_t>(vy);
                    if( abs_y < 0 )
                        continue;
                    const NSRect row_rect =
                        NSMakeRect(0.0, static_cast<double>(abs_y) * font_height, view_w, font_height);
                    if( rect_covered_by_dirty(row_rect) )
                        continue;
                    if( !has_run ) {
                        has_run = true;
                        run_start = abs_y;
                        run_end = abs_y;
                    }
                    else if( abs_y == run_end + 1 ) {
                        run_end = abs_y;
                    }
                    else {
                        flush_run();
                        has_run = true;
                        run_start = abs_y;
                        run_end = abs_y;
                    }
                }
                flush_run();
            }

            if( cursor_changed ) {
                if( m_HasRenderedFrame && m_LastCursor.visible && m_LastCursor.viewport_has_value ) {
                    const double ox = std::max(0.0, static_cast<double>(m_LastCursor.viewport_x) * font_width - 2.0);
                    const double oy =
                        static_cast<double>(m_LastViewportOffset + static_cast<int64_t>(m_LastCursor.viewport_y)) *
                        font_height;
                    const NSRect old_rect = NSMakeRect(ox, oy, font_width * 2.0 + 4.0, font_height);
                    if( !rect_covered_by_dirty(old_rect) )
                        [self setNeedsDisplayInRect:old_rect];
                }
                if( cursor.visible && cursor.viewport_has_value ) {
                    const double nx = std::max(0.0, static_cast<double>(cursor.viewport_x) * font_width - 2.0);
                    const double ny =
                        static_cast<double>(viewport_offset + static_cast<int64_t>(cursor.viewport_y)) * font_height;
                    const NSRect new_rect = NSMakeRect(nx, ny, font_width * 2.0 + 4.0, font_height);
                    if( !rect_covered_by_dirty(new_rect) )
                        [self setNeedsDisplayInRect:new_rect];
                }
            }

            if( m_MarkedText.length > 0 && (dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE || cursor_changed) ) {
                const double py =
                    static_cast<double>(m_Terminal->ScrollbackRows() + static_cast<size_t>(m_Terminal->CursorY())) *
                    font_height;
                const NSRect preedit_row = NSMakeRect(0.0, py, view_w, font_height);
                if( !rect_covered_by_dirty(preedit_row) )
                    [self setNeedsDisplayInRect:preedit_row];
            }
        }
    }

    m_HasRenderedFrame = true;
    m_LastViewportOffset = viewport_offset;
    m_LastReverseVideo = reverse_video;
    m_LastCursor = cursor;
    if( covers_visible || queued_full_redraw )
        m_NeedsFullRedraw = false;
    ghostty_render_state_clean(m_RenderState);

    // Draw inline IME preedit (marked text) at the cursor position if active.
    if( m_MarkedText.length > 0 ) {
        const int cx = m_Terminal->CursorX();
        const int cy = m_Terminal->CursorY();
        const size_t scrollback = m_Terminal->ScrollbackRows();
        NSColor *const fg_ns = [NSColor colorWithCGColor:default_fg];
        NSMutableAttributedString *const preedit =
            [[NSMutableAttributedString alloc] initWithString:m_MarkedText.string
                                                   attributes:@{
                                                       NSFontAttributeName: m_Font,
                                                       NSForegroundColorAttributeName: fg_ns,
                                                       NSUnderlineStyleAttributeName: @(NSUnderlineStyleSingle),
                                                       NSUnderlineColorAttributeName: fg_ns,
                                                   }];
        if( m_MarkedSelectedRange.length > 0 && NSMaxRange(m_MarkedSelectedRange) <= preedit.length ) {
            [preedit addAttribute:NSUnderlineStyleAttributeName
                            value:@(NSUnderlineStyleThick)
                            range:m_MarkedSelectedRange];
        }

        const NSSize sz = [preedit size];
        const double preedit_w = std::max(font_width, std::ceil(sz.width));
        const double max_x = std::max(0.0, self.bounds.size.width - preedit_w);
        const double px = std::min(static_cast<double>(cx) * font_width, max_x);
        const double py = static_cast<double>(scrollback + static_cast<size_t>(cy)) * font_height;

        CGContextSetFillColorWithColor(context, default_bg);
        CGContextFillRect(context, CGRectMake(px, py, preedit_w, font_height));
        [preedit drawAtPoint:NSMakePoint(px, py)];
    }

    const bool next_blinking_spaces =
        covers_visible ? any_blinking_cells : (m_HasVisibleBlinkingSpaces || any_blinking_cells);
    if( next_blinking_spaces != m_HasVisibleBlinkingSpaces || cursor.blinking != m_TerminalCursorBlinking ) {
        m_HasVisibleBlinkingSpaces = next_blinking_spaces;
        m_TerminalCursorBlinking = cursor.blinking;
        [self updateBlinkSheduling];
    }
}

- (void)drawRowCells:(std::span<const CellRenderInfo>)_cells
           graphemes:(std::span<const uint32_t>)_graphemes
                 atY:(int64_t)_abs_y
             context:(CGContextRef)_context
           defaultBg:(CGColorRef)_default_bg
           defaultFg:(CGColorRef)_default_fg
        reverseVideo:(bool)_reverse_video
            rsColors:(const GhosttyRenderStateColors *)_rs_colors
           selection:(const GhosttyRenderStateRowSelection *)_selection
              cursor:(const GhosttyRenderStateCursor *)_cursor
{
    const double width = m_FontCache->Width();
    const double height = m_FontCache->Height();
    const double descent = m_FontCache->Descent();
    const double origin_y = static_cast<double>(_abs_y) * height;
    const int num_cols = static_cast<int>(_cells.size());

    // 1. Cell backgrounds
    {
        LazyLineRectFiller filler(_context, 0., origin_y, width, height);
        for( int x = 0; x < num_cols; ++x ) {
            const auto &cell = _cells[static_cast<size_t>(x)];
            const bool inverse = (cell.style.flags & GHOSTTY_STYLE_FLAG_INVERSE) != 0;
            CGColorRef bg_color = _default_bg;
            if( inverse ) {
                if( cell.has_fg )
                    bg_color = m_Colors.GetRGBColor(FromGhosttyRGB(cell.fg_rgb), false);
                else
                    bg_color = _default_fg;
            }
            else if( cell.has_bg ) {
                bg_color = m_Colors.GetRGBColor(FromGhosttyRGB(cell.bg_rgb), false);
            }

            if( bg_color != _default_bg )
                filler.draw(bg_color, x);
        }
    }

    // 2. Selection highlight
    if( _selection && _selection->end_x >= _selection->start_x ) {
        const double sx = static_cast<double>(_selection->start_x) * width;
        const double sw = static_cast<double>(_selection->end_x - _selection->start_x + 1) * width;
        CGContextSetFillColorWithColor(_context, m_Colors.GetSpecialColor(ColorMap::Special::Selection));
        CGContextFillRect(_context, CGRectMake(sx, origin_y, sw, height));
    }

    // 3. Cursor
    const bool is_wnd_active = self.window.isKeyWindow;
    const bool cursor_blink_on =
        _cursor && (!(_cursor->blinking && m_AllowCursorBlinking) || m_BlinkScheduler.Visible());
    const bool filled_block_cursor = _cursor && is_wnd_active && m_IsFirstResponder && cursor_blink_on &&
                                     _cursor->visual_style == GHOSTTY_CURSOR_STYLE_BLOCK;
    const int filled_cursor_col = filled_block_cursor ? static_cast<int>(_cursor->viewport_x) : -1;
    bool wide_cursor = false;

    if( _cursor ) {
        const int cx_idx = static_cast<int>(_cursor->viewport_x);
        const double cx = static_cast<double>(cx_idx) * width;
        wide_cursor =
            cx_idx >= 0 && cx_idx < num_cols && _cells[static_cast<size_t>(cx_idx)].wide == GHOSTTY_CELL_WIDE_WIDE;
        const double cursor_w = wide_cursor ? (width * 2.0) : width;
        [self drawCursor:NSMakeRect(cx, origin_y, cursor_w, height)
                   style:_cursor->visual_style
                blinking:_cursor->blinking
                 context:_context
                rsColors:_rs_colors];
    }
    const int filled_cursor_end = filled_block_cursor ? (filled_cursor_col + (wide_cursor ? 2 : 1)) : -1;

    // 4. Glyphs & decorations batched by matching style
    const bool blink_visible = m_BlinkScheduler.Visible();
    CGContextSetShouldAntialias(_context, true);

    auto draw_run = [&](int _first, int _last) {
        const auto &attr = _cells[static_cast<size_t>(_first)];
        const bool invisible = (attr.style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE) != 0;
        const bool blink = (attr.style.flags & GHOSTTY_STYLE_FLAG_BLINK) != 0;
        if( invisible || (blink && !blink_visible) )
            return;

        const bool bold = (attr.style.flags & GHOSTTY_STYLE_FLAG_BOLD) != 0;
        const bool italic = (attr.style.flags & GHOSTTY_STYLE_FLAG_ITALIC) != 0;
        const bool faint = (attr.style.flags & GHOSTTY_STYLE_FLAG_FAINT) != 0;
        const bool inverse = (attr.style.flags & GHOSTTY_STYLE_FLAG_INVERSE) != 0;
        const bool strikethrough = (attr.style.flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH) != 0;
        const bool overline = (attr.style.flags & GHOSTTY_STYLE_FLAG_OVERLINE) != 0;
        const int underline_style = GHOSTTY_STYLE_UNDERLINE(attr.style);
        const bool on_filled_block_cursor =
            (filled_cursor_col >= 0 && _first >= filled_cursor_col && _first < filled_cursor_end);

        // Resolve foreground color (invert to cell background under a filled block cursor for legibility)
        CGColorRef fg_color = nullptr;
        if( on_filled_block_cursor ) {
            if( inverse ) {
                fg_color = attr.has_fg ? m_Colors.GetRGBColor(FromGhosttyRGB(attr.fg_rgb), false) : _default_fg;
            }
            else if( attr.has_bg ) {
                fg_color = m_Colors.GetRGBColor(FromGhosttyRGB(attr.bg_rgb), false);
            }
            else {
                fg_color = _default_bg;
            }
        }
        else if( inverse ) {
            if( attr.has_bg )
                fg_color = m_Colors.GetRGBColor(FromGhosttyRGB(attr.bg_rgb), faint);
            else
                fg_color = _default_bg;
        }
        else if( attr.has_fg ) {
            fg_color = m_Colors.GetRGBColor(FromGhosttyRGB(attr.fg_rgb), faint);
        }
        else if( bold && !_reverse_video ) {
            fg_color = faint ? m_Colors.GetSpecialFaintColor(ColorMap::Special::BoldForeground)
                             : m_Colors.GetSpecialColor(ColorMap::Special::BoldForeground);
        }
        else if( faint ) {
            fg_color = m_Colors.GetSpecialFaintColor(_reverse_video ? ColorMap::Special::Background
                                                                    : ColorMap::Special::Foreground);
        }
        else {
            fg_color = _default_fg;
        }

        CGContextSetFillColorWithColor(_context, fg_color);

        CTCache &font = [&]() -> CTCache & {
            if( bold )
                return italic ? *m_BoldItalicFontCache : *m_BoldFontCache;
            else
                return italic ? *m_ItalicFontCache : *m_FontCache;
        }();

        std::array<char, 8192> mem_buffer;
        std::pmr::monotonic_buffer_resource mem_resource(mem_buffer.data(), mem_buffer.size());
        std::pmr::vector<char32_t> codes(&mem_resource);
        std::pmr::vector<CGPoint> positions(&mem_resource);

        const double baseline_y = origin_y + height - descent;
        for( int x = _first; x < _last; ++x ) {
            const auto &cell = _cells[static_cast<size_t>(x)];
            if( !cell.has_text || cell.wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ||
                cell.wide == GHOSTTY_CELL_WIDE_SPACER_HEAD )
                continue;

            const double rx = static_cast<double>(x) * width;
            if( cell.grapheme_len > 1 ) {
                // Flush pending single-codepoint batch to preserve draw order
                if( !codes.empty() ) {
                    font.DrawCharacters(codes.data(), positions.data(), codes.size(), _context);
                    codes.clear();
                    positions.clear();
                }
                const auto cluster = _graphemes.subspan(cell.grapheme_offset, cell.grapheme_len);
                font.DrawGrapheme(cluster, CGPoint{.x = rx, .y = baseline_y}, _context);
            }
            else if( cell.codepoint != 0 && cell.codepoint != 32 ) {
                codes.push_back(static_cast<char32_t>(cell.codepoint));
                positions.push_back(CGPoint{.x = rx, .y = baseline_y});
            }
        }

        if( !codes.empty() )
            font.DrawCharacters(codes.data(), positions.data(), codes.size(), _context);

        const double run_x = static_cast<double>(_first) * width;
        const double run_w = static_cast<double>(_last - _first) * width;

        if( underline_style != GHOSTTY_SGR_UNDERLINE_NONE ) {
            CGColorRef ul_color = fg_color;
            if( attr.style.underline_color.tag == GHOSTTY_STYLE_COLOR_RGB ) {
                ul_color = m_Colors.GetRGBColor(FromGhosttyRGB(attr.style.underline_color.value.rgb), faint);
            }
            else if( attr.style.underline_color.tag == GHOSTTY_STYLE_COLOR_PALETTE ) {
                const uint8_t idx = attr.style.underline_color.value.palette;
                if( _rs_colors )
                    ul_color = m_Colors.GetRGBColor(FromGhosttyRGB(_rs_colors->palette[idx]), faint);
                else
                    ul_color = faint ? m_Colors.GetFaintColor(idx) : m_Colors.GetColor(idx);
            }
            DrawUnderline(_context, underline_style, ul_color, run_x, origin_y + height, run_w);
        }

        if( strikethrough ) {
            CGContextSetFillColorWithColor(_context, fg_color);
            CGContextFillRect(_context, CGRectMake(run_x, origin_y + (height / 2.0), run_w, 1.0));
        }

        if( overline ) {
            CGContextSetFillColorWithColor(_context, fg_color);
            CGContextFillRect(_context, CGRectMake(run_x, origin_y, run_w, 1.0));
        }
    };

    const auto is_cursor_cell = [filled_cursor_col, filled_cursor_end](int _x) noexcept {
        return filled_cursor_col >= 0 && _x >= filled_cursor_col && _x < filled_cursor_end;
    };
    for( int x = 0, start = 0; x < num_cols; ++x ) {
        if( is_cursor_cell(x) != is_cursor_cell(start) ||
            !SameRunStyle(_cells[static_cast<size_t>(x)], _cells[static_cast<size_t>(start)]) ) {
            draw_run(start, x);
            start = x;
        }
        if( x + 1 == num_cols )
            draw_run(start, x + 1);
    }
}

- (void)drawCursor:(NSRect)_char_rect
             style:(GhosttyCursorStyle)_style
          blinking:(bool)_blinking
           context:(CGContextRef)_context
          rsColors:(const GhosttyRenderStateColors *)_rs_colors
{
    CGColorRef cur_color = m_Colors.GetSpecialColor(ColorMap::Special::Cursor);
    if( _rs_colors && _rs_colors->cursor_has_value )
        cur_color = m_Colors.GetRGBColor(FromGhosttyRGB(_rs_colors->cursor), false);

    const bool is_wnd_active = self.window.isKeyWindow;
    if( is_wnd_active && m_IsFirstResponder ) {
        const bool blink_on = !(_blinking && m_AllowCursorBlinking) || m_BlinkScheduler.Visible();
        if( blink_on ) {
            CGContextSetFillColorWithColor(_context, cur_color);
            switch( _style ) {
                case GHOSTTY_CURSOR_STYLE_BLOCK:
                    CGContextFillRect(_context, NSRectToCGRect(_char_rect));
                    break;
                case GHOSTTY_CURSOR_STYLE_UNDERLINE:
                    CGContextFillRect(_context,
                                      CGRectMake(_char_rect.origin.x,
                                                 _char_rect.origin.y + _char_rect.size.height - 2.0,
                                                 _char_rect.size.width,
                                                 2.0));
                    break;
                case GHOSTTY_CURSOR_STYLE_BAR:
                    CGContextFillRect(
                        _context, CGRectMake(_char_rect.origin.x, _char_rect.origin.y, 1.5, _char_rect.size.height));
                    break;
                case GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW:
                default:
                    CGContextSetStrokeColorWithColor(_context, cur_color);
                    CGContextSetLineWidth(_context, 1.0);
                    CGContextSetShouldAntialias(_context, false);
                    _char_rect.origin.y += 1.0;
                    _char_rect.size.height -= 1.0;
                    CGContextStrokeRect(_context, NSRectToCGRect(_char_rect));
                    break;
            }
        }
    }
    else {
        CGContextSetStrokeColorWithColor(_context, cur_color);
        CGContextSetLineWidth(_context, 1.0);
        CGContextSetShouldAntialias(_context, false);
        _char_rect.origin.y += 1.0;
        _char_rect.size.height -= 1.0;
        CGContextStrokeRect(_context, NSRectToCGRect(_char_rect));
    }
}

- (std::pair<uint16_t, uint32_t>)projectScreenPoint:(NSPoint)_point
{
    if( !m_Terminal )
        return {0, 0};

    const auto cols = std::max(1, m_Terminal->Width());
    const auto total = std::max<size_t>(1, m_Terminal->TotalRows());

    const auto y_pos = std::max<CGFloat>(_point.y, 0.0);
    const auto x_pos = std::max<CGFloat>(_point.x, 0.0);

    const auto row = std::clamp<int64_t>(
        static_cast<int64_t>(std::floor(y_pos / m_FontCache->Height())), 0, static_cast<int64_t>(total - 1));
    const auto col = std::clamp<int>(static_cast<int>(std::floor(x_pos / m_FontCache->Width())), 0, cols - 1);
    return {static_cast<uint16_t>(col), static_cast<uint32_t>(row)};
}

- (std::pair<uint16_t, uint16_t>)projectViewportPoint:(NSPoint)_point
{
    if( !m_Terminal )
        return {0, 0};

    const auto [col, abs_row] = [self projectScreenPoint:_point];
    const auto sb = m_Terminal->GetScrollbar();
    const auto rows = std::max<uint64_t>(1, sb.len);
    const int64_t rel = static_cast<int64_t>(abs_row) - static_cast<int64_t>(sb.offset);
    const auto vp_row = static_cast<uint16_t>(std::clamp<int64_t>(rel, 0, static_cast<int64_t>(rows - 1)));
    return {col, vp_row};
}

- (bool)shouldForwardMouseToTerminalForEvent:(NSEvent *)_event
{
    if( !m_Terminal || !m_Terminal->HasMouseTracking() )
        return false;
    // Holding Option temporarily bypasses terminal mouse reporting for local text selection.
    return (_event.modifierFlags & NSEventModifierFlagOption) == 0;
}

- (void)mouseDown:(NSEvent *)_event
{
    if( [self shouldForwardMouseToTerminalForEvent:_event] ) {
        m_ForwardedMouseButtons |= g_MouseButtonLeftBit;
        [self passMouseEvent:_event];
        return;
    }

    if( _event.clickCount > 2 )
        [self handleSelectionWithTripleClick:_event];
    else if( _event.clickCount == 2 )
        [self handleSelectionWithDoubleClick:_event];
    else
        [self handleSelectionWithMouseDragging:_event];
}

- (void)mouseDragged:(NSEvent *)_event
{
    if( (m_ForwardedMouseButtons & g_MouseButtonLeftBit) != 0 && m_Terminal && m_Terminal->HasMouseTracking() ) {
        [self passMouseEvent:_event];
        return;
    }
}

- (void)mouseUp:(NSEvent *)_event
{
    if( (m_ForwardedMouseButtons & g_MouseButtonLeftBit) != 0 ) {
        m_ForwardedMouseButtons &= static_cast<uint8_t>(~g_MouseButtonLeftBit);
        if( m_Terminal && m_Terminal->HasMouseTracking() )
            [self passMouseEvent:_event];
        return;
    }
}

- (void)rightMouseDown:(NSEvent *)_event
{
    if( [self shouldForwardMouseToTerminalForEvent:_event] ) {
        m_ForwardedMouseButtons |= g_MouseButtonRightBit;
        [self passMouseEvent:_event];
        return;
    }
}

- (void)rightMouseDragged:(NSEvent *)_event
{
    if( (m_ForwardedMouseButtons & g_MouseButtonRightBit) != 0 && m_Terminal && m_Terminal->HasMouseTracking() ) {
        [self passMouseEvent:_event];
        return;
    }
}

- (void)rightMouseUp:(NSEvent *)_event
{
    if( (m_ForwardedMouseButtons & g_MouseButtonRightBit) != 0 ) {
        m_ForwardedMouseButtons &= static_cast<uint8_t>(~g_MouseButtonRightBit);
        if( m_Terminal && m_Terminal->HasMouseTracking() )
            [self passMouseEvent:_event];
        return;
    }
}

- (void)otherMouseDown:(NSEvent *)_event
{
    if( [self shouldForwardMouseToTerminalForEvent:_event] ) {
        m_ForwardedMouseButtons |= g_MouseButtonOtherBit;
        [self passMouseEvent:_event];
        return;
    }
}

- (void)otherMouseDragged:(NSEvent *)_event
{
    if( (m_ForwardedMouseButtons & g_MouseButtonOtherBit) != 0 && m_Terminal && m_Terminal->HasMouseTracking() ) {
        [self passMouseEvent:_event];
        return;
    }
}

- (void)otherMouseUp:(NSEvent *)_event
{
    if( (m_ForwardedMouseButtons & g_MouseButtonOtherBit) != 0 ) {
        m_ForwardedMouseButtons &= static_cast<uint8_t>(~g_MouseButtonOtherBit);
        if( m_Terminal && m_Terminal->HasMouseTracking() )
            [self passMouseEvent:_event];
        return;
    }
}

- (void)mouseMoved:(NSEvent *)_event
{
    if( [self shouldForwardMouseToTerminalForEvent:_event] &&
        TerminalBackendAccess::GetMode(*m_Terminal, GHOSTTY_MODE_MOUSE_EVENT_ANY) ) {
        [self passMouseEvent:_event];
        return;
    }
    [super mouseMoved:_event];
}

- (void)scrollWheel:(NSEvent *)_event
{
    if( [self handleTerminalScrollWheel:_event] )
        return;
    [super scrollWheel:_event];
}

- (bool)handleTerminalScrollWheel:(NSEvent *)_event
{
    if( !m_Terminal || !m_InputTranslator )
        return false;

    const bool mouse_tracking = m_Terminal->HasMouseTracking();
    const bool alt_scroll = !mouse_tracking && m_Terminal->IsAlternateScreen() && m_Terminal->AlternateScrollEnabled();
    if( !mouse_tracking && !alt_scroll )
        return false;

    int lines_y = 0;
    int lines_x = 0;
    if( _event.hasPreciseScrollingDeltas ) {
        const double line_h = std::max(1.0, m_FontCache->Height());
        const double char_w = std::max(1.0, m_FontCache->Width());
        m_ScrollWheelAccumulatorY += _event.scrollingDeltaY;
        m_ScrollWheelAccumulatorX += _event.scrollingDeltaX;
        lines_y = static_cast<int>(std::trunc(m_ScrollWheelAccumulatorY / line_h));
        lines_x = static_cast<int>(std::trunc(m_ScrollWheelAccumulatorX / char_w));
        m_ScrollWheelAccumulatorY -= static_cast<double>(lines_y) * line_h;
        m_ScrollWheelAccumulatorX -= static_cast<double>(lines_x) * char_w;
    }
    else {
        lines_y = static_cast<int>(std::lround(_event.scrollingDeltaY));
        lines_x = static_cast<int>(std::lround(_event.scrollingDeltaX));
        if( lines_y == 0 && _event.scrollingDeltaY != 0.0 )
            lines_y = _event.scrollingDeltaY > 0.0 ? 1 : -1;
        if( lines_x == 0 && _event.scrollingDeltaX != 0.0 )
            lines_x = _event.scrollingDeltaX > 0.0 ? 1 : -1;
    }

    if( mouse_tracking ) {
        if( lines_y != 0 ) {
            const auto type =
                lines_y > 0 ? InputTranslator::MouseEvent::WheelUp : InputTranslator::MouseEvent::WheelDown;
            const int count = std::min(std::abs(lines_y), 32);
            for( int i = 0; i < count; ++i )
                [self passMouseEvent:_event withType:type];
        }
        if( lines_x != 0 ) {
            const auto type =
                lines_x > 0 ? InputTranslator::MouseEvent::WheelLeft : InputTranslator::MouseEvent::WheelRight;
            const int count = std::min(std::abs(lines_x), 32);
            for( int i = 0; i < count; ++i )
                [self passMouseEvent:_event withType:type];
        }
        return true;
    }

    if( alt_scroll && lines_y != 0 )
        m_InputTranslator->ProcessAlternateScroll(lines_y);
    return true;
}

- (void)handleSelectionWithTripleClick:(NSEvent *)event
{
    if( !m_Terminal )
        return;
    const NSPoint click_location = [self convertPoint:event.locationInWindow fromView:nil];
    const auto [col, vp_row] = [self projectViewportPoint:click_location];
    m_Terminal->SelectLineAtViewport(col, vp_row);
    m_NeedsFullRedraw = true;
    m_HasPreparedFrame = false;
    [self setNeedsDisplay:YES];
}

- (void)handleSelectionWithDoubleClick:(NSEvent *)event
{
    if( !m_Terminal )
        return;
    const NSPoint click_location = [self convertPoint:event.locationInWindow fromView:nil];
    const auto [col, vp_row] = [self projectViewportPoint:click_location];
    m_Terminal->SelectWordAtViewport(col, vp_row);
    m_NeedsFullRedraw = true;
    m_HasPreparedFrame = false;
    [self setNeedsDisplay:YES];
}

- (void)handleSelectionWithMouseDragging:(NSEvent *)event
{
    if( !m_Terminal )
        return;

    const bool bypassed_mouse_tracking = m_Terminal->HasMouseTracking();
    const NSPoint first_loc = [self convertPoint:event.locationInWindow fromView:nil];
    const auto [start_col, start_row] = [self projectScreenPoint:first_loc];
    bool dragged = false;

    while( event != nil && event.type != NSEventTypeLeftMouseUp && self.window != nil && m_Terminal != nullptr ) {
        const NSPoint curr_loc = [self convertPoint:event.locationInWindow fromView:nil];
        const auto [curr_col, curr_row] = [self projectScreenPoint:curr_loc];
        const bool is_rect = !bypassed_mouse_tracking && (event.modifierFlags & NSEventModifierFlagOption) != 0;

        if( dragged || curr_col != start_col || curr_row != start_row ) {
            dragged = true;
            m_Terminal->SelectRangeScreen(start_col, start_row, curr_col, curr_row, is_rect);
            m_NeedsFullRedraw = true;
            m_HasPreparedFrame = false;
            [self setNeedsDisplay:YES];
        }

        event = [self.window nextEventMatchingMask:(NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp)];
    }

    if( !dragged && m_Terminal != nullptr ) {
        m_Terminal->ClearSelection();
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        [self setNeedsDisplay:YES];
    }
}

- (void)copy:(id) [[maybe_unused]] _sender
{
    if( !m_Terminal || !m_Terminal->HasSelection() )
        return;

    const std::string utf8 = m_Terminal->CopySelectionText();
    if( utf8.empty() )
        return;

    NSString *const result = [[NSString alloc] initWithBytes:utf8.data()
                                                      length:utf8.size()
                                                    encoding:NSUTF8StringEncoding];
    if( !result )
        return;
    NSPasteboard *const pasteBoard = NSPasteboard.generalPasteboard;
    [pasteBoard clearContents];
    [pasteBoard setString:result forType:NSPasteboardTypeString];
}

- (IBAction)paste:(id) [[maybe_unused]] _sender
{
    NSPasteboard *const paste_board = [NSPasteboard generalPasteboard];
    NSString *const best_type = [paste_board availableTypeFromArray:@[NSPasteboardTypeString]];
    if( !best_type )
        return;

    NSString *const text = [paste_board stringForType:NSPasteboardTypeString];
    if( !text || !m_InputTranslator )
        return;

    if( const char *utf8 = text.UTF8String )
        m_InputTranslator->ProcessPaste(utf8);
}

- (void)selectAll:(id) [[maybe_unused]] _sender
{
    if( !m_Terminal )
        return;
    m_Terminal->SelectAll();
    m_NeedsFullRedraw = true;
    m_HasPreparedFrame = false;
    [self setNeedsDisplay:YES];
}

- (void)deselectAll:(id) [[maybe_unused]] _sender
{
    if( !m_Terminal )
        return;
    m_Terminal->ClearSelection();
    m_NeedsFullRedraw = true;
    m_HasPreparedFrame = false;
    [self setNeedsDisplay:YES];
}

- (void)loadSettings
{
    assert(m_Settings);
    self.font = m_Settings->Font();
    self.foregroundColor = m_Settings->ForegroundColor();
    self.boldForegroundColor = m_Settings->BoldForegroundColor();
    self.backgroundColor = m_Settings->BackgroundColor();
    self.selectionColor = m_Settings->SelectionColor();
    self.cursorColor = m_Settings->CursorColor();
    self.ansiColor0 = m_Settings->AnsiColor0();
    self.ansiColor1 = m_Settings->AnsiColor1();
    self.ansiColor2 = m_Settings->AnsiColor2();
    self.ansiColor3 = m_Settings->AnsiColor3();
    self.ansiColor4 = m_Settings->AnsiColor4();
    self.ansiColor5 = m_Settings->AnsiColor5();
    self.ansiColor6 = m_Settings->AnsiColor6();
    self.ansiColor7 = m_Settings->AnsiColor7();
    self.ansiColor8 = m_Settings->AnsiColor8();
    self.ansiColor9 = m_Settings->AnsiColor9();
    self.ansiColorA = m_Settings->AnsiColorA();
    self.ansiColorB = m_Settings->AnsiColorB();
    self.ansiColorC = m_Settings->AnsiColorC();
    self.ansiColorD = m_Settings->AnsiColorD();
    self.ansiColorE = m_Settings->AnsiColorE();
    self.ansiColorF = m_Settings->AnsiColorF();
    m_FPS.fps = m_Settings->MaxFPS();
    self.cursorMode = m_Settings->CursorMode();
    [self syncThemeToTerminal];
}

- (std::shared_ptr<nc::term::Settings>)settings
{
    return m_Settings;
}

- (void)setSettings:(std::shared_ptr<nc::term::Settings>)settings
{
    if( m_Settings == settings )
        return;

    if( m_Settings )
        m_Settings->StopChangesObserving(m_SettingsNotificationTicket);

    m_Settings = settings;
    [self loadSettings];

    __weak NCTermView *weak_self = self;
    m_SettingsNotificationTicket = settings->StartChangesObserving([weak_self] {
        if( const auto s = weak_self )
            [s loadSettings];
    });
}

- (nc::term::CursorMode)cursorMode
{
    return m_DefaultCursorMode;
}

- (void)setCursorMode:(nc::term::CursorMode)cursorMode
{
    if( m_DefaultCursorMode != cursorMode ) {
        m_DefaultCursorMode = cursorMode;
        if( m_Terminal )
            m_Terminal->SetDefaultCursorMode(cursorMode);
        m_TerminalCursorBlinking = !IsSteady(cursorMode);
        [self updateBlinkSheduling];
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        self.needsDisplay = YES;
    }
}

- (NSFont *)font
{
    return m_Font;
}

- (void)setFont:(NSFont *)font
{
    if( m_Font != font ) {
        m_Font = font;
        m_BoldFont = [NSFontManager.sharedFontManager convertFont:m_Font toHaveTrait:NSBoldFontMask];
        m_ItalicFont = [NSFontManager.sharedFontManager convertFont:m_Font toHaveTrait:NSItalicFontMask];
        m_BoldItalicFont = [NSFontManager.sharedFontManager convertFont:m_BoldFont toHaveTrait:NSItalicFontMask];

        auto &creg = g_CacheRegistry;
        m_FontCache = creg.CacheForFont(base::CFPtr<CTFontRef>((__bridge CTFontRef)m_Font));
        m_BoldFontCache = creg.CacheForFont(base::CFPtr<CTFontRef>((__bridge CTFontRef)m_BoldFont));
        m_ItalicFontCache = creg.CacheForFont(base::CFPtr<CTFontRef>((__bridge CTFontRef)m_ItalicFont));
        m_BoldItalicFontCache = creg.CacheForFont(base::CFPtr<CTFontRef>((__bridge CTFontRef)m_BoldItalicFont));
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        self.needsDisplay = YES;
    }
}

- (NSColor *)foregroundColor
{
    return [NSColor colorWithCGColor:m_Colors.GetSpecialColor(ColorMap::Special::Foreground)];
}

- (void)setForegroundColor:(NSColor *)foregroundColor
{
    if( ![foregroundColor isEqualTo:self.foregroundColor] ) {
        m_Colors.SetSpecialColor(ColorMap::Special::Foreground, foregroundColor);
        if( m_Terminal )
            m_Terminal->SetForegroundColor(ColorMap::ToRGB(foregroundColor));
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        self.needsDisplay = YES;
    }
}

- (NSColor *)boldForegroundColor
{
    return [NSColor colorWithCGColor:m_Colors.GetSpecialColor(ColorMap::Special::BoldForeground)];
}

- (void)setBoldForegroundColor:(NSColor *)boldForegroundColor
{
    if( ![boldForegroundColor isEqualTo:self.boldForegroundColor] ) {
        m_Colors.SetSpecialColor(ColorMap::Special::BoldForeground, boldForegroundColor);
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        self.needsDisplay = YES;
    }
}

- (NSColor *)backgroundColor
{
    return [NSColor colorWithCGColor:m_Colors.GetSpecialColor(ColorMap::Special::Background)];
}

- (void)setBackgroundColor:(NSColor *)backgroundColor
{
    if( ![backgroundColor isEqualTo:self.backgroundColor] ) {
        m_Colors.SetSpecialColor(ColorMap::Special::Background, backgroundColor);
        if( m_Terminal ) {
            const auto bg = ColorMap::ToRGB(backgroundColor);
            m_Terminal->SetBackgroundColor(bg);
            const auto ghostty_bg = ToGhosttyRGB(bg);
            m_Terminal->SetDarkColorScheme(ghostty_color_perceived_luminance(&ghostty_bg) <= 0.5);
        }
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        self.needsDisplay = YES;
    }
}

- (NSColor *)selectionColor
{
    return [NSColor colorWithCGColor:m_Colors.GetSpecialColor(ColorMap::Special::Selection)];
}

- (void)setSelectionColor:(NSColor *)selectionColor
{
    if( ![selectionColor isEqualTo:self.selectionColor] ) {
        m_Colors.SetSpecialColor(ColorMap::Special::Selection, selectionColor);
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        self.needsDisplay = YES;
    }
}

- (NSColor *)cursorColor
{
    return [NSColor colorWithCGColor:m_Colors.GetSpecialColor(ColorMap::Special::Cursor)];
}

- (void)setCursorColor:(NSColor *)cursorColor
{
    if( ![cursorColor isEqualTo:self.cursorColor] ) {
        m_Colors.SetSpecialColor(ColorMap::Special::Cursor, cursorColor);
        if( m_Terminal )
            m_Terminal->SetCursorColor(ColorMap::ToRGB(cursorColor));
        m_NeedsFullRedraw = true;
        m_HasPreparedFrame = false;
        self.needsDisplay = YES;
    }
}

// NOLINTBEGIN(bugprone-macro-parentheses)
#define ANSI_COLOR(getter, setter, index)                                                                              \
    -(NSColor *)getter                                                                                                 \
    {                                                                                                                  \
        return [NSColor colorWithCGColor:m_Colors.GetColor(index)];                                                    \
    }                                                                                                                  \
    -(void)setter : (NSColor *)color                                                                                   \
    {                                                                                                                  \
        if( ![color isEqualTo:self.getter] ) {                                                                         \
            m_Colors.SetANSIColor(index, color);                                                                       \
            if( m_Terminal )                                                                                           \
                m_Terminal->SetAnsiColor(index, ColorMap::ToRGB(color));                                               \
            m_NeedsFullRedraw = true;                                                                                  \
            m_HasPreparedFrame = false;                                                                                \
            self.needsDisplay = YES;                                                                                   \
        }                                                                                                              \
    }
// NOLINTEND(bugprone-macro-parentheses)

ANSI_COLOR(ansiColor0, setAnsiColor0, 0);
ANSI_COLOR(ansiColor1, setAnsiColor1, 1);
ANSI_COLOR(ansiColor2, setAnsiColor2, 2);
ANSI_COLOR(ansiColor3, setAnsiColor3, 3);
ANSI_COLOR(ansiColor4, setAnsiColor4, 4);
ANSI_COLOR(ansiColor5, setAnsiColor5, 5);
ANSI_COLOR(ansiColor6, setAnsiColor6, 6);
ANSI_COLOR(ansiColor7, setAnsiColor7, 7);
ANSI_COLOR(ansiColor8, setAnsiColor8, 8);
ANSI_COLOR(ansiColor9, setAnsiColor9, 9);
ANSI_COLOR(ansiColorA, setAnsiColorA, 10);
ANSI_COLOR(ansiColorB, setAnsiColorB, 11);
ANSI_COLOR(ansiColorC, setAnsiColorC, 12);
ANSI_COLOR(ansiColorD, setAnsiColorD, 13);
ANSI_COLOR(ansiColorE, setAnsiColorE, 14);
ANSI_COLOR(ansiColorF, setAnsiColorF, 15);

#undef ANSI_COLOR

- (void)viewStatusDidChange
{
    const auto wnd = self.window;
    const bool is_wnd_active = wnd.isKeyWindow;
    const bool focused = is_wnd_active && m_IsFirstResponder;
    if( m_IsFocused != focused ) {
        m_IsFocused = focused;
        if( m_InputTranslator )
            m_InputTranslator->ProcessFocus(focused);
    }
    m_CursorShouldBlink = focused;
    [self updateBlinkSheduling];
    m_NeedsFullRedraw = true;
    m_HasPreparedFrame = false;
    self.needsDisplay = YES;
}

- (void)updateBlinkSheduling
{
    const bool cursor_blink = m_AllowCursorBlinking && m_CursorShouldBlink && m_TerminalCursorBlinking;
    const bool spaces_blink = m_HasVisibleBlinkingSpaces;
    m_BlinkScheduler.Enable(cursor_blink || spaces_blink);
}

- (void)passMouseEvent:(NSEvent *)_event
{
    [self passMouseEvent:_event withType:NSEventTypeToMouseEventType(_event.type)];
}

- (void)passMouseEvent:(NSEvent *)_event withType:(InputTranslator::MouseEvent::Type)_type
{
    if( !m_Terminal || !m_InputTranslator )
        return;

    const utility::NSEventModifierFlagsHolder flags = _event.modifierFlags;
    const NSPoint location_px = [self convertPoint:_event.locationInWindow fromView:nil];
    const auto sb = m_Terminal->GetScrollbar();
    const double cell_w = std::max(1.0, m_FontCache->Width());
    const double cell_h = std::max(1.0, m_FontCache->Height());
    const double viewport_top_px = static_cast<double>(sb.offset) * cell_h;

    InputTranslator::PixelMouseEvent evt;
    evt.cell_width = static_cast<uint32_t>(std::max(1L, std::lround(cell_w)));
    evt.cell_height = static_cast<uint32_t>(std::max(1L, std::lround(cell_h)));
    evt.screen_width = static_cast<uint32_t>(m_Terminal->Width()) * evt.cell_width;
    evt.screen_height = static_cast<uint32_t>(m_Terminal->Height()) * evt.cell_height;
    const double max_x = evt.screen_width > 0 ? static_cast<double>(evt.screen_width - 1) : 0.0;
    const double max_y = evt.screen_height > 0 ? static_cast<double>(evt.screen_height - 1) : 0.0;
    const double scaled_x = location_px.x * (static_cast<double>(evt.cell_width) / cell_w);
    const double scaled_y = (location_px.y - viewport_top_px) * (static_cast<double>(evt.cell_height) / cell_h);
    evt.x = static_cast<float>(std::clamp(scaled_x, 0.0, max_x));
    evt.y = static_cast<float>(std::clamp(scaled_y, 0.0, max_y));
    evt.type = _type;
    evt.shift = flags.is_shift();
    evt.alt = flags.is_option();
    evt.control = flags.is_control();
    m_InputTranslator->ProcessPixelMouseEvent(evt);
}

@end
