// Copyright (C) 2016-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelListViewSizeView.h"
#include "PanelListView.h"
#include "PanelListViewGeometry.h"
#include "PanelListViewRowView.h"
#include "PanelListViewTableView.h"
#include "../PanelViewPresentationSettings.h"
#include <Base/CFPtr.h>
#include <CoreText/CoreText.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <Utility/ByteCountFormatter.h>
#include <Utility/ObjCpp.h>
#include <algorithm>

using namespace nc;
using namespace nc::panel;

// use values from 0xFFFFFFFFFFFFFFFDu to encode additional states
static const auto g_InvalidSize = 0xFFFFFFFFFFFFFFFFu;
static const auto g_NonCalculatedSizeForDotDot = g_InvalidSize - 1;
static const auto g_NonCalculatedSizeForDir = g_InvalidSize - 2;

static ByteCountFormatter::Type CurrentFileSizeFormat() noexcept
{
    return NCAppDelegate.me != nil ? GetFileSizeFormat() : ByteCountFormatter::Adaptive6;
}

// LanguagePack installs overrides in +load / AppDelegate -init before any panel views exist,
// and switching languages in Preferences always relaunches the application.
static NSString *FolderWord() noexcept
{
    [[clang::no_destroy]] static NSString *const word =
        NSLocalizedString(@"__MODERNPRESENTATION_FOLDER_WORD",
                          "Folders dummy string when size is not available, for English is 'Folder'");
    return word;
}

static NSString *UpWord() noexcept
{
    [[clang::no_destroy]] static NSString *const word =
        NSLocalizedString(@"__MODERNPRESENTATION_UP_WORD", "Upper-level in directory, for English is 'Up'");
    return word;
}

static uint64_t ExtractSizeFromInfos(const VFSListingItem &_dirent, const data::ItemVolatileData &_vd)
{
    if( _dirent.IsDir() ) {
        if( _vd.is_size_calculated() )
            return _vd.size;
        else
            return _dirent.IsDotDot() ? g_NonCalculatedSizeForDotDot : g_NonCalculatedSizeForDir;
    }
    else {
        // a listing may not carry the sizes at all (e.g. a names-only enumeration) - then it's the
        // volatile data that has the calculated one, or nothing yet
        if( _dirent.HasSize() )
            return _dirent.Size();
        if( _vd.is_size_calculated() )
            return _vd.size;
        return g_InvalidSize;
    }
}

static NSString *SizeStringFromEncodedSize(uint64_t _sz, ByteCountFormatter::Type _format)
{
    if( _sz == g_InvalidSize )
        return @"";
    if( _sz == g_NonCalculatedSizeForDir )
        return FolderWord();
    if( _sz == g_NonCalculatedSizeForDotDot )
        return UpWord();

    return ByteCountFormatter::Instance().ToNSString(_sz, _format);
}

@implementation PanelListViewSizeView {
    NSString *m_String;
    base::CFPtr<CTLineRef> m_Line;
    double m_LineWidth;
    NSFont *m_BuiltFont;
    NSColor *m_BuiltColor;
    NSColor *m_BuiltBackgroundColor;
    NSString *m_BuiltString;
    uint64_t m_BuiltThemeGeneration;
    NSAppearanceName m_BuiltAppearanceName;
    uint64_t m_Size;
    ByteCountFormatter::Type m_SizeFormat;
    bool m_HasValidPresentation;
    __weak PanelListViewRowView *m_RowView;
}

- (id)initWithFrame:(NSRect)frameRect
{
    self = [super initWithFrame:frameRect];
    if( self ) {
        m_Size = g_InvalidSize;
        m_String = @"";
        m_LineWidth = 0.0;
        m_BuiltThemeGeneration = 0;
        m_SizeFormat = ByteCountFormatter::Adaptive6;
        m_HasValidPresentation = false;
    }
    return self;
}

- (BOOL)acceptsFirstMouse:(NSEvent *) [[maybe_unused]] _event
{
    /* really always??? */
    return true;
}

- (BOOL)shouldDelayWindowOrderingForEvent:[[maybe_unused]] _event
{
    /* really always??? */
    return true;
}

- (BOOL)isOpaque
{
    return true;
}

- (BOOL)wantsDefaultClipping
{
    return false;
}

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];
    m_RowView = nc::objc_cast<PanelListViewRowView>(self.superview);
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self setNeedsDisplay:true];
}

- (void)prepareForReuse
{
    [super prepareForReuse];
    m_Size = g_InvalidSize;
    m_String = @"";
    m_HasValidPresentation = false;
    m_BuiltColor = nil;
    m_BuiltBackgroundColor = nil;
    m_BuiltThemeGeneration = 0;
    m_BuiltAppearanceName = nil;
    m_RowView = nil;
}

- (void)drawRect:(NSRect) [[maybe_unused]] _rect
{
    if( PanelListViewRowView *const rv = m_RowView ?: nc::objc_cast<PanelListViewRowView>(self.superview) ) {
        if( NCPanelListView *const lv = rv.listView ) {
            const auto bounds = self.bounds;
            const auto geometry = lv.geometry;

            [rv.rowBackgroundColor set];
            NSRectFill(bounds);
            [PanelListViewTableView drawVerticalSeparatorForView:self];

            if( m_HasValidPresentation && m_Line ) {
                const CGFloat left_inset = static_cast<CGFloat>(nc::panel::PanelListViewGeometry::LeftInset());
                const CGFloat right_inset = static_cast<CGFloat>(nc::panel::PanelListViewGeometry::RightInset());
                const CGFloat clip_width = bounds.size.width - left_inset - right_inset;
                if( clip_width > 0.0 ) {
                    const CGContextRef context = NSGraphicsContext.currentContext.CGContext;
                    const CGFloat x = bounds.size.width - right_inset - static_cast<CGFloat>(m_LineWidth);
                    CGContextSaveGState(context);
                    CGContextClipToRect(context, CGRectMake(left_inset, 0.0, clip_width, bounds.size.height));
                    CGContextSetTextMatrix(context, CGAffineTransformIdentity);
                    CGContextSetFillColorWithColor(context, rv.rowSecondaryTextColor.CGColor);
                    CGContextSetTextDrawingMode(context, kCGTextFill);
                    CGContextSetTextPosition(context, x, geometry.TextBaseLine());
                    CTLineDraw(m_Line.get(), context);
                    CGContextRestoreGState(context);
                }
            }
        }
    }
}

- (void)setSizeWithItem:(const VFSListingItem &)_dirent andVD:(const data::ItemVolatileData &)_vd
{
    if( !_dirent )
        return;

    const auto new_sz = ExtractSizeFromInfos(_dirent, _vd);
    const auto format = CurrentFileSizeFormat();
    if( new_sz != m_Size || format != m_SizeFormat || !m_HasValidPresentation ) {
        m_Size = new_sz;
        m_SizeFormat = format;
        m_String = SizeStringFromEncodedSize(m_Size, m_SizeFormat);
    }
    [self buildPresentation];
}

- (void)buildPresentation
{
    PanelListViewRowView *const row_view = m_RowView ?: nc::objc_cast<PanelListViewRowView>(self.superview);
    if( !row_view )
        return;
    NSFont *const font = row_view.listView.font;
    if( !font )
        return;

    if( m_Size < g_NonCalculatedSizeForDir ) {
        const auto format = CurrentFileSizeFormat();
        if( format != m_SizeFormat ) {
            m_SizeFormat = format;
            m_String = SizeStringFromEncodedSize(m_Size, m_SizeFormat);
        }
    }

    NSString *const text = m_String ?: @"";
    const bool text_changed = (m_BuiltString != text) && ![m_BuiltString isEqualToString:text];
    const bool font_changed = (m_BuiltFont != font) && ![m_BuiltFont isEqual:font];
    const bool has_cached_line = (text.length == 0 && !m_Line) || (text.length > 0 && m_Line);
    const bool line_needs_rebuild = !has_cached_line || text_changed || font_changed;

    if( line_needs_rebuild ) {
        if( text.length > 0 ) {
            NSDictionary *const attrs = @{
                NSFontAttributeName: font,
                static_cast<NSString *>(kCTForegroundColorFromContextAttributeName): @YES,
            };
            NSAttributedString *const attr_str = [[NSAttributedString alloc] initWithString:text attributes:attrs];
            m_Line = base::CFPtr<CTLineRef>::adopt(
                CTLineCreateWithAttributedString(static_cast<CFAttributedStringRef>(attr_str)));
            m_LineWidth =
                m_Line ? std::max(0.0, CTLineGetTypographicBounds(m_Line.get(), nullptr, nullptr, nullptr)) : 0.0;
        }
        else {
            m_Line.reset();
            m_LineWidth = 0.0;
        }
        m_BuiltFont = font;
        m_BuiltString = text;
    }

    const auto theme = nc::CurrentTheme();
    const uint64_t theme_gen = theme ? theme->Generation() : 0;
    const NSAppearanceName appearance_name = self.effectiveAppearance.name;
    NSColor *const text_color = row_view.rowSecondaryTextColor;
    NSColor *const bg_color = row_view.rowBackgroundColor;
    const bool color_changed = (m_BuiltColor != text_color) && ![m_BuiltColor isEqual:text_color];
    const bool bg_changed = (m_BuiltBackgroundColor != bg_color) && ![m_BuiltBackgroundColor isEqual:bg_color];
    const bool theme_changed = (m_BuiltThemeGeneration != theme_gen);
    const bool appearance_changed =
        (m_BuiltAppearanceName != appearance_name) && ![m_BuiltAppearanceName isEqualToString:appearance_name];

    if( !m_HasValidPresentation || line_needs_rebuild || color_changed || bg_changed || theme_changed ||
        appearance_changed ) {
        m_BuiltColor = text_color;
        m_BuiltBackgroundColor = bg_color;
        m_BuiltThemeGeneration = theme_gen;
        m_BuiltAppearanceName = appearance_name;
        m_HasValidPresentation = true;
        [self setNeedsDisplay:true];
    }
}

- (NSMenu *)menuForEvent:(NSEvent *)_event
{
    // TODO: mb switch to defaultMenu with a delegate instead of these shenanigans?
    if( PanelListViewRowView *const rv = m_RowView ?: nc::objc_cast<PanelListViewRowView>(self.superview) )
        return [rv menuForEvent:_event];
    else
        return nil;
}

@end
