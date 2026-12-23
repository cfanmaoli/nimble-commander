// Copyright (C) 2013-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "GoToFolderSheetController.h"
#include <VFS/VFS.h>
#include <NimbleCommander/Bootstrap/Config.h>
#include <NimbleCommander/States/FilePanels/PanelController.h>
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>
#include <Base/dispatch_cpp.h>
#include <algorithm>
#include <atomic>
#include <memory>

static const auto g_StateGoToKey = "filePanel.goToSheetLastPath";
static constexpr size_t g_MaxCompletionMenuItems = 200;
static constexpr size_t g_MaxCustomFolderIconItems = 16;

static std::vector<unsigned> ListDirsWithPrefix(const VFSListing &_listing, const std::string &_prefix)
{
    std::vector<unsigned> result;

    NSString *const prefix = [NSString stringWithUTF8StdString:_prefix];
    const NSRange range = NSMakeRange(0, prefix.length);

    for( const auto &i : _listing ) {

        if( !i.IsDir() )
            continue;

        if( i.DisplayNameNS().length < range.length )
            continue;

        const auto compare = [i.DisplayNameNS() compare:prefix options:NSCaseInsensitiveSearch range:range];

        if( compare == 0 )
            result.emplace_back(i.Index());
    }

    return result;
}

@interface GoToFolderSheetController ()

@property(nonatomic, readonly) std::string currentDirectory; // return expanded value
@property(nonatomic, readonly) std::string currentFilename;
@property(nonatomic) IBOutlet NSTextField *Text;
@property(nonatomic) IBOutlet NSTextField *Error;
@property(nonatomic) IBOutlet NSButton *GoButton;

- (IBAction)OnGo:(id)sender;
- (IBAction)OnCancel:(id)sender;

@end

@implementation GoToFolderSheetController {
    std::function<void()> m_Handler; // return VFS error code
    VFSListingPtr m_LastListing;
    std::string m_RequestedPath;
    uint64_t m_CompletionGeneration;
    std::shared_ptr<std::atomic_bool> m_CompletionCancel;
}
@synthesize requestedPath = m_RequestedPath;
@synthesize panel;
@synthesize Text;
@synthesize Error;
@synthesize GoButton;

- (id)init
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
    }
    return self;
}

- (void)loadWindow
{
    NSPanel *const panel_win =
        [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 457., 116.)
                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                             NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                     backing:NSBackingStoreBuffered
                                       defer:true];
    panel_win.releasedWhenClosed = false;
    panel_win.autorecalculatesKeyViewLoop = true;
    panel_win.allowsToolTipsWhenApplicationIsInactive = false;

    NSView *const content = panel_win.contentView;

    NSTextField *const label = [NSTextField labelWithString:NSLocalizedString(@"Go to the folder:", "")];
    label.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:label];

    NSTextField *const text = [[NSTextField alloc] initWithFrame:NSZeroRect];
    text.translatesAutoresizingMaskIntoConstraints = false;
    text.usesSingleLineMode = true;
    text.lineBreakMode = NSLineBreakByClipping;
    [content addSubview:text];
    self.Text = text;

    NSTextField *const error_label = [NSTextField labelWithString:@""];
    error_label.translatesAutoresizingMaskIntoConstraints = false;
    error_label.textColor = NSColor.systemRedColor;
    error_label.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    error_label.lineBreakMode = NSLineBreakByTruncatingTail;
    [error_label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addSubview:error_label];
    self.Error = error_label;

    NSButton *const go_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Go", "")
                                                target:self
                                                action:@selector(OnGo:)];
    go_btn.translatesAutoresizingMaskIntoConstraints = false;
    go_btn.bezelStyle = NSBezelStyleRounded;
    go_btn.keyEquivalent = @"\r";
    [content addSubview:go_btn];
    self.GoButton = go_btn;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(OnCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [label.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-20.],

        [text.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:8.],
        [text.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [text.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [text.widthAnchor constraintGreaterThanOrEqualToConstant:417.],

        [go_btn.topAnchor constraintEqualToAnchor:text.bottomAnchor constant:16.],
        [go_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [go_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [go_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:go_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:go_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [error_label.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [error_label.trailingAnchor constraintLessThanOrEqualToAnchor:cancel_btn.leadingAnchor constant:-12.],
        [error_label.centerYAnchor constraintEqualToAnchor:go_btn.centerYAnchor],
    ]];

    panel_win.initialFirstResponder = text;
    self.window = panel_win;
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    if( StateConfig().Has(g_StateGoToKey) ) {
        auto path = StateConfig().GetString(g_StateGoToKey);
        self.Text.stringValue = [NSString stringWithUTF8StdString:path];
    }

    self.Text.delegate = self;
    [self controlTextDidChange:[NSNotification notificationWithName:@"" object:nil]];
}

- (void)showSheetWithParentWindow:(NSWindow *)_window handler:(std::function<void()>)_handler
{
    m_Handler = _handler;
    [_window beginSheet:self.window
        completionHandler:^([[maybe_unused]] NSModalResponse returnCode) {
          self->m_Handler = nullptr;
        }];
}

- (void)cancelPendingCompletion
{
    ++m_CompletionGeneration;
    if( m_CompletionCancel ) {
        m_CompletionCancel->store(true, std::memory_order_release);
        m_CompletionCancel.reset();
    }
}

- (void)dealloc
{
    [self cancelPendingCompletion];
}

- (IBAction)OnGo:(id) [[maybe_unused]] sender
{
    [self cancelPendingCompletion];
    m_RequestedPath = self.Text.stringValue.fileSystemRepresentationSafe;
    m_Handler();
}

- (void)tellLoadingResult:(const std::expected<void, nc::Error> &)_result
{
    if( _result ) {
        StateConfig().Set(g_StateGoToKey, self.Text.stringValue.fileSystemRepresentationSafe);
        [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseStop];
    }
    else { // show error here
        self.Error.stringValue = [NSString stringWithUTF8StdString:_result.error().LocalizedFailureReason()];
    }
}

- (IBAction)OnCancel:(id) [[maybe_unused]] sender
{
    [self cancelPendingCompletion];
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseStop];
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] notification
{
    [self cancelPendingCompletion];
    self.GoButton.enabled = self.Text.stringValue.length > 0;
}

- (void)presentCompletionsForListing:(const VFSListingPtr &)_listing prefix:(const std::string &)_prefix
{
    auto inds = ListDirsWithPrefix(*_listing, _prefix);
    if( inds.empty() ) {
        NSBeep();
        return;
    }

    if( inds.size() == 1 ) {
        [self updateUserInputWithAutocompetion:_listing->Filename(inds.front())];
    }
    else {
        auto menu = [self buildMenuWithElements:inds ofListing:*_listing];
        [menu popUpMenuPositioningItem:nil
                            atLocation:NSMakePoint(self.Text.frame.origin.x, self.Text.frame.origin.y - 10)
                                inView:self.window.contentView];
    }
}

- (BOOL)control:(NSControl *) [[maybe_unused]] control
               textView:(NSTextView *) [[maybe_unused]] textView
    doCommandBySelector:(SEL)commandSelector
{
    if( commandSelector == @selector(insertTab:) ) {
        if( !self.panel.isUniform ) {
            NSBeep();
            return true;
        }

        const std::string p = self.currentDirectory;
        const std::string f = self.currentFilename;
        if( p.empty() ) {
            NSBeep();
            return true;
        }
        const std::string dir_with_slash = p.back() == '/' ? p : p + '/';
        if( m_LastListing && m_LastListing->Directory() == dir_with_slash ) {
            [self presentCompletionsForListing:m_LastListing prefix:f];
            return true;
        }

        [self cancelPendingCompletion];
        const uint64_t gen = m_CompletionGeneration;
        auto cancel_flag = std::make_shared<std::atomic_bool>(false);
        m_CompletionCancel = cancel_flag;
        const VFSHostPtr vfs = self.panel.vfs;
        NSString *const original_text = [self.Text.stringValue copy];
        __weak GoToFolderSheetController *const weak_self = self;

        dispatch_to_background([weak_self, vfs, dir_with_slash, f, gen, cancel_flag, original_text] {
            if( cancel_flag->load(std::memory_order_acquire) )
                return;
            const auto listing = vfs->FetchDirectoryListing(dir_with_slash, VFSFlags::F_NoDotDot, [cancel_flag] {
                return cancel_flag->load(std::memory_order_acquire);
            });
            if( cancel_flag->load(std::memory_order_acquire) )
                return;
            dispatch_to_main_queue([weak_self, listing, f, gen, cancel_flag, original_text] {
                GoToFolderSheetController *const me = weak_self;
                if( me == nil || me->m_CompletionGeneration != gen || cancel_flag->load(std::memory_order_acquire) ||
                    !me.window.visible || ![me.Text.stringValue isEqualToString:original_text] ) {
                    return;
                }
                me->m_CompletionCancel.reset();
                if( listing && *listing ) {
                    me->m_LastListing = *listing;
                    [me presentCompletionsForListing:*listing prefix:f];
                }
                else {
                    NSBeep();
                }
            });
        });

        return true;
    }
    return false;
}

- (NSMenu *)buildMenuWithElements:(const std::vector<unsigned> &)_inds ofListing:(const VFSListing &)_listing
{
    std::vector<NSString *> filenames;
    filenames.reserve(_inds.size());
    for( auto i : _inds )
        filenames.emplace_back(_listing.FilenameNS(i));

    std::ranges::sort(filenames, [](auto _1st, auto _2nd) {
        static const auto opts =
            NSCaseInsensitiveSearch | NSNumericSearch | NSWidthInsensitiveSearch | NSForcedOrderingSearch;
        return [_1st compare:_2nd options:opts] < 0;
    });

    const size_t total = filenames.size();
    const size_t shown = std::min(total, g_MaxCompletionMenuItems);
    const bool use_custom_icons = _listing.Host()->IsNativeFS() && shown <= g_MaxCustomFolderIconItems;
    static const auto icon_size = NSMakeSize(NSFont.systemFontSize, NSFont.systemFontSize);
    NSImage *const generic_folder = [[NSImage imageNamed:NSImageNameFolder] copy];
    generic_folder.size = icon_size;

    NSMenu *menu = [NSMenu new];

    for( size_t idx = 0; idx < shown; ++idx ) {
        NSString *const i = filenames[idx];
        NSMenuItem *it = [NSMenuItem new];
        it.title = i;
        it.target = self;
        it.action = @selector(menuItemClicked:);
        it.representedObject = i;

        NSImage *image = nil;
        if( use_custom_icons ) {
            image = [NSWorkspace.sharedWorkspace
                iconForFile:[[NSString stringWithUTF8StdString:_listing.Directory()] stringByAppendingString:i]];
            image.size = icon_size;
        }
        else {
            image = generic_folder;
        }
        it.image = image;

        [menu addItem:it];
    }

    if( total > shown ) {
        NSMenuItem *const more = [[NSMenuItem alloc]
            initWithTitle:[NSString
                              stringWithFormat:NSLocalizedString(@"… (%zu more)", "Autocomplete overflow indicator"),
                                               total - shown]
                   action:nil
            keyEquivalent:@""];
        more.enabled = false;
        [menu addItem:more];
    }

    return menu;
}

- (void)menuItemClicked:(id)sender
{
    if( auto item = nc::objc_cast<NSMenuItem>(sender) )
        if( auto dir = nc::objc_cast<NSString>(item.representedObject) )
            [self updateUserInputWithAutocompetion:dir.fileSystemRepresentationSafe];
}

- (void)updateUserInputWithAutocompetion:(std::string_view)_dir_name
{
    std::filesystem::path curr = self.Text.stringValue.fileSystemRepresentationSafe;

    if( curr != "/" && curr.has_filename() )
        curr.remove_filename();

    curr /= _dir_name;
    curr += "/";

    self.Text.stringValue = [NSString stringWithUTF8StdString:curr.native()];
}

- (std::string)currentDirectory
{
    std::filesystem::path path = [self.panel expandPath:self.Text.stringValue.fileSystemRepresentationSafe];

    if( path == "/" )
        return path;

    if( path.has_filename() )
        path = path.parent_path();

    return path;
}

- (std::string)currentFilename
{
    std::filesystem::path path = [self.panel expandPath:self.Text.stringValue.fileSystemRepresentationSafe];

    if( path.has_filename() )
        if( path.native().back() != '/' )
            return path.filename().native();
    return "";
}

@end
