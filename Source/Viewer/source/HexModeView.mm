// Copyright (C) 2019-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "HexModeView.h"
#include "HexModeFrame.h"
#include "HexModeInspector.h"
#include "HexModeLayout.h"
#include "MonospaceGlyphAtlas.h"
#include <CUI/OverlayScrollView.h>
#include <Viewer/Localizable.h>

#include <Base/CFRange.h>
#include <Base/algo.h>
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <optional>
#include <span>
#include <string>
#include <vector>

namespace nc::viewer {

namespace {

constexpr double g_HexInspectorHeight = 68.;
constexpr double g_ScrollerThickness = 15.;
constexpr int g_BytesPerColumn = 8;

constexpr HexModeLayout::Gaps g_ModernGaps{
    .left_inset = 8.,
    .address_columns_gap = 16.,
    .between_columns_gap = 10.,
    .columns_snippet_gap = 16.,
};

NSColor *BlendColors(NSColor *_a, NSColor *_b, CGFloat _t)
{
    NSColor *const sa = [_a colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    NSColor *const sb = [_b colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if( sa != nil && sb != nil ) {
        if( NSColor *const blended = [sa blendedColorWithFraction:_t ofColor:sb] )
            return blended;
    }
    return _a;
}

bool ColorsAreClose(NSColor *_a, NSColor *_b)
{
    NSColor *const sa = [_a colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    NSColor *const sb = [_b colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if( sa == nil || sb == nil )
        return false;
    return std::abs(sa.redComponent - sb.redComponent) < 0.02 &&
           std::abs(sa.greenComponent - sb.greenComponent) < 0.02 &&
           std::abs(sa.blueComponent - sb.blueComponent) < 0.02;
}

struct HexDerivedPalette {
    NSColor *background = nil;
    NSColor *text = nil;
    NSColor *address = nil;
    NSColor *null_byte = nil;
    NSColor *control_byte = nil;
    NSColor *high_byte = nil;
    NSColor *non_printable_snippet = nil;
    NSColor *header_bg = nil;
    NSColor *divider = nil;
    NSColor *hover_bg = nil;
    NSColor *selection_bg = nil;
};

HexDerivedPalette BuildHexPalette(const Theme &_theme)
{
    NSColor *const bg = _theme.ViewerBackgroundColor();
    NSColor *const text = _theme.TextColor();
    NSColor *const comment = _theme.TextSyntaxCommentColor();
    NSColor *const number = _theme.TextSyntaxNumberColor();
    NSColor *const keyword = _theme.TextSyntaxKeywordColor();
    NSColor *const selection = _theme.ViewerSelectionColor();

    HexDerivedPalette p;
    p.background = bg;
    p.text = text;
    p.address = BlendColors(comment, text, 0.15);
    p.null_byte = BlendColors(text, bg, 0.62);
    p.control_byte = BlendColors(number, text, 0.25);
    p.high_byte = BlendColors(keyword, text, 0.30);
    p.non_printable_snippet = BlendColors(text, bg, 0.58);
    p.header_bg = BlendColors(bg, text, 0.045);
    p.divider = BlendColors(bg, text, 0.14);
    p.selection_bg = selection;
    if( ColorsAreClose(bg, selection) )
        p.hover_bg = BlendColors(bg, text, 0.12);
    else
        p.hover_bg = BlendColors(bg, selection, 0.42);
    return p;
}

int AddressDigitsForFileSize(uint64_t _file_size) noexcept
{
    if( _file_size <= 0xFFFFFFFFULL )
        return 8;
    if( _file_size <= 0xFFFFFFFFFFULL )
        return 10;
    return 12;
}

void CopyStringToPasteboard(NSString *_string)
{
    if( _string == nil )
        return;
    NSPasteboard *const pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:_string forType:NSPasteboardTypeString];
}

enum class HexSelectionOrigin : uint8_t {
    Hex = 0,
    Snippet = 1
};

base::CFPtr<CTLineRef> MakeSimpleCTLine(NSString *_text, CTFontRef _font, CGColorRef _color)
{
    if( _text == nil || _font == nullptr || _color == nullptr )
        return {};
    const void *keys[2] = {kCTFontAttributeName, kCTForegroundColorAttributeName};
    const void *values[2] = {_font, _color};
    const auto attrs = base::CFPtr<CFDictionaryRef>::adopt(
        CFDictionaryCreate(nullptr, keys, values, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks));
    const auto attr_str = base::CFPtr<CFAttributedStringRef>::adopt(
        CFAttributedStringCreate(nullptr, (__bridge CFStringRef)_text, attrs.get()));
    return base::CFPtr<CTLineRef>::adopt(CTLineCreateWithAttributedString(attr_str.get()));
}

} // namespace

} // namespace nc::viewer

@interface NCViewerHexInspectorView : NSView

@property(nonatomic, copy) void (^onToggleEndian)();
@property(nonatomic, copy) void (^onCollapse)();
@property(nonatomic) bool bigEndian;

- (void)updatePalette:(const nc::viewer::HexDerivedPalette &)_palette;
- (void)updateValues:(const nc::viewer::HexInspectorValues &)_values
        globalOffset:(int64_t)_offset
     selectionLength:(int64_t)_selection_length;

@end

@implementation NCViewerHexInspectorView {
    nc::viewer::HexDerivedPalette m_Palette;
    nc::viewer::HexInspectorValues m_Values;
    int64_t m_GlobalOffset;
    int64_t m_SelectionLength;
    bool m_BigEndian;
    NSFont *m_MonoFont;
    NSButton *m_EndianButton;
    NSButton *m_CollapseButton;
}

@synthesize onToggleEndian;
@synthesize onCollapse;

- (instancetype)initWithFrame:(NSRect)_frame
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        self.clipsToBounds = true;
        m_GlobalOffset = -1;
        m_SelectionLength = 0;
        m_BigEndian = false;
        m_MonoFont = [NSFont monospacedSystemFontOfSize:11.0 weight:NSFontWeightRegular];

        m_EndianButton = [NSButton buttonWithTitle:@"LE" target:self action:@selector(handleToggleEndian:)];
        m_EndianButton.translatesAutoresizingMaskIntoConstraints = false;
        m_EndianButton.bezelStyle = NSBezelStyleInline;
        m_EndianButton.font = [NSFont monospacedSystemFontOfSize:10.0 weight:NSFontWeightMedium];
        m_EndianButton.toolTip = nc::viewer::localizable::HexInspectorEndianTooltip();
        [self addSubview:m_EndianButton];

        m_CollapseButton = [[NSButton alloc] initWithFrame:NSZeroRect];
        m_CollapseButton.translatesAutoresizingMaskIntoConstraints = false;
        m_CollapseButton.bordered = false;
        m_CollapseButton.buttonType = NSButtonTypeMomentaryChange;
        NSImageSymbolConfiguration *const sym_cfg =
            [NSImageSymbolConfiguration configurationWithPointSize:10.0 weight:NSFontWeightMedium];
        NSImage *const chevron = [[NSImage imageWithSystemSymbolName:@"chevron.down"
                                            accessibilityDescription:nil] imageWithSymbolConfiguration:sym_cfg];
        [chevron setTemplate:true];
        m_CollapseButton.image = chevron;
        m_CollapseButton.imagePosition = NSImageOnly;
        m_CollapseButton.target = self;
        m_CollapseButton.action = @selector(handleCollapse:);
        m_CollapseButton.toolTip = nc::viewer::localizable::HexInspectorHideTooltip();
        [self addSubview:m_CollapseButton];

        [NSLayoutConstraint activateConstraints:@[
            [m_CollapseButton.topAnchor constraintEqualToAnchor:self.topAnchor constant:4.],
            [m_CollapseButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-8.],
            [m_CollapseButton.widthAnchor constraintEqualToConstant:18.],
            [m_CollapseButton.heightAnchor constraintEqualToConstant:18.],

            [m_EndianButton.centerYAnchor constraintEqualToAnchor:m_CollapseButton.centerYAnchor],
            [m_EndianButton.trailingAnchor constraintEqualToAnchor:m_CollapseButton.leadingAnchor constant:-6.],
            [m_EndianButton.widthAnchor constraintGreaterThanOrEqualToConstant:30.],
            [m_EndianButton.heightAnchor constraintEqualToConstant:17.],
        ]];
    }
    return self;
}

- (BOOL)isFlipped
{
    return true;
}

- (BOOL)isOpaque
{
    return true;
}

- (bool)bigEndian
{
    return m_BigEndian;
}

- (void)setBigEndian:(bool)_big_endian
{
    if( m_BigEndian == _big_endian )
        return;
    m_BigEndian = _big_endian;
    m_EndianButton.title = m_BigEndian ? @"BE" : @"LE";
    [self setNeedsDisplay:true];
}

- (void)handleToggleEndian:(id) [[maybe_unused]] _sender
{
    if( self.onToggleEndian )
        self.onToggleEndian();
}

- (void)handleCollapse:(id) [[maybe_unused]] _sender
{
    if( self.onCollapse )
        self.onCollapse();
}

- (void)updatePalette:(const nc::viewer::HexDerivedPalette &)_palette
{
    m_Palette = _palette;
    m_CollapseButton.contentTintColor = m_Palette.address ?: NSColor.secondaryLabelColor;
    [self setNeedsDisplay:true];
}

- (void)updateValues:(const nc::viewer::HexInspectorValues &)_values
        globalOffset:(int64_t)_offset
     selectionLength:(int64_t)_selection_length
{
    if( m_Values == _values && m_GlobalOffset == _offset && m_SelectionLength == _selection_length )
        return;
    m_Values = _values;
    m_GlobalOffset = _offset;
    m_SelectionLength = _selection_length;
    [self setNeedsDisplay:true];
}

- (void)drawKey:(NSString *)_key
          value:(NSString *)_value
         dimmed:(bool)_dimmed
             at:(CGPoint)_pt
       maxWidth:(CGFloat)_max_width
       keyAttrs:(NSDictionary *)_key_attrs
       valAttrs:(NSDictionary *)_val_attrs
       dimAttrs:(NSDictionary *)_dim_attrs
{
    const CGSize key_sz = [_key sizeWithAttributes:_key_attrs];
    [_key drawAtPoint:_pt withAttributes:_key_attrs];
    const CGFloat val_x = _pt.x + key_sz.width + 4.;
    const CGFloat avail = _max_width - (key_sz.width + 4.);
    if( avail <= 4. )
        return;
    NSDictionary *const chosen = _dimmed ? _dim_attrs : _val_attrs;
    [_value drawWithRect:NSMakeRect(val_x, _pt.y, avail, 16.)
                 options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine
              attributes:chosen];
}

- (void)drawRect:(NSRect) [[maybe_unused]] _dirty_rect
{
    const CGContextRef ctx = NSGraphicsContext.currentContext.CGContext;
    NSColor *const bg = m_Palette.header_bg ?: NSColor.controlBackgroundColor;
    NSColor *const divider = m_Palette.divider ?: NSColor.separatorColor;
    NSColor *const key_color = m_Palette.address ?: NSColor.secondaryLabelColor;
    NSColor *const val_color = m_Palette.text ?: NSColor.labelColor;
    NSColor *const dim_color = m_Palette.non_printable_snippet ?: NSColor.tertiaryLabelColor;

    CGContextSetFillColorWithColor(ctx, bg.CGColor);
    CGContextFillRect(ctx, NSRectToCGRect(self.bounds));

    CGContextSetFillColorWithColor(ctx, divider.CGColor);
    CGContextFillRect(ctx, CGRectMake(0., 0., self.bounds.size.width, 1.));

    NSDictionary *const key_attrs = @{
        NSFontAttributeName: m_MonoFont,
        NSForegroundColorAttributeName: key_color,
    };
    NSDictionary *const val_attrs = @{
        NSFontAttributeName: m_MonoFont,
        NSForegroundColorAttributeName: val_color,
    };
    NSDictionary *const dim_attrs = @{
        NSFontAttributeName: m_MonoFont,
        NSForegroundColorAttributeName: dim_color,
    };

    const CGFloat pad_x = 10.;
    const CGFloat right_reserve = 72.;
    const CGFloat row1_y = 6.;
    const CGFloat row2_y = 26.;
    const CGFloat row3_y = 46.;

    // Row 1: Offset, optional Sel, Bin
    const CGFloat row1_width = std::max<CGFloat>(100., self.bounds.size.width - pad_x - right_reserve);
    NSString *offset_str = @"—";
    if( m_Values.valid && m_GlobalOffset >= 0 ) {
        const std::string hex_off = nc::viewer::FormatOffsetHex(m_GlobalOffset);
        offset_str = [NSString stringWithFormat:@"%s (%lld)", hex_off.c_str(), static_cast<long long>(m_GlobalOffset)];
    }
    [self drawKey:@"Offset"
            value:offset_str
           dimmed:!m_Values.valid
               at:CGPointMake(pad_x, row1_y)
         maxWidth:row1_width * 0.44
         keyAttrs:key_attrs
         valAttrs:val_attrs
         dimAttrs:dim_attrs];

    const CGFloat sel_x = pad_x + (row1_width * 0.45);
    if( m_SelectionLength > 0 ) {
        NSString *const sel_str = [NSString stringWithFormat:@"%lld B", static_cast<long long>(m_SelectionLength)];
        [self drawKey:@"Sel"
                value:sel_str
               dimmed:false
                   at:CGPointMake(sel_x, row1_y)
             maxWidth:row1_width * 0.22
             keyAttrs:key_attrs
             valAttrs:val_attrs
             dimAttrs:dim_attrs];
    }

    const CGFloat bin_x = pad_x + (row1_width * 0.68);
    NSString *bin_str = @"—";
    if( m_Values.valid )
        bin_str = [NSString stringWithUTF8StdString:m_Values.binary];
    [self drawKey:@"Bin"
            value:bin_str
           dimmed:!m_Values.valid
               at:CGPointMake(bin_x, row1_y)
         maxWidth:row1_width * 0.32
         keyAttrs:key_attrs
         valAttrs:val_attrs
         dimAttrs:dim_attrs];

    // Row 2 & 3: 5 aligned numeric columns
    const CGFloat usable_w = std::max<CGFloat>(160., self.bounds.size.width - (pad_x * 2.));
    const std::array<CGFloat, 5> col_fracs = {0.0, 0.14, 0.31, 0.52, 0.78};
    const std::array<CGFloat, 5> col_widths = {0.13, 0.16, 0.20, 0.25, 0.22};

    const auto draw_opt_u = [&](size_t col, NSString *key, std::optional<uint64_t> val, CGFloat y) {
        NSString *const str = val ? [NSString stringWithFormat:@"%llu", static_cast<unsigned long long>(*val)] : @"—";
        [self drawKey:key
                value:str
               dimmed:!val.has_value()
                   at:CGPointMake(pad_x + (usable_w * col_fracs[col]), y)
             maxWidth:usable_w * col_widths[col]
             keyAttrs:key_attrs
             valAttrs:val_attrs
             dimAttrs:dim_attrs];
    };
    const auto draw_opt_i = [&](size_t col, NSString *key, std::optional<int64_t> val, CGFloat y) {
        NSString *const str = val ? [NSString stringWithFormat:@"%lld", static_cast<long long>(*val)] : @"—";
        [self drawKey:key
                value:str
               dimmed:!val.has_value()
                   at:CGPointMake(pad_x + (usable_w * col_fracs[col]), y)
             maxWidth:usable_w * col_widths[col]
             keyAttrs:key_attrs
             valAttrs:val_attrs
             dimAttrs:dim_attrs];
    };

    const auto to_u64 = [](const auto &_opt) -> std::optional<uint64_t> {
        if( !_opt )
            return std::nullopt;
        return static_cast<uint64_t>(*_opt);
    };
    const auto to_i64 = [](const auto &_opt) -> std::optional<int64_t> {
        if( !_opt )
            return std::nullopt;
        return static_cast<int64_t>(*_opt);
    };

    draw_opt_u(0, @"u8 ", to_u64(m_Values.u8), row2_y);
    draw_opt_u(1, @"u16", to_u64(m_Values.u16), row2_y);
    draw_opt_u(2, @"u32", to_u64(m_Values.u32), row2_y);
    draw_opt_u(3, @"u64", m_Values.u64, row2_y);

    NSString *f32_str = @"—";
    if( m_Values.f32 )
        f32_str = [NSString stringWithUTF8StdString:nc::viewer::FormatHexInspectorFloat(*m_Values.f32)];
    [self drawKey:@"f32"
            value:f32_str
           dimmed:!m_Values.f32.has_value()
               at:CGPointMake(pad_x + (usable_w * col_fracs[4]), row2_y)
         maxWidth:usable_w * col_widths[4]
         keyAttrs:key_attrs
         valAttrs:val_attrs
         dimAttrs:dim_attrs];

    draw_opt_i(0, @"i8 ", to_i64(m_Values.i8), row3_y);
    draw_opt_i(1, @"i16", to_i64(m_Values.i16), row3_y);
    draw_opt_i(2, @"i32", to_i64(m_Values.i32), row3_y);
    draw_opt_i(3, @"i64", m_Values.i64, row3_y);

    NSString *f64_str = @"—";
    if( m_Values.f64 )
        f64_str = [NSString stringWithUTF8StdString:nc::viewer::FormatHexInspectorDouble(*m_Values.f64)];
    [self drawKey:@"f64"
            value:f64_str
           dimmed:!m_Values.f64.has_value()
               at:CGPointMake(pad_x + (usable_w * col_fracs[4]), row3_y)
         maxWidth:usable_w * col_widths[4]
         keyAttrs:key_attrs
         valAttrs:val_attrs
         dimAttrs:dim_attrs];
}

@end

@implementation NCViewerHexModeView {
    std::shared_ptr<const nc::viewer::DataBackend> m_Backend;
    const nc::viewer::Theme *m_Theme;
    nc::viewer::HexDerivedPalette m_Palette;
    std::shared_ptr<const nc::viewer::TextModeWorkingSet> m_WorkingSet;
    std::shared_ptr<const nc::viewer::HexModeFrame> m_Frame;
    nc::utility::FontGeometryInfo m_FontInfo;
    std::unique_ptr<nc::viewer::HexModeLayout> m_Layout;
    NCFloatingScrollbar *m_VerticalScroller;
    NCFloatingScrollbar *m_HorizontalScroller;
    NSLayoutConstraint *m_VerticalScrollerTopConstraint;
    NCViewerHexInspectorView *m_InspectorView;
    NSLayoutConstraint *m_InspectorHeightConstraint;
    NSTrackingArea *m_TrackingArea;
    std::vector<CFRange> m_SearchHighlightRanges;
    std::vector<std::pair<CFRange, CFRange>> m_VisibleLocalHighlights;
    nc::base::CFPtr<CGColorRef> m_SecondaryHighlightColor;
    std::optional<nc::viewer::HexModeLayout::HoverHit> m_HoverHit;
    nc::viewer::HexBytesPerRowMode m_BytesPerRowMode;
    nc::viewer::HexSelectionOrigin m_SelectionOrigin;
    bool m_InspectorVisible;
    bool m_InspectorBigEndian;
    bool m_PinnedToEnd;
    nc::viewer::HexModeLayout::ColumnConfig m_ColumnConfig;
    nc::viewer::MonospaceGlyphAtlas m_GlyphAtlas;
    nc::base::CFPtr<CTLineRef> m_RulerOffsetLine;
    nc::base::CFPtr<CTLineRef> m_RulerDecodedLine;
    nc::viewer::MonospaceGlyphBatch m_AddressBatch;
    std::array<nc::viewer::MonospaceGlyphBatch, 4> m_HexBatches;
    nc::viewer::MonospaceGlyphBatch m_SnippetDimBatch;
    std::vector<std::pair<int, double>> m_FallbackSnippetRows;
    NSAppearance *m_ResolvedAppearance;
    bool m_IsOpaque;
    uint64_t m_AsyncWindowMoveGen;
    bool m_AsyncWindowMoveInFlight;
    int m_AsyncWindowMoveDirection;
    int m_PendingAsyncScrollDeltaRows;
}

@synthesize delegate;

- (instancetype)initWithFrame:(NSRect)_frame
                      backend:(std::shared_ptr<const nc::viewer::DataBackend>)_backend
                        theme:(const nc::viewer::Theme &)_theme
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        self.clipsToBounds = true;
        m_Backend = _backend;
        m_Theme = &_theme;
        m_FontInfo = nc::utility::FontGeometryInfo{(__bridge CTFontRef)m_Theme->Font()};
        m_IsOpaque = false;
        [self performWithEffectiveAppearance:^{
          self->m_Palette = nc::viewer::BuildHexPalette(*self->m_Theme);
          self->m_IsOpaque =
              self->m_Palette.background != nil && CGColorGetAlpha(self->m_Palette.background.CGColor) >= 1.0;
          [self rebuildGlyphAtlasAndRuler];
          self->m_ResolvedAppearance = self.effectiveAppearance;
        }];
        m_BytesPerRowMode = nc::viewer::HexBytesPerRowMode::Auto;
        m_SelectionOrigin = nc::viewer::HexSelectionOrigin::Hex;
        m_InspectorVisible = true;
        m_InspectorBigEndian = false;
        m_PinnedToEnd = false;
        m_AsyncWindowMoveGen = 0;
        m_AsyncWindowMoveInFlight = false;
        m_AsyncWindowMoveDirection = 0;
        m_PendingAsyncScrollDeltaRows = 0;
        m_WorkingSet = nc::viewer::MakeEmptyWorkingSet();
        m_ColumnConfig = [self desiredColumnConfigForWidth:_frame.size.width];
        m_Frame = [self buildFrame];

        nc::viewer::HexModeLayout::Source layout_source;
        layout_source.file_size = static_cast<long>(m_Backend->FileSize());
        layout_source.frame = m_Frame;
        layout_source.view_size =
            CGSizeMake(_frame.size.width, std::max(0., _frame.size.height - nc::viewer::g_HexInspectorHeight));
        layout_source.scroll_offset = nc::viewer::HexModeLayout::ScrollOffset{};
        layout_source.header_height = [self headerHeight];
        m_Layout = std::make_unique<nc::viewer::HexModeLayout>(layout_source);
        m_Layout->SetGaps(nc::viewer::g_ModernGaps);

        [self setupSubviews];

        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(frameDidChange)
                                                   name:NSViewFrameDidChangeNotification
                                                 object:self];

        [self backendContentHasChanged];
    }
    return self;
}

- (void)dealloc
{
    ++m_AsyncWindowMoveGen;
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)setupSubviews
{
    __weak NCViewerHexModeView *const weak_self = self;

    m_InspectorView = [[NCViewerHexInspectorView alloc] initWithFrame:NSZeroRect];
    [m_InspectorView updatePalette:m_Palette];
    m_InspectorView.bigEndian = m_InspectorBigEndian;
    m_InspectorView.onToggleEndian = ^{
      if( NCViewerHexModeView *const strong_self = weak_self )
          strong_self.inspectorBigEndian = !strong_self.inspectorBigEndian;
    };
    m_InspectorView.onCollapse = ^{
      if( NCViewerHexModeView *const strong_self = weak_self ) {
          strong_self.inspectorVisible = false;
          if( [strong_self.delegate respondsToSelector:@selector(hexModeView:didChangeInspectorVisible:)] )
              [strong_self.delegate hexModeView:strong_self didChangeInspectorVisible:false];
      }
    };
    [self addSubview:m_InspectorView];

    m_VerticalScroller = [[NCFloatingScrollbar alloc] initWithHorizontal:false];
    m_VerticalScroller.translatesAutoresizingMaskIntoConstraints = false;
    m_VerticalScroller.backdropColor = m_Theme->ViewerBackgroundColor();
    m_VerticalScroller.onScrollToFraction = ^(CGFloat _fraction) {
      if( NCViewerHexModeView *const strong_self = weak_self )
          [strong_self scrollToVerticalFraction:_fraction];
    };
    [self addSubview:m_VerticalScroller];

    m_HorizontalScroller = [[NCFloatingScrollbar alloc] initWithHorizontal:true];
    m_HorizontalScroller.translatesAutoresizingMaskIntoConstraints = false;
    m_HorizontalScroller.backdropColor = m_Theme->ViewerBackgroundColor();
    m_HorizontalScroller.onScrollToFraction = ^(CGFloat _fraction) {
      if( NCViewerHexModeView *const strong_self = weak_self )
          [strong_self scrollToHorizontalFraction:_fraction];
    };
    [self addSubview:m_HorizontalScroller];

    m_InspectorHeightConstraint = [m_InspectorView.heightAnchor
        constraintEqualToConstant:m_InspectorVisible ? nc::viewer::g_HexInspectorHeight : 0.];
    m_VerticalScrollerTopConstraint =
        [m_VerticalScroller.topAnchor constraintEqualToAnchor:self.topAnchor constant:m_Layout->BodyRect().origin.y];

    [NSLayoutConstraint activateConstraints:@[
        [m_InspectorView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_InspectorView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_InspectorView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        m_InspectorHeightConstraint,

        [m_VerticalScroller.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [m_VerticalScroller.widthAnchor constraintEqualToConstant:nc::viewer::g_ScrollerThickness],
        m_VerticalScrollerTopConstraint,
        [m_VerticalScroller.bottomAnchor constraintEqualToAnchor:m_InspectorView.topAnchor],

        [m_HorizontalScroller.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [m_HorizontalScroller.trailingAnchor constraintEqualToAnchor:self.trailingAnchor
                                                            constant:-nc::viewer::g_ScrollerThickness],
        [m_HorizontalScroller.bottomAnchor constraintEqualToAnchor:m_InspectorView.topAnchor],
        [m_HorizontalScroller.heightAnchor constraintEqualToConstant:nc::viewer::g_ScrollerThickness],
    ]];
}

- (double)headerHeight
{
    return std::ceil(m_FontInfo.LineHeight()) + 8.;
}

- (double)inspectorHeight
{
    return m_InspectorVisible ? nc::viewer::g_HexInspectorHeight : 0.;
}

- (double)heightAboveInspector
{
    return std::max(0., self.bounds.size.height - [self inspectorHeight]);
}

- (nc::viewer::HexModeLayout::ColumnConfig)desiredColumnConfigForWidth:(double)_width
{
    using nc::viewer::HexModeLayout;
    switch( m_BytesPerRowMode ) {
        case nc::viewer::HexBytesPerRowMode::Bytes8:
            return {.bytes_per_column = nc::viewer::g_BytesPerColumn, .number_of_columns = 1};
        case nc::viewer::HexBytesPerRowMode::Bytes16:
            return {.bytes_per_column = nc::viewer::g_BytesPerColumn, .number_of_columns = 2};
        case nc::viewer::HexBytesPerRowMode::Bytes32:
            return {.bytes_per_column = nc::viewer::g_BytesPerColumn, .number_of_columns = 4};
        case nc::viewer::HexBytesPerRowMode::Auto: {
            const int digits = nc::viewer::AddressDigitsForFileSize(m_Backend ? m_Backend->FileSize() : 0);
            return HexModeLayout::ChooseAutoLayoutForWidth(_width, m_FontInfo, digits, nc::viewer::g_ModernGaps);
        }
    }
    return {.bytes_per_column = nc::viewer::g_BytesPerColumn, .number_of_columns = 2};
}

- (nc::viewer::HexBytesPerRowMode)bytesPerRowMode
{
    return m_BytesPerRowMode;
}

- (void)setBytesPerRowMode:(nc::viewer::HexBytesPerRowMode)_mode
{
    if( m_BytesPerRowMode == _mode )
        return;
    m_BytesPerRowMode = _mode;
    [self relayoutRebuildingFrame:false];
}

- (bool)inspectorVisible
{
    return m_InspectorVisible;
}

- (void)setInspectorVisible:(bool)_visible
{
    if( m_InspectorVisible == _visible )
        return;
    m_InspectorVisible = _visible;
    m_InspectorView.hidden = !m_InspectorVisible;
    m_InspectorHeightConstraint.constant = [self inspectorHeight];
    [self relayoutRebuildingFrame:false];
}

- (int)effectiveBytesPerRow
{
    return m_Frame ? m_Frame->BytesPerRow() : m_ColumnConfig.BytesPerRow();
}

- (bool)inspectorBigEndian
{
    return m_InspectorBigEndian;
}

- (void)setInspectorBigEndian:(bool)_big_endian
{
    if( m_InspectorBigEndian == _big_endian )
        return;
    m_InspectorBigEndian = _big_endian;
    m_InspectorView.bigEndian = m_InspectorBigEndian;
    [self updateInspector];
}

- (BOOL)isFlipped
{
    return true;
}

- (BOOL)isOpaque
{
    return m_IsOpaque;
}

- (void)performWithEffectiveAppearance:(void (^)(void))_block
{
    NSAppearance *const appearance = self.effectiveAppearance ?: NSAppearance.currentDrawingAppearance;
    if( appearance != nil )
        [appearance performAsCurrentDrawingAppearance:_block];
    else
        _block();
}

- (void)rebuildGlyphAtlasAndRuler
{
    if( m_Theme == nullptr )
        return;
    [self performWithEffectiveAppearance:^{
      const CTFontRef font = (__bridge CTFontRef)self->m_Theme->Font();
      self->m_GlyphAtlas = nc::viewer::MonospaceGlyphAtlas::Build(font, self->m_FontInfo);
      const CGColorRef ruler_color = self->m_Palette.address ? self->m_Palette.address.CGColor : nullptr;
      self->m_RulerOffsetLine =
          nc::viewer::MakeSimpleCTLine(nc::viewer::localizable::HexRulerOffsetTitle(), font, ruler_color);
      self->m_RulerDecodedLine =
          nc::viewer::MakeSimpleCTLine(nc::viewer::localizable::HexRulerDecodedTitle(), font, ruler_color);
      self->m_SecondaryHighlightColor =
          nc::base::CFPtr<CGColorRef>{[NSColor.findHighlightColor colorWithAlphaComponent:0.28].CGColor};
    }];
}

- (void)refreshAppearanceAndRebuildFrame
{
    if( m_Theme == nullptr )
        return;
    [self performWithEffectiveAppearance:^{
      self->m_Palette = nc::viewer::BuildHexPalette(*self->m_Theme);
      self->m_IsOpaque =
          self->m_Palette.background != nil && CGColorGetAlpha(self->m_Palette.background.CGColor) >= 1.0;
      [self rebuildGlyphAtlasAndRuler];
      self->m_ResolvedAppearance = self.effectiveAppearance;
      [self->m_InspectorView updatePalette:self->m_Palette];
      if( self->m_Frame && self->m_Layout )
          [self relayoutRebuildingFrame:true];
      else
          [self setNeedsDisplay:true];
    }];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearanceAndRebuildFrame];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    if( self.window == nil || m_Theme == nullptr )
        return;
    NSAppearance *const current = self.effectiveAppearance;
    if( m_ResolvedAppearance != current && ![m_ResolvedAppearance isEqual:current] )
        [self refreshAppearanceAndRebuildFrame];
}

- (BOOL)acceptsFirstResponder
{
    return true;
}

- (void)viewDidMoveToSuperview
{
    if( self.superview != nil ) {
        if( self.delegate == nil ) {
            throw std::logic_error("HexModeView was inserted without a delegete to work with");
        }
    }
}

- (void)updateTrackingAreas
{
    [super updateTrackingAreas];
    if( m_TrackingArea != nil )
        [self removeTrackingArea:m_TrackingArea];
    const NSTrackingAreaOptions opts =
        NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect;
    m_TrackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:m_TrackingArea];
}

- (void)resetCursorRects
{
    [super resetCursorRects];
    const double hdr_h = [self headerHeight];
    const double w = self.bounds.size.width;
    if( hdr_h > 0. )
        [self addCursorRect:NSMakeRect(0., 0., w, hdr_h) cursor:NSCursor.arrowCursor];
    const auto body = m_Layout->BodyRect();
    if( !CGRectIsEmpty(body) )
        [self addCursorRect:NSRectFromCGRect(body) cursor:NSCursor.IBeamCursor];
    if( m_InspectorVisible )
        [self addCursorRect:NSMakeRect(0., [self heightAboveInspector], w, [self inspectorHeight])
                     cursor:NSCursor.arrowCursor];
}

- (void)backendContentHasChanged
{
    [self rebuildWorkingSetAndFrame];
    [self scrollPositionDidChange];
}

- (void)attachToNewBackend:(std::shared_ptr<const nc::viewer::DataBackend>)_backend
{
    ++m_AsyncWindowMoveGen;
    m_AsyncWindowMoveInFlight = false;
    m_AsyncWindowMoveDirection = 0;
    m_PendingAsyncScrollDeltaRows = 0;
    m_Backend = _backend;
    m_PinnedToEnd = false;
    [self backendContentHasChanged];
}

- (void)rebuildWorkingSetAndFrame
{
    m_WorkingSet = nc::viewer::BuildWorkingSetForBackendState(*m_Backend);
    m_ColumnConfig = [self desiredColumnConfigForWidth:self.bounds.size.width];
    m_Frame = [self buildFrame];
    m_HoverHit.reset();

    m_Layout->SetFileSize(static_cast<int64_t>(m_Backend->FileSize()));
    m_Layout->SetFrame(m_Frame);
}

- (std::shared_ptr<const nc::viewer::HexModeFrame>)buildFrame
{
    __block std::shared_ptr<const nc::viewer::HexModeFrame> frame;
    [self performWithEffectiveAppearance:^{
      nc::viewer::HexModeFrame::Source source;
      source.font = (__bridge CTFontRef)self->m_Theme->Font();
      source.font_info = self->m_FontInfo;
      source.foreground_color = self->m_Palette.text.CGColor;
      source.address_color = self->m_Palette.address.CGColor;
      source.null_byte_color = self->m_Palette.null_byte.CGColor;
      source.control_byte_color = self->m_Palette.control_byte.CGColor;
      source.high_byte_color = self->m_Palette.high_byte.CGColor;
      source.non_printable_snippet_color = self->m_Palette.non_printable_snippet.CGColor;
      source.replace_non_printable_in_snippet = true;
      source.working_set = self->m_WorkingSet;
      source.raw_bytes_begin = reinterpret_cast<const std::byte *>(self->m_Backend->Raw());
      source.raw_bytes_end = reinterpret_cast<const std::byte *>(self->m_Backend->Raw()) + self->m_Backend->RawSize();
      source.number_of_columns = self->m_ColumnConfig.number_of_columns;
      source.bytes_per_column = self->m_ColumnConfig.bytes_per_column;
      source.digits_in_address = nc::viewer::AddressDigitsForFileSize(self->m_Backend->FileSize());
      frame = std::make_shared<nc::viewer::HexModeFrame>(source);
    }];
    return frame;
}

- (void)syncVerticalScrollerPosition
{
    const auto scroll_pos = m_Layout->CalcScrollerPosition();
    const bool was_hidden = m_VerticalScroller.isHidden;
    const bool now_hidden = !m_Layout->HasVerticalScroller();
    m_VerticalScroller.hidden = now_hidden;
    [m_VerticalScroller updateProportion:scroll_pos.proportion fraction:scroll_pos.position];
    if( was_hidden && !now_hidden && self.window != nil )
        [m_VerticalScroller flashScroller];
}

- (void)syncHorizontalScrollerPosition
{
    const auto h_pos = m_Layout->CalcHorizontalScrollerPosition();
    const bool was_hidden = m_HorizontalScroller.isHidden;
    const bool now_hidden = !m_Layout->HasHorizontalScroller();
    m_HorizontalScroller.hidden = now_hidden;
    [m_HorizontalScroller updateProportion:h_pos.proportion fraction:h_pos.position];
    if( was_hidden && !now_hidden && self.window != nil )
        [m_HorizontalScroller flashScroller];
}

- (void)updateInspector
{
    if( !m_InspectorVisible || !m_Backend )
        return;

    const auto raw_begin = reinterpret_cast<const std::byte *>(m_Backend->Raw());
    const auto raw_size = static_cast<size_t>(m_Backend->RawSize());

    const auto selection = [self globalBytesSelection];
    const auto window_start = m_WorkingSet->GlobalOffset();
    if( selection.length > 0 && selection.location >= window_start &&
        static_cast<size_t>(selection.location - window_start) < raw_size ) {
        const auto start = static_cast<size_t>(selection.location - window_start);
        const auto avail = std::min<size_t>(8, raw_size - start);
        const auto values =
            nc::viewer::DecodeHexInspectorValues(std::span{raw_begin + start, avail}, m_InspectorBigEndian);
        [m_InspectorView updateValues:values globalOffset:selection.location selectionLength:selection.length];
        return;
    }

    if( m_HoverHit && m_HoverHit->local_byte_index >= 0 &&
        static_cast<size_t>(m_HoverHit->local_byte_index) < raw_size ) {
        const auto start = static_cast<size_t>(m_HoverHit->local_byte_index);
        const auto avail = std::min<size_t>(8, raw_size - start);
        const auto values =
            nc::viewer::DecodeHexInspectorValues(std::span{raw_begin + start, avail}, m_InspectorBigEndian);
        const int64_t global_off = m_WorkingSet->GlobalOffset() + static_cast<int64_t>(start);
        [m_InspectorView updateValues:values globalOffset:global_off selectionLength:0];
        return;
    }

    [m_InspectorView updateValues:nc::viewer::HexInspectorValues {} globalOffset:-1 selectionLength:0];
}

- (void)moveUp:(id) [[maybe_unused]] _sender
{
    m_Layout->SetOffset(m_Layout->GetOffset().WithoutSmoothOffset());
    [self doMoveUpByOneLine];
    [self verticalScrollDidChange];
}

- (void)moveDown:(id) [[maybe_unused]] _sender
{
    m_Layout->SetOffset(m_Layout->GetOffset().WithoutSmoothOffset());
    [self doMoveDownByOneLine];
    [self verticalScrollDidChange];
}

- (void)pageDown:(id) [[maybe_unused]] _sender
{
    m_Layout->SetOffset(m_Layout->GetOffset().WithoutSmoothOffset());
    int lines_to_scroll = std::max(1, m_Layout->RowsInView());
    while( lines_to_scroll-- > 0 ) {
        if( ![self doMoveDownByOneLine] ) {
            if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection > 0 && lines_to_scroll > 0 ) {
                const int cap = std::max(1, m_Frame->NumberOfRows() / 2);
                m_PendingAsyncScrollDeltaRows = std::min(cap, m_PendingAsyncScrollDeltaRows + lines_to_scroll);
            }
            break;
        }
    }
    [self verticalScrollDidChange];
}

- (void)pageUp:(id) [[maybe_unused]] _sender
{
    m_Layout->SetOffset(m_Layout->GetOffset().WithoutSmoothOffset());
    int lines_to_scroll = std::max(1, m_Layout->RowsInView());
    while( lines_to_scroll-- > 0 ) {
        if( ![self doMoveUpByOneLine] ) {
            if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection < 0 && lines_to_scroll > 0 ) {
                const int cap = std::max(1, m_Frame->NumberOfRows() / 2);
                m_PendingAsyncScrollDeltaRows = std::max(-cap, m_PendingAsyncScrollDeltaRows - lines_to_scroll);
            }
            break;
        }
    }
    [self verticalScrollDidChange];
}

- (void)scrollToVerticalFraction:(CGFloat)_fraction
{
    const auto scroller_pos =
        nc::viewer::HexModeLayout::ScrollerPosition{.position = _fraction, .proportion = m_VerticalScroller.proportion};
    const auto offset = m_Layout->CalcGlobalOffsetForScrollerPosition(scroller_pos);
    [self scrollToGlobalBytesOffset:offset];
}

- (void)scrollToHorizontalFraction:(CGFloat)_fraction
{
    m_Layout->SetHorizontalOffset(_fraction * m_Layout->MaxHorizontalOffset());
    m_HoverHit.reset();
    [self syncHorizontalScrollerPosition];
    [self updateInspector];
    [self setNeedsDisplay:true];
}

- (std::optional<int>)activeRulerColumnIndex:(CFRange)_local_bytes_selection
{
    const int bpr = m_Frame->BytesPerRow();
    if( bpr <= 0 )
        return std::nullopt;
    if( m_HoverHit && m_HoverHit->local_byte_index >= 0 )
        return m_HoverHit->local_byte_index % bpr;
    if( _local_bytes_selection.location >= 0 && _local_bytes_selection.length == 1 )
        return static_cast<int>(_local_bytes_selection.location % bpr);
    return std::nullopt;
}

- (void)drawColumnRulerWithContext:(CGContextRef)_context
                           offsets:(const nc::viewer::HexModeLayout::HorizontalOffsets &)_offsets
                      activeColumn:(std::optional<int>)_active_col
{
    const double hdr_h = [self headerHeight];
    const double view_w = self.bounds.size.width;

    CGContextSaveGState(_context);
    CGContextSetFillColorWithColor(_context, m_Palette.header_bg.CGColor);
    CGContextFillRect(_context, CGRectMake(0., 0., view_w, hdr_h));

    CGContextSetFillColorWithColor(_context, m_Palette.divider.CGColor);
    CGContextFillRect(_context, CGRectMake(0., hdr_h - 1., view_w, 1.));

    const double baseline_y =
        std::floor((hdr_h - m_FontInfo.LineHeight()) / 2.) + m_FontInfo.LineHeight() - m_FontInfo.Descent();
    const CGAffineTransform flip_matrix = CGAffineTransformMake(1., 0., 0., -1., 0., 0.);
    CGContextSetTextMatrix(_context, flip_matrix);

    if( m_GlyphAtlas.hex_fast_path && m_GlyphAtlas.font ) {
        if( m_RulerOffsetLine ) {
            CGContextSetTextPosition(_context, _offsets.address, baseline_y);
            CTLineDraw(m_RulerOffsetLine.get(), _context);
        }
        if( m_RulerDecodedLine ) {
            CGContextSetTextPosition(_context, _offsets.snippet, baseline_y);
            CTLineDraw(m_RulerDecodedLine.get(), _context);
        }

        const double symb_w = m_FontInfo.PreciseMonospaceWidth();
        const int bpc = m_Frame->BytesPerColumn();
        const double glyph_y = -baseline_y;

        std::array<CGGlyph, 64> muted_glyphs{};
        std::array<CGPoint, 64> muted_positions{};
        size_t muted_count = 0;

        std::array<CGGlyph, 2> active_glyphs{};
        std::array<CGPoint, 2> active_positions{};
        size_t active_count = 0;

        for( int col = 0; col < m_Frame->NumberOfColumns(); ++col ) {
            const double col_x = _offsets.columns.at(col);
            for( int b = 0; b < bpc; ++b ) {
                const int byte_idx = (col * bpc) + b;
                const double x = col_x + (static_cast<double>(b) * symb_w * 3.);
                const CGGlyph g_hi = m_GlyphAtlas.hex_glyphs[(static_cast<unsigned>(byte_idx) >> 4U) & 0x0FU];
                const CGGlyph g_lo = m_GlyphAtlas.hex_glyphs[static_cast<unsigned>(byte_idx) & 0x0FU];
                const bool is_active = _active_col && *_active_col == byte_idx;
                if( is_active && active_count == 0 ) {
                    active_glyphs[0] = g_hi;
                    active_positions[0] = CGPointMake(x, glyph_y);
                    active_glyphs[1] = g_lo;
                    active_positions[1] = CGPointMake(x + symb_w, glyph_y);
                    active_count = 2;
                }
                else if( muted_count + 2 <= muted_glyphs.size() ) {
                    muted_glyphs[muted_count] = g_hi;
                    muted_positions[muted_count] = CGPointMake(x, glyph_y);
                    muted_glyphs[muted_count + 1] = g_lo;
                    muted_positions[muted_count + 1] = CGPointMake(x + symb_w, glyph_y);
                    muted_count += 2;
                }
            }
        }

        if( muted_count > 0 ) {
            CGContextSetTextMatrix(_context, flip_matrix);
            CGContextSetFillColorWithColor(_context, m_Palette.address.CGColor);
            CTFontDrawGlyphs(
                m_GlyphAtlas.font.get(), muted_glyphs.data(), muted_positions.data(), muted_count, _context);
        }
        if( active_count > 0 ) {
            CGContextSetTextMatrix(_context, flip_matrix);
            CGContextSetFillColorWithColor(_context, m_Palette.text.CGColor);
            CTFontDrawGlyphs(
                m_GlyphAtlas.font.get(), active_glyphs.data(), active_positions.data(), active_count, _context);
        }

        CGContextRestoreGState(_context);
        return;
    }

    NSFont *const mono_font = m_Theme->Font();
    NSDictionary *const muted_attrs = @{
        NSFontAttributeName: mono_font,
        NSForegroundColorAttributeName: m_Palette.address,
    };
    NSDictionary *const active_attrs = @{
        NSFontAttributeName: mono_font,
        NSForegroundColorAttributeName: m_Palette.text,
    };

    const auto draw_str = [&](NSString *_s, double _x, NSDictionary *_attrs) {
        const CFAttributedStringRef attr =
            CFAttributedStringCreate(nullptr, (__bridge CFStringRef)_s, (__bridge CFDictionaryRef)_attrs);
        const CTLineRef line = CTLineCreateWithAttributedString(attr);
        CGContextSetTextPosition(_context, _x, baseline_y);
        CTLineDraw(line, _context);
        CFRelease(line);
        CFRelease(attr);
    };

    draw_str(nc::viewer::localizable::HexRulerOffsetTitle(), _offsets.address, muted_attrs);

    const double symb_w = m_FontInfo.PreciseMonospaceWidth();
    const int bpc = m_Frame->BytesPerColumn();
    for( int col = 0; col < m_Frame->NumberOfColumns(); ++col ) {
        const double col_x = _offsets.columns.at(col);
        for( int b = 0; b < bpc; ++b ) {
            const int byte_idx = (col * bpc) + b;
            NSString *const label = [NSString stringWithFormat:@"%02X", byte_idx];
            const bool is_active = _active_col && *_active_col == byte_idx;
            draw_str(label, col_x + (static_cast<double>(b) * symb_w * 3.), is_active ? active_attrs : muted_attrs);
        }
    }

    draw_str(nc::viewer::localizable::HexRulerDecodedTitle(), _offsets.snippet, muted_attrs);
    CGContextRestoreGState(_context);
}

- (void)drawRect:(NSRect) [[maybe_unused]] dirtyRect
{
    const auto context = NSGraphicsContext.currentContext.CGContext;
    const auto body = m_Layout->BodyRect();
    const double body_top = CGRectGetMinY(body);

    CGContextSetFillColorWithColor(context, m_Palette.background.CGColor);
    CGContextFillRect(context, NSRectToCGRect(self.bounds));

    const CGAffineTransform transform = CGAffineTransformMake(1., 0., 0., -1., 0., 0.);
    CGContextSetTextMatrix(context, transform);
    CGContextSetTextDrawingMode(context, kCGTextFill);
    CGContextSetShouldSmoothFonts(context, true);
    CGContextSetShouldAntialias(context, true);

    const auto offsets = m_Layout->CalcHorizontalOffsets();
    const auto gaps = m_Layout->GetGaps();
    const auto bytes_selection = [self localBytesSelection];
    const auto chars_selection = [self localCharsSelection];

    // Clip both dividers and rows to the same body used for scroll capacity and hit-testing.
    CGContextSaveGState(context);
    CGContextClipToRect(context, body);
    CGContextSetFillColorWithColor(context, m_Palette.divider.CGColor);
    const double div1_x = std::floor(offsets.columns.front() - (gaps.address_columns_gap / 2.));
    const double div2_x = std::floor(offsets.snippet - (gaps.columns_snippet_gap / 2.));
    CGContextFillRect(context, CGRectMake(div1_x, body_top, 1., body.size.height));
    CGContextFillRect(context, CGRectMake(div2_x, body_top, 1., body.size.height));

    // Hover byte/char ranges for dual-pane cross-highlighting
    CFRange hover_bytes = CFRangeMake(-1, 0);
    CFRange hover_chars = CFRangeMake(-1, 0);
    if( m_HoverHit && m_HoverHit->local_byte_index >= 0 ) {
        if( m_HoverHit->in_snippet && m_HoverHit->local_char_index >= 0 &&
            m_HoverHit->local_char_index < m_WorkingSet->Length() ) {
            const int b0 = m_WorkingSet->ToLocalByteOffset(m_HoverHit->local_char_index);
            const int b1 = m_WorkingSet->ToLocalByteOffset(m_HoverHit->local_char_index + 1);
            hover_bytes = CFRangeMake(b0, std::max(1, b1 - b0));
            hover_chars = CFRangeMake(m_HoverHit->local_char_index, 1);
        }
        else {
            hover_bytes = CFRangeMake(m_HoverHit->local_byte_index, 1);
            if( m_HoverHit->local_char_index >= 0 && m_HoverHit->local_char_index < m_WorkingSet->Length() )
                hover_chars = CFRangeMake(m_HoverHit->local_char_index, 1);
        }
    }

    // Collect secondary search highlights overlapping the current working set
    m_VisibleLocalHighlights.clear();
    if( !m_SearchHighlightRanges.empty() ) {
        const auto &ws = m_Frame->WorkingSet();
        const int64_t ws_start = ws.GlobalOffset();
        const int64_t ws_end = ws_start + static_cast<int64_t>(ws.BytesLength());
        auto it = std::ranges::lower_bound(
            m_SearchHighlightRanges, ws_start, {}, [](const CFRange &_r) { return _r.location + _r.length; });
        while( it != m_SearchHighlightRanges.end() && (it->location + it->length) <= ws_start )
            ++it;
        for( ; it != m_SearchHighlightRanges.end() && it->location < ws_end; ++it ) {
            const CFRange lb = ws.ToLocalBytesRange(*it);
            if( lb.location < 0 || lb.length <= 0 )
                continue;
            const int first_ch = m_WorkingSet->ToLocalCharIndex(static_cast<int>(lb.location));
            const int last_ch = m_WorkingSet->ToLocalCharIndex(static_cast<int>(lb.location + lb.length));
            const CFRange lc =
                (first_ch >= 0 && last_ch > first_ch) ? CFRangeMake(first_ch, last_ch - first_ch) : CFRangeMake(-1, 0);
            m_VisibleLocalHighlights.emplace_back(lb, lc);
        }
    }
    const CGColorRef secondary_hl_color = m_VisibleLocalHighlights.empty() ? nullptr : m_SecondaryHighlightColor.get();

    const auto [lines_start, lines_end] = m_Layout->VisibleRows();
    const auto offset = m_Layout->GetOffset();
    const auto line_height = m_Frame->FontInfo().LineHeight();
    const double symb_width = m_Frame->FontInfo().PreciseMonospaceWidth();
    const bool use_glyph_fast_path = m_GlyphAtlas.hex_fast_path && m_GlyphAtlas.font;
    const auto raw_bytes = m_Frame->RawBytes();
    const auto &ws = m_Frame->WorkingSet();
    const int64_t ws_global_offset = ws.GlobalOffset();
    const char16_t *const ws_chars = ws.Characters();
    const int *const ws_byte_offsets = ws.CharactersByteOffsets();
    const int bytes_per_row = m_Frame->BytesPerRow();
    const int bytes_per_col = m_Frame->BytesPerColumn();
    const int digits_in_address = m_Frame->DigitsInAddress();
    const double body_width = body.size.width;
    const double addr_width = static_cast<double>(digits_in_address) * symb_width;

    m_AddressBatch.clear();
    for( auto &batch : m_HexBatches )
        batch.clear();
    m_SnippetDimBatch.clear();
    m_FallbackSnippetRows.clear();

    auto line_pos = CGPointMake(gaps.left_inset,
                                m_Layout->RowOriginY() - offset.smooth + ((lines_start - offset.row) * line_height));
    for( int row_index = lines_start; row_index < lines_end; ++row_index, line_pos.y += line_height ) {
        const auto text_origin = CGPointMake(line_pos.x, line_pos.y + line_height - m_Frame->FontInfo().Descent());
        const double glyph_y = -text_origin.y;
        auto &row = m_Frame->RowAtIndex(row_index);

        // address
        if( use_glyph_fast_path ) {
            if( offsets.address + addr_width >= 0. && offsets.address <= body_width ) {
                const int64_t unrounded_row_offset = static_cast<int64_t>(row.BytesStart()) + ws_global_offset;
                const int64_t row_offset = unrounded_row_offset - (unrounded_row_offset % bytes_per_row);
                const uint64_t addr_val = static_cast<uint64_t>(row_offset);
                for( int d = 0; d < digits_in_address; ++d ) {
                    const unsigned shift = static_cast<unsigned>(digits_in_address - 1 - d) * 4U;
                    const unsigned nibble = (shift < 64U) ? static_cast<unsigned>((addr_val >> shift) & 0x0FU) : 0U;
                    m_AddressBatch.push(m_GlyphAtlas.hex_glyphs[nibble],
                                        offsets.address + (static_cast<double>(d) * symb_width),
                                        glyph_y);
                }
            }
        }
        else {
            CGContextSetTextPosition(context, offsets.address, text_origin.y);
            CTLineDraw(row.AddressLine(), context);
        }

        const int row_bytes_start = row.BytesStart();
        const int row_bytes_num = row.BytesNum();
        const bool row_has_raw =
            !raw_bytes.empty() && row_bytes_start >= 0 && row_bytes_num > 0 &&
            static_cast<size_t>(row_bytes_start) <= raw_bytes.size() &&
            static_cast<size_t>(row_bytes_num) <= raw_bytes.size() - static_cast<size_t>(row_bytes_start);

        // hex columns
        for( int column_index = 0; column_index < row.ColumnsNumber(); ++column_index ) {
            if( secondary_hl_color != nullptr ) {
                const int row_b_start = row.BytesStart();
                const int row_b_end = row.BytesEnd();
                auto hl_it = std::ranges::lower_bound(
                    m_VisibleLocalHighlights, row_b_start, {}, [](const std::pair<CFRange, CFRange> &_p) {
                        return _p.first.location + _p.first.length;
                    });
                while( hl_it != m_VisibleLocalHighlights.end() &&
                       (hl_it->first.location + hl_it->first.length) <= row_b_start )
                    ++hl_it;
                for( ; hl_it != m_VisibleLocalHighlights.end() && hl_it->first.location < row_b_end; ++hl_it ) {
                    const auto hl_bg =
                        m_Layout->CalcColumnSelectionBackground(hl_it->first, row_index, column_index, offsets);
                    if( hl_bg.first < hl_bg.second ) {
                        [self fillHighlightRect:CGRectMake(
                                                    hl_bg.first, line_pos.y, hl_bg.second - hl_bg.first, line_height)
                                      withColor:secondary_hl_color];
                    }
                }
            }
            if( hover_bytes.location >= 0 && hover_bytes.length > 0 ) {
                const auto hov_bg =
                    m_Layout->CalcColumnSelectionBackground(hover_bytes, row_index, column_index, offsets);
                if( hov_bg.first < hov_bg.second ) {
                    [self fillHighlightRect:CGRectMake(hov_bg.first - 2.,
                                                       line_pos.y,
                                                       hov_bg.second - hov_bg.first + 4.,
                                                       line_height)
                                  withColor:m_Palette.hover_bg.CGColor];
                }
            }
            const auto sel_bg =
                m_Layout->CalcColumnSelectionBackground(bytes_selection, row_index, column_index, offsets);
            if( sel_bg.first < sel_bg.second ) {
                [self fillHighlightRect:CGRectMake(sel_bg.first, line_pos.y, sel_bg.second - sel_bg.first, line_height)
                              withColor:m_Palette.selection_bg.CGColor];
            }

            if( use_glyph_fast_path && row_has_raw ) {
                const double col_x = offsets.columns.at(column_index);
                const int col_bytes = row.BytesInColum(column_index);
                const double col_w = ((static_cast<double>(col_bytes) * 3.) - 1.) * symb_width;
                if( col_bytes > 0 && col_x + col_w >= 0. && col_x <= body_width ) {
                    const int col_byte_base = row_bytes_start + (column_index * bytes_per_col);
                    for( int b = 0; b < col_bytes; ++b ) {
                        const std::byte raw_b = raw_bytes[static_cast<size_t>(col_byte_base) + static_cast<size_t>(b)];
                        const uint8_t v = std::to_integer<uint8_t>(raw_b);
                        const auto cat = static_cast<size_t>(nc::viewer::ClassifyHexByte(raw_b));
                        const double bx = col_x + (static_cast<double>(b) * 3. * symb_width);
                        m_HexBatches[cat].push(m_GlyphAtlas.hex_glyphs[(v >> 4U) & 0x0FU], bx, glyph_y);
                        m_HexBatches[cat].push(m_GlyphAtlas.hex_glyphs[v & 0x0FU], bx + symb_width, glyph_y);
                    }
                }
            }
            else {
                CGContextSetTextPosition(context, offsets.columns.at(column_index), text_origin.y);
                CTLineDraw(row.ColumnLine(column_index), context);
            }
        }

        // decoded snippet column
        if( row.CharsNum() > 0 && offsets.snippet <= body_width ) {
            bool snippet_fast_ok = false;
            if( m_GlyphAtlas.valid && m_GlyphAtlas.font ) {
                auto &default_batch = m_HexBatches[static_cast<size_t>(nc::viewer::HexByteCategory::PrintableASCII)];
                const size_t saved_default = default_batch.size();
                const size_t saved_dim = m_SnippetDimBatch.size();
                snippet_fast_ok = true;
                const int chars_start = row.CharsStart();
                const int chars_num = row.CharsNum();
                for( int i = 0; i < chars_num; ++i ) {
                    const int ws_idx = chars_start + i;
                    const char16_t ch = ws_chars[ws_idx];
                    const int b_start = ws_byte_offsets[ws_idx];
                    const int b_end = ws_byte_offsets[ws_idx + 1];
                    bool non_printable = false;
                    if( b_end - b_start == 1 && b_start >= 0 && static_cast<size_t>(b_start) < raw_bytes.size() ) {
                        const auto raw_b = std::to_integer<uint8_t>(raw_bytes[static_cast<size_t>(b_start)]);
                        if( raw_b < 0x20 || raw_b == 0x7F )
                            non_printable = true;
                    }
                    if( ch < 0x0020 || ch == 0x007F || (ch >= 0x0080 && ch <= 0x009F) || ch == 0xFFFD )
                        non_printable = true;

                    if( non_printable ) {
                        if( !m_GlyphAtlas.dot_fast_path ) {
                            snippet_fast_ok = false;
                            break;
                        }
                        m_SnippetDimBatch.push(
                            m_GlyphAtlas.dot_glyph, offsets.snippet + (static_cast<double>(i) * symb_width), glyph_y);
                    }
                    else if( ch == 0x0020 ) {
                        // Space produces no glyph; uniform advance is verified by m_GlyphAtlas.valid.
                    }
                    else if( ch > 0x0020 && ch <= 0x007E ) {
                        default_batch.push(m_GlyphAtlas.GlyphForASCII(ch),
                                           offsets.snippet + (static_cast<double>(i) * symb_width),
                                           glyph_y);
                    }
                    else {
                        snippet_fast_ok = false;
                        break;
                    }
                }
                if( !snippet_fast_ok ) {
                    default_batch.truncate(saved_default);
                    m_SnippetDimBatch.truncate(saved_dim);
                }
            }

            const auto calc_snippet_bg = [&](CFRange _chars_range) -> std::pair<double, double> {
                if( snippet_fast_ok ) {
                    const auto row_chars_range = CFRangeMake(row.CharsStart(), row.CharsNum());
                    const auto sel_range = nc::base::CFRangeIntersect(_chars_range, row_chars_range);
                    if( sel_range.length <= 0 )
                        return {0., 0.};
                    const double x1 = static_cast<double>(sel_range.location - row.CharsStart()) * symb_width;
                    const double x2 =
                        static_cast<double>(nc::base::CFRangeMax(sel_range) - row.CharsStart()) * symb_width;
                    return {std::floor(x1) + offsets.snippet, std::ceil(x2) + offsets.snippet};
                }
                return m_Layout->CalcSnippetSelectionBackground(_chars_range, row_index, offsets);
            };

            if( secondary_hl_color != nullptr ) {
                const int row_b_start = row.BytesStart();
                const int row_b_end = row.BytesEnd();
                auto hl_it = std::ranges::lower_bound(
                    m_VisibleLocalHighlights, row_b_start, {}, [](const std::pair<CFRange, CFRange> &_p) {
                        return _p.first.location + _p.first.length;
                    });
                while( hl_it != m_VisibleLocalHighlights.end() &&
                       (hl_it->first.location + hl_it->first.length) <= row_b_start )
                    ++hl_it;
                for( ; hl_it != m_VisibleLocalHighlights.end() && hl_it->first.location < row_b_end; ++hl_it ) {
                    const auto &hl_chars = hl_it->second;
                    if( hl_chars.location < 0 || hl_chars.length <= 0 )
                        continue;
                    const auto hl_bg = calc_snippet_bg(hl_chars);
                    if( hl_bg.first < hl_bg.second ) {
                        [self fillHighlightRect:CGRectMake(
                                                    hl_bg.first, line_pos.y, hl_bg.second - hl_bg.first, line_height)
                                      withColor:secondary_hl_color];
                    }
                }
            }
            if( hover_chars.location >= 0 && hover_chars.length > 0 ) {
                const auto hov_bg = calc_snippet_bg(hover_chars);
                if( hov_bg.first < hov_bg.second ) {
                    [self fillHighlightRect:CGRectMake(
                                                hov_bg.first, line_pos.y, hov_bg.second - hov_bg.first, line_height)
                                  withColor:m_Palette.hover_bg.CGColor];
                }
            }
            const auto sel_bg = calc_snippet_bg(chars_selection);
            if( sel_bg.first < sel_bg.second ) {
                [self fillHighlightRect:CGRectMake(sel_bg.first, line_pos.y, sel_bg.second - sel_bg.first, line_height)
                              withColor:m_Palette.selection_bg.CGColor];
            }

            if( !snippet_fast_ok ) {
                m_FallbackSnippetRows.emplace_back(row_index, text_origin.y);
            }
        }
    }

    if( use_glyph_fast_path ) {
        const CTFontRef atlas_font = m_GlyphAtlas.font.get();
        m_AddressBatch.flush(context, atlas_font, m_Palette.address.CGColor, transform);
        m_HexBatches[static_cast<size_t>(nc::viewer::HexByteCategory::Null)].flush(
            context, atlas_font, m_Palette.null_byte.CGColor, transform);
        m_HexBatches[static_cast<size_t>(nc::viewer::HexByteCategory::PrintableASCII)].flush(
            context, atlas_font, m_Palette.text.CGColor, transform);
        m_HexBatches[static_cast<size_t>(nc::viewer::HexByteCategory::Control)].flush(
            context, atlas_font, m_Palette.control_byte.CGColor, transform);
        m_HexBatches[static_cast<size_t>(nc::viewer::HexByteCategory::HighByte)].flush(
            context, atlas_font, m_Palette.high_byte.CGColor, transform);
        m_SnippetDimBatch.flush(context, atlas_font, m_Palette.non_printable_snippet.CGColor, transform);
    }

    if( !m_FallbackSnippetRows.empty() ) {
        CGContextSetTextMatrix(context, transform);
        for( const auto &[row_index, origin_y] : m_FallbackSnippetRows ) {
            const auto &row = m_Frame->RowAtIndex(row_index);
            CGContextSetTextPosition(context, offsets.snippet, origin_y);
            CTLineDraw(row.SnippetLine(), context);
        }
    }

    CGContextRestoreGState(context);

    // Draw pinned top column ruler last so it cleanly covers scrolled content
    [self drawColumnRulerWithContext:context
                             offsets:offsets
                        activeColumn:[self activeRulerColumnIndex:bytes_selection]];
}

- (void)fillHighlightRect:(CGRect)_rc withColor:(CGColorRef)_color
{
    const auto context = NSGraphicsContext.currentContext.CGContext;
    CGContextSaveGState(context);
    CGContextSetShouldAntialias(context, false);
    CGContextSetFillColorWithColor(context, _color);
    CGContextFillRect(context, _rc);
    CGContextRestoreGState(context);
}

- (void)drawFocusRingMask
{
    NSRectFill(self.focusRingMaskBounds);
}

- (NSRect)focusRingMaskBounds
{
    return self.bounds;
}

- (void)frameDidChange
{
    [self relayoutRebuildingFrame:false];
}

- (void)relayoutRebuildingFrame:(bool)_rebuild
{
    // Capture the anchor and EOF intent before changing any viewport geometry.
    const auto old_frame = m_Frame;
    const auto old_offset = m_Layout->GetOffset();
    const bool pin_end = m_PinnedToEnd && [self isAtTheEnd];
    const auto anchor = pin_end ? static_cast<int64_t>(m_Backend->FileSize()) : m_Layout->CalcGlobalOffset();
    const auto desired_cols = [self desiredColumnConfigForWidth:self.bounds.size.width];
    if( _rebuild || desired_cols != m_ColumnConfig ) {
        m_ColumnConfig = desired_cols;
        m_Frame = [self buildFrame];
    }
    m_Layout->SetViewport(
        m_Frame, CGSizeMake(self.bounds.size.width, [self heightAboveInspector]), [self headerHeight]);
    m_VerticalScrollerTopConstraint.constant = m_Layout->BodyRect().origin.y;

    const double lh = m_FontInfo.LineHeight();
    const auto smooth = pin_end ? 0. : std::clamp(old_offset.smooth, -lh, lh);
    if( ![self restoreByteAnchor:anchor smoothOffset:smooth] ) {
        // If a standalone view has no delegate, or the read fails, stay as close
        // to the old anchor as the current window permits.
        const int row =
            nc::viewer::HexModeLayout::FindEqualVerticalOffsetForRebuiltFrame(*old_frame, old_offset.row, *m_Frame);
        m_Layout->SetOffset({.row = std::max(0, row), .smooth = smooth});
    }
    m_HoverHit.reset();
    [self.window invalidateCursorRectsForView:self];
    [self scrollPositionDidChange];
}

- (void)cancelInFlightAsyncWindowMove
{
    ++m_AsyncWindowMoveGen;
    m_AsyncWindowMoveDirection = 0;
    m_PendingAsyncScrollDeltaRows = 0;
    if( m_AsyncWindowMoveInFlight ) {
        m_AsyncWindowMoveInFlight = false;
        if( [self.delegate
                respondsToSelector:@selector(hexModeView:requestsAsyncBackendWindowMovementAt:completion:)] ) {
            [self.delegate hexModeView:self
                requestsAsyncBackendWindowMovementAt:static_cast<int64_t>(m_Backend->FilePos())
                                          completion:nil];
        }
    }
}

- (bool)startAsyncWindowMoveForDirection:(int)_direction forceAtBoundary:(bool)_force initialDeltaRows:(int)_delta_rows
{
    if( !m_Backend || !m_Frame || m_Frame->Empty() || !m_Layout || _direction == 0 )
        return false;
    if( ![self.delegate respondsToSelector:@selector(hexModeView:requestsAsyncBackendWindowMovementAt:completion:)] )
        return false;

    const auto accumulate_delta = [&](int _rows) {
        if( _rows == 0 )
            return;
        const int cap = std::max(1, m_Frame->NumberOfRows() / 2);
        m_PendingAsyncScrollDeltaRows = std::clamp(m_PendingAsyncScrollDeltaRows + _rows, -cap, cap);
    };

    if( m_AsyncWindowMoveInFlight ) {
        if( m_AsyncWindowMoveDirection == 0 )
            return false;
        if( m_AsyncWindowMoveDirection != _direction ) {
            [self cancelInFlightAsyncWindowMove];
        }
        else {
            accumulate_delta(_delta_rows);
            return true;
        }
    }

    const int max_top = m_Layout->MaxTopRow();
    const int prefetch_margin = (max_top >= 64) ? std::min(std::max(m_Layout->RowsInView() * 2, 64), max_top / 3) : 0;
    const auto scroll_offset = m_Layout->GetOffset();
    const int clamped_row = std::clamp(scroll_offset.row, 0, m_Frame->NumberOfRows() - 1);
    const int64_t anchor_glob =
        static_cast<int64_t>(m_Frame->RowAtIndex(clamped_row).BytesStart()) + m_WorkingSet->GlobalOffset();
    const int64_t raw_size = static_cast<int64_t>(m_Backend->RawSize());
    const int64_t file_pos = static_cast<int64_t>(m_Backend->FilePos());
    const int64_t max_wnd_pos = (m_Backend->FileSize() > m_Backend->RawSize())
                                    ? static_cast<int64_t>(m_Backend->FileSize() - m_Backend->RawSize())
                                    : int64_t{0};
    const int64_t bpr = std::max<int64_t>(1, m_Frame->BytesPerRow());

    int64_t desired_window_offset = file_pos;
    if( _direction > 0 ) {
        if( ![self canMoveFileWindowDown] )
            return false;
        if( !_force && scroll_offset.row < max_top - prefetch_margin )
            return false;
        const int64_t raw_desired = std::max<int64_t>(anchor_glob - (raw_size / 4), file_pos + bpr);
        desired_window_offset = std::clamp(raw_desired, int64_t{0}, max_wnd_pos);
        if( desired_window_offset > 0 && desired_window_offset < max_wnd_pos ) {
            const int64_t aligned = desired_window_offset - (desired_window_offset % bpr);
            if( aligned > file_pos )
                desired_window_offset = aligned;
        }
        if( desired_window_offset <= file_pos )
            return false;
    }
    else {
        if( ![self canMoveFileWindowUp] )
            return false;
        if( !_force && scroll_offset.row > prefetch_margin )
            return false;
        const int64_t raw_desired = anchor_glob - raw_size + (raw_size / 4);
        desired_window_offset = std::clamp(raw_desired, int64_t{0}, max_wnd_pos);
        if( desired_window_offset > 0 && desired_window_offset < max_wnd_pos ) {
            const int64_t aligned = desired_window_offset - (desired_window_offset % bpr);
            if( aligned < file_pos )
                desired_window_offset = aligned;
        }
        if( desired_window_offset >= file_pos )
            return false;
    }

    const uint64_t move_gen = ++m_AsyncWindowMoveGen;
    m_AsyncWindowMoveInFlight = true;
    m_AsyncWindowMoveDirection = _direction;
    m_PendingAsyncScrollDeltaRows = 0;
    accumulate_delta(_delta_rows);
    __weak NCViewerHexModeView *const weak_self = self;
    [self.delegate hexModeView:self
        requestsAsyncBackendWindowMovementAt:desired_window_offset
                                  completion:^(std::expected<void, nc::Error> _rc) {
                                    NCViewerHexModeView *const me = weak_self;
                                    if( me == nil || move_gen != me->m_AsyncWindowMoveGen )
                                        return;
                                    me->m_AsyncWindowMoveInFlight = false;
                                    const int completed_dir = std::exchange(me->m_AsyncWindowMoveDirection, 0);
                                    const int pending_rows = std::exchange(me->m_PendingAsyncScrollDeltaRows, 0);
                                    if( !_rc )
                                        return;

                                    const auto live_frame = me->m_Frame;
                                    const auto live_offset = me->m_Layout->GetOffset();
                                    [me rebuildWorkingSetAndFrame];

                                    const int base_row =
                                        nc::viewer::HexModeLayout::FindEqualVerticalOffsetForRebuiltFrame(
                                            *live_frame, live_offset.row, *me->m_Frame);
                                    const int unclamped_row = base_row + pending_rows;
                                    const int new_row = std::clamp(unclamped_row, 0, me->m_Layout->MaxTopRow());
                                    const int remaining_rows = unclamped_row - new_row;
                                    me->m_Layout->SetOffset({.row = new_row, .smooth = live_offset.smooth});
                                    [me verticalScrollDidChange];

                                    if( remaining_rows != 0 && completed_dir != 0 ) {
                                        [me startAsyncWindowMoveForDirection:completed_dir
                                                             forceAtBoundary:true
                                                            initialDeltaRows:remaining_rows];
                                    }
                                    else if( pending_rows != 0 && completed_dir != 0 ) {
                                        [me startAsyncWindowMoveForDirection:completed_dir
                                                             forceAtBoundary:false
                                                            initialDeltaRows:0];
                                    }
                                  }];
    return true;
}

- (bool)restoreByteAnchor:(int64_t)_offset smoothOffset:(double)_smooth
{
    if( _offset < 0 || _offset > static_cast<int64_t>(m_Backend->FileSize()) )
        return false;

    auto row = m_Layout->FindRowToScrollWithGlobalOffset(_offset);
    if( !row ) {
        const auto delegate_for_read = self.delegate;
        if( !delegate_for_read )
            return false;
        const auto desired = m_Layout->WindowPositionForGlobalOffset(_offset);
        if( desired == m_WorkingSet->GlobalOffset() )
            return false;
        ++m_AsyncWindowMoveGen;
        m_AsyncWindowMoveInFlight = false;
        m_AsyncWindowMoveDirection = 0;
        m_PendingAsyncScrollDeltaRows = 0;
        if( ![delegate_for_read hexModeView:self requestsSyncBackendWindowMovementAt:desired] )
            return false;
        [self rebuildWorkingSetAndFrame];
        row = m_Layout->FindRowToScrollWithGlobalOffset(_offset);
    }
    if( !row )
        return false;
    m_Layout->SetOffset({.row = *row, .smooth = _smooth});
    return true;
}

- (bool)scrollToGlobalBytesOffset:(int64_t)_offset
{
    if( _offset < 0 || _offset > static_cast<int64_t>(m_Backend->FileSize()) )
        return false;

    auto probe_instant = m_Layout->FindRowToScrollWithGlobalOffset(_offset);
    if( probe_instant != std::nullopt ) {
        [self cancelInFlightAsyncWindowMove];
        m_Layout->SetOffset({.row = *probe_instant, .smooth = 0.});
        // A seek within a fully visible file does not express End intent.
        const bool requested_end = _offset == static_cast<int64_t>(m_Backend->FileSize());
        m_PinnedToEnd = _offset > 0 && [self isAtTheEnd] && (requested_end || ![self isAtTheBeginning]);
        m_HoverHit.reset();
        [self scrollPositionDidChange];
        return true;
    }

    const auto delegate_for_read = self.delegate;
    if( !delegate_for_read )
        return false;
    const auto desired_wnd_pos = m_Layout->WindowPositionForGlobalOffset(_offset);
    if( desired_wnd_pos == m_WorkingSet->GlobalOffset() )
        return false;

    if( [delegate_for_read
            respondsToSelector:@selector(hexModeView:requestsAsyncBackendWindowMovementAt:completion:)] ) {
        const uint64_t move_gen = ++m_AsyncWindowMoveGen;
        m_AsyncWindowMoveInFlight = true;
        m_AsyncWindowMoveDirection = 0;
        m_PendingAsyncScrollDeltaRows = 0;
        __weak NCViewerHexModeView *const weak_self = self;
        [delegate_for_read hexModeView:self
            requestsAsyncBackendWindowMovementAt:desired_wnd_pos
                                      completion:^(std::expected<void, nc::Error> _rc) {
                                        NCViewerHexModeView *const me = weak_self;
                                        if( me == nil || move_gen != me->m_AsyncWindowMoveGen )
                                            return;
                                        me->m_AsyncWindowMoveInFlight = false;
                                        me->m_AsyncWindowMoveDirection = 0;
                                        me->m_PendingAsyncScrollDeltaRows = 0;
                                        if( !_rc )
                                            return;
                                        [me rebuildWorkingSetAndFrame];
                                        if( const auto second_probe =
                                                me->m_Layout->FindRowToScrollWithGlobalOffset(_offset) ) {
                                            me->m_Layout->SetOffset({.row = *second_probe, .smooth = 0.});
                                            const bool requested_end =
                                                _offset == static_cast<int64_t>(me->m_Backend->FileSize());
                                            me->m_PinnedToEnd = _offset > 0 && [me isAtTheEnd] &&
                                                                (requested_end || ![me isAtTheBeginning]);
                                            me->m_HoverHit.reset();
                                        }
                                        [me scrollPositionDidChange];
                                      }];
        return true;
    }

    const auto old_frame = m_Frame;
    const bool restored = [self restoreByteAnchor:_offset smoothOffset:0.];
    if( restored ) {
        const bool requested_end = _offset == static_cast<int64_t>(m_Backend->FileSize());
        m_PinnedToEnd = _offset > 0 && [self isAtTheEnd] && (requested_end || ![self isAtTheBeginning]);
        m_HoverHit.reset();
    }
    if( restored || m_Frame != old_frame )
        [self scrollPositionDidChange];
    return restored;
}

- (void)verticalScrollDidChange
{
    // A scrollable EOF is sticky; a file that happens to fit is not. Preserve
    // an explicit End across no-op scrolls when the view is both top and bottom.
    if( ![self isAtTheEnd] )
        m_PinnedToEnd = false;
    else if( ![self isAtTheBeginning] )
        m_PinnedToEnd = true;
    [self scrollPositionDidChange];
}

- (void)scrollPositionDidChange
{
    m_Layout->ClampVerticalOffset();
    [self syncVerticalScrollerPosition];
    [self syncHorizontalScrollerPosition];
    [self updateInspector];
    [self setNeedsDisplay:true];

    if( self.delegate ) {
        const auto bytes_position = m_Layout->CalcGlobalOffset();
        const auto scroll_position = m_VerticalScroller.fraction;
        [self.delegate hexModeView:self
            didScrollAtGlobalBytePosition:bytes_position
                     withScrollerPosition:scroll_position];
    }
}

- (bool)canScrollUp
{
    return m_Layout->GetOffset().row > 0 || m_WorkingSet->GlobalOffset() > 0;
}

- (bool)isAtTheBeginning
{
    return ![self canScrollUp];
}

- (bool)canScrollDown
{
    return [self canMoveFileWindowDown] || m_Layout->GetOffset().row < m_Layout->MaxTopRow();
}

- (bool)isAtTheEnd
{
    return ![self canScrollDown];
}

- (bool)canMoveFileWindowUp
{
    return m_Backend->FilePos() > 0;
}

- (bool)canMoveFileWindowDown
{
    return m_Backend->FilePos() + m_Backend->RawSize() < m_Backend->FileSize();
}

- (bool)doMoveUpByOneLine
{
    auto scroll_offset = m_Layout->GetOffset();
    if( scroll_offset.row > 0 ) {
        scroll_offset.row--;
        m_Layout->SetOffset(scroll_offset);
        [self startAsyncWindowMoveForDirection:-1 forceAtBoundary:false initialDeltaRows:0];
        [self setNeedsDisplay:true];
        return true;
    }
    else if( [self canMoveFileWindowUp] ) {
        if( [self.delegate
                respondsToSelector:@selector(hexModeView:requestsAsyncBackendWindowMovementAt:completion:)] ) {
            const uint64_t prev_file_pos = m_Backend->FilePos();
            [self startAsyncWindowMoveForDirection:-1 forceAtBoundary:true initialDeltaRows:-1];
            return m_Backend->FilePos() != prev_file_pos;
        }

        const auto old_frame = m_Frame;
        const auto old_anchor_row_index = std::clamp(scroll_offset.row, 0, old_frame->NumberOfRows() - 1);
        const auto old_anchor_glob_offset =
            static_cast<long>(old_frame->RowAtIndex(old_anchor_row_index).BytesStart()) +
            old_frame->WorkingSet().GlobalOffset();
        const int64_t max_wnd_pos = (m_Backend->FileSize() > m_Backend->RawSize())
                                        ? static_cast<int64_t>(m_Backend->FileSize() - m_Backend->RawSize())
                                        : int64_t{0};
        const auto desired_window_offset =
            std::clamp(old_anchor_glob_offset - static_cast<int64_t>(m_Backend->RawSize()) +
                           (static_cast<int64_t>(m_Backend->RawSize()) / 4),
                       static_cast<int64_t>(0),
                       max_wnd_pos);

        const auto rc = [self.delegate hexModeView:self requestsSyncBackendWindowMovementAt:desired_window_offset];
        if( !rc )
            return false;

        [self rebuildWorkingSetAndFrame];

        auto new_offset =
            nc::viewer::HexModeLayout::FindEqualVerticalOffsetForRebuiltFrame(*old_frame, scroll_offset.row, *m_Frame);
        if( new_offset > 0 )
            new_offset--;

        m_Layout->SetOffset({.row = new_offset, .smooth = scroll_offset.smooth});
        [self setNeedsDisplay:true];
        return true;
    }
    return false;
}

- (bool)doMoveDownByOneLine
{
    auto scroll_offset = m_Layout->GetOffset();
    if( scroll_offset.row < m_Layout->MaxTopRow() ) {
        scroll_offset.row++;
        m_Layout->SetOffset(scroll_offset);
        [self startAsyncWindowMoveForDirection:+1 forceAtBoundary:false initialDeltaRows:0];
        [self setNeedsDisplay:true];
        return true;
    }
    else if( [self canMoveFileWindowDown] ) {
        if( [self.delegate
                respondsToSelector:@selector(hexModeView:requestsAsyncBackendWindowMovementAt:completion:)] ) {
            const uint64_t prev_file_pos = m_Backend->FilePos();
            [self startAsyncWindowMoveForDirection:+1 forceAtBoundary:true initialDeltaRows:+1];
            return m_Backend->FilePos() != prev_file_pos;
        }

        const auto old_frame = m_Frame;
        const auto old_anchor_row_index = std::clamp(scroll_offset.row, 0, old_frame->NumberOfRows() - 1);
        const auto old_anchor_glob_offset =
            static_cast<long>(old_frame->RowAtIndex(old_anchor_row_index).BytesStart()) +
            old_frame->WorkingSet().GlobalOffset();
        const auto raw_desired =
            std::max<int64_t>(old_anchor_glob_offset - (static_cast<int64_t>(m_Backend->RawSize()) / 4),
                              static_cast<int64_t>(m_Backend->FilePos()) + m_Frame->BytesPerRow());
        const int64_t max_wnd_pos = (m_Backend->FileSize() > m_Backend->RawSize())
                                        ? static_cast<int64_t>(m_Backend->FileSize() - m_Backend->RawSize())
                                        : int64_t{0};
        const auto desired_window_offset = std::clamp(raw_desired, static_cast<int64_t>(0), max_wnd_pos);

        if( desired_window_offset <= static_cast<int64_t>(m_Backend->FilePos()) )
            return false;

        const auto rc = [self.delegate hexModeView:self requestsSyncBackendWindowMovementAt:desired_window_offset];
        if( !rc )
            return false;

        [self rebuildWorkingSetAndFrame];

        auto new_offset =
            nc::viewer::HexModeLayout::FindEqualVerticalOffsetForRebuiltFrame(*old_frame, scroll_offset.row, *m_Frame);
        if( new_offset < m_Layout->MaxTopRow() )
            new_offset++;

        m_Layout->SetOffset({.row = new_offset, .smooth = scroll_offset.smooth});
        [self setNeedsDisplay:true];
        return true;
    }
    return false;
}

- (void)scrollWheelVertical:(double)_delta_y
{
    [self setNeedsDisplay:true];
    const auto delta_y = _delta_y;
    const double lh = m_FontInfo.LineHeight();
    if( delta_y > 0 ) {
        if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection > 0 )
            [self cancelInFlightAsyncWindowMove];
        double smooth_offset = m_Layout->GetOffset().smooth;
        if( [self canScrollUp] ) {
            smooth_offset -= delta_y;
            while( smooth_offset <= -lh ) {
                const auto did_move = [self doMoveUpByOneLine];
                if( !did_move ) {
                    if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection < 0 ) {
                        const int total_rows = static_cast<int>(std::floor(-smooth_offset / lh));
                        const int extra = total_rows - 1;
                        if( extra > 0 ) {
                            const int cap = std::max(1, m_Frame->NumberOfRows() / 2);
                            m_PendingAsyncScrollDeltaRows = std::max(-cap, m_PendingAsyncScrollDeltaRows - extra);
                        }
                        smooth_offset += static_cast<double>(total_rows) * lh;
                    }
                    break;
                }
                smooth_offset += lh;
            }
            smooth_offset = std::clamp(smooth_offset, -lh, 0.);
        }
        else {
            smooth_offset = std::max(smooth_offset - delta_y, 0.0);
        }
        m_Layout->SetOffset({.row = m_Layout->GetOffset().row, .smooth = smooth_offset});
    }
    if( delta_y < 0 ) {
        if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection < 0 )
            [self cancelInFlightAsyncWindowMove];
        double smooth_offset = m_Layout->GetOffset().smooth;
        if( [self canScrollDown] ) {
            smooth_offset -= delta_y;
            while( smooth_offset >= lh ) {
                const auto did_move = [self doMoveDownByOneLine];
                if( !did_move ) {
                    if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection > 0 ) {
                        const int total_rows = static_cast<int>(std::floor(smooth_offset / lh));
                        const int extra = total_rows - 1;
                        if( extra > 0 ) {
                            const int cap = std::max(1, m_Frame->NumberOfRows() / 2);
                            m_PendingAsyncScrollDeltaRows = std::min(cap, m_PendingAsyncScrollDeltaRows + extra);
                        }
                        smooth_offset -= static_cast<double>(total_rows) * lh;
                    }
                    break;
                }
                smooth_offset -= lh;
            }
            smooth_offset = std::clamp(smooth_offset, 0., lh);
        }
        else {
            smooth_offset = std::clamp(smooth_offset - delta_y, -lh, 0.);
        }
        m_Layout->SetOffset({.row = m_Layout->GetOffset().row, .smooth = smooth_offset});
    }
}

- (void)scrollWheelHorizontal:(double)_delta_x
{
    if( m_Layout->MaxHorizontalOffset() <= 0. )
        return;
    m_Layout->SetHorizontalOffset(m_Layout->HorizontalOffset() - _delta_x);
    [self setNeedsDisplay:true];
}

- (void)scrollWheel:(NSEvent *)_event
{
    const auto delta_y =
        _event.hasPreciseScrollingDeltas ? _event.scrollingDeltaY : _event.scrollingDeltaY * m_FontInfo.LineHeight();
    const auto delta_x = _event.hasPreciseScrollingDeltas ? _event.scrollingDeltaX
                                                          : _event.scrollingDeltaX * m_FontInfo.MonospaceWidth() * 3.;
    if( delta_y == 0. && delta_x == 0. )
        return;

    m_HoverHit.reset();
    if( std::abs(delta_y) >= std::abs(delta_x) ) {
        [self scrollWheelVertical:delta_y];
        [self verticalScrollDidChange];
        if( !m_VerticalScroller.isHidden )
            [m_VerticalScroller flashScroller];
    }
    else {
        [self scrollWheelHorizontal:delta_x];
        [self scrollPositionDidChange];
        if( !m_HorizontalScroller.isHidden )
            [m_HorizontalScroller flashScroller];
    }
}

- (void)mouseMoved:(NSEvent *)_event
{
    const auto coords = [self convertPoint:_event.locationInWindow fromView:nil];
    const auto hit = m_Layout->HitTestByte(coords);
    if( hit == m_HoverHit )
        return;
    m_HoverHit = hit;
    [self updateInspector];
    [self setNeedsDisplay:true];
}

- (void)mouseExited:(NSEvent *) [[maybe_unused]] _event
{
    if( !m_HoverHit )
        return;
    m_HoverHit.reset();
    [self updateInspector];
    [self setNeedsDisplay:true];
}

- (void)keyDown:(NSEvent *)event
{
    if( event.charactersIgnoringModifiers.length != 1 ) {
        [super keyDown:event];
        return;
    }
    switch( [event.charactersIgnoringModifiers characterAtIndex:0] ) {
        case NSHomeFunctionKey:
            [self scrollToGlobalBytesOffset:int64_t(0)];
            break;
        case NSEndFunctionKey:
            [self scrollToGlobalBytesOffset:int64_t(m_Backend->FileSize())];
            break;
        default:
            [super keyDown:event];
            return;
    }
}

- (void)mouseDown:(NSEvent *)_event
{
    const auto coords = [self convertPoint:_event.locationInWindow fromView:nil];
    if( !CGRectContainsPoint(m_Layout->BodyRect(), coords) )
        return;

    if( _event.clickCount == 2 ) {
        [self handleDoubleClickAtPoint:coords];
        return;
    }
    [self handleSelectionWithMouseDragging:_event];
}

- (void)handleDoubleClickAtPoint:(CGPoint)_coords
{
    if( !self.delegate )
        return;
    const auto hit = m_Layout->HitTestByte(_coords);
    if( !hit )
        return;

    if( !hit->in_snippet ) {
        m_SelectionOrigin = nc::viewer::HexSelectionOrigin::Hex;
        const auto global = CFRangeMake(m_WorkingSet->GlobalOffset() + hit->local_byte_index, 1);
        [self.delegate hexModeView:self setSelection:global];
    }
    else if( hit->local_char_index >= 0 && hit->local_char_index < m_WorkingSet->Length() ) {
        m_SelectionOrigin = nc::viewer::HexSelectionOrigin::Snippet;
        const auto [start, end] =
            nc::viewer::FindSnippetWordRange(m_WorkingSet->Characters(), m_WorkingSet->Length(), hit->local_char_index);
        if( end > start ) {
            const long g0 = m_WorkingSet->ToGlobalByteOffset(start);
            const long g1 = m_WorkingSet->ToGlobalByteOffset(end);
            [self.delegate hexModeView:self setSelection:CFRangeMake(g0, g1 - g0)];
        }
    }
}

- (bool)shouldDoDraggingSelectionInColumns:(NSEvent *)_event
{
    const auto coords = [self convertPoint:_event.locationInWindow fromView:nil];
    const auto hit_part = m_Layout->HitTest(coords.x);
    if( hit_part == nc::viewer::HexModeLayout::HitPart::Columns ||
        hit_part == nc::viewer::HexModeLayout::HitPart::AddressColumsGap ) {
        return true;
    }
    if( hit_part == nc::viewer::HexModeLayout::HitPart::ColumnsSnippetGap ) {
        const auto offsets = m_Layout->CalcHorizontalOffsets();
        if( offsets.snippet - coords.x > m_Layout->GetGaps().columns_snippet_gap / 2. )
            return true;
    }
    return false;
}

- (bool)shouldDoDraggingSelectionInSnippet:(NSEvent *)_event
{
    const auto coords = [self convertPoint:_event.locationInWindow fromView:nil];
    const auto hit_part = m_Layout->HitTest(coords.x);
    if( hit_part == nc::viewer::HexModeLayout::HitPart::Snippet )
        return true;

    if( hit_part == nc::viewer::HexModeLayout::HitPart::ColumnsSnippetGap ) {
        const auto offsets = m_Layout->CalcHorizontalOffsets();
        if( offsets.snippet - coords.x < m_Layout->GetGaps().columns_snippet_gap / 2. )
            return true;
    }
    return false;
}

- (void)handleSelectionWithMouseDragging:(NSEvent *)_event
{
    const auto event_mask = NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp;
    const auto modifying_existing_selection = bool(_event.modifierFlags & NSEventModifierFlagShift);
    const auto first_down_view_coords = [self convertPoint:_event.locationInWindow fromView:nil];
    if( [self shouldDoDraggingSelectionInColumns:_event] ) {
        m_SelectionOrigin = nc::viewer::HexSelectionOrigin::Hex;
        const auto first_ind = m_Layout->ByteOffsetFromColumnHit(first_down_view_coords);
        const auto original_selection = [self localBytesSelection];
        for( auto event = _event; event && event.type != NSEventTypeLeftMouseUp;
             event = [self.window nextEventMatchingMask:event_mask] ) {
            const auto curr_view_coords = [self convertPoint:event.locationInWindow fromView:nil];
            const auto curr_ind = m_Layout->ByteOffsetFromColumnHit(curr_view_coords);
            const auto selection = nc::viewer::HexModeLayout::MergeSelection(
                original_selection, modifying_existing_selection, first_ind, curr_ind);
            if( selection.first != selection.second ) {
                const auto global =
                    CFRangeMake(selection.first + m_WorkingSet->GlobalOffset(), selection.second - selection.first);
                [self.delegate hexModeView:self setSelection:global];
            }
            else
                [self.delegate hexModeView:self setSelection:CFRangeMake(-1, 0)];
        }
    }
    else if( [self shouldDoDraggingSelectionInSnippet:_event] ) {
        m_SelectionOrigin = nc::viewer::HexSelectionOrigin::Snippet;
        const auto first_ind = m_Layout->CharOffsetFromSnippetHit(first_down_view_coords);
        const auto original_selection = [self localCharsSelection];
        for( auto event = _event; event && event.type != NSEventTypeLeftMouseUp;
             event = [self.window nextEventMatchingMask:event_mask] ) {
            const auto curr_view_coords = [self convertPoint:event.locationInWindow fromView:nil];
            const auto curr_ind = m_Layout->CharOffsetFromSnippetHit(curr_view_coords);
            const auto selection = nc::viewer::HexModeLayout::MergeSelection(
                original_selection, modifying_existing_selection, first_ind, curr_ind);
            if( selection.first != selection.second ) {
                const auto global = CFRangeMake(m_WorkingSet->ToGlobalByteOffset(selection.first),
                                                m_WorkingSet->ToGlobalByteOffset(selection.second) -
                                                    m_WorkingSet->ToGlobalByteOffset(selection.first));
                [self.delegate hexModeView:self setSelection:global];
            }
            else
                [self.delegate hexModeView:self setSelection:CFRangeMake(-1, 0)];
        }
    }
}

- (CFRange)globalBytesSelection
{
    return self.delegate ? [self.delegate hexModeViewProvideSelection:self] : CFRangeMake(kCFNotFound, 0);
}

- (CFRange)localBytesSelection
{
    return m_WorkingSet->ToLocalBytesRange([self globalBytesSelection]);
}

- (CFRange)localCharsSelection
{
    const auto bytes = [self localBytesSelection];
    if( nc::base::CFRangeEmpty(bytes) )
        return {.location = -1, .length = 0};

    const auto first = m_WorkingSet->ToLocalCharIndex(static_cast<int>(bytes.location));
    const auto last = m_WorkingSet->ToLocalCharIndex(static_cast<int>(nc::base::CFRangeMax(bytes)));
    return CFRangeMake(first, last - first);
}

- (CFRange)residentLocalRangeForGlobalRange:(CFRange)_range
{
    const auto window_start = m_WorkingSet->GlobalOffset();
    if( _range.location < window_start || _range.length <= 0 )
        return CFRangeMake(kCFNotFound, 0);
    const auto start = _range.location - window_start;
    const auto size = m_WorkingSet->BytesLength();
    if( start >= size || _range.length > size - start )
        return CFRangeMake(kCFNotFound, 0);
    return CFRangeMake(start, _range.length);
}

- (std::span<const std::byte>)bytesSpanForLocalRange:(CFRange)_local_range
{
    if( !m_Backend || _local_range.location < 0 || _local_range.length <= 0 )
        return {};
    return {reinterpret_cast<const std::byte *>(m_Backend->Raw()) + _local_range.location,
            static_cast<size_t>(_local_range.length)};
}

- (void)copyDecodedTextInLocalRange:(CFRange)_range
{
    if( _range.location < 0 || _range.length <= 0 || !m_Backend )
        return;
    const int first = m_WorkingSet->ToLocalCharIndex(static_cast<int>(_range.location));
    const int last = m_WorkingSet->ToLocalCharIndex(static_cast<int>(_range.location + _range.length));
    if( first >= 0 && last > first && last <= static_cast<int>(m_Backend->UniCharsSize()) ) {
        NSString *const str = [[NSString alloc] initWithCharacters:m_Backend->UniChars() + first
                                                            length:static_cast<NSUInteger>(last - first)];
        nc::viewer::CopyStringToPasteboard(str);
    }
}

- (void)copy:(id) [[maybe_unused]] _sender
{
    const auto selection = [self globalBytesSelection];
    const auto local_bytes = [self residentLocalRangeForGlobalRange:selection];
    if( local_bytes.length == 0 ) {
        if( selection.length > 0 )
            NSBeep();
        return;
    }

    if( m_SelectionOrigin == nc::viewer::HexSelectionOrigin::Hex ) {
        const auto bytes = [self bytesSpanForLocalRange:local_bytes];
        if( !bytes.empty() )
            nc::viewer::CopyStringToPasteboard([NSString stringWithUTF8StdString:nc::viewer::FormatBytesAsHex(bytes)]);
    }
    else {
        [self copyDecodedTextInLocalRange:local_bytes];
    }
}

- (BOOL)validateUserInterfaceItem:(id<NSValidatedUserInterfaceItem>)_item
{
    if( _item.action == @selector(copy:) )
        return [self residentLocalRangeForGlobalRange:[self globalBytesSelection]].length > 0;
    return [self respondsToSelector:_item.action];
}

- (void)addCopyItemsToMenu:(NSMenu *)_menu forGlobalRange:(CFRange)_range
{
    const bool enabled = [self residentLocalRangeForGlobalRange:_range].length > 0;
    // Store global offsets so actions can recheck residency even if the read window moves.
    NSValue *const range_val = enabled ? [NSValue valueWithRange:NSMakeRange(static_cast<NSUInteger>(_range.location),
                                                                             static_cast<NSUInteger>(_range.length))]
                                       : nil;
    const auto add_item = [&](NSString *title, SEL action) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
        item.target = self;
        item.enabled = enabled;
        item.representedObject = range_val;
        [_menu addItem:item];
    };

    using namespace nc::viewer::localizable;
    add_item(HexMenuCopyHexTitle(), @selector(onContextCopyHex:));
    add_item(HexMenuCopyCompactHexTitle(), @selector(onContextCopyCompactHex:));
    add_item(HexMenuCopyTextTitle(), @selector(onContextCopyText:));
    add_item(HexMenuCopyCArrayTitle(), @selector(onContextCopyCArray:));
    add_item(HexMenuCopyOffsetTitle(), @selector(onContextCopyOffset:));
}

- (NSMenu *)menuForEvent:(NSEvent *)_event
{
    const auto coords = [self convertPoint:_event.locationInWindow fromView:nil];
    if( coords.y >= CGRectGetMaxY(m_Layout->BodyRect()) )
        return nil;

    const auto selection = [self globalBytesSelection];
    const auto hit = m_Layout->HitTestByte(coords);
    const auto clicked_range =
        hit ? CFRangeMake(m_WorkingSet->GlobalOffset() + hit->local_byte_index, 1) : CFRangeMake(kCFNotFound, 0);
    NSMenu *const menu = [[NSMenu alloc] init];
    menu.autoenablesItems = false;
    [self addCopyItemsToMenu:menu forGlobalRange:selection.length > 0 ? selection : clicked_range];

    if( selection.length > 0 && [self residentLocalRangeForGlobalRange:selection].length == 0 ) {
        NSMenuItem *const reason =
            [[NSMenuItem alloc] initWithTitle:nc::viewer::localizable::HexMenuSelectionNotLoadedTitle()
                                       action:nullptr
                                keyEquivalent:@""];
        reason.enabled = false;
        [menu addItem:reason];
        if( hit ) {
            NSMenuItem *const clicked =
                [[NSMenuItem alloc] initWithTitle:nc::viewer::localizable::HexMenuCopyClickedByteTitle()
                                           action:nullptr
                                    keyEquivalent:@""];
            NSMenu *const submenu = [[NSMenu alloc] init];
            submenu.autoenablesItems = false;
            [self addCopyItemsToMenu:submenu forGlobalRange:clicked_range];
            clicked.submenu = submenu;
            [menu addItem:clicked];
        }
    }

    [menu addItem:NSMenuItem.separatorItem];

    NSMenu *const bpr_submenu = [[NSMenu alloc] init];
    const auto add_bpr = [&](NSString *title, nc::viewer::HexBytesPerRowMode mode) {
        NSMenuItem *const item = [[NSMenuItem alloc] initWithTitle:title
                                                            action:@selector(onContextSelectBytesPerRow:)
                                                     keyEquivalent:@""];
        item.target = self;
        item.tag = static_cast<NSInteger>(mode);
        item.state = (m_BytesPerRowMode == mode) ? NSControlStateValueOn : NSControlStateValueOff;
        [bpr_submenu addItem:item];
    };
    add_bpr(nc::viewer::localizable::HexFooterAutoTitle(), nc::viewer::HexBytesPerRowMode::Auto);
    add_bpr(nc::viewer::localizable::HexMenuBytes8Title(), nc::viewer::HexBytesPerRowMode::Bytes8);
    add_bpr(nc::viewer::localizable::HexMenuBytes16Title(), nc::viewer::HexBytesPerRowMode::Bytes16);
    add_bpr(nc::viewer::localizable::HexMenuBytes32Title(), nc::viewer::HexBytesPerRowMode::Bytes32);

    NSMenuItem *const bpr_parent = [[NSMenuItem alloc] initWithTitle:nc::viewer::localizable::HexMenuBytesPerRowTitle()
                                                              action:nullptr
                                                       keyEquivalent:@""];
    bpr_parent.submenu = bpr_submenu;
    [menu addItem:bpr_parent];

    NSMenuItem *const insp_item = [[NSMenuItem alloc] initWithTitle:nc::viewer::localizable::HexMenuInspectorTitle()
                                                             action:@selector(onContextToggleInspector:)
                                                      keyEquivalent:@""];
    insp_item.target = self;
    insp_item.state = m_InspectorVisible ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:insp_item];

    return menu;
}

- (CFRange)localRangeFromSender:(id)_sender
{
    if( auto *item = nc::objc_cast<NSMenuItem>(_sender) ) {
        if( auto *val = nc::objc_cast<NSValue>(item.representedObject) ) {
            const NSRange r = val.rangeValue;
            return [self residentLocalRangeForGlobalRange:CFRangeMake(static_cast<CFIndex>(r.location),
                                                                      static_cast<CFIndex>(r.length))];
        }
    }
    return CFRangeMake(kCFNotFound, 0);
}

- (void)onContextCopyHex:(id)_sender
{
    const auto bytes = [self bytesSpanForLocalRange:[self localRangeFromSender:_sender]];
    if( !bytes.empty() )
        nc::viewer::CopyStringToPasteboard([NSString stringWithUTF8StdString:nc::viewer::FormatBytesAsHex(bytes)]);
}

- (void)onContextCopyCompactHex:(id)_sender
{
    const auto bytes = [self bytesSpanForLocalRange:[self localRangeFromSender:_sender]];
    if( !bytes.empty() )
        nc::viewer::CopyStringToPasteboard(
            [NSString stringWithUTF8StdString:nc::viewer::FormatBytesAsCompactHex(bytes)]);
}

- (void)onContextCopyText:(id)_sender
{
    [self copyDecodedTextInLocalRange:[self localRangeFromSender:_sender]];
}

- (void)onContextCopyCArray:(id)_sender
{
    const auto bytes = [self bytesSpanForLocalRange:[self localRangeFromSender:_sender]];
    if( !bytes.empty() )
        nc::viewer::CopyStringToPasteboard([NSString stringWithUTF8StdString:nc::viewer::FormatBytesAsCArray(bytes)]);
}

- (void)onContextCopyOffset:(id)_sender
{
    const auto local = [self localRangeFromSender:_sender];
    if( local.length > 0 ) {
        const auto offset = m_WorkingSet->GlobalOffset() + local.location;
        nc::viewer::CopyStringToPasteboard([NSString stringWithUTF8StdString:nc::viewer::FormatOffsetHex(offset)]);
    }
}

- (void)onContextSelectBytesPerRow:(id)_sender
{
    if( auto *item = nc::objc_cast<NSMenuItem>(_sender) ) {
        const auto mode = static_cast<nc::viewer::HexBytesPerRowMode>(item.tag);
        self.bytesPerRowMode = mode;
        if( [self.delegate respondsToSelector:@selector(hexModeView:didChangeBytesPerRowMode:)] )
            [self.delegate hexModeView:self didChangeBytesPerRowMode:mode];
    }
}

- (void)onContextToggleInspector:(id) [[maybe_unused]] _sender
{
    const bool next = !self.inspectorVisible;
    self.inspectorVisible = next;
    if( [self.delegate respondsToSelector:@selector(hexModeView:didChangeInspectorVisible:)] )
        [self.delegate hexModeView:self didChangeInspectorVisible:next];
}

- (void)selectionHasChanged
{
    [self updateInspector];
    [self setNeedsDisplay:true];
}

- (void)setSearchHighlightRanges:(const std::vector<CFRange> &)_ranges
{
    m_SearchHighlightRanges = _ranges;
    [self setNeedsDisplay:true];
}

- (void)themeHasChanged
{
    m_FontInfo = nc::utility::FontGeometryInfo{(__bridge CTFontRef)m_Theme->Font()};
    [self performWithEffectiveAppearance:^{
      self->m_Palette = nc::viewer::BuildHexPalette(*self->m_Theme);
      self->m_IsOpaque =
          self->m_Palette.background != nil && CGColorGetAlpha(self->m_Palette.background.CGColor) >= 1.0;
      [self rebuildGlyphAtlasAndRuler];
      self->m_ResolvedAppearance = self.effectiveAppearance;
      self->m_VerticalScroller.backdropColor = self->m_Theme->ViewerBackgroundColor();
      self->m_HorizontalScroller.backdropColor = self->m_Theme->ViewerBackgroundColor();
      [self->m_InspectorView updatePalette:self->m_Palette];

      [self relayoutRebuildingFrame:true];
    }];
}

@end
