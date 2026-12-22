// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "AttrsChangingDialog.h"
#include <VFS/VFS.h>
#include <Base/algo.h>
#include <sys/types.h>
#include <sys/stat.h>
#include "../Internal.h"
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>

#include <algorithm>

// using namespace nc::ops;

@interface NCOpsAttrsChangingDialog () <NSWindowDelegate>

@property(strong, nonatomic) NSTextField *titleLabel;

@property(strong, nonatomic) NSStackView *stackView;
@property(strong, nonatomic) NSView *permissionsBlockView;
@property(strong, nonatomic) NSView *ownageBlockView;
@property(strong, nonatomic) NSView *flagsBlockView;
@property(strong, nonatomic) NSView *timesBlockView;

@property(strong, nonatomic) NSButton *permUsrR;
@property(strong, nonatomic) NSButton *permUsrW;
@property(strong, nonatomic) NSButton *permUsrX;
@property(strong, nonatomic) NSButton *permGrpR;
@property(strong, nonatomic) NSButton *permGrpW;
@property(strong, nonatomic) NSButton *permGrpX;
@property(strong, nonatomic) NSButton *permOthR;
@property(strong, nonatomic) NSButton *permOthW;
@property(strong, nonatomic) NSButton *permOthX;
@property(strong, nonatomic) NSButton *permSUID;
@property(strong, nonatomic) NSButton *permSGID;
@property(strong, nonatomic) NSButton *permSticky;

@property(strong, nonatomic) NSPopUpButton *userPopup;
@property(strong, nonatomic) NSPopUpButton *groupPopup;

@property(strong, nonatomic) NSButton *flagUAppend;
@property(strong, nonatomic) NSButton *flagUImmutable;
@property(strong, nonatomic) NSButton *flagUHidden;
@property(strong, nonatomic) NSButton *flagUNodump;
@property(strong, nonatomic) NSButton *flagUOpaque;
@property(strong, nonatomic) NSButton *flagUTracked;
@property(strong, nonatomic) NSButton *flagUCompressed;
@property(strong, nonatomic) NSButton *flagUDataVault;
@property(strong, nonatomic) NSButton *flagSAppend;
@property(strong, nonatomic) NSButton *flagSImmutable;
@property(strong, nonatomic) NSButton *flagSArchived;
@property(strong, nonatomic) NSButton *flagSNounlink;
@property(strong, nonatomic) NSButton *flagSRestricted;
@property(strong, nonatomic) NSButton *flagSFirmlink;
@property(strong, nonatomic) NSButton *flagSDataless;

@property(strong, nonatomic) NSDatePicker *timesATime;
@property(strong, nonatomic) NSButton *timesATimeCheckbox;
@property(strong, nonatomic) NSDatePicker *timesMTime;
@property(strong, nonatomic) NSButton *timesMTimeCheckbox;
@property(strong, nonatomic) NSDatePicker *timesCTime;
@property(strong, nonatomic) NSButton *timesCTimeCheckbox;
@property(strong, nonatomic) NSDatePicker *timesBTime;
@property(strong, nonatomic) NSButton *timesBTimeCheckbox;

@property(strong, nonatomic) NSButton *processSubfolders;
@end

namespace nc::ops::attr {

static AttrsChangingCommand::Permissions ExtractCommonPermissions(const std::vector<VFSListingItem> &_items);
static AttrsChangingCommand::Ownage ExtractCommonOwnage(const std::vector<VFSListingItem> &_items);
static AttrsChangingCommand::Flags ExtractCommonFlags(const std::vector<VFSListingItem> &_items);
static AttrsChangingCommand::Times ExtractCommonTimes(const std::vector<VFSListingItem> &_items);

static NSString *UserToString(const VFSUser &_user);
static NSString *GroupToString(const VFSGroup &_group);
static NSString *Title(const std::vector<VFSListingItem> &_items);

static NSImage *UserIcon();
static NSImage *GroupIcon();
static const auto g_MixedOwnageTitle = @"[???]";

} // namespace nc::ops::attr

@implementation NCOpsAttrsChangingDialog {
    std::vector<VFSListingItem> m_Items;
    bool m_ItemsHaveDirectories;
    nc::ops::AttrsChangingCommand::Permissions m_CommonItemsPermissions;
    nc::ops::AttrsChangingCommand::Ownage m_CommonItemsOwnage;
    nc::ops::AttrsChangingCommand::Flags m_CommonItemsFlags;
    nc::ops::AttrsChangingCommand::Times m_CommonItemsTimes;
    VFSHostPtr m_VFS;

    bool m_ProcessSubfolders;
    bool m_AccessRightsBlockShown;
    bool m_OwnageBlockShown;
    bool m_FlagsBlockShown;
    bool m_TimesBlockShown;

    nc::ops::AttrsChangingCommand m_Command;
    std::vector<VFSUser> m_Users;
    std::vector<VFSGroup> m_Groups;
}

@synthesize command = m_Command;
@synthesize titleLabel;
@synthesize stackView;
@synthesize permissionsBlockView;
@synthesize ownageBlockView;
@synthesize flagsBlockView;
@synthesize timesBlockView;
@synthesize permUsrR;
@synthesize permUsrW;
@synthesize permUsrX;
@synthesize permGrpR;
@synthesize permGrpW;
@synthesize permGrpX;
@synthesize permOthR;
@synthesize permOthW;
@synthesize permOthX;
@synthesize permSUID;
@synthesize permSGID;
@synthesize permSticky;
@synthesize userPopup;
@synthesize groupPopup;
@synthesize flagUAppend;
@synthesize flagUImmutable;
@synthesize flagUHidden;
@synthesize flagUNodump;
@synthesize flagUOpaque;
@synthesize flagUTracked;
@synthesize flagUCompressed;
@synthesize flagUDataVault;
@synthesize flagSAppend;
@synthesize flagSImmutable;
@synthesize flagSArchived;
@synthesize flagSNounlink;
@synthesize flagSRestricted;
@synthesize flagSFirmlink;
@synthesize flagSDataless;
@synthesize timesATime;
@synthesize timesATimeCheckbox;
@synthesize timesMTime;
@synthesize timesMTimeCheckbox;
@synthesize timesCTime;
@synthesize timesCTimeCheckbox;
@synthesize timesBTime;
@synthesize timesBTimeCheckbox;
@synthesize processSubfolders;

- (instancetype)initWithItems:(std::vector<VFSListingItem>)_items
{
    if( _items.empty() )
        throw std::invalid_argument("NCOpsAttrsChangingDialog: input array can't be empty");
    const auto &host = _items.front().Host();
    auto users = host->FetchUsers().value_or(std::vector<VFSUser>{});
    auto groups = host->FetchGroups().value_or(std::vector<VFSGroup>{});
    return [self initWithItems:std::move(_items) users:std::move(users) groups:std::move(groups)];
}

- (instancetype)initWithItems:(std::vector<VFSListingItem>)_items
                        users:(std::vector<VFSUser>)_users
                       groups:(std::vector<VFSGroup>)_groups
{
    using namespace nc::ops;
    using namespace nc::ops::attr;
    if( _items.empty() )
        throw std::invalid_argument("NCOpsAttrsChangingDialog: input array can't be empty");
    if( !all_equal(begin(_items), end(_items), [](auto &i) { return i.Host(); }) )
        throw std::invalid_argument("NCOpsAttrsChangingDialog: input items must have a same vfs host");

    self = [super initWithWindowNibName:@""];
    if( !self )
        return nil;

    m_Items = std::move(_items);
    m_ItemsHaveDirectories = std::ranges::any_of(m_Items, [](auto &i) { return i.IsDir(); });
    m_CommonItemsPermissions = ExtractCommonPermissions(m_Items);
    m_CommonItemsOwnage = ExtractCommonOwnage(m_Items);
    m_CommonItemsFlags = ExtractCommonFlags(m_Items);
    m_CommonItemsTimes = ExtractCommonTimes(m_Items);
    m_VFS = m_Items.front().Host();
    m_ProcessSubfolders = false;
    m_Users = std::move(_users);
    m_Groups = std::move(_groups);

    const auto vfs_features = m_VFS->Features();
    m_AccessRightsBlockShown = vfs_features & nc::vfs::HostFeatures::SetPermissions;
    m_OwnageBlockShown = (vfs_features & nc::vfs::HostFeatures::SetOwnership) && !m_Users.empty() && !m_Groups.empty();
    m_FlagsBlockShown = vfs_features & nc::vfs::HostFeatures::SetFlags;
    m_TimesBlockShown = vfs_features & nc::vfs::HostFeatures::SetTimes;

    return self;
}

- (NSView *)buildPermissionsBlock
{
    using namespace nc::ops;
    NSView *const block = [[NSView alloc] initWithFrame:NSZeroRect];
    block.translatesAutoresizingMaskIntoConstraints = false;
    [block setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    [block setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                    forOrientation:NSLayoutConstraintOrientationVertical];

    auto make_lbl = ^(NSString *title, NSTextAlignment align) {
      NSTextField *const tf = [NSTextField labelWithString:title];
      tf.translatesAutoresizingMaskIntoConstraints = false;
      tf.alignment = align;
      [block addSubview:tf];
      return tf;
    };
    auto make_perm_cb = ^(NSString *title) {
      NSButton *const cb = [NSButton checkboxWithTitle:title target:self action:@selector(onPermCheckbox:)];
      cb.translatesAutoresizingMaskIntoConstraints = false;
      cb.allowsMixedState = true;
      [block addSubview:cb];
      return cb;
    };

    NSTextField *const read_lbl = make_lbl(NSLocalizedString(@"Read", ""), NSTextAlignmentCenter);
    NSTextField *const write_lbl = make_lbl(NSLocalizedString(@"Write", ""), NSTextAlignmentCenter);
    NSTextField *const exec_lbl = make_lbl(NSLocalizedString(@"Exec", ""), NSTextAlignmentCenter);

    NSTextField *const owner_lbl = make_lbl(NSLocalizedString(@"Owner:", ""), NSTextAlignmentRight);
    NSTextField *const group_lbl = make_lbl(NSLocalizedString(@"Group:", ""), NSTextAlignmentRight);
    NSTextField *const others_lbl = make_lbl(NSLocalizedString(@"Others:", ""), NSTextAlignmentRight);

    self.permUsrR = make_perm_cb(@"");
    self.permUsrW = make_perm_cb(@"");
    self.permUsrX = make_perm_cb(@"");
    self.permGrpR = make_perm_cb(@"");
    self.permGrpW = make_perm_cb(@"");
    self.permGrpX = make_perm_cb(@"");
    self.permOthR = make_perm_cb(@"");
    self.permOthW = make_perm_cb(@"");
    self.permOthX = make_perm_cb(@"");

    NSTextField *const add_lbl = make_lbl(NSLocalizedString(@"Additional access rights", ""), NSTextAlignmentLeft);
    self.permSUID = make_perm_cb(NSLocalizedString(@"Set UID on execution", ""));
    self.permSGID = make_perm_cb(NSLocalizedString(@"Set GID on execution", ""));
    self.permSticky = make_perm_cb(NSLocalizedString(@"Sticky bit", ""));

    NSBox *const sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    sep.translatesAutoresizingMaskIntoConstraints = false;
    sep.boxType = NSBoxSeparator;
    [block addSubview:sep];

    [NSLayoutConstraint activateConstraints:@[
        [read_lbl.topAnchor constraintEqualToAnchor:block.topAnchor constant:12.],
        [write_lbl.firstBaselineAnchor constraintEqualToAnchor:read_lbl.firstBaselineAnchor],
        [exec_lbl.firstBaselineAnchor constraintEqualToAnchor:read_lbl.firstBaselineAnchor],
        [write_lbl.leadingAnchor constraintEqualToAnchor:read_lbl.trailingAnchor constant:6.],
        [exec_lbl.leadingAnchor constraintEqualToAnchor:write_lbl.trailingAnchor constant:6.],
        [exec_lbl.trailingAnchor constraintEqualToAnchor:block.centerXAnchor constant:-16.],

        [self.permUsrR.topAnchor constraintEqualToAnchor:read_lbl.bottomAnchor constant:8.],
        [self.permUsrR.centerXAnchor constraintEqualToAnchor:read_lbl.centerXAnchor],
        [self.permUsrW.centerXAnchor constraintEqualToAnchor:write_lbl.centerXAnchor],
        [self.permUsrW.centerYAnchor constraintEqualToAnchor:self.permUsrR.centerYAnchor],
        [self.permUsrX.centerXAnchor constraintEqualToAnchor:exec_lbl.centerXAnchor],
        [self.permUsrX.centerYAnchor constraintEqualToAnchor:self.permUsrR.centerYAnchor],

        [self.permGrpR.topAnchor constraintEqualToAnchor:self.permUsrR.bottomAnchor constant:6.],
        [self.permGrpR.centerXAnchor constraintEqualToAnchor:read_lbl.centerXAnchor],
        [self.permGrpW.centerXAnchor constraintEqualToAnchor:write_lbl.centerXAnchor],
        [self.permGrpW.centerYAnchor constraintEqualToAnchor:self.permGrpR.centerYAnchor],
        [self.permGrpX.centerXAnchor constraintEqualToAnchor:exec_lbl.centerXAnchor],
        [self.permGrpX.centerYAnchor constraintEqualToAnchor:self.permGrpR.centerYAnchor],

        [self.permOthR.topAnchor constraintEqualToAnchor:self.permGrpR.bottomAnchor constant:6.],
        [self.permOthR.centerXAnchor constraintEqualToAnchor:read_lbl.centerXAnchor],
        [self.permOthW.centerXAnchor constraintEqualToAnchor:write_lbl.centerXAnchor],
        [self.permOthW.centerYAnchor constraintEqualToAnchor:self.permOthR.centerYAnchor],
        [self.permOthX.centerXAnchor constraintEqualToAnchor:exec_lbl.centerXAnchor],
        [self.permOthX.centerYAnchor constraintEqualToAnchor:self.permOthR.centerYAnchor],
        [self.permOthR.bottomAnchor constraintEqualToAnchor:block.bottomAnchor constant:-12.],

        [owner_lbl.trailingAnchor constraintEqualToAnchor:self.permUsrR.leadingAnchor constant:-8.],
        [owner_lbl.centerYAnchor constraintEqualToAnchor:self.permUsrR.centerYAnchor],
        [owner_lbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:block.leadingAnchor constant:20.],
        [owner_lbl.widthAnchor constraintGreaterThanOrEqualToConstant:55.],

        [group_lbl.trailingAnchor constraintEqualToAnchor:owner_lbl.trailingAnchor],
        [group_lbl.centerYAnchor constraintEqualToAnchor:self.permGrpR.centerYAnchor],
        [group_lbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:block.leadingAnchor constant:20.],
        [group_lbl.widthAnchor constraintGreaterThanOrEqualToConstant:55.],

        [others_lbl.trailingAnchor constraintEqualToAnchor:owner_lbl.trailingAnchor],
        [others_lbl.centerYAnchor constraintEqualToAnchor:self.permOthR.centerYAnchor],
        [others_lbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:block.leadingAnchor constant:20.],
        [others_lbl.widthAnchor constraintGreaterThanOrEqualToConstant:55.],

        [add_lbl.leadingAnchor constraintEqualToAnchor:block.centerXAnchor constant:16.],
        [add_lbl.firstBaselineAnchor constraintEqualToAnchor:exec_lbl.firstBaselineAnchor],
        [add_lbl.trailingAnchor constraintLessThanOrEqualToAnchor:block.trailingAnchor constant:-20.],

        [self.permSUID.leadingAnchor constraintEqualToAnchor:add_lbl.leadingAnchor],
        [self.permSUID.centerYAnchor constraintEqualToAnchor:self.permUsrX.centerYAnchor],
        [self.permSUID.trailingAnchor constraintLessThanOrEqualToAnchor:block.trailingAnchor constant:-20.],

        [self.permSGID.leadingAnchor constraintEqualToAnchor:add_lbl.leadingAnchor],
        [self.permSGID.topAnchor constraintEqualToAnchor:self.permSUID.bottomAnchor constant:6.],
        [self.permSGID.trailingAnchor constraintLessThanOrEqualToAnchor:block.trailingAnchor constant:-20.],

        [self.permSticky.leadingAnchor constraintEqualToAnchor:add_lbl.leadingAnchor],
        [self.permSticky.topAnchor constraintEqualToAnchor:self.permSGID.bottomAnchor constant:6.],
        [self.permSticky.trailingAnchor constraintLessThanOrEqualToAnchor:block.trailingAnchor constant:-20.],

        [sep.leadingAnchor constraintEqualToAnchor:block.leadingAnchor constant:20.],
        [sep.trailingAnchor constraintEqualToAnchor:block.trailingAnchor constant:-20.],
        [sep.bottomAnchor constraintEqualToAnchor:block.bottomAnchor],
    ]];

    return block;
}

- (NSView *)buildFlagsBlock
{
    using namespace nc::ops;
    NSView *const block = [[NSView alloc] initWithFrame:NSZeroRect];
    block.translatesAutoresizingMaskIntoConstraints = false;
    [block setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    [block setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                    forOrientation:NSLayoutConstraintOrientationVertical];

    NSTextField *const user_hdr = [NSTextField labelWithString:NSLocalizedString(@"User flags", "")];
    user_hdr.translatesAutoresizingMaskIntoConstraints = false;
    [block addSubview:user_hdr];

    NSTextField *const sys_hdr = [NSTextField labelWithString:NSLocalizedString(@"System flags", "")];
    sys_hdr.translatesAutoresizingMaskIntoConstraints = false;
    [block addSubview:sys_hdr];

    auto make_flag = ^(NSString *title, NSString *tooltip, bool enabled) {
      NSButton *const cb = [NSButton checkboxWithTitle:title
                                                target:enabled ? self : nil
                                                action:enabled ? @selector(onFlagCheckbox:) : nil];
      cb.translatesAutoresizingMaskIntoConstraints = false;
      cb.toolTip = tooltip;
      cb.enabled = enabled;
      [block addSubview:cb];
      return cb;
    };

    self.flagUAppend = make_flag(NSLocalizedString(@"Append-only", ""), @"UF_APPEND", true);
    self.flagUImmutable = make_flag(NSLocalizedString(@"Immutable", ""), @"UF_IMMUTABLE", true);
    self.flagUHidden = make_flag(NSLocalizedString(@"Hidden", ""), @"UF_HIDDEN", true);
    self.flagUNodump = make_flag(NSLocalizedString(@"No dump", ""), @"UF_NODUMP", true);
    self.flagUOpaque = make_flag(NSLocalizedString(@"Opaque", ""), @"UF_OPAQUE", true);
    self.flagUTracked = make_flag(NSLocalizedString(@"Tracked", ""), @"UF_TRACKED", true);
    self.flagUCompressed = make_flag(NSLocalizedString(@"Compressed", ""), @"UF_COMPRESSED", false);
    self.flagUDataVault = make_flag(NSLocalizedString(@"Data vault", ""), @"UF_DATAVAULT", false);

    self.flagSAppend = make_flag(NSLocalizedString(@"Append-only", ""), @"SF_APPEND", true);
    self.flagSImmutable = make_flag(NSLocalizedString(@"Immutable", ""), @"SF_IMMUTABLE", true);
    self.flagSArchived = make_flag(NSLocalizedString(@"Archived", ""), @"SF_ARCHIVED", true);
    self.flagSNounlink = make_flag(NSLocalizedString(@"No unlink", ""), @"SF_NOUNLINK", true);
    self.flagSRestricted = make_flag(NSLocalizedString(@"Restricted", ""), @"SF_RESTRICTED", true);
    self.flagSFirmlink = make_flag(NSLocalizedString(@"Firmlink", ""), @"SF_FIRMLINK", true);
    self.flagSDataless = make_flag(NSLocalizedString(@"Dataless", ""), @"SF_DATALESS", false);

    NSBox *const sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    sep.translatesAutoresizingMaskIntoConstraints = false;
    sep.boxType = NSBoxSeparator;
    [block addSubview:sep];

    NSArray<NSButton *> *const user_flags = @[
        self.flagUAppend,
        self.flagUImmutable,
        self.flagUHidden,
        self.flagUNodump,
        self.flagUOpaque,
        self.flagUTracked,
        self.flagUCompressed,
        self.flagUDataVault,
    ];
    NSArray<NSButton *> *const sys_flags = @[
        self.flagSAppend,
        self.flagSImmutable,
        self.flagSArchived,
        self.flagSNounlink,
        self.flagSRestricted,
        self.flagSFirmlink,
        self.flagSDataless,
    ];

    NSMutableArray<NSLayoutConstraint *> *const c = [NSMutableArray arrayWithArray:@[
        [user_hdr.topAnchor constraintEqualToAnchor:block.topAnchor constant:12.],
        [user_hdr.widthAnchor constraintGreaterThanOrEqualToConstant:100.],
        [user_hdr.leadingAnchor constraintGreaterThanOrEqualToAnchor:block.leadingAnchor constant:20.],
        [user_hdr.trailingAnchor constraintEqualToAnchor:block.centerXAnchor constant:-16.],

        [sys_hdr.firstBaselineAnchor constraintEqualToAnchor:user_hdr.firstBaselineAnchor],
        [sys_hdr.leadingAnchor constraintEqualToAnchor:block.centerXAnchor constant:16.],
        [sys_hdr.trailingAnchor constraintLessThanOrEqualToAnchor:block.trailingAnchor constant:-20.],

        [sep.topAnchor constraintEqualToAnchor:self.flagUDataVault.bottomAnchor constant:12.],
        [sep.leadingAnchor constraintEqualToAnchor:block.leadingAnchor constant:20.],
        [sep.trailingAnchor constraintEqualToAnchor:block.trailingAnchor constant:-20.],
        [sep.bottomAnchor constraintEqualToAnchor:block.bottomAnchor],
    ]];

    NSView *prev = user_hdr;
    for( NSUInteger i = 0; i < user_flags.count; ++i ) {
        NSButton *const b = user_flags[i];
        [c addObject:[b.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:(i == 0 ? 6. : 4.)]];
        [c addObject:[b.leadingAnchor constraintEqualToAnchor:user_hdr.leadingAnchor]];
        [c addObject:[b.trailingAnchor constraintLessThanOrEqualToAnchor:block.centerXAnchor constant:-8.]];
        prev = b;
    }

    prev = sys_hdr;
    for( NSUInteger i = 0; i < sys_flags.count; ++i ) {
        NSButton *const b = sys_flags[i];
        [c addObject:[b.topAnchor constraintEqualToAnchor:prev.bottomAnchor constant:(i == 0 ? 6. : 4.)]];
        [c addObject:[b.leadingAnchor constraintEqualToAnchor:sys_hdr.leadingAnchor]];
        [c addObject:[b.trailingAnchor constraintLessThanOrEqualToAnchor:block.trailingAnchor constant:-20.]];
        prev = b;
    }

    [NSLayoutConstraint activateConstraints:c];
    return block;
}

- (NSView *)buildOwnageBlock
{
    using namespace nc::ops;
    NSView *const block = [[NSView alloc] initWithFrame:NSZeroRect];
    block.translatesAutoresizingMaskIntoConstraints = false;
    [block setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    [block setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                    forOrientation:NSLayoutConstraintOrientationVertical];

    NSTextField *const owner_lbl = [NSTextField labelWithString:NSLocalizedString(@"Owner:", "")];
    owner_lbl.translatesAutoresizingMaskIntoConstraints = false;
    owner_lbl.alignment = NSTextAlignmentRight;
    [block addSubview:owner_lbl];

    NSTextField *const group_lbl = [NSTextField labelWithString:NSLocalizedString(@"Group:", "")];
    group_lbl.translatesAutoresizingMaskIntoConstraints = false;
    group_lbl.alignment = NSTextAlignmentRight;
    [block addSubview:group_lbl];

    NSPopUpButton *const user_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    user_popup.translatesAutoresizingMaskIntoConstraints = false;
    user_popup.target = self;
    user_popup.action = @selector(onOwnagePopup:);
    [block addSubview:user_popup];
    self.userPopup = user_popup;

    NSPopUpButton *const group_popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:false];
    group_popup.translatesAutoresizingMaskIntoConstraints = false;
    group_popup.target = self;
    group_popup.action = @selector(onOwnagePopup:);
    [block addSubview:group_popup];
    self.groupPopup = group_popup;

    NSBox *const sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    sep.translatesAutoresizingMaskIntoConstraints = false;
    sep.boxType = NSBoxSeparator;
    [block addSubview:sep];

    NSLayoutConstraint *const center_c = [user_popup.centerXAnchor constraintEqualToAnchor:block.centerXAnchor];
    center_c.priority = NSLayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        [owner_lbl.leadingAnchor constraintEqualToAnchor:block.leadingAnchor constant:20.],
        [owner_lbl.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [user_popup.topAnchor constraintEqualToAnchor:block.topAnchor constant:12.],
        [user_popup.leadingAnchor constraintEqualToAnchor:owner_lbl.trailingAnchor constant:8.],
        [user_popup.trailingAnchor constraintLessThanOrEqualToAnchor:block.trailingAnchor constant:-20.],
        [user_popup.firstBaselineAnchor constraintEqualToAnchor:owner_lbl.firstBaselineAnchor],
        [user_popup.widthAnchor constraintGreaterThanOrEqualToConstant:200.],
        [user_popup.widthAnchor constraintLessThanOrEqualToConstant:300.],
        center_c,

        [group_lbl.leadingAnchor constraintEqualToAnchor:block.leadingAnchor constant:20.],
        [group_lbl.trailingAnchor constraintEqualToAnchor:owner_lbl.trailingAnchor],
        [group_lbl.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [group_popup.topAnchor constraintEqualToAnchor:user_popup.bottomAnchor constant:10.],
        [group_popup.leadingAnchor constraintEqualToAnchor:group_lbl.trailingAnchor constant:8.],
        [group_popup.trailingAnchor constraintEqualToAnchor:user_popup.trailingAnchor],
        [group_popup.widthAnchor constraintEqualToAnchor:user_popup.widthAnchor],
        [group_popup.firstBaselineAnchor constraintEqualToAnchor:group_lbl.firstBaselineAnchor],
        [group_popup.bottomAnchor constraintEqualToAnchor:block.bottomAnchor constant:-12.],

        [sep.leadingAnchor constraintEqualToAnchor:block.leadingAnchor constant:20.],
        [sep.trailingAnchor constraintEqualToAnchor:block.trailingAnchor constant:-20.],
        [sep.bottomAnchor constraintEqualToAnchor:block.bottomAnchor],
    ]];

    return block;
}

- (NSView *)buildTimesBlock
{
    using namespace nc::ops;
    NSView *const block = [[NSView alloc] initWithFrame:NSZeroRect];
    block.translatesAutoresizingMaskIntoConstraints = false;
    [block setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    [block setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                    forOrientation:NSLayoutConstraintOrientationVertical];

    struct TimeRow {
        NSString *label;
        SEL setAction;
        NSDatePicker *__strong *pickerOut;
        NSButton *__strong *checkOut;
    };

    NSDatePicker *a_dp = nil;
    NSDatePicker *m_dp = nil;
    NSDatePicker *c_dp = nil;
    NSDatePicker *b_dp = nil;
    NSButton *a_cb = nil;
    NSButton *m_cb = nil;
    NSButton *c_cb = nil;
    NSButton *b_cb = nil;

    const TimeRow rows[] = {
        {.label = NSLocalizedString(@"Access time:", ""),
         .setAction = @selector(onTimesSetATime:),
         .pickerOut = &a_dp,
         .checkOut = &a_cb},
        {.label = NSLocalizedString(@"Modify time:", ""),
         .setAction = @selector(onTimesSetMTime:),
         .pickerOut = &m_dp,
         .checkOut = &m_cb},
        {.label = NSLocalizedString(@"Change time:", ""),
         .setAction = @selector(onTimesSetCTime:),
         .pickerOut = &c_dp,
         .checkOut = &c_cb},
        {.label = NSLocalizedString(@"Create time:", ""),
         .setAction = @selector(onTimesSetBTime:),
         .pickerOut = &b_dp,
         .checkOut = &b_cb},
    };

    NSMutableArray<NSLayoutConstraint *> *const c = [NSMutableArray array];
    NSTextField *first_lbl = nil;
    NSDatePicker *prev_dp = nil;

    for( const auto &row : rows ) {
        NSTextField *const lbl = [NSTextField labelWithString:row.label];
        lbl.translatesAutoresizingMaskIntoConstraints = false;
        lbl.alignment = NSTextAlignmentRight;
        [block addSubview:lbl];

        NSButton *const cb = [NSButton checkboxWithTitle:@"" target:self action:@selector(onTimesCheckboxClicked:)];
        cb.translatesAutoresizingMaskIntoConstraints = false;
        cb.state = NSControlStateValueOn;
        [block addSubview:cb];

        NSDatePicker *const dp = [[NSDatePicker alloc] initWithFrame:NSZeroRect];
        dp.translatesAutoresizingMaskIntoConstraints = false;
        dp.datePickerStyle = NSDatePickerStyleTextField;
        dp.datePickerElements = NSDatePickerElementFlagYearMonthDay | NSDatePickerElementFlagHourMinuteSecond;
        dp.bezeled = true;
        dp.drawsBackground = true;
        dp.target = self;
        dp.action = @selector(onTimeChanged:);
        [block addSubview:dp];

        NSButton *const now_btn = [NSButton buttonWithTitle:@"\u2190" target:self action:row.setAction];
        now_btn.translatesAutoresizingMaskIntoConstraints = false;
        now_btn.bezelStyle = NSBezelStyleRounded;
        [block addSubview:now_btn];

        *row.pickerOut = dp;
        *row.checkOut = cb;

        [c addObject:[lbl.leadingAnchor constraintGreaterThanOrEqualToAnchor:block.leadingAnchor constant:20.]];
        [c addObject:[lbl.widthAnchor constraintGreaterThanOrEqualToConstant:90.]];
        if( first_lbl == nil ) {
            first_lbl = lbl;
            [c addObject:[dp.topAnchor constraintEqualToAnchor:block.topAnchor constant:12.]];
            [c addObject:[dp.centerXAnchor constraintEqualToAnchor:block.centerXAnchor constant:16.]];
        }
        else {
            [c addObject:[lbl.trailingAnchor constraintEqualToAnchor:first_lbl.trailingAnchor]];
            [c addObject:[dp.topAnchor constraintEqualToAnchor:prev_dp.bottomAnchor constant:4.]];
            [c addObject:[dp.leadingAnchor constraintEqualToAnchor:prev_dp.leadingAnchor]];
        }

        [c addObject:[cb.leadingAnchor constraintEqualToAnchor:lbl.trailingAnchor constant:8.]];
        [c addObject:[dp.leadingAnchor constraintEqualToAnchor:cb.trailingAnchor constant:2.]];
        [c addObject:[now_btn.leadingAnchor constraintEqualToAnchor:dp.trailingAnchor constant:6.]];
        [c addObject:[now_btn.trailingAnchor constraintLessThanOrEqualToAnchor:block.trailingAnchor constant:-20.]];

        [c addObject:[lbl.firstBaselineAnchor constraintEqualToAnchor:dp.firstBaselineAnchor]];
        [c addObject:[cb.centerYAnchor constraintEqualToAnchor:dp.centerYAnchor]];
        [c addObject:[now_btn.firstBaselineAnchor constraintEqualToAnchor:dp.firstBaselineAnchor]];

        prev_dp = dp;
    }

    self.timesATime = a_dp;
    self.timesATimeCheckbox = a_cb;
    self.timesMTime = m_dp;
    self.timesMTimeCheckbox = m_cb;
    self.timesCTime = c_dp;
    self.timesCTimeCheckbox = c_cb;
    self.timesBTime = b_dp;
    self.timesBTimeCheckbox = b_cb;

    NSBox *const sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    sep.translatesAutoresizingMaskIntoConstraints = false;
    sep.boxType = NSBoxSeparator;
    [block addSubview:sep];

    [c addObject:[prev_dp.bottomAnchor constraintEqualToAnchor:block.bottomAnchor constant:-12.]];
    [c addObject:[sep.leadingAnchor constraintEqualToAnchor:block.leadingAnchor constant:20.]];
    [c addObject:[sep.trailingAnchor constraintEqualToAnchor:block.trailingAnchor constant:-20.]];
    [c addObject:[sep.bottomAnchor constraintEqualToAnchor:block.bottomAnchor]];

    [NSLayoutConstraint activateConstraints:c];
    return block;
}

- (void)loadWindow
{
    using namespace nc::ops;
    const auto style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable;
    NSWindow *const win = [[NSWindow alloc] initWithContentRect:NSMakeRect(0., 0., 400., 120.)
                                                      styleMask:style
                                                        backing:NSBackingStoreBuffered
                                                          defer:true];
    win.releasedWhenClosed = false;
    win.allowsToolTipsWhenApplicationIsInactive = false;
    win.autorecalculatesKeyViewLoop = true;
    win.delegate = self;

    NSView *const content = win.contentView;
    content.wantsLayer = true;

    NSTextField *const title = [NSTextField labelWithString:@""];
    title.translatesAutoresizingMaskIntoConstraints = false;
    title.alignment = NSTextAlignmentCenter;
    [content addSubview:title];
    self.titleLabel = title;

    NSBox *const top_sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    top_sep.translatesAutoresizingMaskIntoConstraints = false;
    top_sep.boxType = NSBoxSeparator;
    [content addSubview:top_sep];

    NSStackView *const stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.translatesAutoresizingMaskIntoConstraints = false;
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeCenterX;
    stack.distribution = NSStackViewDistributionEqualSpacing;
    stack.spacing = 0.;
    [stack setHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [stack setHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    [stack setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationVertical];
    [stack setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                    forOrientation:NSLayoutConstraintOrientationVertical];
    [content addSubview:stack];
    self.stackView = stack;

    self.permissionsBlockView = [self buildPermissionsBlock];
    self.flagsBlockView = [self buildFlagsBlock];
    self.ownageBlockView = [self buildOwnageBlock];
    self.timesBlockView = [self buildTimesBlock];

    NSButton *const sub_cb = [NSButton checkboxWithTitle:NSLocalizedString(@"Process subfolders", "")
                                                  target:self
                                                  action:@selector(onProcessSubfolder:)];
    sub_cb.translatesAutoresizingMaskIntoConstraints = false;
    [content addSubview:sub_cb];
    self.processSubfolders = sub_cb;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(onCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    NSButton *const ok_btn = [NSButton buttonWithTitle:NSLocalizedString(@"OK", "")
                                                target:self
                                                action:@selector(onOK:)];
    ok_btn.translatesAutoresizingMaskIntoConstraints = false;
    ok_btn.bezelStyle = NSBezelStyleRounded;
    ok_btn.keyEquivalent = @"\r";
    [content addSubview:ok_btn];

    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [title.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [title.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [top_sep.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12.],
        [top_sep.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:12.],
        [top_sep.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-12.],

        [stack.topAnchor constraintEqualToAnchor:top_sep.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],

        [sub_cb.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [sub_cb.firstBaselineAnchor constraintEqualToAnchor:cancel_btn.firstBaselineAnchor],

        [cancel_btn.leadingAnchor constraintGreaterThanOrEqualToAnchor:sub_cb.trailingAnchor constant:8.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:ok_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [ok_btn.topAnchor constraintEqualToAnchor:stack.bottomAnchor constant:12.],
        [ok_btn.leadingAnchor constraintEqualToAnchor:cancel_btn.trailingAnchor constant:12.],
        [ok_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [ok_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [ok_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
    ]];

    self.window = win;
}

- (void)windowDidLoad
{
    using namespace nc::ops::attr;
    [super windowDidLoad];
    self.processSubfolders.hidden = !m_ItemsHaveDirectories;
    self.titleLabel.stringValue = Title(m_Items);

    auto add_block = ^(NSView *block) {
      [self.stackView addArrangedSubview:block];
      [block.widthAnchor constraintEqualToAnchor:self.stackView.widthAnchor].active = true;
    };
    if( m_AccessRightsBlockShown )
        add_block(self.permissionsBlockView);
    if( m_FlagsBlockShown )
        add_block(self.flagsBlockView);
    if( m_OwnageBlockShown )
        add_block(self.ownageBlockView);
    if( m_TimesBlockShown )
        add_block(self.timesBlockView);

    [self.window updateConstraintsIfNeeded];
    [self.window recalculateKeyViewLoop];

    [self populate];
}

- (IBAction)onOK:(id) [[maybe_unused]] _sender
{
    m_Command.items = std::move(m_Items);
    m_Command.apply_to_subdirs = m_ProcessSubfolders;
    m_Command.permissions = [self extractPermissionsFromUI];
    m_Command.ownage = [self extractOwnageFromUI];
    m_Command.flags = [self extractFlagsFromUI];
    m_Command.times = [self extractTimesFromUI];

    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseOK];
}

- (IBAction)onCancel:(id) [[maybe_unused]] _sender
{
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseCancel];
}

- (void)populate
{
    if( m_AccessRightsBlockShown )
        [self fillPermUIWithPermissions:m_CommonItemsPermissions];
    if( m_OwnageBlockShown )
        [self fillOwnageControls:m_CommonItemsOwnage];
    if( m_FlagsBlockShown )
        [self fillFlags];
    if( m_TimesBlockShown )
        [self fillTimes];
}

- (void)fillFlags
{
    const auto f = m_CommonItemsFlags;
    const auto m = [=](NSButton *_b, std::optional<bool> _v) {
        const auto has_user_input = _b.tag > 0;
        if( m_ProcessSubfolders ) {
            _b.allowsMixedState = true;
            if( !has_user_input )
                _b.state = NSControlStateValueMixed;
        }
        else {
            if( has_user_input ) {
                if( _b.state == NSControlStateValueMixed && _v )
                    _b.state = *_v;
                _b.allowsMixedState = !bool(_v);
            }
            else {
                _b.allowsMixedState = !bool(_v);
                _b.state = _v ? *_v : NSControlStateValueMixed;
            }
        }
        // these two lines are intended to remove a strange behaviour of non-redrawing NSButton
        // on 10.12.4
        _b.enabled = !_b.enabled;
        _b.enabled = !_b.enabled;
    };

    const auto fr = self.window.firstResponder;

    m(self.flagUAppend, f.u_append);
    m(self.flagUImmutable, f.u_immutable);
    m(self.flagUHidden, f.u_hidden);
    m(self.flagUNodump, f.u_nodump);
    m(self.flagUOpaque, f.u_opaque);
    m(self.flagUTracked, f.u_tracked);
    m(self.flagUCompressed, f.u_compressed);
    m(self.flagUDataVault, f.u_datavault);
    m(self.flagSAppend, f.s_append);
    m(self.flagSImmutable, f.s_immutable);
    m(self.flagSArchived, f.s_archived);
    m(self.flagSNounlink, f.s_nounlink);
    m(self.flagSRestricted, f.s_restricted);
    m(self.flagSFirmlink, f.s_firmlink);
    m(self.flagSDataless, f.s_dataless);

    [self.window makeFirstResponder:fr];
}

- (void)fillTimepicker:(NSDatePicker *)_dp andCheckbox:(NSButton *)_b withTime:(std::optional<time_t>)_t
{
    const auto user_has_entered_date = _dp.tag > 0;
    const auto user_has_toggled_applying = _b.tag > 0;

    if( !user_has_entered_date ) {
        if( _t )
            _dp.dateValue = [NSDate dateWithTimeIntervalSince1970:static_cast<double>(*_t)];
        else
            _dp.dateValue = [NSDate date];
    }

    if( !user_has_toggled_applying ) {
        if( _t && !m_ProcessSubfolders )
            _b.state = NSControlStateValueOn;
        else
            _b.state = NSControlStateValueOff;
    }

    if( _b.state == NSControlStateValueOn ) {
        _dp.enabled = true;
        _dp.textColor = NSColor.controlTextColor;
    }
    else {
        _dp.enabled = false;
        _dp.textColor = NSColor.disabledControlTextColor;
    }
}

- (void)fillTimes
{
    [self fillTimepicker:self.timesATime andCheckbox:self.timesATimeCheckbox withTime:m_CommonItemsTimes.atime];
    [self fillTimepicker:self.timesMTime andCheckbox:self.timesMTimeCheckbox withTime:m_CommonItemsTimes.mtime];
    [self fillTimepicker:self.timesCTime andCheckbox:self.timesCTimeCheckbox withTime:m_CommonItemsTimes.ctime];
    [self fillTimepicker:self.timesBTime andCheckbox:self.timesBTimeCheckbox withTime:m_CommonItemsTimes.btime];
}

- (IBAction)onTimesCheckboxClicked:(id)sender
{
    if( const auto b = nc::objc_cast<NSButton>(sender) ) {
        b.tag++;
        [self fillTimes];
    }
}

- (IBAction)onTimeChanged:(id)sender
{
    if( const auto dp = nc::objc_cast<NSDatePicker>(sender) )
        dp.tag++;
}

- (IBAction)onTimesSetATime:(id) [[maybe_unused]] _sender
{
    self.timesATime.dateValue = [NSDate date];
    self.timesATime.tag++;
    self.timesATimeCheckbox.state = NSControlStateValueOn;
    self.timesATimeCheckbox.tag++;
    [self fillTimes];
}

- (IBAction)onTimesSetMTime:(id) [[maybe_unused]] _sender
{
    self.timesMTime.dateValue = [NSDate date];
    self.timesMTime.tag++;
    self.timesMTimeCheckbox.state = NSControlStateValueOn;
    self.timesMTimeCheckbox.tag++;
    [self fillTimes];
}

- (IBAction)onTimesSetCTime:(id) [[maybe_unused]] _sender
{
    self.timesCTime.dateValue = [NSDate date];
    self.timesCTime.tag++;
    self.timesCTimeCheckbox.state = NSControlStateValueOn;
    self.timesCTimeCheckbox.tag++;
    [self fillTimes];
}

- (IBAction)onTimesSetBTime:(id) [[maybe_unused]] _sender
{
    self.timesBTime.dateValue = [NSDate date];
    self.timesBTime.tag++;
    self.timesBTimeCheckbox.state = NSControlStateValueOn;
    self.timesBTimeCheckbox.tag++;
    [self fillTimes];
}

- (void)fillPermUIWithPermissions:(const nc::ops::AttrsChangingCommand::Permissions &)_p
{
    const auto m = [=](NSButton *_b, std::optional<bool> _v) {
        const auto has_user_input = _b.tag > 0;
        if( m_ProcessSubfolders ) {
            _b.allowsMixedState = true;
            if( !has_user_input )
                _b.state = NSControlStateValueMixed;
        }
        else {
            if( has_user_input ) {
                if( _b.state == NSControlStateValueMixed && _v )
                    _b.state = *_v;
                _b.allowsMixedState = !bool(_v);
            }
            else {
                _b.allowsMixedState = !bool(_v);
                _b.state = _v ? *_v : NSControlStateValueMixed;
            }
        }
        // these two lines are intended to remove a strange behaviour of non-redrawing NSButton
        // on 10.12.4
        _b.enabled = false;
        _b.enabled = true;
    };

    const auto fr = self.window.firstResponder;

    m(self.permUsrR, _p.usr_r);
    m(self.permUsrW, _p.usr_w);
    m(self.permUsrX, _p.usr_x);
    m(self.permGrpR, _p.grp_r);
    m(self.permGrpW, _p.grp_w);
    m(self.permGrpX, _p.grp_x);
    m(self.permOthR, _p.oth_r);
    m(self.permOthW, _p.oth_w);
    m(self.permOthX, _p.oth_x);
    m(self.permSUID, _p.suid);
    m(self.permSGID, _p.sgid);
    m(self.permSticky, _p.sticky);

    [self.window makeFirstResponder:fr];
}

- (void)makeDefaultOwnerSelection:(const nc::ops::AttrsChangingCommand::Ownage &)_o
{
    if( m_ProcessSubfolders ) {
        [self.userPopup selectItemWithTag:-1];
    }
    else {
        if( _o.uid )
            [self.userPopup selectItemWithTag:*_o.uid];
        else
            [self.userPopup selectItemWithTag:-1];
    }
}

- (void)makeDefaultGroupSelection:(const nc::ops::AttrsChangingCommand::Ownage &)_o
{
    if( m_ProcessSubfolders ) {
        [self.groupPopup selectItemWithTag:-1];
    }
    else {
        if( _o.gid )
            [self.groupPopup selectItemWithTag:*_o.gid];
        else
            [self.groupPopup selectItemWithTag:-1];
    }
}

- (void)fillOwner:(const nc::ops::AttrsChangingCommand::Ownage &)_o
{
    using namespace nc::ops;
    using namespace nc::ops::attr;
    const auto popup = self.userPopup;
    const auto previous_selection = popup.tag > 0 ? std::optional<long>{popup.selectedTag} : std::optional<long>{};
    [popup removeAllItems];
    NSMenu *const menu = popup.menu;
    NSImage *const icon = UserIcon();
    for( const auto &i : m_Users ) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:UserToString(i) action:nil keyEquivalent:@""];
        item.tag = i.uid;
        item.image = icon;
        [menu addItem:item];
    }

    if( !_o.uid || m_ProcessSubfolders ) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:g_MixedOwnageTitle action:nil keyEquivalent:@""];
        item.tag = -1;
        item.image = icon;
        [menu addItem:item];
    }

    if( !previous_selection || ![popup selectItemWithTag:*previous_selection] )
        [self makeDefaultOwnerSelection:_o];
}

- (void)fillGroup:(const nc::ops::AttrsChangingCommand::Ownage &)_o
{
    using namespace nc::ops::attr;
    const auto popup = self.groupPopup;
    const auto previous_selection =
        popup.tag > 0 ? std::optional<long>{self.groupPopup.selectedTag} : std::optional<long>{};

    [popup removeAllItems];
    NSMenu *const menu = popup.menu;
    NSImage *const icon = GroupIcon();
    for( const auto &i : m_Groups ) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:GroupToString(i) action:nil keyEquivalent:@""];
        item.tag = i.gid;
        item.image = icon;
        [menu addItem:item];
    }

    if( !_o.gid || m_ProcessSubfolders ) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:g_MixedOwnageTitle action:nil keyEquivalent:@""];
        item.tag = -1;
        item.image = icon;
        [menu addItem:item];
    }
    if( !previous_selection || ![popup selectItemWithTag:*previous_selection] )
        [self makeDefaultGroupSelection:_o];
}

- (void)fillOwnageControls:(const nc::ops::AttrsChangingCommand::Ownage &)_o
{
    [self fillOwner:_o];
    [self fillGroup:_o];
}

- (std::optional<nc::ops::AttrsChangingCommand::Permissions>)extractPermissionsFromUI
{
    using namespace nc::ops;
    if( !m_AccessRightsBlockShown )
        return std::nullopt;

    AttrsChangingCommand::Permissions p;

    auto m = [](NSButton *_b, std::optional<bool> &_v) {
        const auto state = _b.state;
        if( state == NSControlStateValueOn )
            _v = true;
        else if( state == NSControlStateValueOff )
            _v = false;
    };

    m(self.permUsrR, p.usr_r);
    m(self.permUsrW, p.usr_w);
    m(self.permUsrX, p.usr_x);
    m(self.permGrpR, p.grp_r);
    m(self.permGrpW, p.grp_w);
    m(self.permGrpX, p.grp_x);
    m(self.permOthR, p.oth_r);
    m(self.permOthW, p.oth_w);
    m(self.permOthX, p.oth_x);
    m(self.permSUID, p.suid);
    m(self.permSGID, p.sgid);
    m(self.permSticky, p.sticky);

    if( !p.usr_r && !p.usr_w && !p.usr_x && !p.grp_r && !p.grp_w && !p.grp_x && !p.oth_r && !p.oth_w && !p.oth_x &&
        !p.suid && !p.sgid && !p.sticky )
        return std::nullopt;

    const auto &common = m_CommonItemsPermissions;
    if( !m_ProcessSubfolders && p.usr_r == common.usr_r && p.usr_w == common.usr_w && p.usr_x == common.usr_x &&
        p.grp_r == common.grp_r && p.grp_w == common.grp_w && p.grp_x == common.grp_x && p.oth_r == common.oth_r &&
        p.oth_w == common.oth_w && p.oth_x == common.oth_x && p.suid == common.suid && p.sgid == common.sgid &&
        p.sticky == common.sticky )
        return std::nullopt;

    return p;
}

- (std::optional<nc::ops::AttrsChangingCommand::Flags>)extractFlagsFromUI
{
    using namespace nc::ops;
    if( !m_FlagsBlockShown )
        return std::nullopt;

    AttrsChangingCommand::Flags f;

    auto m = [](NSButton *_b, std::optional<bool> &_v) {
        const auto state = _b.state;
        if( state == NSControlStateValueOn )
            _v = true;
        else if( state == NSControlStateValueOff )
            _v = false;
    };

    m(self.flagUAppend, f.u_append);
    m(self.flagUImmutable, f.u_immutable);
    m(self.flagUHidden, f.u_hidden);
    m(self.flagUNodump, f.u_nodump);
    m(self.flagUOpaque, f.u_opaque);
    m(self.flagUTracked, f.u_tracked);
    m(self.flagUCompressed, f.u_compressed);
    m(self.flagUDataVault, f.u_datavault);
    m(self.flagSAppend, f.s_append);
    m(self.flagSImmutable, f.s_immutable);
    m(self.flagSArchived, f.s_archived);
    m(self.flagSNounlink, f.s_nounlink);
    m(self.flagSRestricted, f.s_restricted);
    m(self.flagSFirmlink, f.s_firmlink);
    m(self.flagSDataless, f.s_dataless);

    if( !f.u_append && !f.u_immutable && !f.u_hidden && !f.u_nodump && !f.u_opaque && !f.u_tracked && !f.u_compressed &&
        !f.s_append && !f.s_immutable && !f.s_archived && !f.s_nounlink && !f.s_restricted && !f.u_datavault &&
        !f.s_firmlink && !f.s_dataless )
        return std::nullopt;

    const auto &common = m_CommonItemsFlags;
    if( !m_ProcessSubfolders && f.u_append == common.u_append && f.u_immutable == common.u_immutable &&
        f.u_hidden == common.u_hidden && f.u_nodump == common.u_nodump && f.u_opaque == common.u_opaque &&
        f.u_tracked == common.u_tracked && f.u_compressed == common.u_compressed &&
        f.u_datavault == common.u_datavault && f.s_append == common.s_append && f.s_immutable == common.s_immutable &&
        f.s_archived == common.s_archived && f.s_nounlink == common.s_nounlink &&
        f.s_restricted == common.s_restricted && f.s_firmlink == common.s_firmlink &&
        f.s_dataless == common.s_dataless )
        return std::nullopt;

    return f;
}

- (std::optional<nc::ops::AttrsChangingCommand::Ownage>)extractOwnageFromUI
{
    using namespace nc::ops;
    if( !m_OwnageBlockShown )
        return std::nullopt;

    AttrsChangingCommand::Ownage o;
    if( const auto u = self.userPopup.selectedTag; u >= 0 )
        o.uid = static_cast<uint32_t>(u);
    if( const auto g = self.groupPopup.selectedTag; g >= 0 )
        o.gid = static_cast<uint32_t>(g);

    if( !o.uid && !o.gid )
        return std::nullopt;

    const auto &common = m_CommonItemsOwnage;
    if( !m_ProcessSubfolders && o.uid == common.uid && o.gid == common.gid )
        return std::nullopt;

    return o;
}

- (std::optional<nc::ops::AttrsChangingCommand::Times>)extractTimesFromUI
{
    using namespace nc::ops;
    if( !m_TimesBlockShown )
        return std::nullopt;

    AttrsChangingCommand::Times t;
    if( self.timesATimeCheckbox.state == NSControlStateValueOn )
        t.atime = self.timesATime.dateValue.timeIntervalSince1970;
    if( self.timesMTimeCheckbox.state == NSControlStateValueOn )
        t.mtime = self.timesMTime.dateValue.timeIntervalSince1970;
    if( self.timesCTimeCheckbox.state == NSControlStateValueOn )
        t.ctime = self.timesCTime.dateValue.timeIntervalSince1970;
    if( self.timesBTimeCheckbox.state == NSControlStateValueOn )
        t.btime = self.timesBTime.dateValue.timeIntervalSince1970;

    const auto &common = m_CommonItemsTimes;
    if( !m_ProcessSubfolders && t.atime == common.atime )
        t.atime = std::nullopt;
    if( !m_ProcessSubfolders && t.mtime == common.mtime )
        t.mtime = std::nullopt;
    if( !m_ProcessSubfolders && t.ctime == common.ctime )
        t.ctime = std::nullopt;
    if( !m_ProcessSubfolders && t.btime == common.btime )
        t.btime = std::nullopt;

    if( !t.atime && !t.mtime && !t.ctime && !t.btime )
        return std::nullopt;

    return t;
}

- (IBAction)onProcessSubfolder:(id) [[maybe_unused]] _sender
{
    m_ProcessSubfolders = self.processSubfolders.state;
    [self populate];
}

- (IBAction)onPermCheckbox:(id)sender
{
    if( const auto b = nc::objc_cast<NSButton>(sender) )
        b.tag++;
}

- (IBAction)onOwnagePopup:(id)sender
{
    if( const auto b = nc::objc_cast<NSPopUpButton>(sender) )
        b.tag++;
}

- (IBAction)onFlagCheckbox:(id)sender
{
    if( const auto b = nc::objc_cast<NSButton>(sender) )
        b.tag++;
}

+ (bool)canEditAnythingInItems:(const std::vector<VFSListingItem> &)_items
{
    if( _items.empty() )
        return false;

    if( !all_equal(begin(_items), end(_items), [](auto &i) { return i.Host(); }) )
        return false;

    const auto &vfs = _items.front().Host();
    return [NCOpsAttrsChangingDialog canEditAnythingInHost:*vfs];
}

+ (bool)canEditAnythingInHost:(const VFSHost &)_host
{
    if( !_host.IsWritable() )
        return false;
    const auto vfs_features = _host.Features();
    return (vfs_features & nc::vfs::HostFeatures::SetPermissions) || //
           (vfs_features & nc::vfs::HostFeatures::SetOwnership) ||   //
           (vfs_features & nc::vfs::HostFeatures::SetFlags) ||       //
           (vfs_features & nc::vfs::HostFeatures::SetTimes);         //
}

namespace nc::ops::attr {

template <class _InputIterator, class _Predicate>
static auto optional_common_value(_InputIterator _first, _InputIterator _last, _Predicate _pred)
    -> std::optional<std::decay_t<decltype(_pred(*_first))>>
{
    if( _first == _last )
        return std::nullopt;

    const std::optional<std::decay_t<decltype(_pred(*_first))>> value = _pred(*(_first++));
    for( ; _first != _last; ++_first )
        if( _pred(*_first) != *value )
            return std::nullopt;
    return value;
}

static AttrsChangingCommand::Permissions ExtractCommonPermissions(const std::vector<VFSListingItem> &_items)
{
    std::vector<uint16_t> modes;
    modes.reserve(_items.size());
    for( const auto &i : _items )
        modes.emplace_back(i.UnixMode());

    AttrsChangingCommand::Permissions p;

    const auto first = begin(modes);
    const auto last = end(modes);
    p.usr_r = optional_common_value(first, last, [](auto m) -> bool { return m & S_IRUSR; });
    p.usr_w = optional_common_value(first, last, [](auto m) -> bool { return m & S_IWUSR; });
    p.usr_x = optional_common_value(first, last, [](auto m) -> bool { return m & S_IXUSR; });
    p.grp_r = optional_common_value(first, last, [](auto m) -> bool { return m & S_IRGRP; });
    p.grp_w = optional_common_value(first, last, [](auto m) -> bool { return m & S_IWGRP; });
    p.grp_x = optional_common_value(first, last, [](auto m) -> bool { return m & S_IXGRP; });
    p.oth_r = optional_common_value(first, last, [](auto m) -> bool { return m & S_IROTH; });
    p.oth_w = optional_common_value(first, last, [](auto m) -> bool { return m & S_IWOTH; });
    p.oth_x = optional_common_value(first, last, [](auto m) -> bool { return m & S_IXOTH; });
    p.suid = optional_common_value(first, last, [](auto m) -> bool { return m & S_ISUID; });
    p.sgid = optional_common_value(first, last, [](auto m) -> bool { return m & S_ISGID; });
    p.sticky = optional_common_value(first, last, [](auto m) -> bool { return m & S_ISVTX; });

    return p;
}

static AttrsChangingCommand::Ownage ExtractCommonOwnage(const std::vector<VFSListingItem> &_items)
{
    AttrsChangingCommand::Ownage o;
    o.uid = optional_common_value(begin(_items), end(_items), [](auto &i) { return i.UnixUID(); });
    o.gid = optional_common_value(begin(_items), end(_items), [](auto &i) { return i.UnixGID(); });
    return o;
}

static AttrsChangingCommand::Flags ExtractCommonFlags(const std::vector<VFSListingItem> &_items)
{
    std::vector<uint32_t> flags;
    flags.reserve(_items.size());
    for( const auto &i : _items )
        flags.emplace_back(i.UnixFlags());

    AttrsChangingCommand::Flags f;
    const auto b = begin(flags);
    const auto e = end(flags);
    f.u_nodump = optional_common_value(b, e, [](auto m) -> bool { return m & UF_NODUMP; });
    f.u_immutable = optional_common_value(b, e, [](auto m) -> bool { return m & UF_IMMUTABLE; });
    f.u_append = optional_common_value(b, e, [](auto m) -> bool { return m & UF_APPEND; });
    f.u_opaque = optional_common_value(b, e, [](auto m) -> bool { return m & UF_OPAQUE; });
    f.u_tracked = optional_common_value(b, e, [](auto m) -> bool { return m & UF_TRACKED; });
    f.u_hidden = optional_common_value(b, e, [](auto m) -> bool { return m & UF_HIDDEN; });
    f.u_compressed = optional_common_value(b, e, [](auto m) -> bool { return m & UF_COMPRESSED; });
    f.u_datavault = optional_common_value(b, e, [](auto m) -> bool { return m & UF_DATAVAULT; });
    f.s_archived = optional_common_value(b, e, [](auto m) -> bool { return m & SF_ARCHIVED; });
    f.s_immutable = optional_common_value(b, e, [](auto m) -> bool { return m & SF_IMMUTABLE; });
    f.s_append = optional_common_value(b, e, [](auto m) -> bool { return m & SF_APPEND; });
    f.s_restricted = optional_common_value(b, e, [](auto m) -> bool { return m & SF_RESTRICTED; });
    f.s_nounlink = optional_common_value(b, e, [](auto m) -> bool { return m & SF_NOUNLINK; });
    f.s_firmlink = optional_common_value(b, e, [](auto m) -> bool { return m & SF_FIRMLINK; });
    f.s_dataless = optional_common_value(b, e, [](auto m) -> bool { return m & SF_DATALESS; });

    return f;
}

static AttrsChangingCommand::Times ExtractCommonTimes(const std::vector<VFSListingItem> &_items)
{
    AttrsChangingCommand::Times t;

    const auto b = begin(_items);
    const auto e = end(_items);
    t.atime = optional_common_value(b, e, [](auto &i) { return i.ATime(); });
    t.mtime = optional_common_value(b, e, [](auto &i) { return i.MTime(); });
    t.ctime = optional_common_value(b, e, [](auto &i) { return i.CTime(); });
    t.btime = optional_common_value(b, e, [](auto &i) { return i.BTime(); });

    return t;
}

static NSString *UserToString(const VFSUser &_user)
{
    if( _user.gecos.empty() )
        return [NSString stringWithFormat:@"%@ (%d)", [NSString stringWithUTF8StdString:_user.name], signed(_user.uid)];
    else
        return [NSString stringWithFormat:@"%@ (%d) - %@",
                                          [NSString stringWithUTF8StdString:_user.name],
                                          signed(_user.uid),
                                          [NSString stringWithUTF8StdString:_user.gecos]];
}

static NSString *GroupToString(const VFSGroup &_group)
{
    if( _group.gecos.empty() )
        return
            [NSString stringWithFormat:@"%@ (%d)", [NSString stringWithUTF8StdString:_group.name], signed(_group.gid)];
    else
        return [NSString stringWithFormat:@"%@ (%d) - %@",
                                          [NSString stringWithUTF8StdString:_group.name],
                                          signed(_group.gid),
                                          [NSString stringWithUTF8StdString:_group.gecos]];
}

static NSString *Title(const std::vector<VFSListingItem> &_items)
{
    if( _items.size() == 1 )
        return [NSString stringWithFormat:localizable::AttrChangingSingleTitle(),
                                          [NSString stringWithUTF8String:_items.front().FilenameC()]];
    else
        return [NSString stringWithFormat:localizable::AttrChangingMultiTitle(),
                                          [NSNumber numberWithInt:static_cast<int>(_items.size())]];
}

static NSImage *UserIcon()
{
    static const auto icon = [] {
        const auto img = [NSImage imageNamed:NSImageNameUser];
        img.size = NSMakeSize([NSFont menuFontOfSize:0].pointSize, [NSFont menuFontOfSize:0].pointSize);
        return img;
    }();
    return icon;
}

static NSImage *GroupIcon()
{
    static const auto icon = [] {
        const auto img = [NSImage imageNamed:NSImageNameUserGroup];
        img.size = NSMakeSize([NSFont menuFontOfSize:0].pointSize, [NSFont menuFontOfSize:0].pointSize);
        return img;
    }();
    return icon;
}

} // namespace nc::ops::attr

@end
