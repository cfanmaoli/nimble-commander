// Copyright (C) 2013-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowViewerTab.h"
#include "SettingsConfigBinder.h"
#include "SettingsModernUI.h"
#include "../Bootstrap/Config.h"
#include <Base/dispatch_cpp.h>
#include <Utility/ActionsShortcutsManager.h>
#include <Utility/Encodings.h>
#include <Viewer/History.h>
#include <string_view>

namespace {

constexpr auto g_ConfigDefaultEncoding = "viewer.defaultEncoding";

NSString *Loc(NSString *_key, [[maybe_unused]] const char *_comment)
{
    return NSLocalizedStringFromTable(_key, @"Preferences", _comment);
}

void AddTaggedItem(NSPopUpButton *_popup, NSString *_title, NSInteger _tag)
{
    [_popup addItemWithTitle:_title];
    _popup.lastItem.tag = _tag;
}

NSString *FirstShortcutPretty(const nc::utility::ActionsShortcutsManager *_shortcuts, std::string_view _action)
{
    if( _shortcuts == nullptr )
        return nil;
    const auto shortcuts = _shortcuts->ShortcutsFromAction(_action);
    if( !shortcuts || shortcuts->empty() )
        return nil;
    NSString *const pretty = shortcuts->front().PrettyString();
    return pretty.length > 0 ? pretty : nil;
}

NSString *FormatPreviewSubtitle(const nc::utility::ActionsShortcutsManager *_shortcuts)
{
    NSMutableArray<NSString *> *const parts = [NSMutableArray array];
    for( const std::string_view action : {"panel.show_preview", "menu.command.quick_look"} ) {
        if( NSString *const sc = FirstShortcutPretty(_shortcuts, action) ) {
            if( ![parts containsObject:sc] )
                [parts addObject:sc];
        }
    }
    if( parts.count > 0 ) {
        NSString *const joined = [parts componentsJoinedByString:@" / "];
        return [NSString stringWithFormat:Loc(@"Applies to quick preview (%@).",
                                              "Viewer preferences: preview presentation subtitle with shortcuts"),
                                          joined];
    }
    return Loc(@"Applies to quick preview.", "Viewer preferences: preview presentation subtitle");
}

NSString *FormatViewerSubtitle(const nc::utility::ActionsShortcutsManager *_shortcuts)
{
    if( NSString *const sc = FirstShortcutPretty(_shortcuts, "menu.command.internal_viewer") ) {
        return [NSString stringWithFormat:Loc(@"Applies to full Internal Viewer (%@).",
                                              "Viewer preferences: full viewer subtitle with shortcut"),
                                          sc];
    }
    return Loc(@"Applies to full Internal Viewer.", "Viewer preferences: full viewer subtitle");
}

} // namespace

@implementation PreferencesWindowViewerTab {
    nc::viewer::History *m_History;
    nc::config::Config *m_Config;
    const nc::utility::ActionsShortcutsManager *m_Shortcuts;
    NCSettingsBindBag *m_Bindings;
    NSPopUpButton *m_DefaultEncodingPopUp;
    NCSettingsRow *m_PreviewDisplayRow;
    NCSettingsRow *m_ViewerDisplayRow;
    nc::config::Token m_EncodingToken;
    nc::utility::ActionsShortcutsManager::ObservationTicket m_ShortcutsToken;
}

- (instancetype)initWithHistory:(nc::viewer::History &)_history
{
    return [self initWithHistory:_history config:GlobalConfig() shortcuts:nullptr];
}

- (instancetype)initWithHistory:(nc::viewer::History &)_history config:(nc::config::Config &)_config
{
    return [self initWithHistory:_history config:_config shortcuts:nullptr];
}

- (instancetype)initWithHistory:(nc::viewer::History &)_history
                         config:(nc::config::Config &)_config
                      shortcuts:(const nc::utility::ActionsShortcutsManager *)_shortcuts
{
    self = [super initWithNibName:nil bundle:nil];
    if( self ) {
        m_History = &_history;
        m_Config = &_config;
        m_Shortcuts = _shortcuts;
    }
    return self;
}

- (id)initWithNibName:(NSString *) [[maybe_unused]] _nibNameOrNil bundle:(NSBundle *) [[maybe_unused]] _nibBundleOrNil
{
    assert(0);
    return nil;
}

- (void)dealloc
{
    m_ShortcutsToken = {};
    m_EncodingToken = {};
    [m_Bindings unbindAll];
}

- (void)syncShortcutSubtitles
{
    if( m_PreviewDisplayRow != nil ) {
        NSString *const subtitle = FormatPreviewSubtitle(m_Shortcuts);
        m_PreviewDisplayRow.subtitleLabel.stringValue = subtitle;
        if( [m_PreviewDisplayRow.trailingView isKindOfClass:NSControl.class] )
            m_PreviewDisplayRow.trailingView.accessibilityHelp = subtitle;
    }
    if( m_ViewerDisplayRow != nil ) {
        NSString *const subtitle = FormatViewerSubtitle(m_Shortcuts);
        m_ViewerDisplayRow.subtitleLabel.stringValue = subtitle;
        if( [m_ViewerDisplayRow.trailingView isKindOfClass:NSControl.class] )
            m_ViewerDisplayRow.trailingView.accessibilityHelp = subtitle;
    }
}

- (void)syncDefaultEncodingFromConfig
{
    if( m_DefaultEncodingPopUp == nil )
        return;
    nc::utility::Encoding encoding =
        nc::utility::EncodingFromName(m_Config->GetString(g_ConfigDefaultEncoding).c_str());
    if( encoding == nc::utility::Encoding::ENCODING_INVALID )
        encoding = nc::utility::Encoding::ENCODING_UTF8;
    for( const auto &item : nc::utility::LiteralEncodingsList() ) {
        if( item.first == encoding ) {
            [m_DefaultEncodingPopUp selectItemWithTitle:(__bridge NSString *)item.second];
            return;
        }
    }
}

- (void)loadView
{
    m_Bindings = [[NCSettingsBindBag alloc] initWithConfig:*m_Config];

    NCSettingsFormView *const form = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    // Section 1: Display
    NSPopUpButton *const quicklook_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    quicklook_popup.translatesAutoresizingMaskIntoConstraints = NO;
    [quicklook_popup.widthAnchor constraintGreaterThanOrEqualToConstant:180.0].active = YES;
    AddTaggedItem(quicklook_popup, Loc(@"Panel Overlay", "Panels preferences: quicklook overlay"), 0);
    AddTaggedItem(quicklook_popup, Loc(@"Floating Window", "Panels preferences: quicklook floating"), 1);
    [m_Bindings bindPopUp:quicklook_popup
             toBoolTagKey:"filePanel.presentation.showQuickLookAsFloatingPanel"
                 inverted:false
                 onChange:{}];

    NSPopUpButton *const show_in_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    show_in_popup.translatesAutoresizingMaskIntoConstraints = NO;
    [show_in_popup.widthAnchor constraintGreaterThanOrEqualToConstant:180.0].active = YES;
    AddTaggedItem(show_in_popup, Loc(@"Same window", "Viewer preferences: modal viewer option"), 1);
    AddTaggedItem(show_in_popup, Loc(@"Separate window", "Viewer preferences: separate window option"), 0);
    [m_Bindings bindPopUp:show_in_popup toBoolTagKey:"viewer.modalMode" inverted:false onChange:{}];

    NSSwitch *const highlight_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:highlight_switch toBoolKey:"viewer.enableHighlighting"];

    NSSwitch *const autoreload_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:autoreload_switch toBoolKey:"viewer.automaticRefresh"];

    __weak PreferencesWindowViewerTab *weak_self = self;
    NCSettingsCard *const display_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    m_PreviewDisplayRow = [NCSettingsRow rowWithTitle:Loc(@"Show Preview as a", "Panels preferences: quicklook mode")
                                             subtitle:FormatPreviewSubtitle(m_Shortcuts)
                                         trailingView:quicklook_popup];
    m_ViewerDisplayRow = [NCSettingsRow rowWithTitle:Loc(@"Show viewer in", "Viewer preferences: show viewer in")
                                            subtitle:FormatViewerSubtitle(m_Shortcuts)
                                        trailingView:show_in_popup];
    [display_card addRow:m_PreviewDisplayRow];
    [display_card addRow:m_ViewerDisplayRow];
    if( m_Shortcuts != nullptr ) {
        m_ShortcutsToken = m_Shortcuts->ObserveChanges([weak_self] {
            dispatch_to_main_queue([weak_self] {
                if( PreferencesWindowViewerTab *const me = weak_self )
                    [me syncShortcutSubtitles];
            });
        });
    }
    [display_card
        addRow:[NCSettingsRow rowWithTitle:Loc(@"Enable syntax highlighting", "Viewer preferences: syntax highlighting")
                                  subtitle:nil
                              trailingView:highlight_switch]];
    [display_card
        addRow:[NCSettingsRow rowWithTitle:Loc(@"Reload automatically", "Viewer preferences: automatic reload")
                                  subtitle:Loc(@"Refresh the viewer when the file changes on disk.",
                                               "Viewer preferences: automatic reload subtitle")
                              trailingView:autoreload_switch]];
    [form addSectionWithTitle:Loc(@"Display", "Viewer preferences: display section title")
                         card:display_card
                       footer:nil];

    // Section 2: File Modes & Quick Look
    NSPopUpButton *const archive_mode_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    archive_mode_popup.translatesAutoresizingMaskIntoConstraints = NO;
    [archive_mode_popup.widthAnchor constraintGreaterThanOrEqualToConstant:180.0].active = YES;
    AddTaggedItem(archive_mode_popup, Loc(@"Archive Contents", "Viewer preferences: archive contents mode"), 0);
    AddTaggedItem(archive_mode_popup, Loc(@"Hex", "Viewer preferences: hex mode"), 1);
    AddTaggedItem(archive_mode_popup, Loc(@"Quick Look Preview", "Viewer preferences: quick look preview mode"), 2);
    [m_Bindings bindPopUp:archive_mode_popup toIntTagKey:"viewer.archiveDefaultMode"];

    NSTextField *const ql_exts_field = [[NSTextField alloc] initWithFrame:NSZeroRect];
    ql_exts_field.translatesAutoresizingMaskIntoConstraints = NO;
    ql_exts_field.bezelStyle = NSTextFieldRoundedBezel;
    ql_exts_field.usesSingleLineMode = YES;
    ql_exts_field.placeholderString = @"md, markdown, html";
    [ql_exts_field.widthAnchor constraintEqualToConstant:210.0].active = YES;
    [m_Bindings bindTextField:ql_exts_field toStringKey:"viewer.quickLookPreferredExtensions" continuous:true];

    NCSettingsCard *const modes_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [modes_card
        addRow:[NCSettingsRow rowWithTitle:Loc(@"Archive default mode", "Viewer preferences: archive default mode")
                                  subtitle:Loc(@"Initial view mode when opening archive files.",
                                               "Viewer preferences: archive default mode subtitle")
                              trailingView:archive_mode_popup]];
    [modes_card
        addRow:[NCSettingsRow rowWithTitle:Loc(@"Quick Look extensions", "Viewer preferences: quick look extensions")
                                  subtitle:Loc(@"Comma-separated extensions (e.g. md, html) or * to default to "
                                               @"Quick Look.",
                                               "Viewer preferences: quick look extensions subtitle")
                              trailingView:ql_exts_field]];
    [form addSectionWithTitle:Loc(@"File Modes & Quick Look", "Viewer preferences: file modes section title")
                         card:modes_card
                       footer:nil];

    // Section 3: Encoding & Performance
    m_DefaultEncodingPopUp = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    m_DefaultEncodingPopUp.translatesAutoresizingMaskIntoConstraints = NO;
    [m_DefaultEncodingPopUp.widthAnchor constraintGreaterThanOrEqualToConstant:210.0].active = YES;
    for( const auto &item : nc::utility::LiteralEncodingsList() )
        [m_DefaultEncodingPopUp addItemWithTitle:(__bridge NSString *)item.second];
    m_DefaultEncodingPopUp.target = self;
    m_DefaultEncodingPopUp.action = @selector(DefaultEncodingChanged:);
    [self syncDefaultEncodingFromConfig];

    m_EncodingToken = m_Config->Observe(g_ConfigDefaultEncoding, [weak_self] {
        dispatch_to_main_queue([weak_self] {
            if( PreferencesWindowViewerTab *const me = weak_self )
                [me syncDefaultEncodingFromConfig];
        });
    });

    NSSwitch *const autodetect_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:autodetect_switch toBoolKey:"viewer.autoDetectEncoding"];

    NSSwitch *const xattr_switch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    [m_Bindings bindSwitch:xattr_switch toBoolKey:"viewer.respectComAppleTextEncoding"];

    NSPopUpButton *const window_size_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    window_size_popup.translatesAutoresizingMaskIntoConstraints = NO;
    [window_size_popup.widthAnchor constraintGreaterThanOrEqualToConstant:150.0].active = YES;
    [window_size_popup addItemWithTitle:Loc(@"32 Kb", "Viewer preferences: buffer size")];
    [window_size_popup addItemWithTitle:Loc(@"64 Kb", "Viewer preferences: buffer size")];
    [window_size_popup addItemWithTitle:Loc(@"128 Kb", "Viewer preferences: buffer size")];
    [window_size_popup addItemWithTitle:Loc(@"256 Kb", "Viewer preferences: buffer size")];
    [window_size_popup addItemWithTitle:Loc(@"512 Kb", "Viewer preferences: buffer size")];
    [window_size_popup addItemWithTitle:Loc(@"1024 Kb", "Viewer preferences: buffer size")];
    [m_Bindings bindPopUp:window_size_popup toIntIndexKey:"viewer.fileWindowSize"];

    NCSettingsCard *const encoding_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [encoding_card addRow:[NCSettingsRow rowWithTitle:Loc(@"Default encoding", "Viewer preferences: default encoding")
                                             subtitle:nil
                                         trailingView:m_DefaultEncodingPopUp]];
    [encoding_card
        addRow:[NCSettingsRow rowWithTitle:Loc(@"Auto-detect encoding", "Viewer preferences: auto-detect encoding")
                                  subtitle:nil
                              trailingView:autodetect_switch]];
    [encoding_card
        addRow:[NCSettingsRow
                   rowWithTitle:Loc(@"Check com.apple.TextEncoding", "Viewer preferences: check text encoding xattr")
                       subtitle:Loc(@"Prefer the encoding recorded in the file extended attribute.",
                                    "Viewer preferences: check text encoding xattr subtitle")
                   trailingView:xattr_switch]];
    [encoding_card addRow:[NCSettingsRow rowWithTitle:Loc(@"File window size", "Viewer preferences: file window size")
                                             subtitle:Loc(@"Sliding memory buffer size used for Text and Hex views.",
                                                          "Viewer preferences: file window size subtitle")
                                         trailingView:window_size_popup]];
    [form addSectionWithTitle:Loc(@"Text Encoding & Buffer", "Viewer preferences: encoding section title")
                         card:encoding_card
                       footer:nil];

    // Section 4: File History
    auto make_switch_row = [&](NSString *_title, const char *_key) -> NCSettingsRow * {
        NSSwitch *const sw = [[NSSwitch alloc] initWithFrame:NSZeroRect];
        [m_Bindings bindSwitch:sw toBoolKey:_key];
        return [NCSettingsRow rowWithTitle:_title subtitle:nil trailingView:sw];
    };

    NSButton *const clear_button =
        [NCSettingsRow destructiveButtonWithTitle:Loc(@"Clear history", "Viewer preferences: clear history button")
                                           target:self
                                           action:@selector(ClearHistory:)];

    NCSettingsCard *const history_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [history_card addRows:@[
        make_switch_row(Loc(@"Save position", "Viewer preferences: save position"), "viewer.saveFilePosition"),
        make_switch_row(Loc(@"Save view mode", "Viewer preferences: save view mode"), "viewer.saveFileMode"),
        make_switch_row(Loc(@"Save encoding", "Viewer preferences: save encoding"), "viewer.saveFileEncoding"),
        make_switch_row(Loc(@"Save wrapping", "Viewer preferences: save wrapping"), "viewer.saveFileWrapping"),
        make_switch_row(Loc(@"Save selection", "Viewer preferences: save selection"), "viewer.saveFileSelection"),
        make_switch_row(Loc(@"Save language", "Viewer preferences: save language"), "viewer.saveFileLanguage"),
        [NCSettingsRow rowWithTitle:Loc(@"Saved file states", "Viewer preferences: clear saved file states label")
                           subtitle:Loc(@"Erase stored positions, encodings, selections, and modes.",
                                        "Viewer preferences: clear saved file states subtitle")
                       trailingView:clear_button],
    ]];
    [form addSectionWithTitle:Loc(@"File history", "Viewer preferences: history section title")
                         card:history_card
                       footer:nil];

    self.view = form;
}

- (NSString *)identifier
{
    return NSStringFromClass(self.class);
}

- (NSImage *)toolbarItemImage
{
    return [NSImage imageNamed:@"preferences.toolbar.viewer"];
}

- (NSString *)toolbarItemLabel
{
    return NSLocalizedStringFromTable(@"Viewer", @"Preferences", "General preferences tab title");
}

- (IBAction)DefaultEncodingChanged:(id) [[maybe_unused]] _sender
{
    for( const auto &item : nc::utility::LiteralEncodingsList() ) {
        if( [(__bridge NSString *)item.second isEqualToString:m_DefaultEncodingPopUp.selectedItem.title] ) {
            m_Config->Set(g_ConfigDefaultEncoding, nc::utility::NameFromEncoding(item.first));
            break;
        }
    }
}

- (IBAction)ClearHistory:(id) [[maybe_unused]] _sender
{
    if( NCSettingsConfirmDestructive(
            NSLocalizedStringFromTable(@"Are you sure you want to clear saved file states?",
                                       @"Preferences",
                                       "Message text asking if user really wants to clear saved viewer file states"),
            NSLocalizedStringFromTable(
                @"This will erase stored positions, encodings, selections, etc.",
                @"Preferences",
                "Informative text displayed when the user is going to clear saved file state")) ) {
        m_History->ClearHistory();
    }
}

@end
