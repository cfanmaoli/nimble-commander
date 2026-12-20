// Copyright (C) 2026 cfanmaoli and Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "PreferencesWindowLanguageTab.h"
#include "SettingsModernUI.h"
#include <CUI/Alert.h>
#include "../Core/LanguagePack.h"

#include <cstdint>
#include <limits>
#include <string>
#include <vector>

using namespace std::literals;

namespace {

NSString *FromStd(const std::string &_string)
{
    return [NSString stringWithUTF8String:_string.c_str()];
}

enum class EntryKind : std::uint8_t {
    FollowSystem,
    BuiltIn,
    Pack,
};

struct Entry {
    EntryKind kind;
    std::string value;
};

NSStackView *MakeHorizontalGroup(NSArray<NSView *> *_views)
{
    NSStackView *const stack = [NSStackView stackViewWithViews:_views];
    stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    stack.alignment = NSLayoutAttributeCenterY;
    stack.spacing = 8.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    return stack;
}

} // namespace

@implementation PreferencesWindowLanguageTab {
    NCSettingsFormView *m_FormView;
    NSPopUpButton *m_LanguagePopup;
    NSButton *m_RestartButton;
    NSPopUpButton *m_PackPopup;
    NCSettingsRow *m_PackRow;
    NCSettingsCaptionLabel *m_Status;
    NSButton *m_RemoveButton;
    std::vector<Entry> m_Entries;
    std::vector<nc::lang::PackInfo> m_Packs;
}

- (instancetype)init
{
    return [super initWithNibName:nil bundle:nil];
}

- (void)loadView
{
    m_FormView = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Section 1: Interface Language
    m_LanguagePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    m_LanguagePopup.translatesAutoresizingMaskIntoConstraints = NO;
    [m_LanguagePopup.widthAnchor constraintGreaterThanOrEqualToConstant:190.0].active = YES;
    m_LanguagePopup.target = self;
    m_LanguagePopup.action = @selector(onLanguageChanged:);

    m_RestartButton =
        [NSButton buttonWithTitle:NSLocalizedStringFromTable(
                                      @"Restart to Apply", @"Preferences", "Language preferences tab button")
                           target:self
                           action:@selector(onRestart:)];

    NCSettingsCard *const language_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [language_card
        addRow:[NCSettingsRow rowWithTitle:NSLocalizedStringFromTable(
                                               @"Interface language", @"Preferences", "Language preferences tab label")
                                  subtitle:NSLocalizedStringFromTable(
                                               @"A restart is required for a language change to take effect.",
                                               @"Preferences",
                                               "Language preferences tab hint")
                              trailingView:MakeHorizontalGroup(@[m_LanguagePopup, m_RestartButton])]];

    [m_FormView
        addSectionWithTitle:NSLocalizedStringFromTable(
                                @"Interface Language", @"Preferences", "Language preferences section title")
                       card:language_card
                     footer:NSLocalizedStringFromTable(
                                @"You can translate the interface of NC Fork into another language, or "
                                @"use a translation made by someone else. Export the current language, replace the "
                                @"text with your own translation, then import the file back and restart the app.",
                                @"Preferences",
                                "Language preferences tab description")];

    // Section 2: Language Packs
    m_PackPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    m_PackPopup.translatesAutoresizingMaskIntoConstraints = NO;
    [m_PackPopup.widthAnchor constraintGreaterThanOrEqualToConstant:190.0].active = YES;
    m_PackPopup.target = self;
    m_PackPopup.action = @selector(onPackSelectionChanged:);

    m_RemoveButton =
        [NCSettingsRow destructiveButtonWithTitle:NSLocalizedStringFromTable(
                                                      @"Remove", @"Preferences", "Language preferences tab button")
                                           target:self
                                           action:@selector(onRemove:)];

    m_PackRow = [NCSettingsRow
        rowWithTitle:NSLocalizedStringFromTable(@"Language pack", @"Preferences", "Language preferences tab label")
            subtitle:@" "
        trailingView:MakeHorizontalGroup(@[m_PackPopup, m_RemoveButton])];

    NSButton *const export_button =
        [NSButton buttonWithTitle:NSLocalizedStringFromTable(
                                      @"Export Current Language…", @"Preferences", "Language preferences tab button")
                           target:self
                           action:@selector(onExport:)];

    NSButton *const import_button =
        [NSButton buttonWithTitle:NSLocalizedStringFromTable(
                                      @"Import Language File…", @"Preferences", "Language preferences tab button")
                           target:self
                           action:@selector(onImport:)];

    NCSettingsCard *const packs_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [packs_card addRow:m_PackRow];
    [packs_card
        addRow:[NCSettingsRow rowWithTitle:NSLocalizedStringFromTable(@"Translation files",
                                                                      @"Preferences",
                                                                      "Language preferences: translation files label")
                                  subtitle:nil
                              trailingView:MakeHorizontalGroup(@[export_button, import_button])]];

    [m_FormView
        addSectionWithTitle:NSLocalizedStringFromTable(@"Language Packs", @"Preferences", "Language preferences title")
                       card:packs_card
                     footer:nil];

    m_Status = [NCSettingsCaptionLabel captionWithText:@""];
    [m_FormView addFullWidthView:m_Status topSpacing:10.0];

    self.view = m_FormView;
    [self refresh];
}

- (NSString *)titleForLanguage:(const std::string &)_code
{
    return [NSString stringWithFormat:@"%@ (%@)", FromStd(nc::lang::DisplayNameForLanguage(_code)), FromStd(_code)];
}

- (void)refresh
{
    m_Entries.clear();
    [m_LanguagePopup removeAllItems];

    auto add_entry = [&](EntryKind _kind, const std::string &_value, NSString *_title) -> NSInteger {
        const NSInteger menu_index = m_LanguagePopup.numberOfItems;
        [m_LanguagePopup addItemWithTitle:_title];
        m_LanguagePopup.lastItem.tag = static_cast<NSInteger>(m_Entries.size());
        m_Entries.push_back({.kind = _kind, .value = _value});
        return menu_index;
    };

    const std::string selection = nc::lang::ActiveLanguageSelection();
    const std::string active_pack = nc::lang::ActivePackIdentifier();
    std::string active_builtin;
    if( selection.starts_with("builtin:") )
        active_builtin = selection.substr(8);

    NSInteger selected_index =
        add_entry(EntryKind::FollowSystem,
                  {},
                  NSLocalizedStringFromTable(@"Follow System", @"Preferences", "Language preferences tab popup"));
    if( !selection.empty() )
        selected_index = -1;

    [m_LanguagePopup.menu addItem:NSMenuItem.separatorItem];
    for( const std::string &code : nc::lang::BuiltInLanguages() ) {
        const NSInteger index = add_entry(EntryKind::BuiltIn, code, [self titleForLanguage:code]);
        if( !active_builtin.empty() && code == active_builtin )
            selected_index = index;
    }

    const std::vector<nc::lang::PackInfo> packs = nc::lang::ListPacks();
    if( !packs.empty() ) {
        [m_LanguagePopup.menu addItem:NSMenuItem.separatorItem];
        for( const nc::lang::PackInfo &pack : packs ) {
            const NSInteger index =
                add_entry(EntryKind::Pack, pack.identifier, [self titleForLanguage:pack.identifier]);
            if( pack.identifier == active_pack )
                selected_index = index;
        }
    }
    [m_LanguagePopup selectItemAtIndex:selected_index < 0 ? 0 : selected_index];

    m_Packs = nc::lang::ListPacks();
    [m_PackPopup removeAllItems];
    NSInteger pack_selection = -1;
    for( std::size_t i = 0; i != m_Packs.size(); ++i ) {
        [m_PackPopup addItemWithTitle:[self titleForLanguage:m_Packs[i].identifier]];
        if( m_Packs[i].identifier == active_pack )
            pack_selection = static_cast<NSInteger>(i);
    }
    if( m_Packs.empty() ) {
        [m_PackPopup
            addItemWithTitle:NSLocalizedStringFromTable(@"None", @"Preferences", "Language preferences tab status")];
        [m_PackPopup selectItemAtIndex:0];
        m_PackPopup.enabled = NO;
        m_RemoveButton.enabled = NO;
        m_PackRow.subtitleLabel.stringValue = @"";
    }
    else {
        m_PackPopup.enabled = YES;
        m_RemoveButton.enabled = YES;
        [m_PackPopup selectItemAtIndex:pack_selection < 0 ? 0 : pack_selection];
        [self updatePackInfo];
    }
    [m_FormView relayout];
}

- (void)updatePackInfo
{
    const NSInteger index = m_PackPopup.indexOfSelectedItem;
    if( index < 0 || index >= static_cast<NSInteger>(m_Packs.size()) ) {
        m_PackRow.subtitleLabel.stringValue = @"";
        [m_FormView relayout];
        return;
    }
    const nc::lang::PackInfo &pack = m_Packs[static_cast<std::size_t>(index)];
    const bool active = pack.identifier == nc::lang::ActivePackIdentifier();
    NSString *info = nil;
    if( pack.translated == std::numeric_limits<std::size_t>::max() ) {
        info = [NSString stringWithFormat:NSLocalizedStringFromTable(@"%@ (%@) · language pack · %@ entries",
                                                                     @"Preferences",
                                                                     "Language preferences tab status"),
                                          FromStd(pack.display_name),
                                          FromStd(pack.language),
                                          @(pack.entries)];
    }
    else {
        info = [NSString
            stringWithFormat:NSLocalizedStringFromTable(@"%@ (%@) · language pack · %@ entries · %@ translated",
                                                        @"Preferences",
                                                        "Language preferences tab status"),
                             FromStd(pack.display_name),
                             FromStd(pack.language),
                             @(pack.entries),
                             @(pack.translated)];
    }
    if( active )
        info = [info stringByAppendingFormat:@" · %@",
                                             NSLocalizedStringFromTable(
                                                 @"in use", @"Preferences", "Language preferences tab status")];
    m_PackRow.subtitleLabel.stringValue = info;
    [m_FormView relayout];
}

- (void)setStatus:(NSString *)_status
{
    m_Status.stringValue = _status ?: @"";
    [m_FormView relayout];
}

- (NSString *)identifier
{
    return NSStringFromClass(self.class);
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.language"];
}

- (NSString *)toolbarItemLabel
{
    return NSLocalizedStringFromTable(@"Language", @"Preferences", "Language preferences tab title");
}

- (void)onLanguageChanged:(id) [[maybe_unused]] _sender
{
    const NSInteger tag = m_LanguagePopup.selectedItem.tag;
    if( tag < 0 || tag >= static_cast<NSInteger>(m_Entries.size()) )
        return;
    const Entry &entry = m_Entries[static_cast<std::size_t>(tag)];
    switch( entry.kind ) {
        case EntryKind::FollowSystem:
            nc::lang::SetActiveLanguageSelection({});
            break;
        case EntryKind::BuiltIn:
            nc::lang::SetActiveLanguageSelection("builtin:" + entry.value);
            break;
        case EntryKind::Pack:
            nc::lang::SetActiveLanguageSelection("pack:" + entry.value);
            break;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      [self refresh];
      [self setStatus:NSLocalizedStringFromTable(@"A restart is required for a language change to take effect.",
                                                 @"Preferences",
                                                 "Language preferences tab hint")];
    });
}

- (void)onRestart:(id) [[maybe_unused]] _sender
{
    NCAlert *const alert = [[NCAlert alloc] init];
    alert.messageText = NSLocalizedStringFromTable(
        @"Restart NC Fork to apply the new language?", @"Preferences", "Language preferences tab restart confirmation");
    alert.informativeText =
        NSLocalizedStringFromTable(@"The interface language will change the next time NC Fork starts.",
                                   @"Preferences",
                                   "Language preferences tab restart prompt");
    [alert addButtonWithTitle:NSLocalizedStringFromTable(
                                  @"Restart Now", @"Preferences", "Language preferences tab button")];
    [alert addButtonWithTitle:NSLocalizedStringFromTable(@"Cancel", @"Preferences", "Language preferences tab button")];
    if( [alert runModal] == NSAlertFirstButtonReturn )
        nc::lang::RelaunchApplication();
}

- (void)onExport:(id) [[maybe_unused]] _sender
{
    const std::string language = nc::lang::CurrentLanguage();
    NSSavePanel *const panel = [NSSavePanel savePanel];
    panel.title = NSLocalizedStringFromTable(
        @"Export Current Language", @"Preferences", "Language preferences tab save panel title");
    panel.nameFieldStringValue = [NSString stringWithFormat:@"%s.json", language.c_str()];
    if( [panel runModal] != NSModalResponseOK )
        return;

    std::string error;
    std::size_t exported_entries = 0;
    if( nc::lang::ExportCurrentLanguage(panel.URL.fileSystemRepresentation, error, &exported_entries) ) {
        NCAlert *const alert = [[NCAlert alloc] init];
        alert.messageText =
            NSLocalizedStringFromTable(@"Export Complete", @"Preferences", "Language preferences tab export result");
        alert.informativeText =
            [NSString stringWithFormat:NSLocalizedStringFromTable(@"Exported %@ entries to:\n%@",
                                                                  @"Preferences",
                                                                  "Language preferences tab export result"),
                                       @(exported_entries),
                                       panel.URL.path];
        [alert addButtonWithTitle:NSLocalizedStringFromTable(@"OK", @"Preferences", "Language preferences tab button")];
        [alert runModal];
        [self setStatus:panel.URL.path];
    }
    else {
        [self reportError:FromStd(error)];
    }
}

- (void)onImport:(id) [[maybe_unused]] _sender
{
    NSOpenPanel *const panel = [NSOpenPanel openPanel];
    panel.title = NSLocalizedStringFromTable(
        @"Import Language File", @"Preferences", "Language preferences tab open panel title");
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    if( [panel runModal] != NSModalResponseOK )
        return;

    nc::lang::ImportStats stats;
    std::string error;
    if( !nc::lang::ImportPack(panel.URL.fileSystemRepresentation, stats, error) ) {
        [self reportError:FromStd(error)];
        return;
    }

    NSMutableString *const message = [NSMutableString string];
    [message appendFormat:NSLocalizedStringFromTable(
                              @"Imported %@ entries for “%@”.\n\nRestart NC Fork to see the new language.",
                              @"Preferences",
                              "Language preferences tab import result"),
                          @(stats.imported),
                          FromStd(stats.display_name)];
    if( stats.skipped_empty )
        [message appendFormat:@"\n\n%@",
                              [NSString stringWithFormat:NSLocalizedStringFromTable(
                                                             @"Skipped %@ entries without a translation.",
                                                             @"Preferences",
                                                             "Language preferences tab import result"),
                                                         @(stats.skipped_empty)]];
    if( stats.skipped_placeholders )
        [message appendFormat:@"\n\n%@",
                              [NSString stringWithFormat:NSLocalizedStringFromTable(
                                                             @"Skipped %@ entries whose format specifiers (%%, %%@, "
                                                             @"%%d …) don’t match the original text.",
                                                             @"Preferences",
                                                             "Language preferences tab import result"),
                                                         @(stats.skipped_placeholders)]];
    if( stats.skipped_malformed )
        [message appendFormat:@"\n\n%@",
                              [NSString
                                  stringWithFormat:NSLocalizedStringFromTable(@"Skipped %@ malformed entries.",
                                                                              @"Preferences",
                                                                              "Language preferences tab import result"),
                                                   @(stats.skipped_malformed)]];
    if( stats.skipped_unknown )
        [message
            appendFormat:@"\n\n%@",
                         [NSString
                             stringWithFormat:NSLocalizedStringFromTable(
                                                  @"Skipped %@ entries that aren’t part of this app’s localization.",
                                                  @"Preferences",
                                                  "Language preferences tab import result"),
                                              @(stats.skipped_unknown)]];
    if( stats.measured_untranslated && stats.identical_to_current )
        [message appendFormat:@"\n\n%@",
                              [NSString stringWithFormat:NSLocalizedStringFromTable(
                                                             @"%@ of them are identical to the text of the current "
                                                             @"language and probably aren’t translated yet.",
                                                             @"Preferences",
                                                             "Language preferences tab import result"),
                                                         @(stats.identical_to_current)]];

    NCAlert *const alert = [[NCAlert alloc] init];
    alert.messageText =
        NSLocalizedStringFromTable(@"Import Complete", @"Preferences", "Language preferences tab import result");
    alert.informativeText = message;
    [alert addButtonWithTitle:NSLocalizedStringFromTable(
                                  @"Restart Now", @"Preferences", "Language preferences tab button")];
    [alert addButtonWithTitle:NSLocalizedStringFromTable(@"Later", @"Preferences", "Language preferences tab button")];
    const BOOL restart = [alert runModal] == NSAlertFirstButtonReturn;

    [self refresh];
    [self setStatus:message];

    if( restart )
        nc::lang::RelaunchApplication();
}

- (void)onPackSelectionChanged:(id) [[maybe_unused]] _sender
{
    [self updatePackInfo];
}

- (void)onRemove:(id) [[maybe_unused]] _sender
{
    const NSInteger index = m_PackPopup.indexOfSelectedItem;
    if( index < 0 || index >= static_cast<NSInteger>(m_Packs.size()) )
        return;
    const nc::lang::PackInfo pack = m_Packs[static_cast<std::size_t>(index)];
    const std::string identifier = pack.identifier;
    if( identifier.empty() )
        return;
    const bool was_active = identifier == nc::lang::ActivePackIdentifier();

    NCAlert *const alert = [[NCAlert alloc] init];
    alert.messageText = [NSString
        stringWithFormat:NSLocalizedStringFromTable(@"Are you sure you want to remove the language pack “%@”?",
                                                    @"Preferences",
                                                    "Language preferences tab confirmation"),
                         FromStd(pack.display_name)];
    alert.informativeText =
        NSLocalizedStringFromTable(@"This can’t be undone.", @"Preferences", "Language preferences tab confirmation");
    [alert addButtonWithTitle:NSLocalizedStringFromTable(@"Remove", @"Preferences", "Language preferences tab button")];
    [alert addButtonWithTitle:NSLocalizedStringFromTable(@"Cancel", @"Preferences", "Language preferences tab button")];
    if( [alert runModal] != NSAlertFirstButtonReturn )
        return;

    std::string error;
    if( !nc::lang::RemovePack(identifier, error) ) {
        [self reportError:FromStd(error)];
        return;
    }
    [self refresh];
    [self setStatus:was_active
                        ? NSLocalizedStringFromTable(@"A restart is required for a language change to take effect.",
                                                     @"Preferences",
                                                     "Language preferences tab hint")
                        : [NSString stringWithFormat:NSLocalizedStringFromTable(@"Removed the language pack “%@”.",
                                                                                @"Preferences",
                                                                                "Language preferences tab status"),
                                                     FromStd(pack.display_name)]];
}

- (void)reportError:(NSString *)_detail
{
    NCAlert *const alert = [[NCAlert alloc] init];
    alert.messageText =
        NSLocalizedStringFromTable(@"Unable to use this file", @"Preferences", "Language preferences tab error");
    alert.informativeText = _detail ?: @"";
    [alert addButtonWithTitle:NSLocalizedStringFromTable(@"OK", @"Preferences", "Language preferences tab button")];
    [alert runModal];
}

@end
