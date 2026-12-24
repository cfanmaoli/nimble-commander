// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include <sys/stat.h>
#include <Base/KeyCodes.h>
using namespace nc::base::keycodes;
#include "FileAlreadyExistDialog.h"
#include "../ModalDialogResponses.h"
#include "../Internal.h"
#include <Utility/StringExtras.h>
#include <Utility/SheetWithHotkeys.h>
#include <Utility/ObjCpp.h>

@interface NCOpsFileAlreadyExistWindow : NCSheetWithHotkeys
@end

@implementation NCOpsFileAlreadyExistWindow

- (BOOL)performKeyEquivalent:(NSEvent *)event
{
    if( event.type == NSEventTypeKeyDown && (event.modifierFlags & NSEventModifierFlagShift) &&
        event.keyCode == kVK_Return ) { // mimic Shift+Enter as enter so hotkey can trigger
        return [super performKeyEquivalent:[NSEvent keyEventWithType:NSEventTypeKeyDown
                                                                  location:event.locationInWindow
                                                             modifierFlags:0
                                                                 timestamp:event.timestamp
                                                              windowNumber:event.windowNumber
                                                                   context:nil
                                                                characters:@"\r"
                                               charactersIgnoringModifiers:@"\r"
                                                                 isARepeat:false
                                                                   keyCode:kVK_Return]];
    }
    return [super performKeyEquivalent:event];
}

@end

@interface NCOpsFileAlreadyExistDialog () <NSWindowDelegate>

@property(strong, nonatomic) NSTextField *TargetFilename;
@property(strong, nonatomic) NSTextField *NewFileSize;
@property(strong, nonatomic) NSTextField *ExistingFileSize;
@property(strong, nonatomic) NSTextField *NewFileTime;
@property(strong, nonatomic) NSTextField *ExistingFileTime;
@property(strong, nonatomic) NSButton *RememberCheck;
@property(strong, nonatomic) NSButton *overwriteButton;
@property(strong, nonatomic) NSButton *skipButton;
@property(strong, nonatomic) NSButton *keepBothButton;
@property(strong, nonatomic) NSButton *appendButton;
@property(strong, nonatomic) NSButton *abortButton;

@end

@implementation NCOpsFileAlreadyExistDialog {
    std::string m_DestPath;
    struct stat m_SourceStat;
    struct stat m_DestinationStat;
    std::shared_ptr<nc::ops::AsyncDialogResponse> m_Ctx;
}
@synthesize allowAppending = m_AllowAppending;
@synthesize allowKeepingBoth = m_AllowKeepingBoth;
@synthesize singleItem = m_SingleItem;
@synthesize TargetFilename;
@synthesize NewFileSize;
@synthesize ExistingFileSize;
@synthesize NewFileTime;
@synthesize ExistingFileTime;
@synthesize RememberCheck;
@synthesize overwriteButton;
@synthesize skipButton;
@synthesize keepBothButton;
@synthesize appendButton;
@synthesize abortButton;

- (id)initWithDestPath:(const std::string &)_path
         withSourceStat:(const struct stat &)_src_stat
    withDestinationStat:(const struct stat &)_dst_stat
             andContext:(std::shared_ptr<nc::ops::AsyncDialogResponse>)_ctx
{
    self = [super initWithWindowNibName:@""];
    if( self ) {
        m_DestPath = _path;
        m_SourceStat = _src_stat;
        m_DestinationStat = _dst_stat;
        m_Ctx = _ctx;
        m_AllowAppending = true;
        m_AllowKeepingBoth = false;
        m_SingleItem = false;
    }
    return self;
}

- (void)setAllowAppending:(bool)_allow
{
    m_AllowAppending = _allow;
    if( self.isWindowLoaded )
        self.appendButton.enabled = _allow;
}

- (void)setAllowKeepingBoth:(bool)_allow
{
    m_AllowKeepingBoth = _allow;
    if( self.isWindowLoaded )
        self.keepBothButton.enabled = _allow;
}

- (void)setSingleItem:(bool)_single
{
    m_SingleItem = _single;
    if( self.isWindowLoaded )
        self.RememberCheck.hidden = _single;
}

- (void)loadWindow
{
    using namespace nc::ops;
    const auto style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    NCOpsFileAlreadyExistWindow *const win =
        [[NCOpsFileAlreadyExistWindow alloc] initWithContentRect:NSMakeRect(0., 0., 529., 202.)
                                                       styleMask:style
                                                         backing:NSBackingStoreBuffered
                                                           defer:true];
    win.releasedWhenClosed = false;
    win.allowsToolTipsWhenApplicationIsInactive = false;
    win.autorecalculatesKeyViewLoop = false;
    win.delegate = self;

    NSView *const content = win.contentView;

    NSTextField *const title_tf = [NSTextField labelWithString:NSLocalizedString(@"File already exists", "")];
    title_tf.translatesAutoresizingMaskIntoConstraints = false;
    title_tf.font = [NSFont boldSystemFontOfSize:NSFont.systemFontSize];
    title_tf.alignment = NSTextAlignmentCenter;
    [content addSubview:title_tf];

    NSTextField *const target_tf = [NSTextField labelWithString:@""];
    target_tf.translatesAutoresizingMaskIntoConstraints = false;
    target_tf.usesSingleLineMode = true;
    target_tf.lineBreakMode = NSLineBreakByTruncatingHead;
    [target_tf setContentHuggingPriority:1. forOrientation:NSLayoutConstraintOrientationHorizontal];
    [target_tf setContentCompressionResistancePriority:1. forOrientation:NSLayoutConstraintOrientationHorizontal];
    [content addSubview:target_tf];
    self.TargetFilename = target_tf;

    NSBox *const top_sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    top_sep.translatesAutoresizingMaskIntoConstraints = false;
    top_sep.boxType = NSBoxSeparator;
    [content addSubview:top_sep];

    NSTextField *const new_lbl = [NSTextField labelWithString:NSLocalizedString(@"New:", "")];
    new_lbl.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:new_lbl];

    NSTextField *const new_size = [NSTextField labelWithString:@""];
    new_size.translatesAutoresizingMaskIntoConstraints = false;
    new_size.alignment = NSTextAlignmentRight;
    [content addSubview:new_size];
    self.NewFileSize = new_size;

    NSTextField *const new_time = [NSTextField labelWithString:@""];
    new_time.translatesAutoresizingMaskIntoConstraints = false;
    new_time.alignment = NSTextAlignmentRight;
    [content addSubview:new_time];
    self.NewFileTime = new_time;

    NSTextField *const exist_lbl = [NSTextField labelWithString:NSLocalizedString(@"Existing:", "")];
    exist_lbl.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:exist_lbl];

    NSTextField *const exist_size = [NSTextField labelWithString:@""];
    exist_size.translatesAutoresizingMaskIntoConstraints = false;
    exist_size.alignment = NSTextAlignmentRight;
    [content addSubview:exist_size];
    self.ExistingFileSize = exist_size;

    NSTextField *const exist_time = [NSTextField labelWithString:@""];
    exist_time.translatesAutoresizingMaskIntoConstraints = false;
    exist_time.alignment = NSTextAlignmentRight;
    [content addSubview:exist_time];
    self.ExistingFileTime = exist_time;

    NSBox *const bottom_sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    bottom_sep.translatesAutoresizingMaskIntoConstraints = false;
    bottom_sep.boxType = NSBoxSeparator;
    [content addSubview:bottom_sep];

    NSButton *const remember_cb = [NSButton checkboxWithTitle:NSLocalizedString(@"Apply to all", "")
                                                       target:nil
                                                       action:nil];
    remember_cb.translatesAutoresizingMaskIntoConstraints = false;
    remember_cb.toolTip = NSLocalizedString(@"Hold Shift to apply to all (^A)", "");
    [content addSubview:remember_cb];
    self.RememberCheck = remember_cb;

    auto make_btn = ^(NSString *title, SEL action, NSString *tooltip, NSString *key_eq) {
      NSButton *const btn = [NSButton buttonWithTitle:title target:self action:action];
      btn.translatesAutoresizingMaskIntoConstraints = false;
      btn.bezelStyle = NSBezelStyleRounded;
      btn.toolTip = tooltip;
      if( key_eq )
          btn.keyEquivalent = key_eq;
      [content addSubview:btn];
      return btn;
    };

    NSButton *const abort_btn = make_btn(NSLocalizedString(@"Abort", ""), @selector(OnCancel:), @"\u238B", @"\x1b");
    NSButton *const append_btn = make_btn(NSLocalizedString(@"Append", ""), @selector(OnAppend:), @"^P", nil);
    NSButton *const keep_btn = make_btn(NSLocalizedString(@"Keep Both", ""), @selector(OnKeepBoth:), @"^K", nil);
    NSButton *const skip_btn = make_btn(NSLocalizedString(@"Skip", ""), @selector(OnSkip:), @"^S", nil);
    NSButton *const overwrite_btn =
        make_btn(NSLocalizedString(@"Overwrite", ""), @selector(OnOverwrite:), @"^O", @"\r");

    self.abortButton = abort_btn;
    self.appendButton = append_btn;
    self.keepBothButton = keep_btn;
    self.skipButton = skip_btn;
    self.overwriteButton = overwrite_btn;

    NSPopUpButton *const overwrite_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:true];
    overwrite_popup.translatesAutoresizingMaskIntoConstraints = false;
    overwrite_popup.bezelStyle = NSBezelStyleRounded;
    NSMenuItem *const dummy_item = [[NSMenuItem alloc] initWithTitle:@"" action:nil keyEquivalent:@""];
    dummy_item.hidden = true;
    dummy_item.toolTip = NSLocalizedString(@"Otherwise the item will be skipped", "");
    [overwrite_popup.menu addItem:dummy_item];
    NSMenuItem *const older_item = [[NSMenuItem alloc] initWithTitle:NSLocalizedString(@"Overwrite Older", "")
                                                              action:@selector(OnOverwriteOlder:)
                                                       keyEquivalent:@""];
    older_item.target = self;
    older_item.toolTip = NSLocalizedString(@"Otherwise the item will be skipped", "");
    [overwrite_popup.menu addItem:older_item];
    [content addSubview:overwrite_popup];

    // Key view loop matching XIB
    overwrite_btn.nextKeyView = overwrite_popup;
    overwrite_popup.nextKeyView = remember_cb;
    remember_cb.nextKeyView = abort_btn;
    abort_btn.nextKeyView = append_btn;
    append_btn.nextKeyView = keep_btn;
    keep_btn.nextKeyView = skip_btn;
    skip_btn.nextKeyView = overwrite_btn;

    [NSLayoutConstraint activateConstraints:@[
        [title_tf.topAnchor constraintEqualToAnchor:content.topAnchor constant:8.],
        [title_tf.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [title_tf.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [target_tf.topAnchor constraintEqualToAnchor:title_tf.bottomAnchor constant:8.],
        [target_tf.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [target_tf.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [target_tf.widthAnchor constraintLessThanOrEqualToConstant:700.],

        [top_sep.topAnchor constraintEqualToAnchor:target_tf.bottomAnchor constant:8.],
        [top_sep.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [top_sep.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],

        [new_lbl.topAnchor constraintEqualToAnchor:top_sep.bottomAnchor constant:8.],
        [new_lbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [new_lbl.widthAnchor constraintGreaterThanOrEqualToConstant:73.],

        [new_size.firstBaselineAnchor constraintEqualToAnchor:new_lbl.firstBaselineAnchor],
        [new_size.leadingAnchor constraintGreaterThanOrEqualToAnchor:new_lbl.trailingAnchor constant:8.],
        [new_size.widthAnchor constraintEqualToConstant:186.],

        [new_time.leadingAnchor constraintEqualToAnchor:new_size.trailingAnchor constant:8.],
        [new_time.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [new_time.firstBaselineAnchor constraintEqualToAnchor:new_size.firstBaselineAnchor],
        [new_time.widthAnchor constraintGreaterThanOrEqualToConstant:194.],

        [exist_lbl.topAnchor constraintEqualToAnchor:new_lbl.bottomAnchor constant:8.],
        [exist_lbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [exist_lbl.trailingAnchor constraintEqualToAnchor:new_lbl.trailingAnchor],
        [exist_lbl.widthAnchor constraintGreaterThanOrEqualToConstant:73.],

        [exist_size.leadingAnchor constraintEqualToAnchor:new_size.leadingAnchor],
        [exist_size.leadingAnchor constraintGreaterThanOrEqualToAnchor:exist_lbl.trailingAnchor constant:8.],
        [exist_size.trailingAnchor constraintEqualToAnchor:new_size.trailingAnchor],
        [exist_size.firstBaselineAnchor constraintEqualToAnchor:exist_lbl.firstBaselineAnchor],
        [exist_size.widthAnchor constraintEqualToConstant:186.],

        [exist_time.leadingAnchor constraintEqualToAnchor:exist_size.trailingAnchor constant:8.],
        [exist_time.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [exist_time.firstBaselineAnchor constraintEqualToAnchor:exist_size.firstBaselineAnchor],
        [exist_time.widthAnchor constraintGreaterThanOrEqualToConstant:194.],

        [bottom_sep.topAnchor constraintEqualToAnchor:exist_lbl.bottomAnchor constant:8.],
        [bottom_sep.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [bottom_sep.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],

        [remember_cb.topAnchor constraintEqualToAnchor:bottom_sep.bottomAnchor constant:8.],
        [remember_cb.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],

        [abort_btn.topAnchor constraintEqualToAnchor:remember_cb.bottomAnchor constant:16.],
        [abort_btn.leadingAnchor constraintGreaterThanOrEqualToAnchor:content.leadingAnchor constant:20.],
        [abort_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [append_btn.leadingAnchor constraintEqualToAnchor:abort_btn.trailingAnchor constant:12.],
        [append_btn.firstBaselineAnchor constraintEqualToAnchor:abort_btn.firstBaselineAnchor],
        [append_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [keep_btn.leadingAnchor constraintEqualToAnchor:append_btn.trailingAnchor constant:12.],
        [keep_btn.firstBaselineAnchor constraintEqualToAnchor:append_btn.firstBaselineAnchor],
        [keep_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [skip_btn.leadingAnchor constraintEqualToAnchor:keep_btn.trailingAnchor constant:12.],
        [skip_btn.firstBaselineAnchor constraintEqualToAnchor:abort_btn.firstBaselineAnchor],
        [skip_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [overwrite_btn.leadingAnchor constraintEqualToAnchor:skip_btn.trailingAnchor constant:12.],
        [overwrite_btn.firstBaselineAnchor constraintEqualToAnchor:skip_btn.firstBaselineAnchor],
        [overwrite_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [overwrite_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [overwrite_popup.leadingAnchor constraintEqualToAnchor:overwrite_btn.trailingAnchor constant:6.],
        [overwrite_popup.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [overwrite_popup.firstBaselineAnchor constraintEqualToAnchor:overwrite_btn.firstBaselineAnchor],
        [overwrite_popup.widthAnchor constraintEqualToConstant:28.],
    ]];

    win.initialFirstResponder = overwrite_btn;
    self.window = win;
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    self.TargetFilename.stringValue = [NSString stringWithUTF8StdString:m_DestPath];

    const auto formatter = [[NSDateFormatter alloc] init];
    formatter.timeStyle = NSDateFormatterMediumStyle;
    formatter.dateStyle = NSDateFormatterMediumStyle;

    const auto old_date = [NSDate dateWithTimeIntervalSince1970:static_cast<double>(m_SourceStat.st_mtime)];
    self.NewFileTime.stringValue = [formatter stringFromDate:old_date];
    const auto new_date = [NSDate dateWithTimeIntervalSince1970:static_cast<double>(m_DestinationStat.st_mtime)];
    self.ExistingFileTime.stringValue = [formatter stringFromDate:new_date];

    self.NewFileSize.integerValue = m_SourceStat.st_size;
    self.ExistingFileSize.integerValue = m_DestinationStat.st_size;
    self.RememberCheck.state = NSControlStateValueOff;
    self.RememberCheck.hidden = m_SingleItem;
    self.appendButton.enabled = m_AllowAppending;
    self.keepBothButton.enabled = m_AllowKeepingBoth;

    NCSheetWithHotkeys *sheet = nc::objc_cast<NCSheetWithHotkeys>(self.window);
    sheet.onCtrlA = [sheet makeClickHotkey:self.RememberCheck];
    sheet.onCtrlK = [sheet makeClickHotkey:self.keepBothButton];
    sheet.onCtrlO = [sheet makeClickHotkey:self.overwriteButton];
    sheet.onCtrlP = [sheet makeClickHotkey:self.appendButton];
    sheet.onCtrlS = [sheet makeClickHotkey:self.skipButton];
}

- (IBAction)OnOverwrite:(id) [[maybe_unused]] _sender
{
    [self endDialogWithReturnCode:nc::ops::NSModalResponseOverwrite];
}

- (IBAction)OnOverwriteOlder:(id) [[maybe_unused]] _sender
{
    [self endDialogWithReturnCode:nc::ops::NSModalResponseOverwriteOld];
}

- (IBAction)OnSkip:(id) [[maybe_unused]] _sender
{
    [self endDialogWithReturnCode:nc::ops::NSModalResponseSkip];
}

- (IBAction)OnAppend:(id) [[maybe_unused]] _sender
{
    [self endDialogWithReturnCode:nc::ops::NSModalResponseAppend];
}

- (IBAction)OnCancel:(id) [[maybe_unused]] _sender
{
    [self endDialogWithReturnCode:nc::ops::NSModalResponseStop];
}

- (IBAction)OnKeepBoth:(id) [[maybe_unused]] _sender
{
    [self endDialogWithReturnCode:nc::ops::NSModalResponseKeepBoth];
}

- (void)endDialogWithReturnCode:(NSInteger)_returnCode
{
    if( (NSEvent.modifierFlags & NSEventModifierFlagShift) != 0 )
        self.RememberCheck.state = NSControlStateValueOn;

    if( m_Ctx )
        m_Ctx->SetApplyToAll(self.RememberCheck.state == NSControlStateValueOn);

    [self.window.sheetParent endSheet:self.window returnCode:_returnCode];
}

- (void)moveRight:(id)sender
{
    [self.window selectNextKeyView:sender];
}

- (void)moveLeft:(id)sender
{
    [self.window selectPreviousKeyView:sender];
}

@end
