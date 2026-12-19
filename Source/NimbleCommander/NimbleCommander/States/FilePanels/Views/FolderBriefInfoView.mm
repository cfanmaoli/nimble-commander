// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "FolderBriefInfoView.h"
#include <CUI/OverlayScrollView.h>
#include <Base/dispatch_cpp.h>
#include <Utility/ByteCountFormatter.h>
#include <Utility/StringExtras.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <atomic>

@interface NCFolderBriefInfoFlippedView : NSView
@end

@implementation NCFolderBriefInfoFlippedView
- (BOOL)isFlipped
{
    return YES;
}
@end

namespace {

NSTextField *MakeLabel(NSFont *_font, NSColor *_color, NSTextAlignment _alignment = NSTextAlignmentLeft)
{
    NSTextField *const tf = [NSTextField labelWithString:@""];
    tf.translatesAutoresizingMaskIntoConstraints = NO;
    tf.font = _font;
    tf.textColor = _color;
    tf.alignment = _alignment;
    tf.selectable = YES;
    return tf;
}

NSBox *MakeSeparator()
{
    NSBox *const sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    sep.translatesAutoresizingMaskIntoConstraints = NO;
    sep.boxType = NSBoxSeparator;
    return sep;
}

NSString *FormatDate(time_t _t)
{
    static NSDateFormatter *const formatter = [] {
        NSDateFormatter *const f = [[NSDateFormatter alloc] init];
        f.dateStyle = NSDateFormatterMediumStyle;
        f.timeStyle = NSDateFormatterShortStyle;
        return f;
    }();
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:static_cast<NSTimeInterval>(_t)]];
}

NSString *FormatSizeValue(uint64_t _bytes)
{
    const auto &bcf = ByteCountFormatter::Instance();
    NSString *const exact = bcf.ToNSString(_bytes, ByteCountFormatter::SpaceSeparated);
    if( _bytes < 1024 )
        return exact;
    NSString *const adaptive = bcf.ToNSString(_bytes, ByteCountFormatter::Adaptive8);
    return [NSString stringWithFormat:@"%@ (%@)", adaptive, exact];
}

NSString *FormatContentsSummary(const nc::panel::FolderDirectContents &_c)
{
    if( _c.unreadable )
        return NSLocalizedString(@"Unreadable", "Folder brief info unreadable status");
    if( _c.total_items == 0 )
        return NSLocalizedString(@"Empty folder", "Folder brief info empty folder status");
    if( _c.count_capped ) {
        return [NSString stringWithFormat:NSLocalizedString(@"%zu+ items (%zu+ folders, %zu+ files)",
                                                            "Folder brief info capped contents summary"),
                                          _c.total_items,
                                          _c.folder_count,
                                          _c.file_count];
    }
    return [NSString
        stringWithFormat:NSLocalizedString(@"%zu items (%zu folders, %zu files)", "Folder brief info contents summary"),
                         _c.total_items,
                         _c.folder_count,
                         _c.file_count];
}

} // namespace

@implementation NCFolderBriefInfoView {
    NSScrollView *m_ScrollView;
    NCFolderBriefInfoFlippedView *m_ContentView;
    NSImageView *m_IconView;
    NSTextField *m_NameField;
    NSTextField *m_PathField;

    NSTextField *m_SizeValue;
    NSProgressIndicator *m_SizeSpinner;
    NSTextField *m_ContentsValue;
    NSTextField *m_ModifiedValue;
    NSStackView *m_CreatedRow;
    NSTextField *m_CreatedValue;
    NSTextField *m_PermissionsValue;
    NSStackView *m_TargetRow;
    NSTextField *m_TargetValue;

    NSBox *m_ItemsSeparator;
    NSTextField *m_ItemsHeader;
    NSStackView *m_ItemsStack;
    std::string m_CurrentIconPath;
    std::shared_ptr<std::atomic_ullong> m_IconTicket;
}

- (instancetype)initWithFrame:(NSRect)_frame_rect
{
    self = [super initWithFrame:_frame_rect];
    if( self ) {
        m_IconTicket = std::make_shared<std::atomic_ullong>(0);
        self.wantsLayer = YES;
        [self buildUI];
    }
    return self;
}

- (void)dealloc
{
    m_IconTicket->fetch_add(1, std::memory_order_acq_rel);
}

- (BOOL)acceptsFirstResponder
{
    return NO;
}

- (BOOL)isOpaque
{
    return YES;
}

- (void)drawRect:(NSRect)_dirty_rect
{
    [NSColor.windowBackgroundColor set];
    NSRectFill(_dirty_rect);
}

- (NSStackView *)makeMetaRowWithTitle:(NSString *)_title valueView:(NSView *)_value_view
{
    NSFont *const key_font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    NSTextField *const key = MakeLabel(key_font, NSColor.secondaryLabelColor, NSTextAlignmentRight);
    key.stringValue = _title;
    key.selectable = NO;
    [key.widthAnchor constraintEqualToConstant:92].active = YES;
    [key setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    [key setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                  forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *const row = [NSStackView stackViewWithViews:@[key, _value_view]];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeFirstBaseline;
    row.spacing = 10;
    return row;
}

- (void)buildUI
{
    m_ScrollView = [[NCOverlayScrollView alloc] initWithFrame:self.bounds];
    m_ScrollView.translatesAutoresizingMaskIntoConstraints = NO;
    m_ScrollView.hasVerticalScroller = YES;
    m_ScrollView.hasHorizontalScroller = NO;
    m_ScrollView.autohidesScrollers = YES;
    m_ScrollView.drawsBackground = NO;
    m_ScrollView.borderType = NSNoBorder;
    [self addSubview:m_ScrollView];

    m_ContentView = [[NCFolderBriefInfoFlippedView alloc] initWithFrame:self.bounds];
    m_ContentView.translatesAutoresizingMaskIntoConstraints = NO;
    m_ScrollView.documentView = m_ContentView;

    // Header: icon + name + path
    m_IconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
    m_IconView.translatesAutoresizingMaskIntoConstraints = NO;
    m_IconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    [m_IconView.widthAnchor constraintEqualToConstant:48].active = YES;
    [m_IconView.heightAnchor constraintEqualToConstant:48].active = YES;

    m_NameField = MakeLabel([NSFont systemFontOfSize:16 weight:NSFontWeightSemibold], NSColor.labelColor);
    m_NameField.lineBreakMode = NSLineBreakByTruncatingTail;
    m_NameField.maximumNumberOfLines = 2;
    [m_NameField setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_PathField = MakeLabel([NSFont systemFontOfSize:11], NSColor.secondaryLabelColor);
    m_PathField.lineBreakMode = NSLineBreakByTruncatingMiddle;
    m_PathField.maximumNumberOfLines = 1;
    [m_PathField setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *const title_stack = [NSStackView stackViewWithViews:@[m_NameField, m_PathField]];
    title_stack.translatesAutoresizingMaskIntoConstraints = NO;
    title_stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    title_stack.alignment = NSLayoutAttributeLeading;
    title_stack.spacing = 3;

    NSStackView *const header = [NSStackView stackViewWithViews:@[m_IconView, title_stack]];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    header.alignment = NSLayoutAttributeCenterY;
    header.spacing = 12;

    // Metadata values
    NSFont *const value_font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];

    m_SizeSpinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    m_SizeSpinner.translatesAutoresizingMaskIntoConstraints = NO;
    m_SizeSpinner.style = NSProgressIndicatorStyleSpinning;
    m_SizeSpinner.controlSize = NSControlSizeSmall;
    m_SizeSpinner.displayedWhenStopped = NO;

    m_SizeValue = MakeLabel(value_font, NSColor.labelColor);
    m_SizeValue.lineBreakMode = NSLineBreakByTruncatingTail;
    [m_SizeValue setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                          forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *const size_box = [NSStackView stackViewWithViews:@[m_SizeSpinner, m_SizeValue]];
    size_box.translatesAutoresizingMaskIntoConstraints = NO;
    size_box.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    size_box.alignment = NSLayoutAttributeCenterY;
    size_box.spacing = 6;

    m_ContentsValue = MakeLabel(value_font, NSColor.labelColor);
    m_ContentsValue.lineBreakMode = NSLineBreakByTruncatingTail;
    [m_ContentsValue setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                              forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_ModifiedValue = MakeLabel(value_font, NSColor.labelColor);
    m_CreatedValue = MakeLabel(value_font, NSColor.labelColor);
    m_PermissionsValue =
        MakeLabel([NSFont monospacedSystemFontOfSize:11.5 weight:NSFontWeightRegular], NSColor.labelColor);
    m_TargetValue = MakeLabel(value_font, NSColor.labelColor);
    m_TargetValue.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [m_TargetValue setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                            forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *const size_row = [self makeMetaRowWithTitle:NSLocalizedString(@"Size:", "Folder brief info size label")
                                                   valueView:size_box];
    NSStackView *const contents_row =
        [self makeMetaRowWithTitle:NSLocalizedString(@"Contents:", "Folder brief info contents label")
                         valueView:m_ContentsValue];
    NSStackView *const modified_row =
        [self makeMetaRowWithTitle:NSLocalizedString(@"Modified:", "Folder brief info modified label")
                         valueView:m_ModifiedValue];
    m_CreatedRow = [self makeMetaRowWithTitle:NSLocalizedString(@"Created:", "Folder brief info created label")
                                    valueView:m_CreatedValue];
    NSStackView *const permissions_row =
        [self makeMetaRowWithTitle:NSLocalizedString(@"Permissions:", "Folder brief info permissions label")
                         valueView:m_PermissionsValue];
    m_TargetRow = [self makeMetaRowWithTitle:NSLocalizedString(@"Target:", "Folder brief info symlink target label")
                                   valueView:m_TargetValue];
    m_TargetRow.hidden = YES;

    NSStackView *const meta_stack = [NSStackView
        stackViewWithViews:@[size_row, contents_row, modified_row, m_CreatedRow, permissions_row, m_TargetRow]];
    meta_stack.translatesAutoresizingMaskIntoConstraints = NO;
    meta_stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    meta_stack.alignment = NSLayoutAttributeLeading;
    meta_stack.spacing = 6;
    for( NSView *row in meta_stack.arrangedSubviews )
        [row.widthAnchor constraintEqualToAnchor:meta_stack.widthAnchor].active = YES;

    // Preview items section
    m_ItemsSeparator = MakeSeparator();
    m_ItemsHeader = MakeLabel([NSFont systemFontOfSize:11 weight:NSFontWeightSemibold], NSColor.secondaryLabelColor);
    m_ItemsHeader.stringValue = NSLocalizedString(@"Items", "Folder brief info preview items section header");
    m_ItemsHeader.selectable = NO;

    m_ItemsStack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    m_ItemsStack.translatesAutoresizingMaskIntoConstraints = NO;
    m_ItemsStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    m_ItemsStack.alignment = NSLayoutAttributeLeading;
    m_ItemsStack.spacing = 4;

    NSBox *const top_sep = MakeSeparator();
    NSStackView *const root =
        [NSStackView stackViewWithViews:@[header, top_sep, meta_stack, m_ItemsSeparator, m_ItemsHeader, m_ItemsStack]];
    root.translatesAutoresizingMaskIntoConstraints = NO;
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 12;
    [root setCustomSpacing:6 afterView:m_ItemsHeader];
    [m_ContentView addSubview:root];

    [NSLayoutConstraint activateConstraints:@[
        [m_ScrollView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_ScrollView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_ScrollView.topAnchor constraintEqualToAnchor:self.topAnchor],
        [m_ScrollView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],

        [m_ContentView.leadingAnchor constraintEqualToAnchor:m_ScrollView.contentView.leadingAnchor],
        [m_ContentView.trailingAnchor constraintEqualToAnchor:m_ScrollView.contentView.trailingAnchor],
        [m_ContentView.topAnchor constraintEqualToAnchor:m_ScrollView.contentView.topAnchor],

        [root.leadingAnchor constraintEqualToAnchor:m_ContentView.leadingAnchor constant:20],
        [root.trailingAnchor constraintEqualToAnchor:m_ContentView.trailingAnchor constant:-20],
        [root.topAnchor constraintEqualToAnchor:m_ContentView.topAnchor constant:20],
        [root.bottomAnchor constraintEqualToAnchor:m_ContentView.bottomAnchor constant:-20],

        [header.widthAnchor constraintEqualToAnchor:root.widthAnchor],
        [top_sep.widthAnchor constraintEqualToAnchor:root.widthAnchor],
        [meta_stack.widthAnchor constraintEqualToAnchor:root.widthAnchor],
        [m_ItemsSeparator.widthAnchor constraintEqualToAnchor:root.widthAnchor],
        [m_ItemsStack.widthAnchor constraintEqualToAnchor:root.widthAnchor],
    ]];
}

- (void)updateWithInfo:(const nc::panel::FolderBriefInfo &)_info
{
    NSString *const name = [NSString stringWithUTF8StdString:_info.name];
    NSString *const path = [NSString stringWithUTF8StdString:_info.path];
    m_NameField.stringValue = name ?: @"";
    m_PathField.stringValue = path ?: @"";
    m_PathField.toolTip = path ?: @"";

    static NSImage *const generic_folder_icon = [NSWorkspace.sharedWorkspace iconForContentType:UTTypeFolder];
    if( _info.is_native && path.length > 0 ) {
        if( m_CurrentIconPath != _info.path ) {
            m_CurrentIconPath = _info.path;
            m_IconView.image = generic_folder_icon;
            const uint64_t ticket = m_IconTicket->fetch_add(1, std::memory_order_acq_rel) + 1;
            const auto ticket_ref = m_IconTicket;
            __weak NCFolderBriefInfoView *const weak_self = self;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), [weak_self, ticket_ref, path, ticket] {
                if( ticket != ticket_ref->load(std::memory_order_acquire) )
                    return;
                NSImage *icon = [NSWorkspace.sharedWorkspace iconForFile:path];
                if( icon != nil ) {
                    NSRect proposed = NSMakeRect(0, 0, 96, 96);
                    if( const CGImageRef cg = [icon CGImageForProposedRect:&proposed context:nil hints:nil] )
                        icon = [[NSImage alloc] initWithCGImage:cg size:NSMakeSize(48, 48)];
                }
                dispatch_to_main_queue([weak_self, ticket_ref, icon, ticket] {
                    if( ticket != ticket_ref->load(std::memory_order_acquire) || icon == nil )
                        return;
                    if( NCFolderBriefInfoView *const main_me = weak_self )
                        main_me->m_IconView.image = icon;
                });
            });
        }
    }
    else {
        m_IconTicket->fetch_add(1, std::memory_order_acq_rel);
        m_CurrentIconPath.clear();
        m_IconView.image = generic_folder_icon;
    }

    if( _info.calculated_size ) {
        [m_SizeSpinner stopAnimation:nil];
        m_SizeSpinner.hidden = YES;
        m_SizeValue.textColor = NSColor.labelColor;
        m_SizeValue.stringValue = FormatSizeValue(*_info.calculated_size);
    }
    else if( _info.calculating_size ) {
        m_SizeSpinner.hidden = NO;
        [m_SizeSpinner startAnimation:nil];
        m_SizeValue.textColor = NSColor.secondaryLabelColor;
        m_SizeValue.stringValue = NSLocalizedString(@"Calculating…", "Folder brief info calculating size");
    }
    else {
        [m_SizeSpinner stopAnimation:nil];
        m_SizeSpinner.hidden = YES;
        m_SizeValue.textColor = NSColor.secondaryLabelColor;
        m_SizeValue.stringValue = NSLocalizedString(@"Not calculated", "Folder brief info uncalculated size");
    }

    m_ModifiedValue.stringValue = _info.mtime > 0 ? FormatDate(_info.mtime) : @"—";
    if( _info.btime > 0 ) {
        m_CreatedRow.hidden = NO;
        m_CreatedValue.stringValue = FormatDate(_info.btime);
    }
    else {
        m_CreatedRow.hidden = YES;
    }

    m_PermissionsValue.stringValue =
        [NSString stringWithUTF8StdString:nc::panel::FormatPosixPermissions(_info.mode)] ?: @"";

    if( !_info.symlink_target.empty() ) {
        m_TargetRow.hidden = NO;
        NSString *const target = [NSString stringWithUTF8StdString:_info.symlink_target];
        m_TargetValue.stringValue = target ?: @"";
        m_TargetValue.toolTip = target ?: @"";
    }
    else {
        m_TargetRow.hidden = YES;
    }
}

- (void)clearItemsStack
{
    for( NSView *view in [m_ItemsStack.arrangedSubviews copy] ) {
        [m_ItemsStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
}

- (void)updateWithLoadingContents
{
    m_ContentsValue.textColor = NSColor.secondaryLabelColor;
    m_ContentsValue.stringValue = NSLocalizedString(@"Loading…", "Folder brief info loading contents");
    [self clearItemsStack];
    m_ItemsSeparator.hidden = YES;
    m_ItemsHeader.hidden = YES;
    m_ItemsStack.hidden = YES;
}

- (void)updateWithDirectContents:(const nc::panel::FolderDirectContents &)_contents
{
    m_ContentsValue.textColor = _contents.unreadable ? NSColor.secondaryLabelColor : NSColor.labelColor;
    m_ContentsValue.stringValue = FormatContentsSummary(_contents);
    [self clearItemsStack];

    if( _contents.preview_items.empty() ) {
        m_ItemsSeparator.hidden = YES;
        m_ItemsHeader.hidden = YES;
        m_ItemsStack.hidden = YES;
        return;
    }

    m_ItemsSeparator.hidden = NO;
    m_ItemsHeader.hidden = NO;
    m_ItemsStack.hidden = NO;

    NSFont *const name_font = [NSFont systemFontOfSize:12];
    NSFont *const size_font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    const auto &bcf = ByteCountFormatter::Instance();

    for( const auto &item : _contents.preview_items ) {
        NSString *sym = @"doc";
        if( item.is_symlink )
            sym = @"arrowshape.turn.up.right";
        else if( item.is_dir )
            sym = @"folder";
        NSImageView *const glyph = [[NSImageView alloc] initWithFrame:NSZeroRect];
        glyph.translatesAutoresizingMaskIntoConstraints = NO;
        glyph.image = [NSImage imageWithSystemSymbolName:sym accessibilityDescription:nil];
        glyph.contentTintColor = item.is_dir ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
        [glyph.widthAnchor constraintEqualToConstant:15].active = YES;
        [glyph.heightAnchor constraintEqualToConstant:15].active = YES;

        NSTextField *const name = MakeLabel(name_font, NSColor.labelColor);
        name.stringValue = [NSString stringWithUTF8StdString:item.name] ?: @"";
        name.lineBreakMode = NSLineBreakByTruncatingMiddle;
        name.selectable = NO;
        [name setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                       forOrientation:NSLayoutConstraintOrientationHorizontal];

        NSTextField *const size = MakeLabel(size_font, NSColor.secondaryLabelColor, NSTextAlignmentRight);
        size.selectable = NO;
        size.stringValue = item.is_dir ? @"" : bcf.ToNSString(item.size, ByteCountFormatter::Adaptive6);
        [size setContentHuggingPriority:NSLayoutPriorityRequired
                         forOrientation:NSLayoutConstraintOrientationHorizontal];
        [size setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                       forOrientation:NSLayoutConstraintOrientationHorizontal];

        NSStackView *const row = [NSStackView stackViewWithViews:@[glyph, name, size]];
        row.translatesAutoresizingMaskIntoConstraints = NO;
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.alignment = NSLayoutAttributeCenterY;
        row.spacing = 6;
        [m_ItemsStack addArrangedSubview:row];
        [row.widthAnchor constraintEqualToAnchor:m_ItemsStack.widthAnchor].active = YES;
    }

    if( _contents.truncated && _contents.total_items > _contents.preview_items.size() ) {
        const size_t remaining = _contents.total_items - _contents.preview_items.size();
        NSTextField *const more = MakeLabel([NSFont systemFontOfSize:11], NSColor.secondaryLabelColor);
        more.selectable = NO;
        more.stringValue =
            _contents.count_capped
                ? [NSString stringWithFormat:NSLocalizedString(@"… and %zu+ more items",
                                                               "Folder brief info capped truncated items footer"),
                                             remaining]
                : [NSString stringWithFormat:NSLocalizedString(@"… and %zu more items",
                                                               "Folder brief info truncated items footer"),
                                             remaining];
        [m_ItemsStack addArrangedSubview:more];
    }
}

@end
