// Copyright (C) 2026 The Das Commander contributors and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
#include "DeepCompareConfirmSheet.h"
#include "DeepCompareViews.h"

namespace dc = nc::panel::deep_compare;
using namespace nc::panel::deep_compare_ui;

@implementation NCFolderSyncConfirmSheet {
    const std::vector<dc::Entry> *m_Entries;
    const std::vector<dc::SyncAction> *m_Actions;
    std::vector<size_t> m_VisibleIndices;
    std::vector<size_t> m_SelectedIndices;
    NSString *m_LeftLabel;
    NSString *m_RightLabel;
    bool m_SupportsTrashL;
    bool m_SupportsTrashR;
    NSByteCountFormatter *m_SizeFormatter;

    NSButton *m_CheckLeftToRight;
    NSTextField *m_DetailLeftToRight;
    NSButton *m_CheckRightToLeft;
    NSTextField *m_DetailRightToLeft;
    NSButton *m_CheckDeleteRight;
    NSTextField *m_DetailDeleteRight;
    NSButton *m_CheckDeleteLeft;
    NSTextField *m_DetailDeleteLeft;
    NSButton *m_CheckTrash;
    NSButton *m_CheckConfirmOverwrite;
    NSButton *m_CheckOnlySelected;
    NSButton *m_StartButton;
    SyncConfirmSelection m_Selection;
}

@synthesize selection = m_Selection;

- (instancetype)initWithEntries:(const std::vector<dc::Entry> *)_entries
                        actions:(const std::vector<dc::SyncAction> *)_actions
                 visibleIndices:(std::vector<size_t>)_visible_indices
                selectedIndices:(std::vector<size_t>)_selected_indices
                  leftPathLabel:(NSString *)_left_label
                 rightPathLabel:(NSString *)_right_label
                 supportsTrashL:(bool)_trash_left
                 supportsTrashR:(bool)_trash_right
                  sizeFormatter:(NSByteCountFormatter *)_size_formatter
{
    NSWindow *const sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 520, 320)
                                                        styleMask:NSWindowStyleMaskTitled
                                                          backing:NSBackingStoreBuffered
                                                            defer:true];
    self = [super initWithWindow:sheet];
    if( !self )
        return nil;
    m_Entries = _entries;
    m_Actions = _actions;
    m_VisibleIndices = std::move(_visible_indices);
    m_SelectedIndices = std::move(_selected_indices);
    m_LeftLabel = _left_label;
    m_RightLabel = _right_label;
    m_SupportsTrashL = _trash_left;
    m_SupportsTrashR = _trash_right;
    m_SizeFormatter = _size_formatter;
    [self buildSheetUI];
    [self refreshCounts];
    return self;
}

- (NSString *)formatCountFiles:(size_t)_files dirs:(size_t)_dirs bytes:(uint64_t)_bytes
{
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if( _files > 0 ) {
        [parts addObject:[NSString
                             stringWithFormat:NSLocalizedString(@"%zu files", "Synchronize Folders: count"), _files]];
    }
    if( _dirs > 0 ) {
        [parts addObject:[NSString
                             stringWithFormat:NSLocalizedString(@"%zu folders", "Synchronize Folders: count"), _dirs]];
    }
    if( parts.count == 0 )
        return NSLocalizedString(@"0 items", "Synchronize Folders: count");
    NSString *base = [parts componentsJoinedByString:@", "];
    if( _files > 0 ) {
        NSString *sz = [m_SizeFormatter stringFromByteCount:static_cast<long long>(_bytes)];
        return [NSString stringWithFormat:@"%@ (%@)", base, sz];
    }
    return base;
}

- (void)buildSheetUI
{
    NSView *const root = self.window.contentView;

    NSStackView *const stack = [[NSStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = false;
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 10;

    NSTextField *const title =
        [NSTextField labelWithString:NSLocalizedString(@"Synchronize Folders", "Synchronize Folders: sheet title")];
    title.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    [stack addArrangedSubview:title];

    const auto make_detail = [&](NSColor *_color) {
        NSTextField *const lbl = [NSTextField labelWithString:@""];
        lbl.font = [NSFont systemFontOfSize:12];
        lbl.textColor = _color;
        lbl.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [lbl setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];
        return lbl;
    };

    const auto add_direction_block =
        [&](NSButton *__strong &_check, NSTextField *__strong &_detail, NSString *_label, NSColor *_detail_color) {
            _check = [NSButton checkboxWithTitle:_label target:self action:@selector(onOptionChanged:)];
            _check.state = NSControlStateValueOn;
            _detail = make_detail(_detail_color);
            NSStackView *const block = [NSStackView stackViewWithViews:@[_check, _detail]];
            block.orientation = NSUserInterfaceLayoutOrientationVertical;
            block.alignment = NSLayoutAttributeLeading;
            block.spacing = 2;
            [stack addArrangedSubview:block];
            [block.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = true;
        };

    add_direction_block(m_CheckLeftToRight,
                        m_DetailLeftToRight,
                        NSLocalizedString(@"Copy Left → Right", "Synchronize Folders: confirm checkbox"),
                        SecondaryTextColor());
    add_direction_block(m_CheckRightToLeft,
                        m_DetailRightToLeft,
                        NSLocalizedString(@"Copy Right → Left", "Synchronize Folders: confirm checkbox"),
                        SecondaryTextColor());
    add_direction_block(m_CheckDeleteRight,
                        m_DetailDeleteRight,
                        NSLocalizedString(@"Delete extra items on Right", "Synchronize Folders: confirm checkbox"),
                        RedActionColor());
    add_direction_block(m_CheckDeleteLeft,
                        m_DetailDeleteLeft,
                        NSLocalizedString(@"Delete marked items on Left", "Synchronize Folders: confirm checkbox"),
                        RedActionColor());

    NSBox *const sep = [[NSBox alloc] init];
    sep.boxType = NSBoxSeparator;
    [stack addArrangedSubview:sep];
    [sep.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active = true;

    m_CheckTrash = [NSButton checkboxWithTitle:NSLocalizedString(@"Move deleted items to Trash (when supported)",
                                                                 "Synchronize Folders: confirm option")
                                        target:self
                                        action:@selector(onOptionChanged:)];
    m_CheckTrash.state = NSControlStateValueOn;
    [stack addArrangedSubview:m_CheckTrash];

    m_CheckConfirmOverwrite =
        [NSButton checkboxWithTitle:NSLocalizedString(@"Confirm before overwriting existing files",
                                                      "Synchronize Folders: confirm option")
                             target:self
                             action:@selector(onOptionChanged:)];
    m_CheckConfirmOverwrite.state = NSControlStateValueOff;
    [stack addArrangedSubview:m_CheckConfirmOverwrite];

    m_CheckOnlySelected =
        [NSButton checkboxWithTitle:NSLocalizedString(@"Only selected rows", "Synchronize Folders: confirm option")
                             target:self
                             action:@selector(onOptionChanged:)];
    m_CheckOnlySelected.state = NSControlStateValueOff;
    m_CheckOnlySelected.enabled = !m_SelectedIndices.empty();
    [stack addArrangedSubview:m_CheckOnlySelected];

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(onCancel:)];
    cancel_btn.keyEquivalent = @"\e";
    m_StartButton = [NSButton buttonWithTitle:NSLocalizedString(@"Synchronize", "Synchronize Folders: button")
                                       target:self
                                       action:@selector(onStart:)];
    m_StartButton.keyEquivalent = @"\r";

    NSStackView *const buttons = [NSStackView stackViewWithViews:@[cancel_btn, m_StartButton]];
    buttons.translatesAutoresizingMaskIntoConstraints = false;
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    buttons.spacing = 8;

    [root addSubview:stack];
    [root addSubview:buttons];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:root.topAnchor constant:20],
        [stack.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],
        [buttons.topAnchor constraintEqualToAnchor:stack.bottomAnchor constant:16],
        [buttons.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],
        [buttons.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-18],
    ]];
}

- (void)refreshCounts
{
    const auto &indices = (m_CheckOnlySelected.state == NSControlStateValueOn && !m_SelectedIndices.empty())
                              ? m_SelectedIndices
                              : m_VisibleIndices;
    const dc::SyncStats st = dc::ComputeSyncStats(*m_Entries, *m_Actions, indices);

    const size_t r_cnt = st.copy_to_right_files + st.copy_to_right_dirs;
    const size_t l_cnt = st.copy_to_left_files + st.copy_to_left_dirs;
    const size_t dr_cnt = st.delete_right_files + st.delete_right_dirs;
    const size_t dl_cnt = st.delete_left_files + st.delete_left_dirs;

    m_CheckLeftToRight.enabled = r_cnt > 0;
    if( r_cnt == 0 )
        m_CheckLeftToRight.state = NSControlStateValueOff;
    m_DetailLeftToRight.stringValue = [NSString stringWithFormat:@"    %@  →  %@",
                                                                 [self formatCountFiles:st.copy_to_right_files
                                                                                   dirs:st.copy_to_right_dirs
                                                                                  bytes:st.copy_to_right_bytes],
                                                                 m_RightLabel];

    m_CheckRightToLeft.enabled = l_cnt > 0;
    if( l_cnt == 0 )
        m_CheckRightToLeft.state = NSControlStateValueOff;
    m_DetailRightToLeft.stringValue = [NSString stringWithFormat:@"    %@  →  %@",
                                                                 [self formatCountFiles:st.copy_to_left_files
                                                                                   dirs:st.copy_to_left_dirs
                                                                                  bytes:st.copy_to_left_bytes],
                                                                 m_LeftLabel];

    m_CheckDeleteRight.superview.hidden = dr_cnt == 0;
    m_CheckDeleteRight.enabled = dr_cnt > 0;
    m_DetailDeleteRight.stringValue = [NSString stringWithFormat:@"    %@",
                                                                 [self formatCountFiles:st.delete_right_files
                                                                                   dirs:st.delete_right_dirs
                                                                                  bytes:st.delete_right_bytes]];

    m_CheckDeleteLeft.superview.hidden = dl_cnt == 0;
    m_CheckDeleteLeft.enabled = dl_cnt > 0;
    m_DetailDeleteLeft.stringValue = [NSString stringWithFormat:@"    %@",
                                                                [self formatCountFiles:st.delete_left_files
                                                                                  dirs:st.delete_left_dirs
                                                                                 bytes:st.delete_left_bytes]];

    const bool any_delete = (dr_cnt > 0 && m_CheckDeleteRight.state == NSControlStateValueOn) ||
                            (dl_cnt > 0 && m_CheckDeleteLeft.state == NSControlStateValueOn);
    const bool trash_possible = (dr_cnt > 0 && m_SupportsTrashR) || (dl_cnt > 0 && m_SupportsTrashL);
    m_CheckTrash.hidden = (dr_cnt == 0 && dl_cnt == 0);
    m_CheckTrash.enabled = any_delete && trash_possible;

    const bool any_enabled = (r_cnt > 0 && m_CheckLeftToRight.state == NSControlStateValueOn) ||
                             (l_cnt > 0 && m_CheckRightToLeft.state == NSControlStateValueOn) || any_delete;
    m_StartButton.enabled = any_enabled;
}

- (void)onOptionChanged:(id) [[maybe_unused]] _sender
{
    [self refreshCounts];
}

- (void)onCancel:(id) [[maybe_unused]] _sender
{
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseCancel];
}

- (void)onStart:(id) [[maybe_unused]] _sender
{
    m_Selection.copy_to_right = m_CheckLeftToRight.enabled && m_CheckLeftToRight.state == NSControlStateValueOn;
    m_Selection.copy_to_left = m_CheckRightToLeft.enabled && m_CheckRightToLeft.state == NSControlStateValueOn;
    m_Selection.delete_right = m_CheckDeleteRight.enabled && m_CheckDeleteRight.state == NSControlStateValueOn;
    m_Selection.delete_left = m_CheckDeleteLeft.enabled && m_CheckDeleteLeft.state == NSControlStateValueOn;
    m_Selection.use_trash = m_CheckTrash.state == NSControlStateValueOn;
    m_Selection.confirm_overwrites = m_CheckConfirmOverwrite.state == NSControlStateValueOn;
    m_Selection.only_selected = m_CheckOnlySelected.enabled && m_CheckOnlySelected.state == NSControlStateValueOn;
    [self.window.sheetParent endSheet:self.window returnCode:NSModalResponseOK];
}

@end
