// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelListViewTagsView.h"
#include "PanelListView.h"
#include "PanelListViewGeometry.h"
#include "PanelListViewRowView.h"
#include "PanelListViewTableView.h"
#include <Base/CFPtr.h>
#include <CoreText/CoreText.h>
#include <NimbleCommander/Core/Theming/Theme.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <ranges>
#include <vector>

using namespace nc;

static CTLineRef EllipsisLineForFont(NSFont *_font)
{
    if( !_font )
        return nullptr;
    struct CacheEntry {
        NSFont *font = nil;
        nc::base::CFPtr<CTLineRef> line;
    };
    [[clang::no_destroy]] static CacheEntry cache[4];
    static size_t next_slot = 0;

    for( const auto &entry : cache ) {
        if( entry.font != nil && (entry.font == _font || [entry.font isEqual:_font]) )
            return entry.line.get();
    }

    NSDictionary *const attrs = @{
        NSFontAttributeName: _font,
        static_cast<NSString *>(kCTForegroundColorFromContextAttributeName): @YES,
    };
    NSAttributedString *const str = [[NSAttributedString alloc] initWithString:@"\u2026" attributes:attrs];
    auto line =
        nc::base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(static_cast<CFAttributedStringRef>(str)));
    const size_t slot = next_slot++ % std::size(cache);
    cache[slot].font = _font;
    cache[slot].line = std::move(line);
    return cache[slot].line.get();
}

@implementation NCPanelListViewTagsView {
    std::vector<utility::Tags::Tag> m_Tags;
    base::CFPtr<CTLineRef> m_BaseLine;
    double m_BaseLineWidth;
    base::CFPtr<CTLineRef> m_TruncatedLine;
    double m_TruncatedForWidth;
    NSFont *m_BuiltFont;
    NSColor *m_BuiltTextColor;
    NSColor *m_BuiltBackgroundColor;
    uint64_t m_BuiltThemeGeneration;
    NSAppearanceName m_BuiltAppearanceName;
    bool m_TagsDirty;
    bool m_BuiltPresentationValid;
    __weak PanelListViewRowView *m_RowView;
}

- (id)initWithFrame:(NSRect) [[maybe_unused]] _rc
{
    self = [super initWithFrame:NSRect()];
    if( self ) {
        m_BaseLineWidth = 0.0;
        m_TruncatedForWidth = -1.0;
        m_BuiltThemeGeneration = 0;
        m_TagsDirty = false;
        m_BuiltPresentationValid = false;
    }
    return self;
}

- (BOOL)isOpaque
{
    return true;
}

- (BOOL)wantsDefaultClipping
{
    return false;
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self setNeedsDisplay:true];
}

- (void)prepareForReuse
{
    [super prepareForReuse];
    m_Tags.clear();
    m_BaseLine.reset();
    m_BaseLineWidth = 0.0;
    m_TruncatedLine.reset();
    m_TruncatedForWidth = -1.0;
    m_BuiltFont = nil;
    m_BuiltTextColor = nil;
    m_BuiltBackgroundColor = nil;
    m_BuiltThemeGeneration = 0;
    m_BuiltAppearanceName = nil;
    m_TagsDirty = true;
    m_BuiltPresentationValid = false;
    m_RowView = nil;
}

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];
    m_RowView = nc::objc_cast<PanelListViewRowView>(self.superview);
}

- (void)setTags:(std::span<const nc::utility::Tags::Tag>)_tags
{
    if( !std::ranges::equal(m_Tags, _tags) ) {
        m_Tags.assign(_tags.begin(), _tags.end());
        m_TagsDirty = true;
        m_BuiltPresentationValid = false;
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

    const bool font_changed = (m_BuiltFont != font) && ![m_BuiltFont isEqual:font];
    const bool has_cached_line = (m_Tags.empty() && !m_BaseLine) || (!m_Tags.empty() && m_BaseLine);
    const bool line_needs_rebuild = m_TagsDirty || !has_cached_line || (!m_Tags.empty() && font_changed);

    if( line_needs_rebuild ) {
        if( !m_Tags.empty() ) {
            std::string text = m_Tags.front().Label();
            for( auto i = std::next(m_Tags.begin()), e = m_Tags.end(); i != e; ++i ) {
                text += ", ";
                text += i->Label();
            }

            NSDictionary *const attrs = @{
                NSFontAttributeName: font,
                static_cast<NSString *>(kCTForegroundColorFromContextAttributeName): @YES,
            };
            NSAttributedString *const attr_str =
                [[NSAttributedString alloc] initWithString:[NSString stringWithUTF8StdString:text] attributes:attrs];
            m_BaseLine = base::CFPtr<CTLineRef>::adopt(
                CTLineCreateWithAttributedString(static_cast<CFAttributedStringRef>(attr_str)));
            m_BaseLineWidth =
                m_BaseLine ? std::max(0.0, CTLineGetTypographicBounds(m_BaseLine.get(), nullptr, nullptr, nullptr))
                           : 0.0;
            m_BuiltFont = font;
        }
        else {
            m_BaseLine.reset();
            m_BaseLineWidth = 0.0;
            m_BuiltFont = nil;
        }
        m_TruncatedLine.reset();
        m_TruncatedForWidth = -1.0;
        m_TagsDirty = false;
    }

    const auto theme = nc::CurrentTheme();
    const uint64_t theme_gen = theme ? theme->Generation() : 0;
    const NSAppearanceName appearance_name = self.effectiveAppearance.name;
    NSColor *const text_color = row_view.rowSecondaryTextColor;
    NSColor *const bg_color = row_view.rowBackgroundColor;
    const bool color_changed = (m_BuiltTextColor != text_color) && ![m_BuiltTextColor isEqual:text_color];
    const bool bg_changed = (m_BuiltBackgroundColor != bg_color) && ![m_BuiltBackgroundColor isEqual:bg_color];
    const bool theme_changed = (m_BuiltThemeGeneration != theme_gen);
    const bool appearance_changed =
        (m_BuiltAppearanceName != appearance_name) && ![m_BuiltAppearanceName isEqualToString:appearance_name];

    if( !m_BuiltPresentationValid || line_needs_rebuild || color_changed || bg_changed || theme_changed ||
        appearance_changed ) {
        m_BuiltTextColor = text_color;
        m_BuiltBackgroundColor = bg_color;
        m_BuiltThemeGeneration = theme_gen;
        m_BuiltAppearanceName = appearance_name;
        m_BuiltPresentationValid = true;
        [self setNeedsDisplay:true];
    }
}

- (CTLineRef)lineToDrawForWidth:(CGFloat)_avail_width ellipsis:(CTLineRef)_ellipsis
{
    if( !m_BaseLine || _avail_width <= 0.0 )
        return nullptr;
    const double avail = static_cast<double>(_avail_width);
    if( m_BaseLineWidth <= avail )
        return m_BaseLine.get();
    if( m_TruncatedForWidth != avail ) {
        m_TruncatedLine = base::CFPtr<CTLineRef>::adopt(
            CTLineCreateTruncatedLine(m_BaseLine.get(), avail, kCTLineTruncationMiddle, _ellipsis));
        m_TruncatedForWidth = avail;
    }
    return m_TruncatedLine ? m_TruncatedLine.get() : _ellipsis;
}

- (void)drawRect:(NSRect) [[maybe_unused]] _rect
{
    if( PanelListViewRowView *const rv = m_RowView ?: nc::objc_cast<PanelListViewRowView>(self.superview) ) {
        if( NCPanelListView *const lv = rv.listView ) {
            const auto bounds = self.bounds;
            [rv.rowBackgroundColor set];
            NSRectFill(bounds);
            [PanelListViewTableView drawVerticalSeparatorForView:self];

            if( m_BaseLine ) {
                const CGFloat left_inset = static_cast<CGFloat>(nc::panel::PanelListViewGeometry::LeftInset());
                const CGFloat right_inset = static_cast<CGFloat>(nc::panel::PanelListViewGeometry::RightInset());
                const CGFloat avail_width = bounds.size.width - left_inset - right_inset;
                if( avail_width > 0.0 ) {
                    const CTLineRef ellipsis = EllipsisLineForFont(m_BuiltFont ?: lv.font);
                    if( const CTLineRef line = [self lineToDrawForWidth:avail_width ellipsis:ellipsis] ) {
                        const auto geometry = lv.geometry;
                        const CGContextRef context = NSGraphicsContext.currentContext.CGContext;
                        CGContextSaveGState(context);
                        CGContextClipToRect(context, CGRectMake(left_inset, 0.0, avail_width, bounds.size.height));
                        CGContextSetTextMatrix(context, CGAffineTransformIdentity);
                        CGContextSetFillColorWithColor(context, rv.rowSecondaryTextColor.CGColor);
                        CGContextSetTextDrawingMode(context, kCGTextFill);
                        CGContextSetTextPosition(context, left_inset, geometry.TextBaseLine());
                        CTLineDraw(line, context);
                        CGContextRestoreGState(context);
                    }
                }
            }
        }
    }
}

@end
