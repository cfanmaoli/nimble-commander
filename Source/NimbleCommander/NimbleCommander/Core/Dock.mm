// Copyright (C) 2017-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Dock.h"
#include <algorithm>
#include <cmath>

@interface NCCoreDockProgressIndicator : NSProgressIndicator
@end

@interface NCCoreDockAdminBadgeView : NSView
- (instancetype)initWithTileSize:(NSSize)_tile_size;
@end

namespace nc::core {

static NSString *const g_AdminBadge = @"ADMIN";

Dock::Dock() : m_Tile{NSApplication.sharedApplication.dockTile}
{
    const auto tile_size = m_Tile.size;
    m_ContentView = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, tile_size.width, tile_size.height)];
    m_ContentView.image = NSApplication.sharedApplication.applicationIconImage;
    m_ContentView.imageScaling = NSImageScaleProportionallyUpOrDown;

    const auto ind_rect = NSMakeRect(0, 0, tile_size.width, 14);
    m_Indicator = [[NCCoreDockProgressIndicator alloc] initWithFrame:ind_rect];
    m_Indicator.style = NSProgressIndicatorStyleBar;
    m_Indicator.indeterminate = false;
    m_Indicator.minValue = 0;
    m_Indicator.maxValue = 1;
    m_Indicator.hidden = true;
    m_Indicator.wantsLayer = true;
    [m_ContentView addSubview:m_Indicator];

    m_AdminBadge = [[NCCoreDockAdminBadgeView alloc] initWithTileSize:tile_size];
    m_AdminBadge.hidden = true;
    [m_ContentView addSubview:m_AdminBadge];
}

Dock::~Dock() = default;

double Dock::Progress() const noexcept
{
    return m_Progress;
}

void Dock::SetProgress(double _value)
{
    if( _value == m_Progress )
        return;

    if( _value >= 0.0 && _value <= 1.0 ) {
        m_Indicator.doubleValue = _value;
        m_Indicator.hidden = false;
    }
    else {
        m_Indicator.hidden = true;
    }

    m_Progress = _value;
    UpdateTileContentView();
}

void Dock::SetAdminBadge(bool _value)
{
    if( m_Admin == _value )
        return;
    m_Admin = _value;
    UpdateBadge();
}

bool Dock::IsAdminBadgeSet() const noexcept
{
    return m_Admin;
}

void Dock::UpdateBadge()
{
    // Draw the ADMIN warning pill directly on the custom dock tile contentView rather than
    // relying on NSDockTile.badgeLabel, which macOS silently suppresses unless the app has been
    // granted Notification Center badge authorization.
    m_AdminBadge.hidden = !m_Admin;
    UpdateTileContentView();
}

void Dock::SetBaseIcon(NSImage *_icon)
{
    assert(_icon != nil);
    m_HasCustomBaseIcon = true;
    NSApplication.sharedApplication.applicationIconImage = _icon;
    m_ContentView.image = _icon;
    UpdateTileContentView();
}

void Dock::UpdateTileContentView()
{
    // Keep dockTile.contentView nil while idle so macOS renders the native AppIcon.icon
    // (including Tahoe Default/Dark/Clear/Tinted Liquid Glass appearances) without overriding it.
    const bool needs_overlay = m_Admin || !m_Indicator.hidden || m_HasCustomBaseIcon;
    if( needs_overlay ) {
        if( !m_HasCustomBaseIcon )
            m_ContentView.image = NSApplication.sharedApplication.applicationIconImage;
        if( m_Tile.contentView != m_ContentView )
            m_Tile.contentView = m_ContentView;
    }
    else if( m_Tile.contentView != nil ) {
        m_Tile.contentView = nil;
    }
    [m_Tile display];
}

} // namespace nc::core

@implementation NCCoreDockProgressIndicator

- (void)drawRect:(NSRect) [[maybe_unused]] _dirty_rect
{
    static auto back_color = [NSColor colorWithCalibratedRed:0.82 green:0.82 blue:0.82 alpha:1.0];
    static auto frame_color = [NSColor colorWithCalibratedRed:0.70 green:0.70 blue:0.70 alpha:1.0];
    static auto inner_color = [NSColor colorWithCalibratedRed:0.19 green:0.51 blue:0.98 alpha:1.0];

    const auto rc = NSMakeRect(
        self.bounds.origin.x - 0.5, self.bounds.origin.y - 0.5, self.bounds.size.width, self.bounds.size.height);
    const auto outer_rect = NSInsetRect(rc, 1.0, 1.0);
    const auto outer_radius = outer_rect.size.height / 2.0;
    NSBezierPath *bezier_path = [NSBezierPath bezierPathWithRoundedRect:outer_rect
                                                                xRadius:outer_radius
                                                                yRadius:outer_radius];
    [back_color set];
    [bezier_path fill];

    [frame_color set];
    [bezier_path setLineWidth:1.0];
    [bezier_path stroke];

    const auto clip_rect = NSInsetRect(outer_rect, 1.0, 1.0);
    const auto clip_radius = clip_rect.size.height / 2;
    bezier_path = [NSBezierPath bezierPathWithRoundedRect:clip_rect xRadius:clip_radius yRadius:clip_radius];
    [bezier_path setLineWidth:1.0];
    [bezier_path addClip];

    const auto inner_rect = NSMakeRect(clip_rect.origin.x,
                                       clip_rect.origin.y,
                                       std::floor(clip_rect.size.width * self.doubleValue),
                                       clip_rect.size.width);

    [inner_color set];
    NSRectFill(inner_rect);
}

@end

@implementation NCCoreDockAdminBadgeView

namespace {

constexpr CGFloat g_ShadowInset = 4.0;
constexpr CGFloat g_PillHeight = 32.0;
constexpr CGFloat g_HorizontalPadding = 11.0;

NSFont *AdminBadgeFont()
{
    return [NSFont boldSystemFontOfSize:19.0];
}

NSDictionary<NSAttributedStringKey, id> *AdminBadgeAttributes()
{
    return @{
        NSFontAttributeName: AdminBadgeFont(),
        NSForegroundColorAttributeName: NSColor.whiteColor,
    };
}

} // namespace

- (instancetype)initWithTileSize:(NSSize)_tile_size
{
    const NSSize text_size = [nc::core::g_AdminBadge sizeWithAttributes:AdminBadgeAttributes()];
    const CGFloat max_pill_width = std::max<CGFloat>(82.0, _tile_size.width - (g_ShadowInset * 2.0));
    const CGFloat pill_width =
        std::clamp<CGFloat>(std::ceil(text_size.width) + (g_HorizontalPadding * 2.0), 82.0, max_pill_width);
    const CGFloat view_width = pill_width + (g_ShadowInset * 2.0);
    const CGFloat view_height = g_PillHeight + (g_ShadowInset * 2.0);
    const NSRect frame =
        NSMakeRect(_tile_size.width - view_width, _tile_size.height - view_height - 2.0, view_width, view_height);
    return [super initWithFrame:frame];
}

- (void)drawRect:(NSRect) [[maybe_unused]] _dirty_rect
{
    const NSRect pill_rect = NSInsetRect(self.bounds, g_ShadowInset, g_ShadowInset);
    const CGFloat radius = pill_rect.size.height / 2.0;
    NSBezierPath *const pill_path = [NSBezierPath bezierPathWithRoundedRect:pill_rect xRadius:radius yRadius:radius];

    [NSGraphicsContext saveGraphicsState];
    NSShadow *const shadow = [[NSShadow alloc] init];
    shadow.shadowOffset = NSMakeSize(0.0, -2.0);
    shadow.shadowBlurRadius = 3.5;
    shadow.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.38];
    [shadow set];

    [[NSColor colorWithSRGBRed:1.0 green:0.231 blue:0.188 alpha:1.0] setFill];
    [pill_path fill];
    [NSGraphicsContext restoreGraphicsState];

    NSFont *const font = AdminBadgeFont();
    NSDictionary<NSAttributedStringKey, id> *const attrs = AdminBadgeAttributes();
    const NSSize text_size = [nc::core::g_AdminBadge sizeWithAttributes:attrs];
    const CGFloat text_x = pill_rect.origin.x + ((pill_rect.size.width - text_size.width) / 2.0);
    const CGFloat text_y = NSMidY(pill_rect) - (font.capHeight / 2.0) + font.descender;
    [nc::core::g_AdminBadge drawAtPoint:NSMakePoint(text_x, text_y) withAttributes:attrs];
}

@end
