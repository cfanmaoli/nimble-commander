// Copyright (C) 2017-2023 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PoolView.h"

@implementation NCOpsPoolView {
    bool m_Active;
}

@synthesize active = m_Active;

- (void)setActive:(bool)_active
{
    if( m_Active == _active )
        return;
    m_Active = _active;
    [self setNeedsDisplay:true];
}

- (void)drawRect:(NSRect) [[maybe_unused]] dirtyRect
{
    if( !m_Active )
        return;

    const NSRect pill_rect = NSInsetRect(self.bounds, 2.0, 4.0);
    NSBezierPath *const path = [NSBezierPath bezierPathWithRoundedRect:pill_rect xRadius:7.0 yRadius:7.0];
    [[NSColor.labelColor colorWithAlphaComponent:self.window.isMainWindow ? 0.07 : 0.04] setFill];
    [path fill];
    [[NSColor.labelColor colorWithAlphaComponent:self.window.isMainWindow ? 0.14 : 0.08] setStroke];
    path.lineWidth = 1.0;
    [path stroke];
}

- (void)viewWillMoveToWindow:(NSWindow *)_wnd
{
    if( _wnd ) {
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(windowStatusDidChange)
                                                   name:NSWindowDidBecomeMainNotification
                                                 object:_wnd];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(windowStatusDidChange)
                                                   name:NSWindowDidResignMainNotification
                                                 object:_wnd];
    }
    else {
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidBecomeMainNotification object:nil];
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidResignMainNotification object:nil];
    }
}

- (void)windowStatusDidChange
{
    [self setNeedsDisplay:true];
}

@end
