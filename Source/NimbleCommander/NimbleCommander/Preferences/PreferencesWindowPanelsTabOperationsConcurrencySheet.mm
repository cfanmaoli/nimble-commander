// Copyright (C) 2021-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowPanelsTabOperationsConcurrencySheet.h"
#include "SettingsModernUI.h"
#include <Base/algo.h>
#include <ankerl/unordered_dense.h>
#include <vector>
#include <ranges>
#include <fmt/core.h>
#include <fmt/ranges.h>

@implementation PreferencesWindowPanelsTabOperationsConcurrencySheet {
    std::string m_OriginalExclusionList;
    std::string m_FinalExclusionList;
    ankerl::unordered_dense::map<std::string, NSButton *> m_Tags;
}

@synthesize exclusionList = m_FinalExclusionList;

- (instancetype)initWithConcurrencyExclusionList:(const std::string &)_list
{
    self = [super initWithWindow:nil];
    if( self ) {
        m_OriginalExclusionList = _list;
        m_FinalExclusionList = _list;
    }
    return self;
}

- (void)loadWindow
{
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 360., 300.)
                                                      styleMask:NSWindowStyleMaskTitled
                                                        backing:NSBackingStoreBuffered
                                                          defer:false];
    panel.backgroundColor = NCSettingsPalette.detailBackground;
    panel.autorecalculatesKeyViewLoop = true;

    NSView *const content = [[NSView alloc] initWithFrame:NSZeroRect];
    content.translatesAutoresizingMaskIntoConstraints = false;

    NSTextField *const title = [NSTextField
        labelWithString:NSLocalizedStringFromTable(@"Choose which operation should be queued.", @"Preferences", "")];
    title.translatesAutoresizingMaskIntoConstraints = false;
    title.font = [NSFont systemFontOfSize:13. weight:NSFontWeightSemibold];
    title.textColor = NCSettingsPalette.primaryText;

    struct OpEntry {
        const char *tag;
        NSString *title_key;
    };
    const OpEntry entries[] = {
        {.tag = "copy", .title_key = @"Copy, move, rename"},
        {.tag = "delete", .title_key = @"Delete, move to Trash"},
        {.tag = "mkdir", .title_key = @"Create directory"},
        {.tag = "link", .title_key = @"Link"},
        {.tag = "compress", .title_key = @"Compress"},
        {.tag = "batch_rename", .title_key = @"Batch rename"},
        {.tag = "attrs_change", .title_key = @"Change attributes"},
    };

    NSStackView *const stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.translatesAutoresizingMaskIntoConstraints = false;
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 8.;
    stack.edgeInsets = NSEdgeInsetsMake(12., 16., 12., 16.);

    m_Tags.clear();
    for( const auto &entry : entries ) {
        NSButton *const cb = [NSButton checkboxWithTitle:NSLocalizedStringFromTable(entry.title_key, @"Preferences", "")
                                                  target:nil
                                                  action:nil];
        cb.translatesAutoresizingMaskIntoConstraints = false;
        cb.font = [NSFont systemFontOfSize:13.];
        cb.state = NSControlStateValueOn;
        [stack addArrangedSubview:cb];
        m_Tags.emplace(entry.tag, cb);
    }

    NCSettingsCard *const card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [card addRow:stack];

    NCSettingsCaptionLabel *const caption = [NCSettingsCaptionLabel
        captionWithText:NSLocalizedStringFromTable(
                            @"Not checked operations will always start immediately.", @"Preferences", "")];
    caption.preferredMaxLayoutWidth = 312.;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"Cancel", @"Preferences", "")
                                                    target:self
                                                    action:@selector(onCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.keyEquivalent = @"\033";

    NSButton *const ok_btn = [NSButton buttonWithTitle:NSLocalizedStringFromTable(@"OK", @"Preferences", "")
                                                target:self
                                                action:@selector(onOK:)];
    ok_btn.translatesAutoresizingMaskIntoConstraints = false;
    ok_btn.keyEquivalent = @"\r";

    [content addSubview:title];
    [content addSubview:card];
    [content addSubview:caption];
    [content addSubview:cancel_btn];
    [content addSubview:ok_btn];

    [NSLayoutConstraint activateConstraints:@[
        [content.widthAnchor constraintEqualToConstant:360.],

        [title.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [title.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],
        [title.topAnchor constraintEqualToAnchor:content.topAnchor constant:18.],

        [card.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [card.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [card.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12.],

        [caption.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:24.],
        [caption.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-24.],
        [caption.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:8.],

        [ok_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [ok_btn.topAnchor constraintEqualToAnchor:caption.bottomAnchor constant:14.],
        [ok_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16.],
        [ok_btn.widthAnchor constraintGreaterThanOrEqualToConstant:76.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:ok_btn.leadingAnchor constant:-10.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:ok_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:76.],
    ]];

    panel.contentView = content;
    self.window = panel;
}

- (NSWindow *)window
{
    if( super.window == nil ) {
        [self loadWindow];
        [self windowDidLoad];
    }
    return super.window;
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    for( auto &p : m_Tags )
        [p.second setState:NSControlStateValueOn];

    std::vector<std::string> excluded;
    for( const auto str : std::views::split(std::string_view{m_OriginalExclusionList}, ',') )
        if( auto trimmed = nc::base::Trim(std::string_view{str}); !trimmed.empty() )
            excluded.emplace_back(trimmed);

    for( const auto &operation : excluded )
        if( m_Tags.contains(operation) )
            [m_Tags[operation] setState:NSControlStateValueOff];
}

- (void)onOK:(id) [[maybe_unused]] _sender
{
    std::vector<std::string> excluded;
    for( const auto &p : m_Tags )
        if( p.second.state == NSControlStateValueOff )
            excluded.push_back(p.first);
    m_FinalExclusionList = fmt::format("{}", fmt::join(excluded, ", "));
    [self endSheet:NSModalResponseOK];
}

- (void)onCancel:(id) [[maybe_unused]] _sender
{
    [self endSheet:NSModalResponseCancel];
}

@end
