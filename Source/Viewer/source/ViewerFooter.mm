// Copyright (C) 2024-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ViewerFooter.h"
#include "Highlighting/SettingsStorage.h"
#include "Internal.h"
#include <Viewer/Localizable.h>
#include <Utility/ByteCountFormatter.h>
#include <Utility/ColoredSeparatorLine.h>
#include <Utility/Encodings.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>
#include <Utility/VerticallyCenteredTextFieldCell.h>
#include <algorithm>
#include <utility>

@implementation NCViewerFooter {
    nc::viewer::ViewMode m_Mode;
    nc::utility::Encoding m_Encoding;
    uint64_t m_FileSize;
    bool m_WrapLines;
    std::string m_HighlightingLanguage;
    nc::viewer::HexBytesPerRowMode m_HexBytesPerRowMode;
    bool m_HexInspectorVisible;

    ColoredSeparatorLine *m_SeparatorLine;
    ColoredSeparatorLine *m_VSep1;
    ColoredSeparatorLine *m_VSep2;
    ColoredSeparatorLine *m_VSep3;
    ColoredSeparatorLine *m_VSep4;
    ColoredSeparatorLine *m_VSep5;
    NSPopUpButton *m_ModeButton;
    NSPopUpButton *m_EncodingButton;
    NSPopUpButton *m_LanguageButton;
    NSButton *m_LineWrapButton;
    NSButton *m_HexInspectorButton;
    NSPopUpButton *m_HexBytesPerRowButton;
    NSTextField *m_FileSizeLabel;
    NSButton *m_LinePositionButton;

    std::vector<std::string> m_Languages;
}

- (instancetype)initWithFrame:(NSRect)_frame andHighlightingSyntaxStorage:(nc::viewer::hl::SettingsStorage &)_stor
{
    using namespace nc::viewer;
    self = [super initWithFrame:_frame];
    if( self ) {
        m_Mode = ViewMode::Text;
        m_Encoding = nc::utility::Encoding::ENCODING_UTF8;
        m_FileSize = 0;
        m_WrapLines = false;
        m_HexBytesPerRowMode = HexBytesPerRowMode::Auto;
        m_HexInspectorVisible = true;

        m_Languages = _stor.List();
        m_Languages.insert(m_Languages.begin(), localizable::FooterSyntaxPlainText().UTF8String);

        [self buildControls];
        [self layoutControls];
        [self updateControlsVisibility];
    }
    return self;
}

- (void)buildControls
{
    using namespace nc::viewer;
    m_SeparatorLine = [[ColoredSeparatorLine alloc] initWithFrame:NSRect()];
    m_SeparatorLine.translatesAutoresizingMaskIntoConstraints = false;
    m_SeparatorLine.borderColor = NSColor.separatorColor;
    [self addSubview:m_SeparatorLine];

    m_VSep1 = [[ColoredSeparatorLine alloc] initWithFrame:NSRect()];
    m_VSep1.translatesAutoresizingMaskIntoConstraints = false;
    m_VSep1.borderColor = NSColor.separatorColor;
    [self addSubview:m_VSep1];

    m_VSep2 = [[ColoredSeparatorLine alloc] initWithFrame:NSRect()];
    m_VSep2.translatesAutoresizingMaskIntoConstraints = false;
    m_VSep2.borderColor = NSColor.separatorColor;
    [self addSubview:m_VSep2];

    m_VSep3 = [[ColoredSeparatorLine alloc] initWithFrame:NSRect()];
    m_VSep3.translatesAutoresizingMaskIntoConstraints = false;
    m_VSep3.borderColor = NSColor.separatorColor;
    [self addSubview:m_VSep3];

    m_VSep4 = [[ColoredSeparatorLine alloc] initWithFrame:NSRect()];
    m_VSep4.translatesAutoresizingMaskIntoConstraints = false;
    m_VSep4.borderColor = NSColor.separatorColor;
    [self addSubview:m_VSep4];

    m_VSep5 = [[ColoredSeparatorLine alloc] initWithFrame:NSRect()];
    m_VSep5.translatesAutoresizingMaskIntoConstraints = false;
    m_VSep5.borderColor = NSColor.separatorColor;
    [self addSubview:m_VSep5];

    NSMenu *mode_menu = [[NSMenu alloc] init];
    [mode_menu addItemWithTitle:localizable::FooterModeTextTitle() action:nullptr keyEquivalent:@""].tag =
        static_cast<int>(ViewMode::Text);
    [mode_menu addItemWithTitle:localizable::FooterModeHexTitle() action:nullptr keyEquivalent:@""].tag =
        static_cast<int>(ViewMode::Hex);
    [mode_menu addItemWithTitle:localizable::FooterModePreviewTitle() action:nullptr keyEquivalent:@""].tag =
        static_cast<int>(ViewMode::Preview);
    [mode_menu addItemWithTitle:localizable::FooterModeArchiveTitle() action:nullptr keyEquivalent:@""].tag =
        static_cast<int>(ViewMode::Archive);
    [mode_menu addItemWithTitle:localizable::FooterModeTableTitle() action:nullptr keyEquivalent:@""].tag =
        static_cast<int>(ViewMode::Table);

    m_ModeButton = [[NSPopUpButton alloc] initWithFrame:NSRect() pullsDown:false];
    m_ModeButton.imagePosition = NSNoImage;
    m_ModeButton.bordered = false;
    m_ModeButton.menu = mode_menu;
    [m_ModeButton selectItemWithTag:std::to_underlying(m_Mode)];
    m_ModeButton.target = self;
    m_ModeButton.action = @selector(onModeChanged:);
    m_ModeButton.translatesAutoresizingMaskIntoConstraints = false;
    m_ModeButton.contentTintColor = NSColor.secondaryLabelColor;
    m_ModeButton.toolTip = localizable::FooterModeTooltip();
    [self addSubview:m_ModeButton];

    NSMenu *encoding_menu = [[NSMenu alloc] init];
    for( const auto &encoding : nc::utility::LiteralEncodingsList() ) {
        [encoding_menu addItemWithTitle:(__bridge NSString *)encoding.second action:nullptr keyEquivalent:@""].tag =
            std::to_underlying(encoding.first);
    }

    m_EncodingButton = [[NSPopUpButton alloc] initWithFrame:NSRect() pullsDown:false];
    m_EncodingButton.imagePosition = NSNoImage;
    m_EncodingButton.bordered = false;
    m_EncodingButton.menu = encoding_menu;
    [m_EncodingButton selectItemWithTag:std::to_underlying(m_Encoding)];
    m_EncodingButton.target = self;
    m_EncodingButton.action = @selector(onEncodingChanged:);
    m_EncodingButton.translatesAutoresizingMaskIntoConstraints = false;
    m_EncodingButton.contentTintColor = NSColor.secondaryLabelColor;
    m_EncodingButton.toolTip = localizable::FooterEncodingTooltip();
    [self addSubview:m_EncodingButton];

    NSMenu *languages_menu = [[NSMenu alloc] init];
    for( size_t idx = 0; const std::string &lang : m_Languages ) {
        [languages_menu addItemWithTitle:[NSString stringWithUTF8StdString:lang] action:nullptr keyEquivalent:@""].tag =
            idx;
        ++idx;
    }

    m_LanguageButton = [[NSPopUpButton alloc] initWithFrame:NSRect() pullsDown:false];
    m_LanguageButton.imagePosition = NSNoImage;
    m_LanguageButton.bordered = false;
    m_LanguageButton.menu = languages_menu;
    [m_LanguageButton selectItemWithTag:0];
    m_LanguageButton.target = self;
    m_LanguageButton.action = @selector(onLanguageChanged:);
    m_LanguageButton.translatesAutoresizingMaskIntoConstraints = false;
    m_LanguageButton.contentTintColor = NSColor.secondaryLabelColor;
    m_LanguageButton.toolTip = localizable::FooterLanguageHighlightingTooltip();
    [self addSubview:m_LanguageButton];

    m_LineWrapButton = [[NSButton alloc] initWithFrame:NSRect()];
    m_LineWrapButton.image = [Bundle() imageForResource:@"text.alignleft.12"];
    [m_LineWrapButton.image setTemplate:true];
    m_LineWrapButton.alternateImage = [Bundle() imageForResource:@"return.left.12"];
    [m_LineWrapButton.alternateImage setTemplate:true];
    m_LineWrapButton.imagePosition = NSImageOnly;
    m_LineWrapButton.imageScaling = NSImageScaleNone;
    m_LineWrapButton.translatesAutoresizingMaskIntoConstraints = false;
    m_LineWrapButton.bordered = false;
    m_LineWrapButton.bezelStyle = NSBezelStyleToolbar;
    m_LineWrapButton.buttonType = NSButtonTypeToggle;
    m_LineWrapButton.target = self;
    m_LineWrapButton.action = @selector(onWrappingChanged:);
    m_LineWrapButton.toolTip = localizable::FooterWrapLinesTooltip();
    [self addSubview:m_LineWrapButton];

    m_HexInspectorButton = [[NSButton alloc] initWithFrame:NSRect()];
    NSImageSymbolConfiguration *const sym_cfg =
        [NSImageSymbolConfiguration configurationWithPointSize:11.0 weight:NSFontWeightRegular];
    NSImage *const inspector_img = [[NSImage imageWithSystemSymbolName:@"dock.rectangle"
                                              accessibilityDescription:nil] imageWithSymbolConfiguration:sym_cfg];
    [inspector_img setTemplate:true];
    m_HexInspectorButton.image = inspector_img;
    m_HexInspectorButton.imagePosition = NSImageOnly;
    m_HexInspectorButton.imageScaling = NSImageScaleNone;
    m_HexInspectorButton.translatesAutoresizingMaskIntoConstraints = false;
    m_HexInspectorButton.bordered = false;
    m_HexInspectorButton.bezelStyle = NSBezelStyleToolbar;
    m_HexInspectorButton.buttonType = NSButtonTypeToggle;
    m_HexInspectorButton.state = m_HexInspectorVisible ? NSControlStateValueOn : NSControlStateValueOff;
    m_HexInspectorButton.contentTintColor =
        m_HexInspectorVisible ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
    m_HexInspectorButton.target = self;
    m_HexInspectorButton.action = @selector(onHexInspectorToggled:);
    m_HexInspectorButton.toolTip = localizable::HexFooterInspectorTooltip();
    [self addSubview:m_HexInspectorButton];

    NSMenu *bpr_menu = [[NSMenu alloc] init];
    [bpr_menu addItemWithTitle:localizable::HexFooterAutoTitle() action:nullptr keyEquivalent:@""].tag =
        std::to_underlying(HexBytesPerRowMode::Auto);
    [bpr_menu addItemWithTitle:@"8 B" action:nullptr keyEquivalent:@""].tag =
        std::to_underlying(HexBytesPerRowMode::Bytes8);
    [bpr_menu addItemWithTitle:@"16 B" action:nullptr keyEquivalent:@""].tag =
        std::to_underlying(HexBytesPerRowMode::Bytes16);
    [bpr_menu addItemWithTitle:@"32 B" action:nullptr keyEquivalent:@""].tag =
        std::to_underlying(HexBytesPerRowMode::Bytes32);

    m_HexBytesPerRowButton = [[NSPopUpButton alloc] initWithFrame:NSRect() pullsDown:false];
    m_HexBytesPerRowButton.imagePosition = NSNoImage;
    m_HexBytesPerRowButton.bordered = false;
    m_HexBytesPerRowButton.menu = bpr_menu;
    [m_HexBytesPerRowButton selectItemWithTag:std::to_underlying(m_HexBytesPerRowMode)];
    m_HexBytesPerRowButton.target = self;
    m_HexBytesPerRowButton.action = @selector(onHexBytesPerRowChanged:);
    m_HexBytesPerRowButton.translatesAutoresizingMaskIntoConstraints = false;
    m_HexBytesPerRowButton.contentTintColor = NSColor.secondaryLabelColor;
    m_HexBytesPerRowButton.toolTip = localizable::HexFooterBytesPerRowTooltip();
    [self addSubview:m_HexBytesPerRowButton];

    m_FileSizeLabel = [[NSTextField alloc] initWithFrame:NSRect()];
    m_FileSizeLabel.translatesAutoresizingMaskIntoConstraints = false;
    m_FileSizeLabel.cell = [VerticallyCenteredTextFieldCell new];
    m_FileSizeLabel.stringValue = @"";
    m_FileSizeLabel.bordered = false;
    m_FileSizeLabel.editable = false;
    m_FileSizeLabel.drawsBackground = false;
    m_FileSizeLabel.lineBreakMode = NSLineBreakByClipping;
    m_FileSizeLabel.usesSingleLineMode = true;
    m_FileSizeLabel.alignment = NSTextAlignmentCenter;
    m_FileSizeLabel.textColor = NSColor.secondaryLabelColor;
    m_FileSizeLabel.toolTip = localizable::FooterFileSizeTooltip();
    [self addSubview:m_FileSizeLabel];

    m_LinePositionButton = [[NSButton alloc] initWithFrame:NSRect()];
    m_LinePositionButton.translatesAutoresizingMaskIntoConstraints = false;
    m_LinePositionButton.bordered = false;
    m_LinePositionButton.buttonType = NSButtonTypeMomentaryPushIn;
    m_LinePositionButton.title = @"";
    m_LinePositionButton.toolTip = localizable::FooterFilePositionTooltip();
    [self addSubview:m_LinePositionButton];
}

- (void)layoutControls
{
    const auto views = NSDictionaryOfVariableBindings(m_SeparatorLine,
                                                      m_ModeButton,
                                                      m_EncodingButton,
                                                      m_LineWrapButton,
                                                      m_FileSizeLabel,
                                                      m_LinePositionButton,
                                                      m_LanguageButton,
                                                      m_VSep1,
                                                      m_VSep2,
                                                      m_VSep3,
                                                      m_VSep4,
                                                      m_VSep5);
    const auto add = [&](NSString *_vf) {
        const auto constraints = [NSLayoutConstraint constraintsWithVisualFormat:_vf options:0 metrics:nil views:views];
        [self addConstraints:constraints];
    };

    add(@"V:|-(==0)-[m_SeparatorLine(==1)]");
    add(@"V:[m_SeparatorLine]-(==0)-[m_ModeButton]-(==0)-|");
    add(@"V:[m_SeparatorLine]-(==0)-[m_FileSizeLabel]-(==0)-|");
    add(@"V:[m_SeparatorLine]-(==0)-[m_LinePositionButton]-(==0)-|");
    add(@"V:[m_SeparatorLine]-(==0)-[m_EncodingButton]-(==0)-|");
    add(@"V:[m_SeparatorLine]-(==0)-[m_LanguageButton]-(==0)-|");
    add(@"V:[m_SeparatorLine]-(==0)-[m_LineWrapButton]-(==0)-|");
    add(@"V:[m_SeparatorLine]-(4)-[m_VSep1]-(4)-|");
    add(@"V:[m_SeparatorLine]-(4)-[m_VSep2]-(4)-|");
    add(@"V:[m_SeparatorLine]-(4)-[m_VSep3]-(4)-|");
    add(@"V:[m_SeparatorLine]-(4)-[m_VSep4]-(4)-|");
    add(@"V:[m_SeparatorLine]-(4)-[m_VSep5]-(4)-|");
    add(@"|-(==0)-[m_SeparatorLine]-(==0)-|");
    add(@"|-(4)-[m_ModeButton]-(>=2)-[m_VSep1(1)]-(2)-"
        @"[m_LineWrapButton(24)]-(2)-[m_VSep2(1)]-(2)-"
        @"[m_LanguageButton(>=50)]-(2)-[m_VSep3(1)]-(2)-"
        @"[m_EncodingButton(>=50)]-(2)-[m_VSep4(1)]-(2)-"
        @"[m_LinePositionButton(>=50)]-(2)-[m_VSep5(1)]-(2)-"
        @"[m_FileSizeLabel(>=50)]-(4)-|");

    [m_LanguageButton setContentCompressionResistancePriority:NSLayoutPriorityDragThatCannotResizeWindow
                                               forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_EncodingButton setContentCompressionResistancePriority:NSLayoutPriorityDragThatCannotResizeWindow
                                               forOrientation:NSLayoutConstraintOrientationHorizontal];
    [m_HexBytesPerRowButton setContentCompressionResistancePriority:NSLayoutPriorityDragThatCannotResizeWindow
                                                     forOrientation:NSLayoutConstraintOrientationHorizontal];

    [NSLayoutConstraint activateConstraints:@[
        [m_HexInspectorButton.leadingAnchor constraintEqualToAnchor:m_LineWrapButton.leadingAnchor],
        [m_HexInspectorButton.trailingAnchor constraintEqualToAnchor:m_LineWrapButton.trailingAnchor],
        [m_HexInspectorButton.topAnchor constraintEqualToAnchor:m_SeparatorLine.bottomAnchor],
        [m_HexInspectorButton.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],

        [m_HexBytesPerRowButton.leadingAnchor constraintEqualToAnchor:m_VSep2.trailingAnchor constant:2.],
        [m_HexBytesPerRowButton.trailingAnchor constraintEqualToAnchor:m_VSep3.leadingAnchor constant:-2.],
        [m_HexBytesPerRowButton.topAnchor constraintEqualToAnchor:m_SeparatorLine.bottomAnchor],
        [m_HexBytesPerRowButton.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
    ]];
}

- (void)updateControlsVisibility
{
    using namespace nc::viewer;
    const bool is_text = m_Mode == ViewMode::Text;
    const bool is_hex = m_Mode == ViewMode::Hex;
    const bool is_table = m_Mode == ViewMode::Table;
    const bool is_text_or_hex = is_text || is_hex;
    m_VSep1.hidden = !is_text_or_hex;
    m_LineWrapButton.hidden = !is_text;
    m_HexInspectorButton.hidden = !is_hex;
    m_VSep2.hidden = !is_text_or_hex;
    m_LanguageButton.hidden = !is_text;
    m_HexBytesPerRowButton.hidden = !is_hex;
    m_VSep3.hidden = !is_text_or_hex;
    m_EncodingButton.hidden = !is_text_or_hex;
    m_VSep4.hidden = !is_text_or_hex;
    m_LinePositionButton.hidden = !(is_text_or_hex || is_table);
    m_VSep5.hidden = !(is_text_or_hex || is_table);
}

- (void)setMode:(nc::viewer::ViewMode)_mode
{
    if( m_Mode == _mode )
        return; // nothing to do

    [self willChangeValueForKey:@"mode"];
    m_Mode = _mode;
    [self didChangeValueForKey:@"mode"];

    [m_ModeButton selectItemWithTag:std::to_underlying(m_Mode)];

    [self updateControlsVisibility];
}

- (nc::viewer::ViewMode)mode
{
    return m_Mode;
}

- (nc::utility::Encoding)encoding
{
    return m_Encoding;
}

- (void)setEncoding:(nc::utility::Encoding)_encoding
{
    if( m_Encoding == _encoding )
        return; // nothing to do

    [self willChangeValueForKey:@"encoding"];
    m_Encoding = _encoding;
    [self didChangeValueForKey:@"encoding"];

    [m_EncodingButton selectItemWithTag:std::to_underlying(m_Encoding)];
}

- (uint64_t)fileSize
{
    return m_FileSize;
}

- (void)setFileSize:(uint64_t)_size
{
    if( m_FileSize == _size )
        return; // nothing to do

    m_FileSize = _size;
    m_FileSizeLabel.stringValue = ByteCountFormatter::Instance().ToNSString(m_FileSize, ByteCountFormatter::Fixed6);
}

- (bool)wrapLines
{
    return m_WrapLines;
}

- (void)setWrapLines:(bool)_wrap_lines
{
    if( m_WrapLines == _wrap_lines )
        return; // nothing to do

    [self willChangeValueForKey:@"wrapLines"];
    m_WrapLines = _wrap_lines;
    [self didChangeValueForKey:@"wrapLines"];

    m_LineWrapButton.state = m_WrapLines ? NSControlStateValueOn : NSControlStateValueOff;
}

- (IBAction)onModeChanged:(id)_sender
{
    using namespace nc::viewer;
    assert(_sender == m_ModeButton);
    self.mode = static_cast<ViewMode>(m_ModeButton.selectedTag); // notifies via KVO
}

- (IBAction)onEncodingChanged:(id)_sender
{
    assert(_sender == m_EncodingButton);
    self.encoding = static_cast<nc::utility::Encoding>(m_EncodingButton.selectedTag); // notifies via KVO
}

- (IBAction)onWrappingChanged:(id)_sender
{
    assert(_sender == m_LineWrapButton);
    self.wrapLines = m_LineWrapButton.state == NSControlStateValueOn;
}

- (NSString *)filePosition
{
    return m_LinePositionButton.title;
}

- (void)setFilePosition:(NSString *)_file_position
{
    NSString *const title = _file_position ?: @"";
    if( [m_LinePositionButton.title isEqualToString:title] )
        return;
    m_LinePositionButton.title = title;
}

- (id)filePositionClickTarget
{
    return m_LinePositionButton.target;
}

- (void)setFilePositionClickTarget:(id)_target
{
    m_LinePositionButton.target = _target;
}

- (SEL)filePositionClickAction
{
    return m_LinePositionButton.action;
}

- (void)setFilePositionClickAction:(SEL)_action
{
    m_LinePositionButton.action = _action;
}

- (void)performFilePositionClick:(id)_sender
{
    [m_LinePositionButton performClick:_sender];
}

- (const std::string &)highlightingLanguage
{
    return m_HighlightingLanguage;
}

- (void)setHighlightingLanguage:(const std::string &)_highlighting_language
{
    if( m_HighlightingLanguage == _highlighting_language ) {
        return;
    }

    [self willChangeValueForKey:@"highlightingLanguage"];
    m_HighlightingLanguage = _highlighting_language;
    [self didChangeValueForKey:@"highlightingLanguage"];

    long tag = -1;
    if( m_HighlightingLanguage.empty() ) {
        tag = 0;
    }
    else if( auto it = std::ranges::find(m_Languages, m_HighlightingLanguage); it != m_Languages.end() ) {
        tag = std::distance(m_Languages.begin(), it);
    }
    [m_LanguageButton selectItemWithTag:tag];
}

- (void)onLanguageChanged:(id)_sender
{
    assert(_sender == m_LanguageButton);

    const long tag = m_LanguageButton.selectedTag;
    if( tag == 0 ) {
        self.highlightingLanguage = std::string{};
    }
    else {
        self.highlightingLanguage = m_Languages.at(tag);
    }
}

- (nc::viewer::HexBytesPerRowMode)hexBytesPerRowMode
{
    return m_HexBytesPerRowMode;
}

- (void)setHexBytesPerRowMode:(nc::viewer::HexBytesPerRowMode)_mode
{
    if( m_HexBytesPerRowMode == _mode )
        return;

    [self willChangeValueForKey:@"hexBytesPerRowMode"];
    m_HexBytesPerRowMode = _mode;
    [self didChangeValueForKey:@"hexBytesPerRowMode"];

    [m_HexBytesPerRowButton selectItemWithTag:std::to_underlying(m_HexBytesPerRowMode)];
}

- (IBAction)onHexBytesPerRowChanged:(id)_sender
{
    assert(_sender == m_HexBytesPerRowButton);
    self.hexBytesPerRowMode = static_cast<nc::viewer::HexBytesPerRowMode>(m_HexBytesPerRowButton.selectedTag);
}

- (bool)hexInspectorVisible
{
    return m_HexInspectorVisible;
}

- (void)setHexInspectorVisible:(bool)_visible
{
    if( m_HexInspectorVisible == _visible )
        return;

    [self willChangeValueForKey:@"hexInspectorVisible"];
    m_HexInspectorVisible = _visible;
    [self didChangeValueForKey:@"hexInspectorVisible"];

    m_HexInspectorButton.state = m_HexInspectorVisible ? NSControlStateValueOn : NSControlStateValueOff;
    m_HexInspectorButton.contentTintColor =
        m_HexInspectorVisible ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
}

- (IBAction)onHexInspectorToggled:(id)_sender
{
    assert(_sender == m_HexInspectorButton);
    self.hexInspectorVisible = m_HexInspectorButton.state == NSControlStateValueOn;
}

@end
