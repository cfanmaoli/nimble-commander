// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once
#include <Utility/SheetController.h>
#include <Panel/UI/PanelViewPresentationItemsColoringFilter.h>

@interface PreferencesWindowPanelsTabColoringFilterSheet : SheetController

- (instancetype)initWithFilter:(nc::panel::PresentationItemsColoringFilter)_filter;

@property(nonatomic, readonly) nc::panel::PresentationItemsColoringFilter filter;

@end
