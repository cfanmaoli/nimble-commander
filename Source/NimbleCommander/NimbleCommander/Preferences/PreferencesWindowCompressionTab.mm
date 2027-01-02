// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PreferencesWindowCompressionTab.h"
#include "SettingsModernUI.h"
#include "../Bootstrap/Config.h"
#include <Base/dispatch_cpp.h>
#include <Operations/Compression.h>
#include <Utility/ObjCpp.h>
#include <VFS/RarHelper.h>
#include <vector>

namespace {

constexpr auto g_ConfigFormat = "compression.format";
constexpr auto g_ConfigMethod = "compression.method";
constexpr auto g_ConfigLevel = "compression.level";
constexpr auto g_ConfigRarSupport = "compression.rarSupport";

NSArray<NSDictionary<NSString *, NSString *> *> *FormatItems()
{
    return @[
        @{@"value": @"zip", @"title": @"Zip"},
        @{@"value": @"7z", @"title": @"7z"},
        @{@"value": @"tar", @"title": @"Tar"},
    ];
}

NSArray<NSDictionary<NSString *, NSString *> *> *MethodItemsForFormat(NSString *_format)
{
    if( [_format isEqualToString:@"tar"] )
        return @[
            @{@"value": @"none", @"title": @"None"},
            @{@"value": @"gzip", @"title": @"Gzip"},
            @{@"value": @"bzip2", @"title": @"Bzip2"},
            @{@"value": @"xz", @"title": @"Xz"},
            @{@"value": @"zstd", @"title": @"Zstd"},
        ];

    return @[
        @{@"value": @"store", @"title": @"Store"},
        @{@"value": @"deflate", @"title": @"Deflate"},
        @{@"value": @"bzip2", @"title": @"Bzip2"},
        @{@"value": @"lzma", @"title": @"LZMA"},
        @{@"value": @"zstd", @"title": @"Zstd"},
    ];
}

NSString *DefaultMethodForFormat(NSString *_format)
{
    if( [_format isEqualToString:@"tar"] )
        return @"none";
    if( [_format isEqualToString:@"7z"] )
        return @"lzma";
    return @"deflate";
}

void AddPopUpItem(NSPopUpButton *_popup, NSString *_title, id _represented_object)
{
    [_popup addItemWithTitle:_title];
    _popup.lastItem.representedObject = _represented_object;
}

NSString *SelectedValue(NSPopUpButton *_popup)
{
    return nc::objc_cast<NSString>(_popup.selectedItem.representedObject);
}

void SelectValue(NSPopUpButton *_popup, id _value)
{
    for( NSMenuItem *item in _popup.itemArray )
        if( [item.representedObject isEqual:_value] ) {
            [_popup selectItem:item];
            return;
        }
}

} // namespace

@interface PreferencesWindowCompressionTab ()
@property(nonatomic) NCSettingsFormView *formView;
@property(nonatomic) NSPopUpButton *formatPopUp;
@property(nonatomic) NSPopUpButton *methodPopUp;
@property(nonatomic) NSPopUpButton *levelPopUp;
@property(nonatomic) NSSwitch *rarSupportSwitch;
@property(nonatomic) NCSettingsRow *rarRow;

- (void)buildViews;
- (void)loadSettings;
- (void)rebuildMethodPopUpForFormat:(NSString *)_format preferredMethod:(NSString *)_preferred_method;
- (void)updateLevelEnabled;
- (void)formatChanged:(id)_sender;
- (void)methodChanged:(id)_sender;
- (void)levelChanged:(id)_sender;
- (void)rarSupportChanged:(id)_sender;
- (void)updateHelperStatus;
@end

@implementation PreferencesWindowCompressionTab {
    std::vector<nc::config::Token> m_Tokens;
}
@synthesize formView;
@synthesize formatPopUp;
@synthesize methodPopUp;
@synthesize levelPopUp;
@synthesize rarSupportSwitch;
@synthesize rarRow;

- (instancetype)init
{
    return [super initWithNibName:nil bundle:nil];
}

- (void)dealloc
{
    m_Tokens.clear();
}

- (void)loadView
{
    [self buildViews];
    [self loadSettings];

    __weak PreferencesWindowCompressionTab *weak_self = self;
    for( const char *key : {g_ConfigFormat, g_ConfigMethod, g_ConfigLevel, g_ConfigRarSupport} ) {
        m_Tokens.push_back(GlobalConfig().Observe(key, [weak_self] {
            dispatch_to_main_queue([weak_self] {
                if( PreferencesWindowCompressionTab *const me = weak_self )
                    [me loadSettings];
            });
        }));
    }
}

- (void)buildViews
{
    self.formView = [[NCSettingsFormView alloc] initWithInitialWidth:560.0];

    self.formatPopUp = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.methodPopUp = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.levelPopUp = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    for( NSPopUpButton *popup in @[self.formatPopUp, self.methodPopUp, self.levelPopUp] ) {
        popup.translatesAutoresizingMaskIntoConstraints = NO;
        [popup.widthAnchor constraintGreaterThanOrEqualToConstant:180.0].active = YES;
    }

    for( NSDictionary<NSString *, NSString *> *item in FormatItems() )
        AddPopUpItem(self.formatPopUp, item[@"title"], item[@"value"]);
    for( int level = 1; level <= 9; ++level )
        AddPopUpItem(self.levelPopUp, [NSString stringWithFormat:@"%d", level], @(level));

    self.formatPopUp.target = self;
    self.formatPopUp.action = @selector(formatChanged:);
    self.methodPopUp.target = self;
    self.methodPopUp.action = @selector(methodChanged:);
    self.levelPopUp.target = self;
    self.levelPopUp.action = @selector(levelChanged:);

    NCSettingsCard *const defaults_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [defaults_card addRow:[NCSettingsRow rowWithTitle:NSLocalizedStringFromTable(
                                                          @"Format", @"Preferences", "Compression preferences: format")
                                             subtitle:nil
                                         trailingView:self.formatPopUp]];
    [defaults_card
        addRow:[NCSettingsRow rowWithTitle:NSLocalizedStringFromTable(
                                               @"Algorithm", @"Preferences", "Compression preferences: algorithm")
                                  subtitle:nil
                              trailingView:self.methodPopUp]];
    [defaults_card addRow:[NCSettingsRow rowWithTitle:NSLocalizedStringFromTable(
                                                          @"Level", @"Preferences", "Compression preferences: level")
                                             subtitle:nil
                                         trailingView:self.levelPopUp]];

    [self.formView addSectionWithTitle:NSLocalizedStringFromTable(
                                           @"Defaults", @"Preferences", "Compression preferences: settings group title")
                                  card:defaults_card
                                footer:nil];

    self.rarSupportSwitch = [[NSSwitch alloc] initWithFrame:NSZeroRect];
    self.rarSupportSwitch.target = self;
    self.rarSupportSwitch.action = @selector(rarSupportChanged:);

    self.rarRow =
        [NCSettingsRow rowWithTitle:NSLocalizedStringFromTable(@"Use the ncrar-helper component for RAR archives",
                                                               @"Preferences",
                                                               "Compression preferences: RAR helper checkbox")
                           subtitle:@" "
                       trailingView:self.rarSupportSwitch];

    NCSettingsCard *const rar_card = [[NCSettingsCard alloc] initWithFrame:NSZeroRect];
    [rar_card addRow:self.rarRow];

    [self.formView addSectionWithTitle:NSLocalizedStringFromTable(
                                           @"RAR Archives", @"Preferences", "Compression preferences: RAR section")
                                  card:rar_card
                                footer:nil];

    self.view = self.formView;
}

- (void)loadSettings
{
    nc::config::Config &config = GlobalConfig();
    const nc::ops::CompressionOptions options = nc::ops::ResolveCompressionOptions(
        config.GetString(g_ConfigFormat), config.GetString(g_ConfigMethod), config.GetInt(g_ConfigLevel));

    NSString *const format = [NSString stringWithUTF8String:nc::ops::CompressionFormatName(options.format)];
    SelectValue(self.formatPopUp, format);
    [self rebuildMethodPopUpForFormat:format
                      preferredMethod:[NSString stringWithUTF8String:nc::ops::CompressionMethodName(options.method)]];
    SelectValue(self.levelPopUp, @(options.level));

    self.rarSupportSwitch.state = config.GetBool(g_ConfigRarSupport) ? NSControlStateValueOn : NSControlStateValueOff;
    [self updateLevelEnabled];
    [self updateHelperStatus];
}

- (void)rebuildMethodPopUpForFormat:(NSString *)_format preferredMethod:(NSString *)_preferred_method
{
    [self.methodPopUp removeAllItems];
    bool preferred_method_exists = false;
    for( NSDictionary<NSString *, NSString *> *item in MethodItemsForFormat(_format) ) {
        AddPopUpItem(self.methodPopUp, item[@"title"], item[@"value"]);
        if( [item[@"value"] isEqualToString:_preferred_method] )
            preferred_method_exists = true;
    }

    SelectValue(self.methodPopUp, preferred_method_exists ? _preferred_method : DefaultMethodForFormat(_format));
    [self updateLevelEnabled];
}

- (void)updateLevelEnabled
{
    NSString *const method = SelectedValue(self.methodPopUp);
    self.levelPopUp.enabled = ![method isEqualToString:@"store"] && ![method isEqualToString:@"none"];
}

- (void)formatChanged:(id) [[maybe_unused]] _sender
{
    NSString *const format = SelectedValue(self.formatPopUp);
    if( format == nil )
        return;
    GlobalConfig().Set(g_ConfigFormat, format.UTF8String);

    [self rebuildMethodPopUpForFormat:format preferredMethod:DefaultMethodForFormat(format)];
    GlobalConfig().Set(g_ConfigMethod, SelectedValue(self.methodPopUp).UTF8String);
}

- (void)methodChanged:(id) [[maybe_unused]] _sender
{
    GlobalConfig().Set(g_ConfigMethod, SelectedValue(self.methodPopUp).UTF8String);
    [self updateLevelEnabled];
}

- (void)levelChanged:(id) [[maybe_unused]] _sender
{
    GlobalConfig().Set(g_ConfigLevel, [self.levelPopUp.selectedItem.representedObject intValue]);
}

- (void)rarSupportChanged:(id) [[maybe_unused]] _sender
{
    const bool enabled = self.rarSupportSwitch.state == NSControlStateValueOn;
    GlobalConfig().Set(g_ConfigRarSupport, enabled);
    nc::vfs::rar::SetHelperEnabled(enabled);
    [self updateHelperStatus];
}

- (void)updateHelperStatus
{
    NSString *status = @"";
    if( !nc::vfs::rar::IsHelperEnabled() ) {
        status = NSLocalizedStringFromTable(@"Disabled", @"Preferences", "Compression preferences: RAR helper status");
    }
    else if( const std::optional<std::string> path = nc::vfs::rar::HelperPath(); !path ) {
        status = NSLocalizedStringFromTable(@"Not installed - the built-in RAR reader is used",
                                            @"Preferences",
                                            "Compression preferences: RAR helper status");
    }
    else {
        NSString *const executable = [NSString stringWithUTF8String:path->c_str()];
        NSString *const bundle_path = [[[executable stringByDeletingLastPathComponent]
            stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
        NSString *const version =
            [[NSBundle bundleWithPath:bundle_path] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if( version.length ) {
            status =
                [NSString stringWithFormat:NSLocalizedStringFromTable(@"Installed · version %@",
                                                                      @"Preferences",
                                                                      "Compression preferences: RAR helper status"),
                                           version];
        }
        else {
            status =
                NSLocalizedStringFromTable(@"Installed", @"Preferences", "Compression preferences: RAR helper status");
        }
    }

    self.rarRow.subtitleLabel.stringValue = status;
    [self.formView relayout];
}

- (NSString *)identifier
{
    return NSStringFromClass(self.class);
}

- (NSImage *)toolbarItemImage
{
    NSImage *const image = [NSImage imageWithSystemSymbolName:@"doc.zipper" accessibilityDescription:nil];
    return image ?: [NSImage imageNamed:NSImageNameAdvanced];
}

- (NSString *)toolbarItemLabel
{
    return NSLocalizedStringFromTable(@"Compression", @"Preferences", "Compression preferences tab title");
}

@end
