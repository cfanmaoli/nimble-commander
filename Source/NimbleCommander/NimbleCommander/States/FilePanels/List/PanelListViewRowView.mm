// Copyright (C) 2016-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <NimbleCommander/Core/Theming/Theme.h>
#include <Panel/UI/PanelViewPresentationItemsColoringFilter.h>
#include "../PanelView.h"
#include "PanelListView.h"
#include "PanelListViewNameView.h"
#include "PanelListViewSizeView.h"
#include "PanelListViewRowView.h"
#include <Utility/ObjCpp.h>

using namespace nc::panel;

@interface PanelListViewRowView ()

@property(nonatomic) bool dropTarget;
@property(nonatomic) bool highlighted;

@end

@implementation PanelListViewRowView {
    VFSListingItem m_Item;
    data::ItemVolatileData m_VD;
    data::QuickSearchHighlight m_QsHighlight;
    NSColor *m_RowColor;
    NSColor *m_TextColor;
    NSColor *m_TextSecondaryColor;
    NSColor *m_TagAccentColor;
    int m_ItemIndex;
    bool m_PanelActive;
    bool m_DropTarget;
    bool m_Highlighted;
}
@synthesize rowBackgroundColor = m_RowColor;
@synthesize rowTextColor = m_TextColor;
@synthesize rowSecondaryTextColor = m_TextSecondaryColor;
@synthesize tagAccentColor = m_TagAccentColor;
@synthesize itemIndex = m_ItemIndex;
@synthesize item = m_Item;
@synthesize listView;

- (id)initWithItem:(VFSListingItem)_item
{
    self = [super initWithFrame:NSRect()];
    if( self ) {
        m_PanelActive = false;
        m_DropTarget = false;
        m_Highlighted = false;
        m_Item = _item;
        m_ItemIndex = 0;
        m_RowColor = NSColor.whiteColor;
        m_TextColor = NSColor.blackColor;
        m_TextSecondaryColor = NSColor.blackColor;
        self.wantsLayer = YES;
        self.selected = false;
        [self updateColors];
        [self registerForDraggedTypes:PanelView.acceptedDragAndDropTypes];
    }
    return self;
}

- (void)setItemIndex:(int)itemIndex
{
    m_ItemIndex = itemIndex;
}

- (BOOL)isOpaque
{
    return true;
}

- (BOOL)wantsDefaultClipping
{
    return false;
}

- (void)setPanelActive:(bool)panelActive
{
    if( m_PanelActive != panelActive ) {
        m_PanelActive = panelActive;
        [self updateColors];
    }
}

- (void)setItem:(VFSListingItem)item
{
    if( m_Item != item ) {
        m_Item = item;
    }
}

- (bool)panelActive
{
    return m_PanelActive;
}

- (void)setVd:(data::ItemVolatileData)vd
{
    if( m_VD != vd ) {
        m_VD = vd;
        [self updateColors];
        [self.sizeView setSizeWithItem:m_Item andVD:m_VD];
        self.highlighted = vd.is_highlighted();
    }
}

- (data::ItemVolatileData)vd
{
    return m_VD;
}

- (void)syncIconSlot:(uint16_t)_slot
{
    m_VD.icon = _slot;
}

- (data::QuickSearchHighlight)qsHighlight
{
    return m_QsHighlight;
}

- (void)setQsHighlight:(data::QuickSearchHighlight)_qsHighlight
{
    if( m_QsHighlight != _qsHighlight ) {
        m_QsHighlight = _qsHighlight;
        [self.nameView buildPresentation];
    }
}

- (void)setSelected:(BOOL)selected
{
    if( selected != self.selected ) {
        [super setSelected:selected];
        [self updateColors];
    }
}

[[clang::no_destroy]] struct {
    uint64_t generation = 0;
    NSColor *focused_active_odd = nil;
    NSColor *focused_active_even = nil;
    NSColor *focused_inactive_odd = nil;
    NSColor *focused_inactive_even = nil;
    NSColor *selected_odd = nil;
    NSColor *selected_even = nil;
    NSColor *odd = nil;
    NSColor *even = nil;
} g_BackgroundColorsCache;

static NSColor *Blend(NSColor *_front, NSColor *_back)
{
    const auto alpha = _front.alphaComponent;
    if( alpha == 1. )
        return _front;
    if( alpha == 0. )
        return _back;

    const auto cs = NSColorSpace.genericRGBColorSpace;
    _front = [_front colorUsingColorSpace:cs];
    _back = [_back colorUsingColorSpace:cs];
    const auto r = (_front.redComponent * alpha) + (_back.redComponent * (1. - alpha));
    const auto g = (_front.greenComponent * alpha) + (_back.greenComponent * (1. - alpha));
    const auto b = (_front.blueComponent * alpha) + (_back.blueComponent * (1. - alpha));
    return [NSColor colorWithCalibratedRed:r green:g blue:b alpha:1.];
}

static void RebuildBackgroundColorsCache(const nc::Theme &_theme)
{
    auto &c = g_BackgroundColorsCache;
    c.generation = _theme.Generation();
    c.focused_active_odd = Blend(_theme.FilePanelsListFocusedActiveRowBackgroundColor(),
                                 _theme.FilePanelsListRegularOddRowBackgroundColor());
    c.focused_active_even = Blend(_theme.FilePanelsListFocusedActiveRowBackgroundColor(),
                                  _theme.FilePanelsListRegularEvenRowBackgroundColor());
    c.focused_inactive_odd = Blend(_theme.FilePanelsListFocusedInactiveRowBackgroundColor(),
                                   _theme.FilePanelsListRegularOddRowBackgroundColor());
    c.focused_inactive_even = Blend(_theme.FilePanelsListFocusedInactiveRowBackgroundColor(),
                                    _theme.FilePanelsListRegularEvenRowBackgroundColor());
    c.selected_odd =
        Blend(_theme.FilePanelsListSelectedRowBackgroundColor(), _theme.FilePanelsListRegularOddRowBackgroundColor());
    c.selected_even =
        Blend(_theme.FilePanelsListSelectedRowBackgroundColor(), _theme.FilePanelsListRegularEvenRowBackgroundColor());
    c.odd = _theme.FilePanelsListRegularOddRowBackgroundColor();
    c.even = _theme.FilePanelsListRegularEvenRowBackgroundColor();
}

static NSColor *FindBackgroundColor(bool _is_focused, bool _is_active, bool _is_selected, bool _is_odd)
{
    const auto &c = g_BackgroundColorsCache;
    if( const auto t = nc::CurrentTheme(); c.generation != t->Generation() ) {
        [t->Appearance() performAsCurrentDrawingAppearance:^{
          RebuildBackgroundColorsCache(*t);
        }];
    }

    if( _is_focused ) {
        if( _is_active ) {
            if( _is_odd )
                return c.focused_active_odd;
            else
                return c.focused_active_even;
        }
        else {
            if( _is_odd )
                return c.focused_inactive_odd;
            else
                return c.focused_inactive_even;
        }
    }
    else {
        if( _is_selected ) {
            if( _is_odd )
                return c.selected_odd;
            else
                return c.selected_even;
        }
        else {
            if( _is_odd )
                return c.odd;
            else
                return c.even;
        }
    }
}

namespace {

NSColor *BlendColor(NSColor *_base, NSColor *_overlay, CGFloat _alpha)
{
    NSColor *const base = [_base colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    NSColor *const overlay = [_overlay colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if( !base || !overlay )
        return _base;
    const CGFloat r = (overlay.redComponent * _alpha) + (base.redComponent * (1.0 - _alpha));
    const CGFloat g = (overlay.greenComponent * _alpha) + (base.greenComponent * (1.0 - _alpha));
    const CGFloat b = (overlay.blueComponent * _alpha) + (base.blueComponent * (1.0 - _alpha));
    const CGFloat a = (overlay.alphaComponent * _alpha) + (base.alphaComponent * (1.0 - _alpha));
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:a];
}

NSColor *TagAccentColorForBackground(NSColor *_bg)
{
    NSColor *const srgb = _bg ? [_bg colorUsingColorSpace:NSColorSpace.sRGBColorSpace] : nil;
    if( !srgb )
        return [NSColor colorWithWhite:1.0 alpha:0.88];
    const CGFloat luminance =
        (0.2126 * srgb.redComponent) + (0.7152 * srgb.greenComponent) + (0.0722 * srgb.blueComponent);
    return luminance > 0.65 ? [NSColor colorWithWhite:0.0 alpha:0.28] : [NSColor colorWithWhite:1.0 alpha:0.88];
}

} // namespace

- (NSColor *)findCurrentBackgroundColor
{
    NSColor *const base = FindBackgroundColor(self.selected, m_PanelActive, m_VD.is_selected(), m_ItemIndex % 2);
    if( m_DropTarget || m_Highlighted )
        return BlendColor(base, nc::CurrentTheme()->FilePanelsGeneralDropBorderColor(), 0.12);
    return base;
}

- (NSColor *)findCurrentTextColor
{
    if( !m_Item )
        return NSColor.blackColor;

    const auto theme = nc::CurrentTheme();
    const auto &rules = theme->FilePanelsItemsColoringRules();

    const auto focus = self.selected && m_PanelActive;
    for( const auto &i : rules )
        if( i.filter.Filter(m_Item, m_VD) )
            return focus ? i.focused : i.regular;

    return NSColor.blackColor;
}

- (NSColor *)findCurrentTagAccentColor
{
    if( m_Item && m_PanelActive && m_Item.HasTags() && (m_VD.is_selected() || self.selected) ) {
        return TagAccentColorForBackground(m_RowColor);
    }
    else {
        return nil;
    }
}

- (void)updateColors
{
    auto colors_has_changed = false;

    auto new_row_bg_color = [self findCurrentBackgroundColor];
    if( ![m_RowColor isEqual:new_row_bg_color] ) {
        m_RowColor = new_row_bg_color;
        colors_has_changed = true;
    }

    auto new_row_fg_color = [self findCurrentTextColor];
    if( new_row_fg_color != m_TextColor ) {
        m_TextColor = new_row_fg_color;

        if( const unsigned opacity = nc::CurrentTheme()->FilePanelsListSecondaryColumnsOpacity(); opacity < 100 )
            m_TextSecondaryColor = [m_TextColor colorWithAlphaComponent:static_cast<double>(opacity) / 100.];
        else
            m_TextSecondaryColor = m_TextColor;
        colors_has_changed = true;
    }

    auto new_accent_color = [self findCurrentTagAccentColor];
    if( new_accent_color != m_TagAccentColor ) {
        m_TagAccentColor = new_accent_color;
        colors_has_changed = true;
    }

    if( colors_has_changed ) {
        [self setNeedsDisplay:true];
        [self notifySubviewsToRebuildPresentation];
    }
}

- (void)notifyThemeChanged
{
    m_RowColor = [self findCurrentBackgroundColor];
    m_TextColor = [self findCurrentTextColor];
    if( const unsigned opacity = nc::CurrentTheme()->FilePanelsListSecondaryColumnsOpacity(); opacity < 100 )
        m_TextSecondaryColor = [m_TextColor colorWithAlphaComponent:static_cast<double>(opacity) / 100.];
    else
        m_TextSecondaryColor = m_TextColor;
    m_TagAccentColor = [self findCurrentTagAccentColor];
    [self setNeedsDisplay:true];
    [self notifySubviewsToRebuildPresentation];
}

- (BOOL)wantsUpdateLayer
{
    return YES;
}

- (void)updateLayer
{
    CALayer *const layer = self.layer;
    if( !layer )
        return;
    [self.effectiveAppearance performAsCurrentDrawingAppearance:^{
      layer.backgroundColor = self->m_RowColor.CGColor;
      if( self->m_DropTarget || self->m_Highlighted ) {
          layer.borderWidth = 1.5;
          layer.cornerRadius = 4.0;
          layer.borderColor = nc::CurrentTheme()->FilePanelsGeneralDropBorderColor().CGColor;
      }
      else {
          layer.borderWidth = 0.0;
          layer.cornerRadius = 0.0;
          layer.borderColor = nil;
      }
    }];
}

- (void)addSubview:(NSView *)view
{
    if( [view respondsToSelector:@selector(buildPresentation)] ) {
        [super addSubview:view];
    }
    else {
    }
}

- (void)addSubview:(NSView *) [[maybe_unused]] view
        positioned:(NSWindowOrderingMode) [[maybe_unused]] place
        relativeTo:(nullable NSView *) [[maybe_unused]] otherView
{
    /* Go away you NSTableView, I'll not accept your fake selection view as my child! */
}

- (void)display
{
}
- (void)displayIfNeeded
{
}
- (void)displayIfNeededIgnoringOpacity
{
}
- (void)displayRect:(NSRect) [[maybe_unused]] rect
{
}
- (void)displayIfNeededInRect:(NSRect) [[maybe_unused]] rect
{
}
- (void)displayRectIgnoringOpacity:(NSRect) [[maybe_unused]] rect
{
}
- (void)displayIfNeededInRectIgnoringOpacity:(NSRect) [[maybe_unused]] rect
{
}
- (void)displayRectIgnoringOpacity:(NSRect) [[maybe_unused]] rect
                         inContext:(NSGraphicsContext *) [[maybe_unused]] context
{
}

- (void)drawBackgroundInRect:(NSRect) [[maybe_unused]] dirtyRect
{
}

- (void)drawSelectionInRect:(NSRect) [[maybe_unused]] dirtyRect
{
}

- (void)drawSeparatorInRect:(NSRect) [[maybe_unused]] dirtyRect
{
}

- (void)drawDraggingDestinationFeedbackInRect:(NSRect) [[maybe_unused]] dirtyRect
{
}

- (void)viewDidMoveToSuperview
{
    if( self.superview )
        [self notifySubviewsToRebuildPresentation];
}

- (void)notifySubviewsToRebuildPresentation
{
    for( NSView *w in self.subviews ) {
        if( [w respondsToSelector:@selector(buildPresentation)] )
            [static_cast<id>(w) buildPresentation];
    }
}

- (void)didAddSubview:(NSView *)subview
{
    if( [subview respondsToSelector:@selector(buildPresentation)] )
        [static_cast<id>(subview) buildPresentation];
}

- (PanelListViewNameView *)nameView
{
    return nc::objc_cast<PanelListViewNameView>([self viewAtColumn:0]); // need to force index #0 somehow
}

- (PanelListViewSizeView *)sizeView
{
    for( NSView *child in self.subviews )
        if( auto v = nc::objc_cast<PanelListViewSizeView>(child) )
            return v;
    return nil;
}

- (BOOL)acceptsFirstMouse:(NSEvent *) [[maybe_unused]] theEvent
{
    /* really always??? */
    return true;
}

- (BOOL)shouldDelayWindowOrderingForEvent:(NSEvent *) [[maybe_unused]] theEvent
{
    /* really always??? */
    return true;
}

static bool g_RowReadyToDrag = false;
static void *g_MouseDownRow = nullptr;
static NSPoint g_LastMouseDownPos = {};

- (void)mouseDown:(NSEvent *)event
{
    const auto my_index = m_ItemIndex;
    if( my_index < 0 )
        return;

    [self.listView.panelView panelItem:my_index mouseDown:event];

    const auto lb_pressed = (NSEvent.pressedMouseButtons & 1) == 1;
    const auto local_point = [self convertPoint:event.locationInWindow fromView:nil];

    if( lb_pressed ) {
        g_RowReadyToDrag = true;
        g_MouseDownRow = (__bridge void *)self;
        g_LastMouseDownPos = local_point;
    }
}

- (void)mouseUp:(NSEvent *)event
{
    const auto my_index = m_ItemIndex;
    if( my_index < 0 )
        return;
    const int click_count = static_cast<int>(event.clickCount);
    // Handle double-or-four-etc clicks as double-click
    if( click_count == 2 || click_count == 4 || click_count == 6 || click_count == 8 )
        [self.listView.panelView panelItem:my_index dblClick:event];

    g_RowReadyToDrag = false;
    g_MouseDownRow = nullptr;
    g_LastMouseDownPos = {};
}

- (void)mouseDragged:(NSEvent *)event
{
    const auto max_drag_dist = 5.;
    if( g_RowReadyToDrag && g_MouseDownRow == (__bridge void *)self ) {
        const auto lp = [self convertPoint:event.locationInWindow fromView:nil];
        const auto dist = hypot(lp.x - g_LastMouseDownPos.x, lp.y - g_LastMouseDownPos.y);
        if( dist > max_drag_dist ) {
            const auto my_index = m_ItemIndex;
            if( my_index < 0 )
                return;

            [self.listView.panelView panelItem:my_index mouseDragged:event];
            g_RowReadyToDrag = false;
            g_MouseDownRow = nullptr;
            g_LastMouseDownPos = {};
        }
    }
}

- (NSMenu *)menuForEvent:(NSEvent *)_event
{
    const auto my_index = m_ItemIndex;
    if( my_index < 0 )
        return nil;

    return [self.listView.panelView panelItem:my_index menuForForEvent:_event];
}

- (bool)validateDropHitTest:(id<NSDraggingInfo>)sender
{
    const auto sv_position = [self.superview convertPoint:sender.draggingLocation fromView:nil];
    if( id v = [self hitTest:sv_position] )
        if( [v respondsToSelector:@selector(dragAndDropHitTest:)] ) {
            const auto v_position = [v convertPoint:sender.draggingLocation fromView:nil];
            return [v dragAndDropHitTest:v_position];
        }
    return true;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender
{
    const auto my_index = m_ItemIndex;
    if( my_index < 0 )
        return NSDragOperationNone;

    [self.listView.panelView panelDragHoverItemView:self containerView:self.superview];

    if( [self validateDropHitTest:sender] ) {
        const auto op = [self.listView.panelView panelItem:my_index operationForDragging:sender];
        if( op != NSDragOperationNone ) {
            self.dropTarget = true;
            [self.superview draggingExited:sender];
            return op;
        }
    }

    self.dropTarget = false;
    return [self.superview draggingEntered:sender];
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender
{
    return [self draggingEntered:sender];
}

- (void)draggingExited:(id<NSDraggingInfo>)sender
{
    if( self.dropTarget ) {
        self.dropTarget = false;
    }
    [self.listView.panelView panelDragExitView:self];
    [self.superview draggingExited:sender];
}

- (void)draggingEnded:(id<NSDraggingInfo>) [[maybe_unused]] sender
{
    self.dropTarget = false;
    [self.listView.panelView panelDragEnded];
}

- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>) [[maybe_unused]] sender
{
    // possibly add some checking stage here later
    return YES;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender
{
    const auto my_index = m_ItemIndex;
    if( my_index < 0 )
        return false;

    if( self.dropTarget && !self.listView.panelView.isDragFolderShieldActive ) {
        self.dropTarget = false;
        return [self.listView.panelView panelItem:my_index performDragOperation:sender];
    }
    else {
        self.dropTarget = false;
        return [self.superview performDragOperation:sender];
    }
}

- (bool)dropTarget
{
    return m_DropTarget;
}

- (void)setDropTarget:(bool)isDropTarget
{
    if( m_DropTarget != isDropTarget ) {
        m_DropTarget = isDropTarget;
        [self updateBorder];
    }
}

- (bool)highlighted
{
    return m_Highlighted;
}

- (void)setHighlighted:(bool)highlighted
{
    if( m_Highlighted != highlighted ) {
        m_Highlighted = highlighted;
        [self updateBorder];
    }
}

- (void)updateBorder
{
    [self updateColors];
    [self setNeedsDisplay:true];
}

@end
