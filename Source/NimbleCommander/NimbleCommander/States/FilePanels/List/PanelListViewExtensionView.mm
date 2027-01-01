// Copyright (C) 2021-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelListViewExtensionView.h"
#include "PanelListView.h"
#include "PanelListViewGeometry.h"
#include "PanelListViewRowView.h"
#include "PanelListViewTableView.h"
#include <Utility/ObjCpp.h>
#include <Base/CFPtr.h>
#include <cassert>

using namespace nc;

static NSParagraphStyle *const g_Style = [] {
    NSMutableParagraphStyle *const style = [NSMutableParagraphStyle new];
    style.alignment = NSTextAlignmentLeft;
    style.lineBreakMode = NSLineBreakByTruncatingTail;
    style.allowsDefaultTighteningForTruncation = false;
    return style;
}();

@implementation NCPanelListViewExtensionView {
    NSString *m_Extension;
    base::CFPtr<CTLineRef> m_Line;
    NSFont *m_BuiltFont;
    bool m_BuiltPresentationValid;
    __weak PanelListViewRowView *m_RowView;
}

- (id)initWithFrame:(NSRect) [[maybe_unused]] _frameRect
{
    self = [super initWithFrame:NSRect()];
    if( self ) {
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

- (void)prepareForReuse
{
    [super prepareForReuse];
    m_Extension = nil;
    m_Line.reset();
    m_BuiltFont = nil;
    m_BuiltPresentationValid = false;
    m_RowView = nil;
}

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];
    if( auto rv = nc::objc_cast<PanelListViewRowView>(self.superview) )
        m_RowView = rv;
}

- (void)setExtension:(NSString *)_extension
{
    const bool ext_changed = (m_Extension != _extension) && ![m_Extension isEqualToString:_extension];
    if( !ext_changed ) {
        PanelListViewRowView *const row_view = m_RowView ?: nc::objc_cast<PanelListViewRowView>(self.superview);
        if( !row_view )
            return;
        NSFont *const font = row_view.listView.font;
        if( m_BuiltPresentationValid && (m_Extension == nil || m_BuiltFont == font) )
            return;
    }
    else {
        m_Extension = _extension;
        m_BuiltPresentationValid = false;
    }
    [self buildPresentation];
}

- (void)buildPresentation
{
    PanelListViewRowView *const row_view = m_RowView ?: nc::objc_cast<PanelListViewRowView>(self.superview);
    if( !row_view )
        return;

    if( m_Extension != nil ) {
        NSFont *const font = row_view.listView.font;
        if( !m_BuiltPresentationValid || !m_Line || m_BuiltFont != font ) {
            NSDictionary *const attrs = @{
                NSFontAttributeName: font,
                static_cast<NSString *>(kCTForegroundColorFromContextAttributeName): @YES,
                NSParagraphStyleAttributeName: g_Style
            };
            auto attr_str = [[NSAttributedString alloc] initWithString:m_Extension attributes:attrs];
            m_Line = base::CFPtr<CTLineRef>::adopt(
                CTLineCreateWithAttributedString(static_cast<CFAttributedStringRef>(attr_str)));
            m_BuiltFont = font;
            m_BuiltPresentationValid = true;
        }
    }
    else {
        m_Line.reset();
        m_BuiltFont = nil;
        m_BuiltPresentationValid = true;
    }

    [self setNeedsDisplay:true];
}

- (void)drawRect:(NSRect) [[maybe_unused]] _rect
{
    if( auto rv = m_RowView ) {
        if( auto lv = rv.listView ) {
            [rv.rowBackgroundColor set];
            NSRectFill(self.bounds);
            [PanelListViewTableView drawVerticalSeparatorForView:self];

            if( m_Line ) {
                const auto geometry = lv.geometry;
                const auto context = NSGraphicsContext.currentContext.CGContext;
                CGContextSetFillColorWithColor(context, rv.rowSecondaryTextColor.CGColor);
                CGContextSetTextPosition(
                    context, nc::panel::PanelListViewGeometry::LeftInset(), geometry.TextBaseLine());
                CGContextSetTextDrawingMode(context, kCGTextFill);
                CTLineDraw(m_Line.get(), context);
            }
        }
    }
}

@end
