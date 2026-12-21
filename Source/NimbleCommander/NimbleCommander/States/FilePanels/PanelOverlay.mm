// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "PanelOverlay.h"
#include "Views/FilePanelMainSplitView.h"
#include <Base/dispatch_cpp.h>

NSString *const NCPanelOverlayIdentifierQuickLook = @"quicklook";
NSString *const NCPanelOverlayIdentifierSystemOverview = @"system_overview";
NSString *const NCPanelOverlayIdentifierTerminal = @"terminal";
NSString *const NCPanelOverlayIdentifierFileCollector = @"file_collector";

static bool ProtectsSlotFromTransient(id<NCPanelOverlay> _overlay)
{
    return _overlay != nil && [_overlay respondsToSelector:@selector(overlayProtectsSlotFromTransientOverlays)] &&
           _overlay.overlayProtectsSlotFromTransientOverlays;
}

static bool SuspendsForTransient(id<NCPanelOverlay> _overlay)
{
    return _overlay != nil && [_overlay respondsToSelector:@selector(overlaySuspendsForTransientOverlays)] &&
           _overlay.overlaySuspendsForTransientOverlays;
}

@implementation NCPanelOverlayHost {
    __weak FilePanelMainSplitView *m_SplitView;
    id<NCPanelOverlay> m_ActiveOverlay;
    NCPanelOverlaySide m_OverlaySide;
    __weak PanelController *m_OwnerPanel;
    bool m_ActiveIsTransient;
    id<NCPanelOverlay> m_SuspendedOverlay;
    NCPanelOverlaySide m_SuspendedSide;
    __weak PanelController *m_SuspendedOwner;
    NSMutableDictionary<NSString *, id<NCPanelOverlay>> *m_CachedOverlays;
}

- (instancetype)initWithSplitView:(FilePanelMainSplitView *)_split_view
{
    self = [super init];
    if( self ) {
        m_SplitView = _split_view;
        m_OverlaySide = NCPanelOverlaySideRight;
        m_ActiveIsTransient = false;
        m_SuspendedSide = NCPanelOverlaySideRight;
        m_CachedOverlays = [NSMutableDictionary dictionary];
    }
    return self;
}

- (id<NCPanelOverlay>)activeOverlay
{
    return m_ActiveOverlay;
}

- (NSString *)activeOverlayIdentifier
{
    return m_ActiveOverlay.overlayIdentifier;
}

- (NCPanelOverlaySide)overlaySide
{
    return m_OverlaySide;
}

- (PanelController *)ownerPanel
{
    return m_OwnerPanel;
}

- (bool)hasActiveOverlay
{
    return m_ActiveOverlay != nil;
}

- (bool)hasFocusableOverlay
{
    return m_ActiveOverlay != nil && m_ActiveOverlay.overlayAcceptsFocus;
}

- (bool)allowsTransientOverlay
{
    return m_ActiveOverlay == nil || !ProtectsSlotFromTransient(m_ActiveOverlay) ||
           SuspendsForTransient(m_ActiveOverlay);
}

- (id<NCPanelOverlay>)overlayWithIdentifier:(NSString *)_identifier
{
    if( m_ActiveOverlay != nil && _identifier != nil &&
        [m_ActiveOverlay.overlayIdentifier isEqualToString:_identifier] )
        return m_ActiveOverlay;
    return nil;
}

- (id<NCPanelOverlay>)suspendedOverlayWithIdentifier:(NSString *)_identifier
{
    if( m_SuspendedOverlay != nil && _identifier != nil &&
        [m_SuspendedOverlay.overlayIdentifier isEqualToString:_identifier] )
        return m_SuspendedOverlay;
    return nil;
}

- (bool)isOverlayActiveOrSuspendedWithIdentifier:(NSString *)_identifier
{
    return [self overlayWithIdentifier:_identifier] != nil || [self suspendedOverlayWithIdentifier:_identifier] != nil;
}

- (id<NCPanelOverlay>)cachedOverlayForIdentifier:(NSString *)_identifier
{
    return _identifier != nil ? m_CachedOverlays[_identifier] : nil;
}

- (void)setCachedOverlay:(id<NCPanelOverlay>)_overlay forIdentifier:(NSString *)_identifier
{
    if( _identifier == nil )
        return;
    if( _overlay != nil )
        m_CachedOverlays[_identifier] = _overlay;
    else
        [m_CachedOverlays removeObjectForKey:_identifier];
}

- (void)removeCachedOverlayForIdentifier:(NSString *)_identifier
{
    if( _identifier != nil )
        [m_CachedOverlays removeObjectForKey:_identifier];
}

- (bool)showOverlay:(id<NCPanelOverlay>)_overlay
             onSide:(NCPanelOverlaySide)_side
              owner:(PanelController *)_owner
          transient:(bool)_transient
{
    dispatch_assert_main_queue();
    FilePanelMainSplitView *const split_view = m_SplitView;
    if( split_view == nil || _overlay == nil || _overlay.overlayView == nil )
        return false;

    if( m_ActiveOverlay == _overlay && m_OverlaySide == _side ) {
        if( !_transient ) {
            m_ActiveIsTransient = false;
            m_SuspendedOverlay = nil;
            m_SuspendedOwner = nil;
        }
        if( m_OwnerPanel != _owner ) {
            m_OwnerPanel = _owner;
            if( [_overlay respondsToSelector:@selector(overlayDidChangeOwner:)] )
                [_overlay overlayDidChangeOwner:_owner];
        }
        return true;
    }

    if( m_ActiveOverlay != nil ) {
        if( _transient && ProtectsSlotFromTransient(m_ActiveOverlay) && !SuspendsForTransient(m_ActiveOverlay) )
            return false;

        if( _transient && SuspendsForTransient(m_ActiveOverlay) ) {
            m_SuspendedOverlay = m_ActiveOverlay;
            m_SuspendedSide = m_OverlaySide;
            m_SuspendedOwner = m_OwnerPanel;
        }
        else if( !_transient ) {
            m_SuspendedOverlay = nil;
            m_SuspendedOwner = nil;
        }
        [self dismissActiveOverlayWithoutRestore];
    }
    else if( !_transient ) {
        m_SuspendedOverlay = nil;
        m_SuspendedOwner = nil;
    }

    if( _side == NCPanelOverlaySideLeft )
        split_view.leftOverlay = _overlay.overlayView;
    else
        split_view.rightOverlay = _overlay.overlayView;

    NSString *ratio_key = nil;
    if( [_overlay respondsToSelector:@selector(overlaySplitRatioKey)] )
        ratio_key = _overlay.overlaySplitRatioKey;

    if( ratio_key != nil && ratio_key.length > 0 ) {
        double frac = 0.5;
        if( [_overlay respondsToSelector:@selector(overlayDefaultWidthFraction)] )
            frac = _overlay.overlayDefaultWidthFraction;
        const double default_left_ratio = (_side == NCPanelOverlaySideLeft) ? frac : (1.0 - frac);
        NSString *const scoped_key =
            [NSString stringWithFormat:@"%@:%s", ratio_key, _side == NCPanelOverlaySideLeft ? "L" : "R"];
        [split_view setActiveRatioKey:scoped_key defaultRatio:default_left_ratio];
    }
    else {
        [split_view setActiveRatioKey:@"" defaultRatio:0.5];
    }

    m_ActiveOverlay = _overlay;
    m_OverlaySide = _side;
    m_OwnerPanel = _owner;
    m_ActiveIsTransient = _transient;

    if( [_overlay respondsToSelector:@selector(overlayDidAttachToOwner:onSide:)] )
        [_overlay overlayDidAttachToOwner:_owner onSide:_side];

    return true;
}

- (void)dismissActiveOverlayWithoutRestore
{
    dispatch_assert_main_queue();
    if( m_ActiveOverlay == nil )
        return;

    const id<NCPanelOverlay> prev = m_ActiveOverlay;
    const NCPanelOverlaySide prev_side = m_OverlaySide;
    m_ActiveOverlay = nil;
    m_OwnerPanel = nil;
    m_ActiveIsTransient = false;

    if( FilePanelMainSplitView *const split_view = m_SplitView ) {
        if( prev_side == NCPanelOverlaySideLeft )
            split_view.leftOverlay = nil;
        else
            split_view.rightOverlay = nil;
        [split_view setActiveRatioKey:@"" defaultRatio:0.5];
    }

    if( [prev respondsToSelector:@selector(overlayDidDetach)] )
        [prev overlayDidDetach];
}

- (void)dismissActiveOverlay
{
    dispatch_assert_main_queue();
    if( m_ActiveOverlay == nil )
        return;

    const bool should_restore = m_ActiveIsTransient && m_SuspendedOverlay != nil;
    id<NCPanelOverlay> restore_overlay = should_restore ? m_SuspendedOverlay : nil;
    const NCPanelOverlaySide restore_side = m_SuspendedSide;
    PanelController *const restore_owner = should_restore ? m_SuspendedOwner : nil;
    if( should_restore ) {
        m_SuspendedOverlay = nil;
        m_SuspendedOwner = nil;
    }

    [self dismissActiveOverlayWithoutRestore];

    if( restore_overlay != nil )
        [self showOverlay:restore_overlay onSide:restore_side owner:restore_owner transient:false];
}

- (void)dismissOverlayIfIdentifier:(NSString *)_identifier
{
    if( [self overlayWithIdentifier:_identifier] != nil )
        [self dismissActiveOverlay];
}

- (void)dismissOverlayOnSide:(NCPanelOverlaySide)_side
{
    if( m_ActiveOverlay != nil && m_OverlaySide == _side )
        [self dismissActiveOverlay];
}

- (void)dismissTransientOverlayForOwner:(PanelController *)_owner
{
    if( m_ActiveOverlay == nil || !m_ActiveIsTransient )
        return;
    if( _owner != nil && m_OwnerPanel != nil && m_OwnerPanel != _owner )
        return;
    if( ProtectsSlotFromTransient(m_ActiveOverlay) )
        return;
    [self dismissActiveOverlay];
}

- (void)handleTabSwitchToPanel:(PanelController *)_panel onSide:(NCPanelOverlaySide)_panel_side
{
    dispatch_assert_main_queue();
    if( m_ActiveOverlay == nil )
        return;

    if( _panel_side == m_OverlaySide ) {
        m_SuspendedOverlay = nil;
        m_SuspendedOwner = nil;
        [self dismissActiveOverlayWithoutRestore];
        return;
    }

    if( m_ActiveOverlay.overlayTabSwitchPolicy == NCPanelOverlayTabSwitchDismiss ) {
        if( m_ActiveIsTransient && m_SuspendedOverlay != nil &&
            m_SuspendedOverlay.overlayTabSwitchPolicy == NCPanelOverlayTabSwitchFollowOwner ) {
            m_SuspendedOwner = _panel;
        }
        [self dismissActiveOverlay];
        return;
    }

    if( m_OwnerPanel != _panel ) {
        m_OwnerPanel = _panel;
        if( [m_ActiveOverlay respondsToSelector:@selector(overlayDidChangeOwner:)] )
            [m_ActiveOverlay overlayDidChangeOwner:_panel];
    }
}

- (void)notifyOwnerDidChangeDirectory:(PanelController *)_panel
{
    if( m_ActiveOverlay != nil && m_OwnerPanel == _panel &&
        [m_ActiveOverlay respondsToSelector:@selector(overlayOwnerDidChangeDirectory:)] )
        [m_ActiveOverlay overlayOwnerDidChangeDirectory:_panel];
}

- (void)notifyOwnerDidChangeSelection:(PanelController *)_panel
{
    if( m_ActiveOverlay != nil && m_OwnerPanel == _panel &&
        [m_ActiveOverlay respondsToSelector:@selector(overlayOwnerDidChangeSelection:)] )
        [m_ActiveOverlay overlayOwnerDidChangeSelection:_panel];
}

- (void)teardownAllOverlays
{
    dispatch_assert_main_queue();
    NSMutableArray<id<NCPanelOverlay>> *const all = [NSMutableArray array];
    if( m_ActiveOverlay != nil )
        [all addObject:m_ActiveOverlay];
    if( m_SuspendedOverlay != nil && ![all containsObject:m_SuspendedOverlay] )
        [all addObject:m_SuspendedOverlay];
    for( id<NCPanelOverlay> cached in m_CachedOverlays.allValues )
        if( ![all containsObject:cached] )
            [all addObject:cached];

    m_SuspendedOverlay = nil;
    m_SuspendedOwner = nil;
    [self dismissActiveOverlayWithoutRestore];
    [m_CachedOverlays removeAllObjects];

    for( id<NCPanelOverlay> overlay in all )
        if( [overlay respondsToSelector:@selector(teardownOverlay)] )
            [overlay teardownOverlay];
}

@end
