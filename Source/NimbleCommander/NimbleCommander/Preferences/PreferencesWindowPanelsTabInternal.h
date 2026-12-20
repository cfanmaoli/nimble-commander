// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include "PreferencesWindowPanelsTab.h"
#include "SettingsConfigBinder.h"
#include "SettingsModernUI.h"
#include <NimbleCommander/Bootstrap/AppServices.h>
#include <NimbleCommander/States/FilePanels/PanelViewLayoutSupport.h>
#include <Panel/UI/TagsPresentation.h>
#include <utility>

namespace nc::prefs::panels {

inline NSString *const g_LayoutColumnsDDType =
    @"com.magnumbytes.nc.pref.PreferencesWindowPanelsTabPrivateTableViewDataColumns";
inline NSString *const g_TagsDDType = @"com.magnumbytes.nc.pref.PreferencesWindowPanelsTabPrivateTableViewTagRows";

inline NSString *Loc(NSString *_key, [[maybe_unused]] const char *_comment)
{
    return NSLocalizedStringFromTable(_key, @"Preferences", _comment);
}

inline void AddTaggedItem(NSPopUpButton *_popup, NSString *_title, NSInteger _tag)
{
    [_popup addItemWithTitle:_title];
    _popup.lastItem.tag = _tag;
}

inline NSPopUpButton *MakePopUp(CGFloat _min_width)
{
    NSPopUpButton *const popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    popup.translatesAutoresizingMaskIntoConstraints = NO;
    [popup.widthAnchor constraintGreaterThanOrEqualToConstant:_min_width].active = YES;
    return popup;
}

inline NSTextField *MakeTextField(CGFloat _width, NSString *_placeholder)
{
    NSTextField *const tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
    tf.translatesAutoresizingMaskIntoConstraints = NO;
    tf.bezelStyle = NSTextFieldRoundedBezel;
    tf.usesSingleLineMode = YES;
    tf.placeholderString = _placeholder ?: @"";
    [tf.widthAnchor constraintEqualToConstant:_width].active = YES;
    return tf;
}

inline NSSegmentedControl *MakeIconScaleControl(id _target, SEL _action)
{
    NSSegmentedControl *const seg = [NSSegmentedControl segmentedControlWithLabels:@[
        Loc(@"None", "Panel layouts: no icons"),
        @"1×",
        @"2×",
    ]
                                                                      trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                            target:_target
                                                                            action:_action];
    seg.translatesAutoresizingMaskIntoConstraints = NO;
    return seg;
}

inline NSString *PanelListColumnTypeToString(nc::panel::PanelListViewColumns _c)
{
    using nc::panel::PanelListViewColumns;
    switch( _c ) {
        case PanelListViewColumns::Filename:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_NAME", "");
        case PanelListViewColumns::Extension:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_EXTENSION", "");
        case PanelListViewColumns::Size:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_SIZE", "");
        case PanelListViewColumns::DateCreated:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_DATE_CREATED", "");
        case PanelListViewColumns::DateAdded:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_DATE_ADDED", "");
        case PanelListViewColumns::DateModified:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_DATE_MODIFIED", "");
        case PanelListViewColumns::DateAccessed:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_DATE_ACCESSED", "");
        case PanelListViewColumns::Tags:
            return NSLocalizedString(@"__PANELVIEW_LIST_COLUMN_TITLE_TAGS", "");
        default:
            return @"";
    }
}

inline NSMenu *BuildTagColorMenu()
{
    using Color = nc::utility::Tags::Color;
    using nc::panel::TagsMenuDisplay;
    [[clang::no_destroy]] static const std::pair<Color, NSString *> items[] = {
        {Color::None, NSLocalizedString(@"No Colour", "")},
        {Color::Red, NSLocalizedString(@"Red", "")},
        {Color::Orange, NSLocalizedString(@"Orange", "")},
        {Color::Yellow, NSLocalizedString(@"Yellow", "")},
        {Color::Green, NSLocalizedString(@"Green", "")},
        {Color::Blue, NSLocalizedString(@"Blue", "")},
        {Color::Purple, NSLocalizedString(@"Purple", "")},
        {Color::Gray, NSLocalizedString(@"Gray", "")}};
    NSMenu *const menu = [[NSMenu alloc] init];
    for( const auto &item : items ) {
        NSMenuItem *const it = [[NSMenuItem alloc] initWithTitle:item.second action:nil keyEquivalent:@""];
        it.image = TagsMenuDisplay::Images().at(std::to_underlying(item.first));
        it.tag = std::to_underlying(item.first);
        [menu addItem:it];
    }
    return menu;
}

} // namespace nc::prefs::panels

@interface NCSettingsPanelsBehaviourController : NSViewController <PreferencesViewControllerProtocol>
- (instancetype)initWithServices:(const nc::AppServices &)_services;
@end

@interface NCSettingsPanelsLayoutsController : NSViewController <PreferencesViewControllerProtocol,
                                                                 NSTableViewDataSource,
                                                                 NSTableViewDelegate,
                                                                 NSTextFieldDelegate>
- (instancetype)initWithServices:(const nc::AppServices &)_services;
@end

@interface NCSettingsPanelsPresentationController : NSViewController <PreferencesViewControllerProtocol>
- (instancetype)initWithServices:(const nc::AppServices &)_services;
@end

@interface NCSettingsPanelsQuickSearchController : NSViewController <PreferencesViewControllerProtocol>
- (instancetype)initWithServices:(const nc::AppServices &)_services;
@end

@interface NCSettingsPanelsTagsController : NSViewController <PreferencesViewControllerProtocol,
                                                              NSTableViewDataSource,
                                                              NSTableViewDelegate,
                                                              NSTextFieldDelegate>
- (instancetype)initWithServices:(const nc::AppServices &)_services;
@end
