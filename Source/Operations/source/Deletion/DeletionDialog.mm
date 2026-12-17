// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "DeletionDialog.h"
#include <Operations/Localizable.h>
#include "../Internal.h"
#include <VFS/VFS.h>

@interface NCOpsDeletionDialog ()

@property(strong, nonatomic) IBOutlet NSTextField *Label;
@property(strong, nonatomic) IBOutlet NSButton *primaryActionButton;
@property(strong, nonatomic) IBOutlet NSPopUpButton *auxiliaryActionPopup;

@end

@implementation NCOpsDeletionDialog {
    nc::ops::DeletionType m_DefaultType;
    nc::ops::DeletionType m_ResultType;

    std::shared_ptr<std::vector<VFSListingItem>> m_Items;
    bool m_AllowMoveToTrash;
}

@synthesize allowMoveToTrash = m_AllowMoveToTrash;
@synthesize resultType = m_ResultType;
@synthesize defaultType = m_DefaultType;
@synthesize Label;
@synthesize primaryActionButton;
@synthesize auxiliaryActionPopup;

- (id)initWithItems:(const std::shared_ptr<std::vector<VFSListingItem>> &)_items
{
    using namespace nc::ops;
    self = [super initWithWindowNibName:@""];
    if( self ) {
        m_AllowMoveToTrash = true;
        m_DefaultType = DeletionType::Permanent;
        m_ResultType = DeletionType::Permanent;
        m_Items = _items;
    }

    return self;
}

- (void)loadWindow
{
    using namespace nc::ops;
    NSPanel *const panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0., 0., 380., 110.)
                                                      styleMask:NSWindowStyleMaskTitled
                                                        backing:NSBackingStoreBuffered
                                                          defer:true];
    panel.releasedWhenClosed = false;
    panel.allowsToolTipsWhenApplicationIsInactive = false;

    NSView *const content = panel.contentView;

    NSTextField *const lbl = [NSTextField wrappingLabelWithString:@""];
    lbl.translatesAutoresizingMaskIntoConstraints = false;
    lbl.alignment = NSTextAlignmentLeft;
    [content addSubview:lbl];
    self.Label = lbl;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(OnCancelAction:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    NSButton *const primary_btn = [NSButton buttonWithTitle:@"" target:self action:@selector(onPrimaryAction:)];
    primary_btn.translatesAutoresizingMaskIntoConstraints = false;
    primary_btn.bezelStyle = NSBezelStyleRounded;
    primary_btn.keyEquivalent = @"\r";
    [content addSubview:primary_btn];
    self.primaryActionButton = primary_btn;

    NSPopUpButton *const aux_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:true];
    aux_popup.translatesAutoresizingMaskIntoConstraints = false;
    aux_popup.bezelStyle = NSBezelStyleRounded;
    [aux_popup addItemWithTitle:@""];
    [content addSubview:aux_popup];
    self.auxiliaryActionPopup = aux_popup;

    [NSLayoutConstraint activateConstraints:@[
        [lbl.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [lbl.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [lbl.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [lbl.widthAnchor constraintGreaterThanOrEqualToConstant:340.],

        [aux_popup.topAnchor constraintEqualToAnchor:lbl.bottomAnchor constant:20.],
        [aux_popup.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [aux_popup.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [aux_popup.widthAnchor constraintEqualToConstant:28.],

        [primary_btn.trailingAnchor constraintEqualToAnchor:aux_popup.leadingAnchor constant:-6.],
        [primary_btn.centerYAnchor constraintEqualToAnchor:aux_popup.centerYAnchor],
        [primary_btn.widthAnchor constraintGreaterThanOrEqualToConstant:90.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:primary_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:aux_popup.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
        [cancel_btn.leadingAnchor constraintGreaterThanOrEqualToAnchor:content.leadingAnchor constant:20.],
    ]];

    cancel_btn.nextKeyView = primary_btn;
    primary_btn.nextKeyView = aux_popup;
    aux_popup.nextKeyView = cancel_btn;

    panel.initialFirstResponder = primary_btn;
    self.window = panel;
}

- (void)windowDidLoad
{
    using namespace nc::ops;
    [super windowDidLoad];

    if( m_DefaultType == DeletionType::Trash ) {
        self.primaryActionButton.title = localizable::DeletionDialogMoveToTrashTitle();

        [self.auxiliaryActionPopup addItemWithTitle:localizable::DeletionDialogDeletePermanentlyTitle()];
        self.auxiliaryActionPopup.lastItem.target = self;
        self.auxiliaryActionPopup.lastItem.action = @selector(onAuxActionPermDelete:);
    }
    else if( m_DefaultType == DeletionType::Permanent ) {
        self.primaryActionButton.title = localizable::DeletionDialogDeletePermanentlyTitle();

        if( m_AllowMoveToTrash ) {
            [self.auxiliaryActionPopup addItemWithTitle:localizable::DeletionDialogMoveToTrashTitle()];
            self.auxiliaryActionPopup.lastItem.target = self;
            self.auxiliaryActionPopup.lastItem.action = @selector(onAuxActionTrash:);
        }
        else {
            self.auxiliaryActionPopup.enabled = false;
        }
    }

    [self buildTitle];
}

- (IBAction)onPrimaryAction:(id) [[maybe_unused]] _sender
{
    m_ResultType = m_DefaultType;
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseOK];
}

- (IBAction)onAuxActionTrash:(id) [[maybe_unused]] _sender
{
    m_ResultType = nc::ops::DeletionType::Trash;
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseOK];
}

- (IBAction)onAuxActionPermDelete:(id) [[maybe_unused]] _sender
{
    m_ResultType = nc::ops::DeletionType::Permanent;
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseOK];
}

- (IBAction)OnCancelAction:(id) [[maybe_unused]] _sender
{
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseCancel];
}

- (void)moveRight:(id)sender
{
    [self.window selectNextKeyView:sender];
}

- (void)moveLeft:(id)sender
{
    [self.window selectPreviousKeyView:sender];
}

- (void)buildTitle
{
    using namespace nc::ops;
    if( m_Items->size() == 1 )
        self.Label.stringValue =
            [NSString stringWithFormat:localizable::DeletionDialogDoYouWantToDeleteSingleMessage(),
                                       [NSString stringWithUTF8String:m_Items->front().FilenameC()]];
    else
        self.Label.stringValue = [NSString stringWithFormat:localizable::DeletionDialogDoYouWantToDeleteMultiMessage(),
                                                            [NSNumber numberWithUnsignedLong:m_Items->size()]];
}

@end
