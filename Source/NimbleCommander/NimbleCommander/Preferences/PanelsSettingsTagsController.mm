// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowPanelsTabInternal.h"
#include <Base/dispatch_cpp.h>
#include <CUI/Alert.h>
#include <Config/Config.h>
#include <Panel/TagsStorage.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <fmt/format.h>
#include <fmt/ranges.h>
#include <ranges>

using namespace nc::panel;
using namespace nc::prefs::panels;

@implementation NCSettingsPanelsTagsController {
    const nc::AppServices *m_Services;
    TagsStorage *m_TagsStorage;
    std::vector<nc::utility::Tags::Tag> m_Tags;
    dispatch_queue m_TagOperationsQue;
    NCSettingsBindBag *m_Bindings;
    bool m_TagsEnabled;

    NCSettingsFormView *m_FormView;
    NSTableView *m_TagsTable;
    NSTextField *m_EmptyTagsLabel;
    NSSegmentedControl *m_PlusMinus;
    NSMenu *m_AdditionalMenu;
}

- (instancetype)initWithServices:(const nc::AppServices &)_services
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_Services = &_services;
        m_TagsStorage = &_services.tags_storage;
        m_Tags = m_TagsStorage->Get();
        m_TagsEnabled = true;
    }
    return self;
}

- (void)dealloc
{
    [m_Bindings unbindAll];
}

- (NSString *)identifier
{
    return @"PanelsTags";
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.panels"];
}

- (NSString *)toolbarItemLabel
{
    return Loc(@"Tags", "Panels preferences: Tags page title");
}

- (void)loadView
{
    m_Bindings = [[NCSettingsBindBag alloc] initWithConfig:m_Services->global_config];
    m_FormView = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Section 1: Enable switch
    NSSwitch *const enable_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    NCSettingsCard *const enable_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [enable_card addRow:[NCSettingsRow rowWithTitle:Loc(@"Enable Tags", "Panels preferences: enable Finder tags")
                                           subtitle:nil
                                       trailingView:enable_switch]];
    [m_FormView addSectionWithTitle:Loc(@"Finder Tags", "Panels preferences: Finder tags section")
                               card:enable_card
                             footer:nil];

    // Section 2: Tags table + +/-/... action bar
    m_TagsTable = [[NSTableView alloc] initWithFrame:NSZeroRect];
    m_TagsTable.headerView = nil;
    m_TagsTable.allowsEmptySelection = YES;
    m_TagsTable.allowsMultipleSelection = NO;
    m_TagsTable.rowHeight = 26.0;
    m_TagsTable.dataSource = self;
    m_TagsTable.delegate = self;
    [m_TagsTable registerForDraggedTypes:@[g_TagsDDType]];

    NSTableColumn *const color_col = [[NSTableColumn alloc] initWithIdentifier:@"color"];
    color_col.width = 48.0;
    color_col.minWidth = 48.0;
    color_col.maxWidth = 48.0;
    [m_TagsTable addTableColumn:color_col];

    NSTableColumn *const label_col = [[NSTableColumn alloc] initWithIdentifier:@"label"];
    label_col.resizingMask = NSTableColumnAutoresizingMask;
    [m_TagsTable addTableColumn:label_col];

    NCSettingsTableScrollView *const scroll = [[NCSettingsTableScrollView alloc] initWithDocumentView:m_TagsTable];

    NSLayoutConstraint *const table_height = [scroll.heightAnchor constraintEqualToConstant:260.0];
    table_height.active = YES;

    NSImage *const plus_img = [NSImage imageWithSystemSymbolName:@"plus" accessibilityDescription:@"Add"]
                                  ?: [NSImage imageNamed:NSImageNameAddTemplate];
    NSImage *const minus_img = [NSImage imageWithSystemSymbolName:@"minus" accessibilityDescription:@"Remove"]
                                   ?: [NSImage imageNamed:NSImageNameRemoveTemplate];
    NSImage *const more_img = [NSImage imageWithSystemSymbolName:@"ellipsis" accessibilityDescription:@"More"]
                                  ?: [NSImage imageNamed:NSImageNameActionTemplate];

    m_PlusMinus = [NSSegmentedControl segmentedControlWithImages:@[plus_img, minus_img, more_img]
                                                    trackingMode:NSSegmentSwitchTrackingMomentary
                                                          target:self
                                                          action:@selector(onTagPlusMinusClicked:)];
    m_PlusMinus.translatesAutoresizingMaskIntoConstraints = NO;
    m_PlusMinus.segmentStyle = NSSegmentStyleSmallSquare;
    [m_PlusMinus setWidth:28.0 forSegment:0];
    [m_PlusMinus setWidth:28.0 forSegment:1];
    [m_PlusMinus setWidth:28.0 forSegment:2];

    m_AdditionalMenu = [[NSMenu alloc] init];
    NSMenuItem *const search_item =
        [[NSMenuItem alloc] initWithTitle:Loc(@"Search for new tags…", "Panels preferences: search for new tags")
                                   action:@selector(onSearchForNewTags:)
                            keyEquivalent:@""];
    search_item.target = self;
    [m_AdditionalMenu addItem:search_item];

    m_EmptyTagsLabel = [NSTextField labelWithString:Loc(@"No Tags", "Panels preferences: empty tags state")];
    m_EmptyTagsLabel.translatesAutoresizingMaskIntoConstraints = NO;
    m_EmptyTagsLabel.font = [NSFont systemFontOfSize:13.];
    m_EmptyTagsLabel.textColor = NSColor.secondaryLabelColor;
    m_EmptyTagsLabel.alignment = NSTextAlignmentCenter;
    m_EmptyTagsLabel.identifier = @"NCSettingsEmptyStateLabel";
    m_EmptyTagsLabel.hidden = !m_Tags.empty();

    NSView *const table_container = [[NSView alloc] initWithFrame:NSZeroRect];
    table_container.translatesAutoresizingMaskIntoConstraints = NO;
    [table_container addSubview:scroll];
    [table_container addSubview:m_EmptyTagsLabel];
    [table_container addSubview:m_PlusMinus];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:table_container.topAnchor constant:12.0],
        [scroll.leadingAnchor constraintEqualToAnchor:table_container.leadingAnchor constant:14.0],
        [scroll.trailingAnchor constraintEqualToAnchor:table_container.trailingAnchor constant:-14.0],

        [m_EmptyTagsLabel.centerXAnchor constraintEqualToAnchor:scroll.centerXAnchor],
        [m_EmptyTagsLabel.centerYAnchor constraintEqualToAnchor:scroll.centerYAnchor],

        [m_PlusMinus.topAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:8.0],
        [m_PlusMinus.leadingAnchor constraintEqualToAnchor:scroll.leadingAnchor],
        [m_PlusMinus.bottomAnchor constraintEqualToAnchor:table_container.bottomAnchor constant:-12.0],
    ]];

    NCSettingsCard *const table_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [table_card addRow:table_container];

    [m_FormView addSectionWithTitle:Loc(@"Tags", "Panels preferences: tags list section") card:table_card footer:nil];
    [m_FormView setFlexibleHeightConstraint:table_height minimumHeight:240.0];

    __weak NCSettingsPanelsTagsController *weak_self = self;
    [m_Bindings bindSwitch:enable_switch
                 toBoolKey:"filePanel.FinderTags.enable"
                  onChange:[weak_self](bool _enabled) {
                      if( NCSettingsPanelsTagsController *const me = weak_self )
                          [me applyTagsEnabled:_enabled];
                  }];

    self.view = m_FormView;
}

- (void)applyTagsEnabled:(bool)_enabled
{
    m_TagsEnabled = _enabled;
    m_TagsTable.enabled = _enabled;
    m_PlusMinus.enabled = _enabled;
    [m_TagsTable reloadData];
}

// MARK: - NSTableViewDataSource / Delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *) [[maybe_unused]] _table
{
    m_EmptyTagsLabel.hidden = !m_Tags.empty();
    return static_cast<NSInteger>(m_Tags.size());
}

- (NSView *)tableView:(NSTableView *) [[maybe_unused]] _table
    viewForTableColumn:(NSTableColumn *)_column
                   row:(NSInteger)_row
{
    if( _row < 0 || static_cast<size_t>(_row) >= m_Tags.size() )
        return nil;
    const auto &tag = m_Tags[static_cast<size_t>(_row)];
    if( [_column.identifier isEqualToString:@"color"] ) {
        NSPopUpButton *const but = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 0, 44, 22) pullsDown:NO];
        but.imagePosition = NSImageOnly;
        but.bordered = NO;
        but.menu = BuildTagColorMenu();
        [but selectItemWithTag:std::to_underlying(tag.Color())];
        but.target = self;
        but.action = @selector(onTagsTableColorChanged:);
        but.enabled = m_TagsEnabled;
        return but;
    }
    if( [_column.identifier isEqualToString:@"label"] ) {
        NSTextField *const tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
        tf.stringValue = [NSString stringWithUTF8StdString:tag.Label()];
        tf.bordered = NO;
        tf.editable = YES;
        tf.drawsBackground = NO;
        tf.usesSingleLineMode = YES;
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        tf.delegate = self;
        tf.enabled = m_TagsEnabled;
        NSTableCellView *const cv = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        [cv addSubview:tf];
        cv.textField = tf;
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cv.leadingAnchor constant:4.0],
            [tf.trailingAnchor constraintEqualToAnchor:cv.trailingAnchor constant:-4.0],
            [tf.centerYAnchor constraintEqualToAnchor:cv.centerYAnchor],
        ]];
        return cv;
    }
    return nil;
}

- (NSDragOperation)tableView:(NSTableView *) [[maybe_unused]] _table
                validateDrop:(id<NSDraggingInfo>) [[maybe_unused]] _info
                 proposedRow:(NSInteger) [[maybe_unused]] _row
       proposedDropOperation:(NSTableViewDropOperation)_operation
{
    return _operation == NSTableViewDropOn ? NSDragOperationNone : NSDragOperationMove;
}

- (nullable id<NSPasteboardWriting>)tableView:(NSTableView *) [[maybe_unused]] _table
                       pasteboardWriterForRow:(NSInteger)_row
{
    NSData *const data = [NSKeyedArchiver archivedDataWithRootObject:@(_row) requiringSecureCoding:YES error:nil];
    NSPasteboardItem *const pb = [[NSPasteboardItem alloc] init];
    [pb setData:data forType:g_TagsDDType];
    return pb;
}

- (BOOL)tableView:(NSTableView *) [[maybe_unused]] _table
       acceptDrop:(id<NSDraggingInfo>)_info
              row:(NSInteger)_drag_to
    dropOperation:(NSTableViewDropOperation) [[maybe_unused]] _operation
{
    NSData *const data = [_info.draggingPasteboard dataForType:g_TagsDDType];
    NSNumber *const ind = [NSKeyedUnarchiver unarchivedObjectOfClass:NSNumber.class fromData:data error:nil];
    if( ind == nil )
        return NO;
    const NSInteger drag_from = ind.integerValue;
    if( _drag_to == drag_from || _drag_to == drag_from + 1 )
        return NO;
    if( drag_from < 0 || static_cast<size_t>(drag_from) >= m_Tags.size() )
        return NO;

    auto begin = m_Tags.begin();
    if( drag_from < _drag_to )
        std::rotate(begin + drag_from, begin + drag_from + 1, begin + _drag_to);
    else
        std::rotate(begin + _drag_to, begin + drag_from, begin + drag_from + 1);
    [m_TagsTable reloadData];
    m_TagsStorage->Set(m_Tags);
    return YES;
}

- (void)onTagsTableColorChanged:(id)_sender
{
    NSPopUpButton *const but = nc::objc_cast<NSPopUpButton>(_sender);
    if( !but )
        return;
    const long row = [m_TagsTable rowForView:but];
    if( row < 0 || static_cast<size_t>(row) >= m_Tags.size() )
        return;

    const long selected_color = std::clamp(but.selectedTag, 0L, 7L);
    const nc::utility::Tags::Tag old_tag = m_Tags[static_cast<size_t>(row)];
    const nc::utility::Tags::Tag new_tag{&old_tag.Label(), static_cast<nc::utility::Tags::Color>(selected_color)};
    if( old_tag == new_tag )
        return;

    m_Tags[static_cast<size_t>(row)] = new_tag;
    m_TagsStorage->Set(m_Tags);
    m_TagOperationsQue.async(
        [new_tag] { nc::utility::Tags::ChangeColorOfAllItemsWithTag(new_tag.Label(), new_tag.Color()); });
}

- (void)controlTextDidEndEditing:(NSNotification *)_notification
{
    NSTextField *const tf = nc::objc_cast<NSTextField>(_notification.object);
    if( !tf || !tf.stringValue )
        return;

    if( const long row = [m_TagsTable rowForView:tf]; row >= 0 && static_cast<size_t>(row) < m_Tags.size() ) {
        const nc::utility::Tags::Tag old_tag = m_Tags[static_cast<size_t>(row)];

        NSString *const value = tf.stringValue;
        if( value.length == 0 || value.length > 255 ) {
            tf.stringValue = [NSString stringWithUTF8StdString:old_tag.Label()];
            return;
        }

        const std::string new_label = value.UTF8String;
        if( old_tag.Label() == new_label )
            return;

        if( std::ranges::find_if(m_Tags, [&](const auto &_tag) { return _tag.Label() == new_label; }) !=
            m_Tags.end() ) {
            NSString *const fmt_str =
                NSLocalizedString(@"The name “%@” is already taken.\nPlease choose a different name.",
                                  "Alert shown when a user tries to enter a tag label that is already in use");
            NCAlert *const alert = [[NCAlert alloc] init];
            alert.messageText = [NSString localizedStringWithFormat:fmt_str, value];
            alert.alertStyle = NSAlertStyleCritical;
            [alert beginSheetModalForWindow:m_TagsTable.window
                          completionHandler:^([[maybe_unused]] NSModalResponse){
                          }];
            tf.stringValue = [NSString stringWithUTF8StdString:old_tag.Label()];
            return;
        }

        const nc::utility::Tags::Tag new_tag{nc::utility::Tags::Tag::Internalize(new_label), old_tag.Color()};
        m_Tags[static_cast<size_t>(row)] = new_tag;
        m_TagsStorage->Set(m_Tags);
        m_TagOperationsQue.async(
            [old_tag, new_tag] { nc::utility::Tags::ChangeLabelOfAllItemsWithTag(old_tag.Label(), new_tag.Label()); });
    }
}

- (std::string)findNextTagLabel
{
    const std::string base = NSLocalizedString(@"Untitled", "Name of a newly created tag").UTF8String;
    for( int i = 1;; ++i ) {
        const std::string label = i == 1 ? base : fmt::format("{} {}", base, i);
        if( std::ranges::none_of(m_Tags, [&](const auto &_tag) { return _tag.Label() == label; }) )
            return label;
    }
}

- (void)onTagPlusMinusClicked:(id)_sender
{
    using nc::utility::Tags;
    if( _sender != m_PlusMinus )
        return;

    const auto segment = m_PlusMinus.selectedSegment;
    if( segment == 0 ) {
        const std::string new_label = [self findNextTagLabel];
        const Tags::Tag new_tag{Tags::Tag::Internalize(new_label), Tags::Color::None};
        m_Tags.insert(m_Tags.begin(), new_tag);
        m_TagsStorage->Set(m_Tags);
        [m_TagsTable reloadData];
        [m_TagsTable scrollRowToVisible:0];
        if( NSTableRowView *const row = [m_TagsTable rowViewAtRow:0 makeIfNecessary:YES] ) {
            if( NSTableCellView *const cell = nc::objc_cast<NSTableCellView>([row viewAtColumn:1]) ) {
                if( NSTextField *const tf = cell.textField ) {
                    [m_TagsTable.window makeFirstResponder:tf];
                    [tf selectText:nil];
                }
            }
        }
    }
    else if( segment == 1 ) {
        const long row = m_TagsTable.selectedRow;
        if( row < 0 || static_cast<size_t>(row) >= m_Tags.size() )
            return;

        const nc::utility::Tags::Tag tag = m_Tags[static_cast<size_t>(row)];
        NCAlert *const alert = [[NCAlert alloc] init];
        NSString *const fmt_str =
            NSLocalizedString(@"Do you want to delete tag “%@”?", "Alert shown when a user removes a tag");
        alert.messageText =
            [NSString localizedStringWithFormat:fmt_str, [NSString stringWithUTF8StdString:tag.Label()]];
        alert.informativeText =
            NSLocalizedString(@"You can’t undo this action.", "Alert shown when a user removes a tag - message");
        [alert addButtonWithTitle:NSLocalizedString(@"Delete Tag", "")];
        [alert addButtonWithTitle:NSLocalizedString(@"Cancel", "")];
        [alert.buttons objectAtIndex:0].keyEquivalent = @"";
        alert.alertStyle = NSAlertStyleCritical;
        [alert beginSheetModalForWindow:m_TagsTable.window
                      completionHandler:^(NSModalResponse _resp) {
                        if( _resp != NSAlertFirstButtonReturn )
                            return;
                        if( static_cast<size_t>(row) >= self->m_Tags.size() )
                            return;
                        self->m_Tags.erase(std::next(self->m_Tags.begin(), row));
                        self->m_TagsStorage->Set(self->m_Tags);
                        [self->m_TagsTable reloadData];
                        self->m_TagOperationsQue.async([tag] { Tags::RemoveTagFromAllItems(tag.Label()); });
                      }];
    }
    else if( segment == 2 ) {
        const NSRect b = m_PlusMinus.bounds;
        const NSPoint origin = NSMakePoint(b.size.width - [m_PlusMinus widthForSegment:2] - 3.0, b.size.height + 3.0);
        [m_AdditionalMenu popUpMenuPositioningItem:nil atLocation:origin inView:m_PlusMinus];
    }
}

- (void)onSearchForNewTags:(id) [[maybe_unused]] _sender
{
    __weak NCSettingsPanelsTagsController *weak_self = self;
    m_TagOperationsQue.async([weak_self] {
        if( weak_self ) {
            auto all_tags = nc::utility::Tags::GatherAllItemsTags();
            dispatch_to_main_queue([all_tags = std::move(all_tags), weak_self] {
                if( NCSettingsPanelsTagsController *const me = weak_self )
                    [me acceptFSTags:all_tags];
            });
        }
    });
}

- (void)acceptFSTags:(const std::vector<nc::utility::Tags::Tag> &)_tags
{
    using nc::utility::Tags;
    std::vector<Tags::Tag> added;
    for( const auto &fs_tag : _tags ) {
        if( std::ranges::none_of(m_Tags, [&](const auto &_tag) { return _tag.Label() == fs_tag.Label(); }) ) {
            m_Tags.push_back(fs_tag);
            added.push_back(fs_tag);
        }
    }

    if( added.empty() ) {
        NCAlert *const alert = [[NCAlert alloc] init];
        alert.messageText = NSLocalizedString(@"No new tags were found.",
                                              "Information shown when no new tags were found after searching the fs");
        alert.alertStyle = NSAlertStyleInformational;
        [alert beginSheetModalForWindow:m_TagsTable.window
                      completionHandler:^([[maybe_unused]] NSModalResponse){
                      }];
    }
    else {
        m_TagsStorage->Set(m_Tags);
        [m_TagsTable reloadData];
        std::vector<std::string> labels;
        labels.reserve(added.size());
        for( const auto &tag : added )
            labels.push_back(fmt::format("“{}”", tag.Label()));

        NCAlert *const alert = [[NCAlert alloc] init];
        NSString *const msg = NSLocalizedString(@"The following tags were added: %@.",
                                                "Information shown when new tags were found after searching the fs");
        alert.messageText = [NSString
            localizedStringWithFormat:msg,
                                      [NSString stringWithUTF8StdString:fmt::format("{}", fmt::join(labels, ", "))]];
        alert.alertStyle = NSAlertStyleInformational;
        [alert beginSheetModalForWindow:m_TagsTable.window
                      completionHandler:^([[maybe_unused]] NSModalResponse){
                      }];
    }
}

@end
