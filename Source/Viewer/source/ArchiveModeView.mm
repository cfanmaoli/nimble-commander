// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "ArchiveModeView.h"
#include "ArchiveTree.h"
#include "Theme.h"
#include <Base/dispatch_cpp.h>
#include <CUI/OverlayScrollView.h>
#include <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <Utility/ByteCountFormatter.h>
#include <Utility/ColoredSeparatorLine.h>
#include <Utility/ObjCpp.h>
#include <Utility/PathManip.h>
#include <Utility/StringExtras.h>
#include <VFS/VFSSeqToRandomWrapper.h>
#include <Viewer/Localizable.h>
#include <algorithm>
#include <atomic>
#include <unordered_map>
#include <utility>

namespace nc::viewer {
namespace {
namespace archive_view_detail {

constexpr CGFloat kModifiedColumnHideWidth = 380.0;
constexpr size_t kMaxAutoExpandDirs = 500;

bool IsDarkColor(NSColor *_color)
{
    if( _color == nil )
        return false;
    NSColor *const srgb = [_color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if( srgb == nil )
        return false;
    const CGFloat lum = (0.2126 * srgb.redComponent) + (0.7152 * srgb.greenComponent) + (0.0722 * srgb.blueComponent);
    return lum < 0.5;
}

NSColor *BlendColors(NSColor *_base, NSColor *_tint, CGFloat _amount)
{
    NSColor *const b = [_base colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    NSColor *const t = [_tint colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if( b == nil || t == nil )
        return _base;
    return [b blendedColorWithFraction:_amount ofColor:t] ?: _base;
}

NSString *FormatBytesAdaptive(const uint64_t _bytes)
{
    return ByteCountFormatter::Instance().ToNSString(_bytes, ByteCountFormatter::Adaptive8);
}

NSString *FormatTimestampShort(const time_t _ts)
{
    if( _ts <= 0 )
        return @"—";
    static NSDateFormatter *const formatter = [] {
        NSDateFormatter *const f = [[NSDateFormatter alloc] init];
        f.dateStyle = NSDateFormatterShortStyle;
        f.timeStyle = NSDateFormatterShortStyle;
        return f;
    }();
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:static_cast<NSTimeInterval>(_ts)]] ?: @"—";
}

NSImage *IconForExtensionCached(const std::string_view _filename, const bool _is_dir, const bool _archive_root)
{
    static NSCache<NSString *, NSImage *> *const cache = [] {
        NSCache<NSString *, NSImage *> *const c = [[NSCache alloc] init];
        c.countLimit = 256;
        return c;
    }();

    NSString *key = nil;
    if( _is_dir ) {
        key = @"__dir__";
    }
    else {
        const std::string_view ext = nc::utility::PathManip::Extension(_filename);
        if( ext.empty() )
            key = _archive_root ? @"__archive_root__" : @"__data__";
        else
            key = [NSString stringWithUTF8StdString:std::string{ext}].lowercaseString ?: @"__data__";
        if( _archive_root )
            key = [@"__arc__" stringByAppendingString:key];
    }

    if( NSImage *cached = [cache objectForKey:key] )
        return cached;

    NSImage *icon = nil;
    if( _is_dir ) {
        icon = [NSWorkspace.sharedWorkspace iconForContentType:UTTypeFolder];
    }
    else {
        const std::string_view ext = nc::utility::PathManip::Extension(_filename);
        UTType *type = nil;
        if( !ext.empty() ) {
            if( NSString *const ext_ns = [NSString stringWithUTF8StdString:std::string{ext}] )
                type = [UTType typeWithFilenameExtension:ext_ns];
        }
        if( type == nil )
            type = _archive_root ? UTTypeArchive : UTTypeData;
        icon = [NSWorkspace.sharedWorkspace iconForContentType:type];
    }

    if( icon != nil ) {
        const CGFloat target = _archive_root ? 32.0 : 16.0;
        icon = [icon copy];
        icon.size = NSMakeSize(target, target);
        [cache setObject:icon forKey:key];
    }
    return icon;
}

} // namespace archive_view_detail
} // namespace
} // namespace nc::viewer

@interface NCArchiveBadgePillView : NSView
@property(nonatomic, readonly) NSTextField *label;
@property(nonatomic, readonly) NSImageView *iconView;
- (instancetype)initWithIconName:(NSString *)_symbol_name title:(NSString *)_title;
- (void)setTitle:(NSString *)_title
       textColor:(NSColor *)_text_color
       fillColor:(NSColor *)_fill_color
     borderColor:(NSColor *)_border_color;
@end

@implementation NCArchiveBadgePillView {
    NSTextField *m_Label;
    NSImageView *m_IconView;
    NSStackView *m_Stack;
}

- (instancetype)initWithIconName:(NSString *)_symbol_name title:(NSString *)_title
{
    self = [super initWithFrame:NSZeroRect];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        self.wantsLayer = true;
        self.layer.cornerRadius = 4.0;
        self.layer.borderWidth = 0.5;

        m_Stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
        m_Stack.translatesAutoresizingMaskIntoConstraints = false;
        m_Stack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        m_Stack.alignment = NSLayoutAttributeCenterY;
        m_Stack.spacing = 3.0;
        [self addSubview:m_Stack];

        if( _symbol_name.length > 0 ) {
            NSImageSymbolConfiguration *const cfg =
                [NSImageSymbolConfiguration configurationWithPointSize:9.0 weight:NSFontWeightSemibold];
            NSImage *const img = [[NSImage imageWithSystemSymbolName:_symbol_name
                                            accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
            [img setTemplate:true];
            m_IconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
            m_IconView.translatesAutoresizingMaskIntoConstraints = false;
            m_IconView.image = img;
            [m_IconView.widthAnchor constraintEqualToConstant:10.0].active = true;
            [m_IconView.heightAnchor constraintEqualToConstant:10.0].active = true;
            [m_Stack addArrangedSubview:m_IconView];
        }

        m_Label = [NSTextField labelWithString:_title ?: @""];
        m_Label.translatesAutoresizingMaskIntoConstraints = false;
        m_Label.font = [NSFont systemFontOfSize:10.0 weight:NSFontWeightSemibold];
        m_Label.lineBreakMode = NSLineBreakByClipping;
        m_Label.usesSingleLineMode = true;
        [m_Stack addArrangedSubview:m_Label];

        [NSLayoutConstraint activateConstraints:@[
            [m_Stack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:6.0],
            [m_Stack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-6.0],
            [m_Stack.topAnchor constraintEqualToAnchor:self.topAnchor constant:2.0],
            [m_Stack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-2.0],
        ]];
        [self setContentHuggingPriority:NSLayoutPriorityRequired
                         forOrientation:NSLayoutConstraintOrientationHorizontal];
        [self setContentCompressionResistancePriority:NSLayoutPriorityRequired
                                       forOrientation:NSLayoutConstraintOrientationHorizontal];
    }
    return self;
}

- (NSTextField *)label
{
    return m_Label;
}

- (NSImageView *)iconView
{
    return m_IconView;
}

- (void)setTitle:(NSString *)_title
       textColor:(NSColor *)_text_color
       fillColor:(NSColor *)_fill_color
     borderColor:(NSColor *)_border_color
{
    m_Label.stringValue = _title ?: @"";
    m_Label.textColor = _text_color;
    m_IconView.contentTintColor = _text_color;
    self.layer.backgroundColor = _fill_color.CGColor;
    self.layer.borderColor = _border_color.CGColor;
}

@end

@interface NCArchiveOutlineNode : NSObject
@property(nonatomic, assign) const nc::viewer::ArchiveTreeNode *node;
@property(nonatomic, strong) NSMutableArray<NCArchiveOutlineNode *> *children;
@property(nonatomic, assign) BOOL childrenLoaded;
@end

@implementation NCArchiveOutlineNode
@synthesize node;
@synthesize children;
@synthesize childrenLoaded;
@end

@interface NCArchiveNameCellView : NSTableCellView
@property(nonatomic, strong) NSImageView *lockIconView;
@end

@implementation NCArchiveNameCellView
@synthesize lockIconView;
@end

@interface NCViewerArchiveModeView () <NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuItemValidation>
@end

@implementation NCViewerArchiveModeView {
    const nc::viewer::Theme *m_Theme;
    std::shared_ptr<nc::vfs::FileWindow> m_File;
    void (^m_OnRequestModeSwitch)(nc::viewer::ViewMode);
    void (^m_OnInspectionStateChanged)(void);

    std::shared_ptr<std::atomic_ullong> m_Ticket;
    std::shared_ptr<std::atomic_bool> m_Cancelled;
    std::shared_ptr<std::atomic_ullong> m_FilterGeneration;
    dispatch_queue_t m_FilterQueue;
    bool m_Deallocated;

    nc::vfs::ArchiveInspectionResult m_Result;
    bool m_IsLoading;
    bool m_IsFiltering;
    std::shared_ptr<const nc::viewer::ArchiveTree> m_FullTree;
    std::shared_ptr<const nc::viewer::ArchiveTree> m_FilteredTree;
    std::string m_FilterQuery;
    NCArchiveOutlineNode *m_RootOutlineNode;
    std::unordered_map<const nc::viewer::ArchiveTreeNode *, NCArchiveOutlineNode *> m_OutlineNodeMap;

    // Header
    NSView *m_HeaderView;
    ColoredSeparatorLine *m_HeaderSeparator;
    NSImageView *m_ArchiveIconView;
    NSTextField *m_ArchiveNameLabel;
    NCArchiveBadgePillView *m_FormatBadge;
    NCArchiveBadgePillView *m_EncryptedBadge;
    NSProgressIndicator *m_Spinner;
    NSTextField *m_SummaryLabel;

    // Outline Body
    NCOverlayScrollView *m_ScrollView;
    NSOutlineView *m_OutlineView;
    NSTableColumn *m_NameColumn;
    NSTableColumn *m_SizeColumn;
    NSTableColumn *m_ModifiedColumn;

    // State Card
    NSView *m_StateCardContainer;
    NSImageView *m_StateIconView;
    NSTextField *m_StateTitleLabel;
    NSTextField *m_StateDetailLabel;
    NSStackView *m_StateButtonsStack;
    NSButton *m_ScanButton;
    NSButton *m_HexButton;
    NSButton *m_QuickLookButton;

    // Bottom Notice Strip
    NSView *m_NoticeStrip;
    ColoredSeparatorLine *m_NoticeSeparator;
    NSTextField *m_NoticeLabel;

    // Derived theme colors
    NSColor *m_PrimaryTextColor;
    NSColor *m_SecondaryTextColor;
    NSColor *m_SeparatorColor;
    NSColor *m_BadgeFillColor;
    NSColor *m_BadgeBorderColor;
    NSColor *m_EncryptedTextColor;
    NSColor *m_EncryptedFillColor;
    NSColor *m_EncryptedBorderColor;
    NSColor *m_NoticeFillColor;
}

@synthesize onRequestModeSwitch = m_OnRequestModeSwitch;
@synthesize onInspectionStateChanged = m_OnInspectionStateChanged;

- (instancetype)initWithFrame:(NSRect)_frame
                         file:(std::shared_ptr<nc::vfs::FileWindow>)_file
                        theme:(const nc::viewer::Theme &)_theme
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        m_Theme = &_theme;
        m_File = std::move(_file);
        m_Ticket = std::make_shared<std::atomic_ullong>(0);
        m_Cancelled = std::make_shared<std::atomic_bool>(false);
        m_FilterGeneration = std::make_shared<std::atomic_ullong>(0);
        m_FilterQueue = dispatch_queue_create("io.github.cfanmaoli.NCFork.ArchiveFilter", DISPATCH_QUEUE_SERIAL);
        m_Deallocated = false;
        m_IsLoading = false;
        m_IsFiltering = false;

        [self updateDerivedThemeColors];
        [self buildUI];
        [self applyThemeColors];
        [self startInspectionWithForceScan:false];
    }
    return self;
}

- (void)dealloc
{
    m_Deallocated = true;
    m_OnRequestModeSwitch = nil;
    m_OnInspectionStateChanged = nil;
    [self cancelInspection];
    m_OutlineView.dataSource = nil;
    m_OutlineView.delegate = nil;
    m_OutlineNodeMap.clear();
    m_RootOutlineNode = nil;
}

- (BOOL)isOpaque
{
    return true;
}

- (void)drawRect:(NSRect)_dirty_rect
{
    [m_Theme->ViewerBackgroundColor() set];
    NSRectFill(_dirty_rect);
}

- (void)setFrameSize:(NSSize)_new_size
{
    [super setFrameSize:_new_size];
    [self updateResponsiveColumns];
}

- (void)layout
{
    [super layout];
    [self updateResponsiveColumns];
}

- (void)updateResponsiveColumns
{
    if( m_ModifiedColumn != nil )
        m_ModifiedColumn.hidden = self.bounds.size.width < nc::viewer::archive_view_detail::kModifiedColumnHideWidth;
}

- (void)updateDerivedThemeColors
{
    using namespace nc::viewer::archive_view_detail;
    NSColor *const bg = m_Theme->ViewerBackgroundColor() ?: NSColor.textBackgroundColor;
    NSColor *const fg = m_Theme->TextColor() ?: NSColor.labelColor;
    const bool dark = IsDarkColor(bg);

    m_PrimaryTextColor = fg;
    m_SecondaryTextColor = [fg colorWithAlphaComponent:dark ? 0.62 : 0.58];
    m_SeparatorColor = [fg colorWithAlphaComponent:dark ? 0.14 : 0.11];
    m_BadgeFillColor = BlendColors(bg, fg, dark ? 0.11 : 0.06);
    m_BadgeBorderColor = [fg colorWithAlphaComponent:dark ? 0.16 : 0.12];
    m_EncryptedTextColor = dark ? [NSColor colorWithSRGBRed:1.0 green:0.74 blue:0.35 alpha:1.0]
                                : [NSColor colorWithSRGBRed:0.68 green:0.38 blue:0.02 alpha:1.0];
    m_EncryptedFillColor = [m_EncryptedTextColor colorWithAlphaComponent:dark ? 0.16 : 0.12];
    m_EncryptedBorderColor = [m_EncryptedTextColor colorWithAlphaComponent:dark ? 0.35 : 0.28];
    m_NoticeFillColor = BlendColors(bg, fg, dark ? 0.06 : 0.035);
}

- (void)buildUI
{
    using namespace nc::viewer;

    // Header bar
    m_HeaderView = [[NSView alloc] initWithFrame:NSZeroRect];
    m_HeaderView.translatesAutoresizingMaskIntoConstraints = false;
    m_HeaderView.wantsLayer = true;
    [self addSubview:m_HeaderView];

    m_ArchiveIconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
    m_ArchiveIconView.translatesAutoresizingMaskIntoConstraints = false;
    m_ArchiveIconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    [m_ArchiveIconView.widthAnchor constraintEqualToConstant:32.0].active = true;
    [m_ArchiveIconView.heightAnchor constraintEqualToConstant:32.0].active = true;

    m_ArchiveNameLabel = [NSTextField labelWithString:@""];
    m_ArchiveNameLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_ArchiveNameLabel.font = [NSFont systemFontOfSize:13.5 weight:NSFontWeightSemibold];
    m_ArchiveNameLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    m_ArchiveNameLabel.maximumNumberOfLines = 1;
    [m_ArchiveNameLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                                 forOrientation:NSLayoutConstraintOrientationHorizontal];

    m_FormatBadge = [[NCArchiveBadgePillView alloc] initWithIconName:nil title:@"ARCHIVE"];
    m_EncryptedBadge = [[NCArchiveBadgePillView alloc] initWithIconName:@"lock.fill"
                                                                  title:localizable::ArchiveBadgeEncryptedTitle()];
    m_EncryptedBadge.hidden = true;

    NSStackView *const title_row =
        [NSStackView stackViewWithViews:@[m_ArchiveNameLabel, m_FormatBadge, m_EncryptedBadge]];
    title_row.translatesAutoresizingMaskIntoConstraints = false;
    title_row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    title_row.alignment = NSLayoutAttributeCenterY;
    title_row.spacing = 6.0;

    m_Spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    m_Spinner.translatesAutoresizingMaskIntoConstraints = false;
    m_Spinner.style = NSProgressIndicatorStyleSpinning;
    m_Spinner.controlSize = NSControlSizeSmall;
    m_Spinner.displayedWhenStopped = false;

    m_SummaryLabel = [NSTextField labelWithString:@""];
    m_SummaryLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_SummaryLabel.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightRegular];
    m_SummaryLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    m_SummaryLabel.maximumNumberOfLines = 1;
    [m_SummaryLabel setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                             forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *const summary_row = [NSStackView stackViewWithViews:@[m_Spinner, m_SummaryLabel]];
    summary_row.translatesAutoresizingMaskIntoConstraints = false;
    summary_row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    summary_row.alignment = NSLayoutAttributeCenterY;
    summary_row.spacing = 6.0;

    NSStackView *const text_col = [NSStackView stackViewWithViews:@[title_row, summary_row]];
    text_col.translatesAutoresizingMaskIntoConstraints = false;
    text_col.orientation = NSUserInterfaceLayoutOrientationVertical;
    text_col.alignment = NSLayoutAttributeLeading;
    text_col.spacing = 2.0;

    [m_HeaderView addSubview:m_ArchiveIconView];
    [m_HeaderView addSubview:text_col];

    m_HeaderSeparator = [[ColoredSeparatorLine alloc] initWithFrame:NSZeroRect];
    m_HeaderSeparator.translatesAutoresizingMaskIntoConstraints = false;
    [self addSubview:m_HeaderSeparator];

    // Outline scroll view
    m_ScrollView = [[NCOverlayScrollView alloc] initWithFrame:self.bounds];
    m_ScrollView.translatesAutoresizingMaskIntoConstraints = false;
    m_ScrollView.hasVerticalScroller = true;
    m_ScrollView.hasHorizontalScroller = false;
    m_ScrollView.autohidesScrollers = true;
    m_ScrollView.drawsBackground = true;
    m_ScrollView.borderType = NSNoBorder;
    m_ScrollView.hidden = true;
    [self addSubview:m_ScrollView];

    m_OutlineView = [[NSOutlineView alloc] initWithFrame:self.bounds];
    m_OutlineView.style = NSTableViewStylePlain;
    m_OutlineView.backgroundColor = NSColor.clearColor;
    m_OutlineView.rowHeight = 22.0;
    m_OutlineView.indentationPerLevel = 16.0;
    m_OutlineView.allowsMultipleSelection = false;
    m_OutlineView.allowsEmptySelection = true;
    m_OutlineView.columnAutoresizingStyle = NSTableViewFirstColumnOnlyAutoresizingStyle;
    m_OutlineView.usesAlternatingRowBackgroundColors = false;
    m_OutlineView.intercellSpacing = NSMakeSize(6.0, 0.0);

    m_NameColumn = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    m_NameColumn.title = localizable::ArchiveColumnNameTitle();
    m_NameColumn.minWidth = 120.0;
    m_NameColumn.width = 260.0;
    m_NameColumn.resizingMask = NSTableColumnAutoresizingMask | NSTableColumnUserResizingMask;
    [m_OutlineView addTableColumn:m_NameColumn];
    m_OutlineView.outlineTableColumn = m_NameColumn;

    m_SizeColumn = [[NSTableColumn alloc] initWithIdentifier:@"size"];
    m_SizeColumn.title = localizable::ArchiveColumnSizeTitle();
    m_SizeColumn.minWidth = 68.0;
    m_SizeColumn.maxWidth = 120.0;
    m_SizeColumn.width = 84.0;
    m_SizeColumn.headerCell.alignment = NSTextAlignmentRight;
    m_SizeColumn.resizingMask = NSTableColumnUserResizingMask;
    [m_OutlineView addTableColumn:m_SizeColumn];

    m_ModifiedColumn = [[NSTableColumn alloc] initWithIdentifier:@"modified"];
    m_ModifiedColumn.title = localizable::ArchiveColumnModifiedTitle();
    m_ModifiedColumn.minWidth = 104.0;
    m_ModifiedColumn.maxWidth = 180.0;
    m_ModifiedColumn.width = 124.0;
    m_ModifiedColumn.headerCell.alignment = NSTextAlignmentRight;
    m_ModifiedColumn.resizingMask = NSTableColumnUserResizingMask;
    [m_OutlineView addTableColumn:m_ModifiedColumn];

    m_OutlineView.dataSource = self;
    m_OutlineView.delegate = self;
    m_OutlineView.menu = [self buildContextMenu];
    m_ScrollView.documentView = m_OutlineView;

    // Centered state card
    m_StateCardContainer = [[NSView alloc] initWithFrame:NSZeroRect];
    m_StateCardContainer.translatesAutoresizingMaskIntoConstraints = false;
    m_StateCardContainer.hidden = true;
    [self addSubview:m_StateCardContainer];

    m_StateIconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
    m_StateIconView.translatesAutoresizingMaskIntoConstraints = false;
    m_StateIconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    [m_StateIconView.widthAnchor constraintEqualToConstant:40.0].active = true;
    [m_StateIconView.heightAnchor constraintEqualToConstant:40.0].active = true;

    m_StateTitleLabel = [NSTextField labelWithString:@""];
    m_StateTitleLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_StateTitleLabel.font = [NSFont systemFontOfSize:14.0 weight:NSFontWeightSemibold];
    m_StateTitleLabel.alignment = NSTextAlignmentCenter;
    m_StateTitleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    m_StateTitleLabel.maximumNumberOfLines = 2;

    m_StateDetailLabel = [NSTextField labelWithString:@""];
    m_StateDetailLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_StateDetailLabel.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
    m_StateDetailLabel.alignment = NSTextAlignmentCenter;
    m_StateDetailLabel.lineBreakMode = NSLineBreakByWordWrapping;
    m_StateDetailLabel.maximumNumberOfLines = 4;

    m_ScanButton = [NSButton buttonWithTitle:localizable::ArchiveActionScanContents()
                                      target:self
                                      action:@selector(onScanContentsClicked:)];
    m_ScanButton.translatesAutoresizingMaskIntoConstraints = false;
    m_ScanButton.bezelStyle = NSBezelStyleRounded;

    m_HexButton = [NSButton buttonWithTitle:localizable::ArchiveActionViewAsHex()
                                     target:self
                                     action:@selector(onViewAsHexClicked:)];
    m_HexButton.translatesAutoresizingMaskIntoConstraints = false;
    m_HexButton.bezelStyle = NSBezelStyleRounded;

    m_QuickLookButton = [NSButton buttonWithTitle:localizable::ArchiveActionQuickLook()
                                           target:self
                                           action:@selector(onQuickLookClicked:)];
    m_QuickLookButton.translatesAutoresizingMaskIntoConstraints = false;
    m_QuickLookButton.bezelStyle = NSBezelStyleRounded;

    m_StateButtonsStack = [NSStackView stackViewWithViews:@[m_ScanButton, m_HexButton, m_QuickLookButton]];
    m_StateButtonsStack.translatesAutoresizingMaskIntoConstraints = false;
    m_StateButtonsStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    m_StateButtonsStack.alignment = NSLayoutAttributeCenterY;
    m_StateButtonsStack.spacing = 8.0;

    NSStackView *const card_stack =
        [NSStackView stackViewWithViews:@[m_StateIconView, m_StateTitleLabel, m_StateDetailLabel, m_StateButtonsStack]];
    card_stack.translatesAutoresizingMaskIntoConstraints = false;
    card_stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    card_stack.alignment = NSLayoutAttributeCenterX;
    card_stack.spacing = 8.0;
    [card_stack setCustomSpacing:14.0 afterView:m_StateDetailLabel];
    [m_StateCardContainer addSubview:card_stack];

    // Bottom notice strip
    m_NoticeStrip = [[NSView alloc] initWithFrame:NSZeroRect];
    m_NoticeStrip.translatesAutoresizingMaskIntoConstraints = false;
    m_NoticeStrip.wantsLayer = true;
    m_NoticeStrip.hidden = true;
    [self addSubview:m_NoticeStrip];

    m_NoticeSeparator = [[ColoredSeparatorLine alloc] initWithFrame:NSZeroRect];
    m_NoticeSeparator.translatesAutoresizingMaskIntoConstraints = false;
    [m_NoticeStrip addSubview:m_NoticeSeparator];

    m_NoticeLabel = [NSTextField labelWithString:@""];
    m_NoticeLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_NoticeLabel.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
    m_NoticeLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    m_NoticeLabel.maximumNumberOfLines = 1;
    [m_NoticeStrip addSubview:m_NoticeLabel];

    [NSLayoutConstraint activateConstraints:@[
        // Header
        [m_HeaderView.topAnchor constraintEqualToAnchor:self.topAnchor],
        [m_HeaderView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_HeaderView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],

        [m_ArchiveIconView.leadingAnchor constraintEqualToAnchor:m_HeaderView.leadingAnchor constant:14.0],
        [m_ArchiveIconView.centerYAnchor constraintEqualToAnchor:m_HeaderView.centerYAnchor],

        [text_col.leadingAnchor constraintEqualToAnchor:m_ArchiveIconView.trailingAnchor constant:10.0],
        [text_col.trailingAnchor constraintLessThanOrEqualToAnchor:m_HeaderView.trailingAnchor constant:-14.0],
        [text_col.topAnchor constraintEqualToAnchor:m_HeaderView.topAnchor constant:10.0],
        [text_col.bottomAnchor constraintEqualToAnchor:m_HeaderView.bottomAnchor constant:-10.0],
        [title_row.widthAnchor constraintLessThanOrEqualToAnchor:text_col.widthAnchor],
        [summary_row.widthAnchor constraintLessThanOrEqualToAnchor:text_col.widthAnchor],

        [m_HeaderSeparator.topAnchor constraintEqualToAnchor:m_HeaderView.bottomAnchor],
        [m_HeaderSeparator.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_HeaderSeparator.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_HeaderSeparator.heightAnchor constraintEqualToConstant:1.0],

        // Scroll view
        [m_ScrollView.topAnchor constraintEqualToAnchor:m_HeaderSeparator.bottomAnchor],
        [m_ScrollView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_ScrollView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_ScrollView.bottomAnchor constraintEqualToAnchor:m_NoticeStrip.topAnchor],

        // State card
        [m_StateCardContainer.topAnchor constraintEqualToAnchor:m_HeaderSeparator.bottomAnchor],
        [m_StateCardContainer.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_StateCardContainer.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_StateCardContainer.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],

        [card_stack.centerXAnchor constraintEqualToAnchor:m_StateCardContainer.centerXAnchor],
        [card_stack.centerYAnchor constraintEqualToAnchor:m_StateCardContainer.centerYAnchor constant:-8.0],
        [card_stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:m_StateCardContainer.leadingAnchor
                                                              constant:28.0],
        [card_stack.trailingAnchor constraintLessThanOrEqualToAnchor:m_StateCardContainer.trailingAnchor
                                                            constant:-28.0],
        [card_stack.widthAnchor constraintLessThanOrEqualToConstant:380.0],

        // Notice strip (collapsed via height constraint toggled in updateNoticeStrip)
        [m_NoticeStrip.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_NoticeStrip.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_NoticeStrip.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],

        [m_NoticeSeparator.topAnchor constraintEqualToAnchor:m_NoticeStrip.topAnchor],
        [m_NoticeSeparator.leadingAnchor constraintEqualToAnchor:m_NoticeStrip.leadingAnchor],
        [m_NoticeSeparator.trailingAnchor constraintEqualToAnchor:m_NoticeStrip.trailingAnchor],
        [m_NoticeSeparator.heightAnchor constraintEqualToConstant:1.0],

        [m_NoticeLabel.leadingAnchor constraintEqualToAnchor:m_NoticeStrip.leadingAnchor constant:12.0],
        [m_NoticeLabel.trailingAnchor constraintEqualToAnchor:m_NoticeStrip.trailingAnchor constant:-12.0],
        [m_NoticeLabel.centerYAnchor constraintEqualToAnchor:m_NoticeStrip.centerYAnchor],
    ]];

    [self updateNoticeStripVisibility];
    [self updateResponsiveColumns];
}

- (void)updateNoticeStripVisibility
{
    using namespace nc::viewer;
    NSString *notice = nil;
    if( !m_IsLoading && m_Result.status == nc::vfs::ArchiveInspectionStatus::Ok &&
        (!m_Result.entries.empty() || m_Result.truncated) ) {
        if( m_Result.truncated ) {
            const size_t shown = (m_FullTree && m_FullTree->root && m_FullTree->truncated)
                                     ? (m_FullTree->total_files + m_FullTree->total_dirs)
                                     : m_Result.entries.size();
            notice = [NSString stringWithFormat:localizable::ArchiveNoticeTruncatedFormat(), shown];
        }
        else if( m_Result.has_encrypted_entries ) {
            notice = localizable::ArchiveNoticeEncryptedEntries();
        }
    }

    NSLayoutConstraint *height_c = nil;
    for( NSLayoutConstraint *c in m_NoticeStrip.constraints ) {
        if( c.firstAttribute == NSLayoutAttributeHeight && c.firstItem == m_NoticeStrip && c.secondItem == nil ) {
            height_c = c;
            break;
        }
    }
    if( height_c == nil ) {
        height_c = [m_NoticeStrip.heightAnchor constraintEqualToConstant:0.0];
        height_c.active = true;
    }

    if( notice.length > 0 ) {
        m_NoticeLabel.stringValue = notice;
        m_NoticeStrip.hidden = false;
        height_c.constant = 24.0;
    }
    else {
        m_NoticeLabel.stringValue = @"";
        m_NoticeStrip.hidden = true;
        height_c.constant = 0.0;
    }
}

- (NSMenu *)buildContextMenu
{
    using namespace nc::viewer;
    NSMenu *const menu = [[NSMenu alloc] init];
    [menu addItemWithTitle:localizable::ArchiveMenuCopyPath() action:@selector(onCopySelectedPath:) keyEquivalent:@""]
        .target = self;
    [menu addItemWithTitle:localizable::ArchiveMenuCopyName() action:@selector(onCopySelectedName:) keyEquivalent:@""]
        .target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:localizable::ArchiveMenuExpandAll() action:@selector(onExpandAll:) keyEquivalent:@""]
        .target = self;
    [menu addItemWithTitle:localizable::ArchiveMenuCollapseAll() action:@selector(onCollapseAll:) keyEquivalent:@""]
        .target = self;
    return menu;
}

- (void)applyThemeColors
{
    NSColor *const bg = m_Theme->ViewerBackgroundColor() ?: NSColor.textBackgroundColor;
    m_HeaderView.layer.backgroundColor = bg.CGColor;
    m_HeaderSeparator.borderColor = m_SeparatorColor;
    m_ArchiveNameLabel.textColor = m_PrimaryTextColor;
    m_SummaryLabel.textColor = m_SecondaryTextColor;

    [m_FormatBadge setTitle:m_FormatBadge.label.stringValue
                  textColor:m_SecondaryTextColor
                  fillColor:m_BadgeFillColor
                borderColor:m_BadgeBorderColor];
    [m_EncryptedBadge setTitle:nc::viewer::localizable::ArchiveBadgeEncryptedTitle()
                     textColor:m_EncryptedTextColor
                     fillColor:m_EncryptedFillColor
                   borderColor:m_EncryptedBorderColor];

    m_ScrollView.backgroundColor = bg;
    m_StateIconView.contentTintColor = m_SecondaryTextColor;
    m_StateTitleLabel.textColor = m_PrimaryTextColor;
    m_StateDetailLabel.textColor = m_SecondaryTextColor;

    m_NoticeStrip.layer.backgroundColor = m_NoticeFillColor.CGColor;
    m_NoticeSeparator.borderColor = m_SeparatorColor;
    m_NoticeLabel.textColor = m_SecondaryTextColor;

    [self setNeedsDisplay:true];
}

- (void)themeHasChanged
{
    [self updateDerivedThemeColors];
    [self applyThemeColors];
    [m_OutlineView reloadData];
    [self reExpandForCurrentState];
}

- (void)attachToNewFile:(std::shared_ptr<nc::vfs::FileWindow>)_file
{
    [self cancelInspection];
    m_File = std::move(_file);
    [self startInspectionWithForceScan:false];
}

- (void)cancelInspection
{
    m_Ticket->fetch_add(1, std::memory_order_acq_rel);
    m_FilterGeneration->fetch_add(1, std::memory_order_acq_rel);
    if( m_Cancelled )
        m_Cancelled->store(true, std::memory_order_release);
    m_IsLoading = false;
    m_IsFiltering = false;
    [m_Spinner stopAnimation:nil];
}

- (void)updateHeaderForCurrentFile
{
    using namespace nc::viewer::archive_view_detail;
    const std::string full_path = (m_File && m_File->File()) ? std::string{m_File->File()->Path()} : std::string{};
    const std::string filename = std::string{nc::utility::PathManip::Filename(full_path)};
    NSString *const name_ns = [NSString stringWithUTF8StdString:filename] ?: @"";
    NSString *const path_ns = [NSString stringWithUTF8StdString:full_path] ?: @"";
    m_ArchiveNameLabel.stringValue = name_ns;
    m_ArchiveNameLabel.toolTip = path_ns;
    m_ArchiveIconView.image = IconForExtensionCached(filename, false, true);

    const std::string badge =
        m_Result.format_name.empty() ? nc::vfs::GuessArchiveFormatLabel(full_path) : m_Result.format_name;
    [m_FormatBadge setTitle:[NSString stringWithUTF8StdString:badge] ?: @"ARCHIVE"
                  textColor:m_SecondaryTextColor
                  fillColor:m_BadgeFillColor
                borderColor:m_BadgeBorderColor];
    m_EncryptedBadge.hidden = !m_Result.has_encrypted_entries;
}

- (const nc::viewer::ArchiveTree *)activeTreePtr
{
    return m_FilterQuery.empty() ? m_FullTree.get() : m_FilteredTree.get();
}

- (void)startInspectionWithForceScan:(const bool)_force_scan
{
    using namespace nc::viewer;
    [self cancelInspection];

    m_Result = nc::vfs::ArchiveInspectionResult{};
    // Keep previous trees alive until after reloadData so cached NCArchiveOutlineNode raw pointers
    // cannot dangle during AppKit's reload teardown.
    auto prev_full = std::move(m_FullTree);
    auto prev_filtered = std::move(m_FilteredTree);
    m_FullTree.reset();
    m_FilteredTree.reset();
    m_OutlineNodeMap.clear();
    m_RootOutlineNode = nil;
    [m_OutlineView reloadData];
    prev_filtered.reset();
    prev_full.reset();

    if( !m_File || !m_File->File() ) {
        m_IsLoading = false;
        [self updateHeaderForCurrentFile];
        [self updateUIForResult];
        if( m_OnInspectionStateChanged )
            m_OnInspectionStateChanged();
        return;
    }

    const VFSFilePtr vfs_file = m_File->File();
    const std::string path = vfs_file->Path() ? std::string{vfs_file->Path()} : std::string{};
    const VFSHostPtr host = vfs_file->Host();
    m_Result.compressed_size = m_File->FileSize();
    m_Result.format_name = nc::vfs::GuessArchiveFormatLabel(path);
    m_Result.is_streaming_format = nc::vfs::IsStreamingArchivePath(path);
    m_IsLoading = true;

    [self updateHeaderForCurrentFile];
    m_SummaryLabel.stringValue = localizable::ArchiveStatusInspecting();
    [m_Spinner startAnimation:nil];
    m_ScrollView.hidden = true;
    m_StateCardContainer.hidden = true;
    [self updateNoticeStripVisibility];
    if( m_OnInspectionStateChanged )
        m_OnInspectionStateChanged();

    const uint64_t ticket = m_Ticket->fetch_add(1, std::memory_order_acq_rel) + 1;
    const auto ticket_ref = m_Ticket;
    auto cancel_flag = std::make_shared<std::atomic_bool>(false);
    m_Cancelled = cancel_flag;

    nc::vfs::ArchiveInspectionOptions options;
    options.force_scan = _force_scan;
    const std::string initial_filter = m_FilterQuery;

    __weak NCViewerArchiveModeView *const weak_self = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
                   [weak_self, ticket_ref, cancel_flag, ticket, vfs_file, host, path, options, initial_filter] {
                       const auto is_cancelled = [cancel_flag, ticket_ref, ticket] {
                           return cancel_flag->load(std::memory_order_acquire) ||
                                  ticket != ticket_ref->load(std::memory_order_acquire);
                       };

                       nc::vfs::ArchiveInspectionResult res;
                       if( auto wrapper = std::dynamic_pointer_cast<VFSSeqToRandomROWrapperFile>(vfs_file) ) {
                           if( auto shared = wrapper->Share() ) {
                               res = nc::vfs::InspectArchiveFile(shared, path, options, is_cancelled);
                           }
                           else {
                               res.status = nc::vfs::ArchiveInspectionStatus::Error;
                               res.error_detail = "Archive file handle is closed";
                           }
                       }
                       else if( host && (host->IsNativeFS() || host != VFSHost::DummyHost()) ) {
                           res = nc::vfs::InspectArchive(host, path, options, is_cancelled);
                       }
                       else {
                           res = nc::vfs::InspectArchiveFile(vfs_file, path, options, is_cancelled);
                       }

                       if( is_cancelled() )
                           return;

                       // Build and pre-filter the archive tree off the main thread.
                       std::shared_ptr<ArchiveTree> full_tree;
                       if( res.status == nc::vfs::ArchiveInspectionStatus::Ok && !res.entries.empty() ) {
                           full_tree = std::make_shared<ArchiveTree>(BuildArchiveTree(res.entries));
                           if( full_tree->truncated )
                               res.truncated = true;
                       }
                       if( is_cancelled() )
                           return;

                       std::shared_ptr<ArchiveTree> prefiltered_tree;
                       if( !initial_filter.empty() && full_tree && full_tree->root ) {
                           prefiltered_tree =
                               std::make_shared<ArchiveTree>(FilterArchiveTree(*full_tree, initial_filter));
                           if( is_cancelled() )
                               return;
                       }

                       dispatch_to_main_queue([weak_self,
                                               ticket_ref,
                                               ticket,
                                               res = std::move(res),
                                               full_tree = std::move(full_tree),
                                               initial_filter,
                                               prefiltered_tree = std::move(prefiltered_tree)]() mutable {
                           NCViewerArchiveModeView *const me = weak_self;
                           if( me == nil || me->m_Deallocated || ticket != ticket_ref->load(std::memory_order_acquire) )
                               return;
                           me->m_IsLoading = false;
                           [me->m_Spinner stopAnimation:nil];
                           me->m_Result = std::move(res);
                           auto prev_full_keep = std::move(me->m_FullTree);
                           auto prev_filtered_keep = std::move(me->m_FilteredTree);
                           me->m_FullTree = std::move(full_tree);
                           bool needs_async_filter = false;
                           if( me->m_FilterQuery.empty() || !me->m_FullTree || !me->m_FullTree->root ) {
                               me->m_FilteredTree.reset();
                               me->m_IsFiltering = false;
                           }
                           else if( me->m_FilterQuery == initial_filter ) {
                               me->m_FilteredTree = std::move(prefiltered_tree);
                               me->m_IsFiltering = false;
                           }
                           else {
                               me->m_FilteredTree.reset();
                               needs_async_filter = true;
                           }
                           [me rebuildOutlineFromActiveTree];
                           prev_filtered_keep.reset();
                           prev_full_keep.reset();
                           [me updateHeaderForCurrentFile];
                           [me updateUIForResult];
                           if( needs_async_filter ) {
                               [me scheduleFilterForCurrentQuery];
                           }
                           else if( me->m_OnInspectionStateChanged ) {
                               me->m_OnInspectionStateChanged();
                           }
                       });
                   });
}

- (NSMutableArray<NCArchiveOutlineNode *> *)ensureChildrenLoadedForWrapper:(NCArchiveOutlineNode *)_wrapper
{
    if( _wrapper == nil || _wrapper.node == nullptr || !_wrapper.node->is_dir )
        return nil;
    if( _wrapper.childrenLoaded )
        return _wrapper.children;
    _wrapper.childrenLoaded = true;
    const auto &kids = _wrapper.node->children;
    if( !kids.empty() ) {
        NSMutableArray<NCArchiveOutlineNode *> *const arr = [NSMutableArray arrayWithCapacity:kids.size()];
        for( const auto &child : kids ) {
            if( !child )
                continue;
            NCArchiveOutlineNode *const w = [[NCArchiveOutlineNode alloc] init];
            w.node = child.get();
            m_OutlineNodeMap.emplace(child.get(), w);
            [arr addObject:w];
        }
        _wrapper.children = arr;
    }
    return _wrapper.children;
}

- (void)rebuildOutlineFromActiveTree
{
    m_OutlineNodeMap.clear();
    m_RootOutlineNode = nil;

    const nc::viewer::ArchiveTree *const active = [self activeTreePtr];
    if( active != nullptr && active->root ) {
        NCArchiveOutlineNode *const root_wrapper = [[NCArchiveOutlineNode alloc] init];
        root_wrapper.node = active->root.get();
        m_OutlineNodeMap.emplace(active->root.get(), root_wrapper);
        m_RootOutlineNode = root_wrapper;
    }

    [m_OutlineView reloadData];
    [self reExpandForCurrentState];
}

- (void)scheduleFilterForCurrentQuery
{
    using namespace nc::viewer;
    const uint64_t filter_gen = m_FilterGeneration->fetch_add(1, std::memory_order_acq_rel) + 1;

    if( m_FilterQuery.empty() || !m_FullTree || !m_FullTree->root ) {
        auto prev_filtered = std::move(m_FilteredTree);
        m_FilteredTree.reset();
        m_IsFiltering = false;
        [self rebuildOutlineFromActiveTree];
        prev_filtered.reset();
        if( m_OnInspectionStateChanged )
            m_OnInspectionStateChanged();
        return;
    }

    m_IsFiltering = true;
    if( m_OnInspectionStateChanged )
        m_OnInspectionStateChanged();

    const auto full_tree = m_FullTree;
    const std::string query = m_FilterQuery;
    const uint64_t ticket = m_Ticket->load(std::memory_order_acquire);
    const auto ticket_ref = m_Ticket;
    const auto gen_ref = m_FilterGeneration;
    __weak NCViewerArchiveModeView *const weak_self = self;

    dispatch_async(m_FilterQueue, [weak_self, full_tree, query, ticket, ticket_ref, gen_ref, filter_gen] {
        if( filter_gen != gen_ref->load(std::memory_order_acquire) ||
            ticket != ticket_ref->load(std::memory_order_acquire) ) {
            return;
        }
        auto filtered = std::make_shared<ArchiveTree>(FilterArchiveTree(*full_tree, query));
        if( filter_gen != gen_ref->load(std::memory_order_acquire) ||
            ticket != ticket_ref->load(std::memory_order_acquire) ) {
            return;
        }
        dispatch_to_main_queue(
            [weak_self, ticket, ticket_ref, gen_ref, filter_gen, filtered = std::move(filtered)]() mutable {
                NCViewerArchiveModeView *const me = weak_self;
                if( me == nil || me->m_Deallocated || filter_gen != gen_ref->load(std::memory_order_acquire) ||
                    ticket != ticket_ref->load(std::memory_order_acquire) ) {
                    return;
                }
                auto prev_filtered = std::move(me->m_FilteredTree);
                me->m_FilteredTree = std::move(filtered);
                me->m_IsFiltering = false;
                [me rebuildOutlineFromActiveTree];
                prev_filtered.reset();
                if( me->m_OnInspectionStateChanged )
                    me->m_OnInspectionStateChanged();
            });
    });
}

- (void)reExpandForCurrentState
{
    const nc::viewer::ArchiveTree *const active = [self activeTreePtr];
    if( m_RootOutlineNode == nil || active == nullptr || !active->root )
        return;

    if( !m_FilterQuery.empty() ) {
        size_t expanded = 0;
        [m_OutlineView beginUpdates];
        [self expandSubtree:m_RootOutlineNode expandedCount:&expanded];
        [m_OutlineView endUpdates];
        return;
    }

    const auto auto_nodes = nc::viewer::ComputeAutoExpandNodes(*active, 2);
    if( auto_nodes.empty() )
        return;
    [m_OutlineView beginUpdates];
    NCArchiveOutlineNode *cursor = m_RootOutlineNode;
    for( const nc::viewer::ArchiveTreeNode *target : auto_nodes ) {
        [self ensureChildrenLoadedForWrapper:cursor];
        if( const auto it = m_OutlineNodeMap.find(target); it != m_OutlineNodeMap.end() ) {
            [m_OutlineView expandItem:it->second];
            cursor = it->second;
        }
        else {
            break;
        }
    }
    [m_OutlineView endUpdates];
}

- (void)expandSubtree:(NCArchiveOutlineNode *)_wrapper expandedCount:(size_t *)_count
{
    if( _wrapper == nil || _wrapper.node == nullptr || !_wrapper.node->is_dir || _wrapper.node->children.empty() ||
        *_count >= nc::viewer::archive_view_detail::kMaxAutoExpandDirs ) {
        return;
    }
    NSMutableArray<NCArchiveOutlineNode *> *const kids = [self ensureChildrenLoadedForWrapper:_wrapper];
    if( kids == nil )
        return;
    for( NCArchiveOutlineNode *child in kids ) {
        if( *_count >= nc::viewer::archive_view_detail::kMaxAutoExpandDirs )
            return;
        if( child.node != nullptr && child.node->is_dir && !child.node->children.empty() ) {
            [m_OutlineView expandItem:child];
            ++(*_count);
            [self expandSubtree:child expandedCount:_count];
        }
    }
}

- (void)updateUIForResult
{
    using namespace nc::viewer;
    using namespace nc::viewer::archive_view_detail;
    using nc::vfs::ArchiveInspectionStatus;

    m_ScanButton.hidden = true;
    m_HexButton.hidden = true;
    m_QuickLookButton.hidden = true;

    const auto show_state_card = [&](NSString *_symbol, NSString *_title, NSString *_detail) {
        NSImageSymbolConfiguration *const cfg =
            [NSImageSymbolConfiguration configurationWithPointSize:34.0 weight:NSFontWeightLight];
        NSImage *const img = [[NSImage imageWithSystemSymbolName:_symbol
                                        accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
        [img setTemplate:true];
        m_StateIconView.image = img;
        m_StateTitleLabel.stringValue = _title ?: @"";
        m_StateDetailLabel.stringValue = _detail ?: @"";
        m_ScrollView.hidden = true;
        m_StateCardContainer.hidden = false;
    };

    switch( m_Result.status ) {
        case ArchiveInspectionStatus::Ok: {
            const size_t folders = (m_FullTree && m_FullTree->root) ? m_FullTree->total_dirs : m_Result.dir_count;
            const size_t files = (m_FullTree && m_FullTree->root) ? m_FullTree->total_files : m_Result.file_count;
            NSString *counts =
                [NSString stringWithFormat:(m_Result.truncated ? localizable::ArchiveSummaryCountsTruncatedFormat()
                                                               : localizable::ArchiveSummaryCountsFormat()),
                                           folders,
                                           files];
            NSString *const comp_str = FormatBytesAdaptive(m_Result.compressed_size);
            if( m_Result.uncompressed_size_unknown || m_Result.truncated ) {
                m_SummaryLabel.stringValue = [NSString stringWithFormat:@"%@  ·  %@", counts, comp_str];
            }
            else {
                NSString *const uncomp_str = FormatBytesAdaptive(m_Result.uncompressed_size);
                if( const auto savings =
                        ComputeCompressionSavingsPercent(m_Result.compressed_size, m_Result.uncompressed_size) ) {
                    m_SummaryLabel.stringValue =
                        [NSString stringWithFormat:@"%@  ·  %@ → %@ (-%d%%)", counts, comp_str, uncomp_str, *savings];
                }
                else {
                    m_SummaryLabel.stringValue =
                        [NSString stringWithFormat:@"%@  ·  %@ → %@", counts, comp_str, uncomp_str];
                }
            }

            const bool no_displayable_entries =
                m_Result.entries.empty() ||
                (m_FullTree && m_FullTree->root && m_FullTree->total_files == 0 && m_FullTree->total_dirs == 0);
            if( no_displayable_entries ) {
                if( m_Result.truncated ) {
                    show_state_card(@"archivebox",
                                    localizable::ArchiveStatusTruncatedTitle(),
                                    localizable::ArchiveStatusTruncatedDetail());
                }
                else {
                    show_state_card(
                        @"archivebox", localizable::ArchiveStatusEmptyTitle(), localizable::ArchiveStatusEmptyDetail());
                }
                m_HexButton.hidden = false;
            }
            else {
                m_StateCardContainer.hidden = true;
                m_ScrollView.hidden = false;
            }
            break;
        }
        case ArchiveInspectionStatus::DeferredLargeArchive: {
            const bool is_native =
                m_File && m_File->File() && m_File->File()->Host() && m_File->File()->Host()->IsNativeFS();
            NSString *const comp_str = FormatBytesAdaptive(m_Result.compressed_size);
            m_SummaryLabel.stringValue = comp_str;
            show_state_card(@"archivebox",
                            is_native ? localizable::ArchiveStatusDeferredStreamingTitle()
                                      : localizable::ArchiveStatusDeferredRemoteTitle(),
                            [NSString stringWithFormat:localizable::ArchiveStatusDeferredDetailFormat(), comp_str]);
            m_ScanButton.hidden = false;
            m_HexButton.hidden = false;
            break;
        }
        case ArchiveInspectionStatus::EncryptedHeaders: {
            m_SummaryLabel.stringValue = FormatBytesAdaptive(m_Result.compressed_size);
            show_state_card(
                @"lock.doc", localizable::ArchiveStatusEncryptedTitle(), localizable::ArchiveStatusEncryptedDetail());
            m_HexButton.hidden = false;
            break;
        }
        case ArchiveInspectionStatus::NotAnArchive: {
            m_SummaryLabel.stringValue = FormatBytesAdaptive(m_Result.compressed_size);
            show_state_card(@"exclamationmark.triangle",
                            localizable::ArchiveStatusNotArchiveTitle(),
                            localizable::ArchiveStatusNotArchiveDetail());
            m_HexButton.hidden = false;
            m_QuickLookButton.hidden = false;
            break;
        }
        case ArchiveInspectionStatus::Error: {
            m_SummaryLabel.stringValue = FormatBytesAdaptive(m_Result.compressed_size);
            NSString *const detail = m_Result.error_detail.empty()
                                         ? localizable::ArchiveStatusNotArchiveDetail()
                                         : ([NSString stringWithUTF8StdString:m_Result.error_detail]
                                                ?: localizable::ArchiveStatusNotArchiveDetail());
            show_state_card(@"exclamationmark.triangle", localizable::ArchiveStatusErrorTitle(), detail);
            m_HexButton.hidden = false;
            m_QuickLookButton.hidden = false;
            break;
        }
        case ArchiveInspectionStatus::Cancelled:
            break;
    }

    [self updateNoticeStripVisibility];
}

// Actions
- (void)onScanContentsClicked:(id) [[maybe_unused]] _sender
{
    [self startInspectionWithForceScan:true];
}

- (void)onViewAsHexClicked:(id) [[maybe_unused]] _sender
{
    if( m_OnRequestModeSwitch )
        m_OnRequestModeSwitch(nc::viewer::ViewMode::Hex);
}

- (void)onQuickLookClicked:(id) [[maybe_unused]] _sender
{
    if( m_OnRequestModeSwitch )
        m_OnRequestModeSwitch(nc::viewer::ViewMode::Preview);
}

- (void)setFilterQuery:(NSString *)_query
{
    const std::string new_query = (_query.length > 0) ? std::string{_query.UTF8String ?: ""} : std::string{};
    if( new_query == m_FilterQuery )
        return;
    m_FilterQuery = new_query;
    [self scheduleFilterForCurrentQuery];
}

- (size_t)filteredMatchCount
{
    const nc::viewer::ArchiveTree *const active = [self activeTreePtr];
    if( active == nullptr || !active->root )
        return 0;
    return active->total_files + active->total_dirs;
}

- (bool)isLoading
{
    return m_IsLoading;
}

- (bool)isFiltering
{
    return m_IsFiltering;
}

- (bool)isTruncated
{
    return m_Result.truncated;
}

- (NSString *)summaryText
{
    return m_SummaryLabel.stringValue ?: @"";
}

- (NSString *)stateCardTitle
{
    return m_StateTitleLabel.stringValue ?: @"";
}

- (size_t)materializedOutlineNodeCount
{
    return m_OutlineNodeMap.size();
}

- (nc::vfs::ArchiveInspectionStatus)status
{
    return m_Result.status;
}

- (size_t)entryCount
{
    return m_Result.entries.size();
}

- (NSOutlineView *)outlineView
{
    return m_OutlineView;
}

- (NCOverlayScrollView *)scrollView
{
    return m_ScrollView;
}

- (NSResponder *)keyboardResponder
{
    if( !m_ScrollView.hidden && m_OutlineView != nil )
        return m_OutlineView;
    return self;
}

- (const nc::viewer::ArchiveTreeNode *)targetNodeForMenuOrCopy
{
    NSInteger row = m_OutlineView.clickedRow;
    if( row < 0 )
        row = m_OutlineView.selectedRow;
    if( row < 0 )
        return nullptr;
    NCArchiveOutlineNode *const wrapper = nc::objc_cast<NCArchiveOutlineNode>([m_OutlineView itemAtRow:row]);
    return wrapper != nil ? wrapper.node : nullptr;
}

- (void)copyStringToPasteboard:(NSString *)_str
{
    if( _str.length == 0 )
        return;
    NSPasteboard *const pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:_str forType:NSPasteboardTypeString];
}

- (void)copy:(id) [[maybe_unused]] _sender
{
    [self onCopySelectedPath:_sender];
}

- (void)onCopySelectedPath:(id) [[maybe_unused]] _sender
{
    if( const auto *node = [self targetNodeForMenuOrCopy] )
        [self copyStringToPasteboard:[NSString stringWithUTF8StdString:node->full_path]];
}

- (void)onCopySelectedName:(id) [[maybe_unused]] _sender
{
    if( const auto *node = [self targetNodeForMenuOrCopy] )
        [self copyStringToPasteboard:[NSString stringWithUTF8StdString:node->name]];
}

- (void)onExpandAll:(id) [[maybe_unused]] _sender
{
    size_t expanded = 0;
    [m_OutlineView beginUpdates];
    [self expandSubtree:m_RootOutlineNode expandedCount:&expanded];
    [m_OutlineView endUpdates];
}

- (void)onCollapseAll:(id) [[maybe_unused]] _sender
{
    [m_OutlineView collapseItem:nil collapseChildren:true];
}

- (BOOL)validateMenuItem:(NSMenuItem *)_item
{
    if( _item.action == @selector(onCopySelectedPath:) || _item.action == @selector(onCopySelectedName:) )
        return [self targetNodeForMenuOrCopy] != nullptr;
    if( _item.action == @selector(onExpandAll:) || _item.action == @selector(onCollapseAll:) )
        return m_RootOutlineNode != nil && m_RootOutlineNode.node != nullptr &&
               !m_RootOutlineNode.node->children.empty();
    return [self respondsToSelector:_item.action];
}

// NSOutlineViewDataSource
- (NSInteger)outlineView:(NSOutlineView *) [[maybe_unused]] _outline_view numberOfChildrenOfItem:(id)_item
{
    NCArchiveOutlineNode *const wrapper =
        (_item == nil) ? m_RootOutlineNode : nc::objc_cast<NCArchiveOutlineNode>(_item);
    if( wrapper == nil || wrapper.node == nullptr || !wrapper.node->is_dir )
        return 0;
    return static_cast<NSInteger>(wrapper.node->children.size());
}

- (id)outlineView:(NSOutlineView *) [[maybe_unused]] _outline_view child:(NSInteger)_index ofItem:(id)_item
{
    NCArchiveOutlineNode *const parent =
        (_item == nil) ? m_RootOutlineNode : nc::objc_cast<NCArchiveOutlineNode>(_item);
    NSMutableArray<NCArchiveOutlineNode *> *const kids = [self ensureChildrenLoadedForWrapper:parent];
    return kids[static_cast<NSUInteger>(_index)];
}

- (BOOL)outlineView:(NSOutlineView *) [[maybe_unused]] _outline_view isItemExpandable:(id)_item
{
    NCArchiveOutlineNode *const wrapper = nc::objc_cast<NCArchiveOutlineNode>(_item);
    return wrapper != nil && wrapper.node != nullptr && wrapper.node->is_dir && !wrapper.node->children.empty();
}

// NSOutlineViewDelegate
- (NSView *)outlineView:(NSOutlineView *)_outline_view viewForTableColumn:(NSTableColumn *)_table_column item:(id)_item
{
    using namespace nc::viewer::archive_view_detail;
    NCArchiveOutlineNode *const wrapper = nc::objc_cast<NCArchiveOutlineNode>(_item);
    if( wrapper == nil || wrapper.node == nullptr )
        return nil;
    const nc::viewer::ArchiveTreeNode &node = *wrapper.node;
    NSString *const col_id = _table_column.identifier;

    if( [col_id isEqualToString:@"name"] ) {
        NCArchiveNameCellView *cell = [_outline_view makeViewWithIdentifier:@"ArchiveNameCell" owner:self];
        if( cell == nil ) {
            cell = [[NCArchiveNameCellView alloc] initWithFrame:NSZeroRect];
            cell.identifier = @"ArchiveNameCell";

            NSImageView *const iv = [[NSImageView alloc] initWithFrame:NSZeroRect];
            iv.translatesAutoresizingMaskIntoConstraints = false;
            iv.imageScaling = NSImageScaleProportionallyUpOrDown;
            cell.imageView = iv;
            [cell addSubview:iv];

            NSTextField *const tf = [NSTextField labelWithString:@""];
            tf.translatesAutoresizingMaskIntoConstraints = false;
            tf.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
            tf.lineBreakMode = NSLineBreakByTruncatingTail;
            tf.maximumNumberOfLines = 1;
            [tf setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                         forOrientation:NSLayoutConstraintOrientationHorizontal];
            cell.textField = tf;
            [cell addSubview:tf];

            NSImageSymbolConfiguration *const lock_cfg =
                [NSImageSymbolConfiguration configurationWithPointSize:9.5 weight:NSFontWeightRegular];
            NSImage *const lock_img = [[NSImage imageWithSystemSymbolName:@"lock.fill"
                                                 accessibilityDescription:nil] imageWithSymbolConfiguration:lock_cfg];
            [lock_img setTemplate:true];
            NSImageView *const lock_iv = [[NSImageView alloc] initWithFrame:NSZeroRect];
            lock_iv.translatesAutoresizingMaskIntoConstraints = false;
            lock_iv.image = lock_img;
            cell.lockIconView = lock_iv;
            [cell addSubview:lock_iv];

            [NSLayoutConstraint activateConstraints:@[
                [iv.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2.0],
                [iv.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                [iv.widthAnchor constraintEqualToConstant:16.0],
                [iv.heightAnchor constraintEqualToConstant:16.0],

                [tf.leadingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:6.0],
                [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                [tf.trailingAnchor constraintLessThanOrEqualToAnchor:lock_iv.leadingAnchor constant:-4.0],

                [lock_iv.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-4.0],
                [lock_iv.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
                [lock_iv.widthAnchor constraintEqualToConstant:12.0],
                [lock_iv.heightAnchor constraintEqualToConstant:12.0],
            ]];
        }

        cell.imageView.image = IconForExtensionCached(node.name, node.is_dir, false);
        NSString *const name_ns = [NSString stringWithUTF8StdString:node.name] ?: @"";
        NSString *const full_ns = [NSString stringWithUTF8StdString:node.full_path] ?: name_ns;
        if( node.is_symlink && !node.symlink_target.empty() ) {
            NSString *const target_ns = [NSString stringWithUTF8StdString:node.symlink_target] ?: @"";
            NSMutableAttributedString *const attr = [[NSMutableAttributedString alloc]
                initWithString:[NSString stringWithFormat:@"%@ → %@", name_ns, target_ns]];
            [attr addAttribute:NSForegroundColorAttributeName
                         value:m_PrimaryTextColor
                         range:NSMakeRange(0, name_ns.length)];
            [attr addAttribute:NSForegroundColorAttributeName
                         value:m_SecondaryTextColor
                         range:NSMakeRange(name_ns.length, attr.length - name_ns.length)];
            cell.textField.attributedStringValue = attr;
            cell.toolTip = [NSString stringWithFormat:@"%@ → %@", full_ns, target_ns];
        }
        else {
            cell.textField.stringValue = name_ns;
            cell.textField.textColor = m_PrimaryTextColor;
            cell.toolTip = full_ns;
        }
        cell.lockIconView.hidden = !node.is_encrypted;
        cell.lockIconView.contentTintColor = m_EncryptedTextColor;
        return cell;
    }

    NSTableCellView *cell = [_outline_view makeViewWithIdentifier:@"ArchiveMetaCell" owner:self];
    if( cell == nil ) {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = @"ArchiveMetaCell";
        NSTextField *const tf = [NSTextField labelWithString:@""];
        tf.translatesAutoresizingMaskIntoConstraints = false;
        tf.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightRegular];
        tf.alignment = NSTextAlignmentRight;
        tf.lineBreakMode = NSLineBreakByClipping;
        tf.usesSingleLineMode = true;
        cell.textField = tf;
        [cell addSubview:tf];
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2.0],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-4.0],
            [tf.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }

    if( [col_id isEqualToString:@"size"] ) {
        if( node.is_dir ) {
            cell.textField.stringValue = (node.size > 0) ? FormatBytesAdaptive(node.size) : @"—";
            cell.textField.textColor = m_SecondaryTextColor;
        }
        else if( m_Result.uncompressed_size_unknown ) {
            cell.textField.stringValue = @"—";
            cell.textField.textColor = m_SecondaryTextColor;
        }
        else {
            cell.textField.stringValue = FormatBytesAdaptive(node.size);
            cell.textField.textColor = m_PrimaryTextColor;
        }
    }
    else {
        cell.textField.stringValue = FormatTimestampShort(node.mtime);
        cell.textField.textColor = m_SecondaryTextColor;
    }
    return cell;
}

@end
