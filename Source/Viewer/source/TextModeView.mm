// Copyright (C) 2019-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "TextModeView.h"
#include "MonospaceGlyphAtlas.h"
#include "TextProcessing.h"
#include "TextModeIndexedTextLine.h"
#include "TextModeWorkingSet.h"
#include "TextModeWorkingSetHighlighting.h"
#include "TextModeFrame.h"
#include "Highlighting/SettingsStorage.h"
#include <Base/CFPtr.h>
#include <CUI/OverlayScrollView.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <iostream>
#include <utility>

namespace nc::viewer {

static const auto g_TextModeTabSpaces = 4;
static const auto g_TextModeWrappingWidth = 10000.;
static const auto g_TextModeTopInset = 4.;
static const auto g_TextModeLeftInset = 4.;
static const auto g_TextModeRightInset = 10.;
static const auto g_TextModeSyncHighlightingThreshold = std::chrono::milliseconds{0};

struct TextModeScrollPosition {
    double position = 0.;
    double proportion = 0.;
};

static int FindEqualVerticalOffsetForRebuiltFrame(const TextModeFrame &old_frame,
                                                  int old_vertical_offset,
                                                  const TextModeFrame &new_frame);

static TextModeScrollPosition CalculateScrollPosition(const TextModeFrame &_frame,
                                                      const DataBackend &_backend,
                                                      NSSize _view_size,
                                                      int _vertical_line_offset,
                                                      double _vertical_px_offset);

static int64_t CalculateGlobalBytesOffsetFromScrollPosition(const TextModeFrame &_frame,
                                                            const DataBackend &_backend,
                                                            NSSize _view_size,
                                                            int _vertical_line_offset,
                                                            double _scroll_knob_position);

static std::optional<int> FindVerticalLineToScrollToBytesOffsetWithFrame(const TextModeFrame &_frame,
                                                                         const DataBackend &_backend,
                                                                         NSSize _view_size,
                                                                         int64_t _global_offset);

static double CalculateVerticalPxPositionFromScrollPosition(const nc::viewer::TextModeFrame &_frame,
                                                            NSSize _view_size,
                                                            double _scroll_knob_position);

} // namespace nc::viewer

@implementation NCViewerTextModeView {
    std::shared_ptr<const nc::viewer::DataBackend> m_Backend;
    const nc::viewer::Theme *m_Theme;
    nc::viewer::hl::SettingsStorage *m_HighlightingSettings;
    std::shared_ptr<const nc::viewer::TextModeWorkingSet> m_WorkingSet;
    std::shared_ptr<nc::viewer::TextModeWorkingSetHighlighting> m_WorkingSetHighlighting;
    std::shared_ptr<nc::viewer::TextModeFrame> m_Frame;
    std::string m_Language;
    std::vector<CFRange> m_SearchHighlightRanges;
    std::vector<CFRange> m_VisibleLocalHighlights;
    nc::base::CFPtr<CGColorRef> m_SecondaryHighlightColor;
    bool m_LineWrap;
    bool m_EnableSyntaxHighlighting;
    nc::utility::FontGeometryInfo m_FontInfo;
    nc::viewer::MonospaceGlyphAtlas m_GlyphAtlas;
    std::array<nc::viewer::MonospaceGlyphBatch, nc::viewer::hl::kStyleCount> m_StyleBatches;
    std::vector<std::pair<nc::base::CFPtr<CTLineRef>, double>> m_FallbackLines;
    NSAppearance *m_ResolvedAppearance;

    int m_VerticalLineOffset;    // offset in lines number within existing text lines in Frame
    int m_HorizontalCharsOffset; // horizontal offset/scroll in monowidth chars
    CGPoint m_PxOffset;          // smooth offset in pixels
    uint64_t m_AsyncWindowMoveGen;
    bool m_AsyncWindowMoveInFlight;
    int m_AsyncWindowMoveDirection;
    int m_PendingAsyncScrollDeltaRows;

    NCFloatingScrollbar *m_VerticalScroller;
    NCFloatingScrollbar *m_HorizontalScroller;
}

@synthesize delegate;

- (instancetype _Nonnull)initWithFrame:(NSRect)_frame
                               backend:(std::shared_ptr<const nc::viewer::DataBackend>)_backend
                                 theme:(const nc::viewer::Theme &)_theme
                  highlightingSettings:(nc::viewer::hl::SettingsStorage &)_hl_settings
                    enableHighlighting:(bool)_highlighting_enabled
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        self.clipsToBounds = true;
        m_Backend = _backend;
        m_Theme = &_theme;
        m_HighlightingSettings = &_hl_settings;
        m_WorkingSet = nc::viewer::MakeEmptyWorkingSet();
        m_LineWrap = true;
        m_FontInfo = nc::utility::FontGeometryInfo{(__bridge CTFontRef)m_Theme->Font()};
        m_GlyphAtlas = nc::viewer::MonospaceGlyphAtlas::Build((__bridge CTFontRef)m_Theme->Font(), m_FontInfo);
        m_VerticalLineOffset = 0;
        m_HorizontalCharsOffset = 0;
        m_PxOffset = CGPointMake(0., 0.);
        m_AsyncWindowMoveGen = 0;
        m_AsyncWindowMoveInFlight = false;
        m_AsyncWindowMoveDirection = 0;
        m_PendingAsyncScrollDeltaRows = 0;
        m_EnableSyntaxHighlighting = _highlighting_enabled;
        [self performWithEffectiveAppearance:^{
          self->m_SecondaryHighlightColor =
              nc::base::CFPtr<CGColorRef>{[NSColor.findHighlightColor colorWithAlphaComponent:0.28].CGColor};
          self->m_ResolvedAppearance = self.effectiveAppearance;
        }];

        m_VerticalScroller = [[NCFloatingScrollbar alloc] initWithHorizontal:false];
        m_VerticalScroller.translatesAutoresizingMaskIntoConstraints = false;
        m_VerticalScroller.backdropColor = m_Theme->ViewerBackgroundColor();
        __weak NCViewerTextModeView *const weak_self = self;
        m_VerticalScroller.onScrollToFraction = ^(CGFloat _fraction) {
          if( NCViewerTextModeView *const strong_self = weak_self )
              [strong_self scrollToVerticalFraction:_fraction];
        };
        [self addSubview:m_VerticalScroller];

        m_HorizontalScroller = [[NCFloatingScrollbar alloc] initWithHorizontal:true];
        m_HorizontalScroller.translatesAutoresizingMaskIntoConstraints = false;
        m_HorizontalScroller.backdropColor = m_Theme->ViewerBackgroundColor();
        m_HorizontalScroller.onScrollToFraction = ^(CGFloat _fraction) {
          if( NCViewerTextModeView *const strong_self = weak_self )
              [strong_self scrollToHorizontalFraction:_fraction];
        };
        [self addSubview:m_HorizontalScroller];

        NSDictionary *views = NSDictionaryOfVariableBindings(m_VerticalScroller, m_HorizontalScroller);
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"[m_VerticalScroller(15)]-(0)-|"
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|-(0)-[m_VerticalScroller]-(0)-|"
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(0)-[m_HorizontalScroller]-(15)-|"
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:[m_HorizontalScroller(15)]-(0)-|"
                                                                     options:0
                                                                     metrics:nil
                                                                       views:views]];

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
    if( m_WorkingSetHighlighting ) {
        m_WorkingSetHighlighting->Cancel();
        m_WorkingSetHighlighting.reset();
    }
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (BOOL)isFlipped
{
    return true;
}

- (BOOL)acceptsFirstResponder
{
    return true;
}

- (const nc::viewer::TextModeWorkingSet &)workingSet
{
    assert(m_WorkingSet);
    return *m_WorkingSet;
}

- (const nc::viewer::TextModeFrame &)textFrame
{
    assert(m_Frame);
    return *m_Frame;
}

- (void)backendContentHasChanged
{
    [self cancelInFlightAsyncWindowMove];
    [self rebuildWorkingSetAndHighlightingAndFrame];
}

- (void)attachToNewBackend:(std::shared_ptr<const nc::viewer::DataBackend>)_backend
{
    ++m_AsyncWindowMoveGen;
    m_AsyncWindowMoveInFlight = false;
    m_AsyncWindowMoveDirection = 0;
    m_PendingAsyncScrollDeltaRows = 0;
    m_Backend = _backend;
    [self rebuildWorkingSetAndHighlightingAndFrame];
}

- (void)rebuildWorkingSetAndHighlightingAndFrame
{
    [self rebuildWorkingSetAndHighlightingAndFrameNotify:true];
}

- (void)rebuildWorkingSetAndHighlightingAndFrameNotify:(bool)_notify
{
    m_WorkingSet = BuildWorkingSetForBackendState(*m_Backend);
    [self rebuildHighlightingAndFrameNotify:_notify];
}

- (void)rebuildHighlightingAndFrame
{
    [self rebuildHighlightingAndFrameNotify:true];
}

- (void)rebuildHighlightingAndFrameNotify:(bool)_notify
{
    using namespace nc::viewer;
    if( m_WorkingSetHighlighting ) {
        m_WorkingSetHighlighting->Cancel();
        m_WorkingSetHighlighting.reset();
    }
    if( m_EnableSyntaxHighlighting && !m_Language.empty() ) {
        if( const std::shared_ptr<const std::string> settings = m_HighlightingSettings->Settings(m_Language) ) {
            m_WorkingSetHighlighting =
                std::make_shared<nc::viewer::TextModeWorkingSetHighlighting>(m_WorkingSet, settings);
            __weak NCViewerTextModeView *weak_self = self;
            m_WorkingSetHighlighting->Highlight(
                g_TextModeSyncHighlightingThreshold,
                [weak_self](std::shared_ptr<const nc::viewer::TextModeWorkingSetHighlighting> _hl) {
                    NCViewerTextModeView *const strong_self = weak_self;
                    if( !strong_self || _hl != strong_self->m_WorkingSetHighlighting )
                        return;
                    [strong_self highlightingHasChanged];
                });
        }
    }

    m_Frame = [self buildLayout];
    if( _notify ) {
        [self setNeedsDisplay:true];
        [self scrollPositionDidChange];
    }
}

- (NSSize)contentsSize
{
    using namespace nc::viewer;
    auto width = self.bounds.size.width - g_TextModeLeftInset - g_TextModeRightInset;
    auto height = self.bounds.size.height;

    return NSMakeSize(width, height);
}

- (double)wrappingWidth
{
    using namespace nc::viewer;
    return m_LineWrap ? self.contentsSize.width : g_TextModeWrappingWidth;
}

- (void)performWithEffectiveAppearance:(void (^_Nonnull)(void))_block
{
    NSAppearance *const appearance = self.effectiveAppearance ?: NSAppearance.currentDrawingAppearance;
    if( appearance != nil )
        [appearance performAsCurrentDrawingAppearance:_block];
    else
        _block();
}

- (std::array<nc::base::CFPtr<CGColorRef>, nc::viewer::hl::kStyleCount>)themeForegroundColors
{
    using S = nc::viewer::hl::Style;
    __block std::array<nc::base::CFPtr<CGColorRef>, nc::viewer::hl::kStyleCount> colors{};
    [self performWithEffectiveAppearance:^{
      colors[std::to_underlying(S::Default)] = nc::base::CFPtr<CGColorRef>{self->m_Theme->TextColor().CGColor};
      colors[std::to_underlying(S::Comment)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxCommentColor().CGColor};
      colors[std::to_underlying(S::Preprocessor)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxPreprocessorColor().CGColor};
      colors[std::to_underlying(S::Keyword)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxKeywordColor().CGColor};
      colors[std::to_underlying(S::Operator)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxOperatorColor().CGColor};
      colors[std::to_underlying(S::Identifier)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxIdentifierColor().CGColor};
      colors[std::to_underlying(S::Number)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxNumberColor().CGColor};
      colors[std::to_underlying(S::String)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxStringColor().CGColor};
      colors[std::to_underlying(S::Type)] = nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxTypeColor().CGColor};
      colors[std::to_underlying(S::Function)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxFunctionColor().CGColor};
      colors[std::to_underlying(S::Property)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxPropertyColor().CGColor};
      colors[std::to_underlying(S::Constant)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxConstantColor().CGColor};
      colors[std::to_underlying(S::Escape)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxEscapeColor().CGColor};
      colors[std::to_underlying(S::Punctuation)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxPunctuationColor().CGColor};
      colors[std::to_underlying(S::Tag)] = nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxTagColor().CGColor};
      colors[std::to_underlying(S::Attribute)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxAttributeColor().CGColor};
      colors[std::to_underlying(S::DiffAdd)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxDiffAddColor().CGColor};
      colors[std::to_underlying(S::DiffDelete)] =
          nc::base::CFPtr<CGColorRef>{self->m_Theme->TextSyntaxDiffDeleteColor().CGColor};
    }];
    return colors;
}

- (std::shared_ptr<nc::viewer::TextModeFrame>)buildLayout
{
    using namespace nc::viewer;
    const auto wrapping_width = [self wrappingWidth];
    __block std::shared_ptr<nc::viewer::TextModeFrame> frame;
    [self performWithEffectiveAppearance:^{
      const auto colors = [self themeForegroundColors];
      nc::viewer::TextModeFrame::Source source;
      source.wrapping_width = wrapping_width;
      source.font = (__bridge CTFontRef)self->m_Theme->Font();
      source.font_info = self->m_FontInfo;
      for( size_t i = 0; i < source.foreground_colors.size(); ++i )
          source.foreground_colors[i] = colors[i].get();
      source.tab_spaces = g_TextModeTabSpaces;
      source.working_set = self->m_WorkingSet;
      source.working_set_highlighting = self->m_WorkingSetHighlighting;
      frame = std::make_shared<nc::viewer::TextModeFrame>(source);
    }];
    return frame;
}

/**
 * Returns local view coordinates of the left-top corner of text.
 * Does move on both vertical and horizontal movement.
 */
- (CGPoint)textOrigin
{
    using namespace nc::viewer;
    const auto origin = CGPointMake(g_TextModeLeftInset, g_TextModeTopInset);
    const auto vertical_shift = (m_VerticalLineOffset * m_FontInfo.LineHeight()) + m_PxOffset.y;
    const auto horizontal_shift = (m_HorizontalCharsOffset * m_FontInfo.PreciseMonospaceWidth()) + m_PxOffset.x;
    return CGPointMake(origin.x - horizontal_shift, origin.y - vertical_shift);
}

/**
 * Returns a number of lines which could be fitted into the view.
 * This is a floor estimation, i.e. number of fully fitting lines.
 */
- (int)numberOfLinesFittingInView
{
    const auto vertical_lines = static_cast<int>(std::floor(self.contentsSize.height / m_FontInfo.LineHeight()));
    return vertical_lines;
}

- (CFRange)localSelection
{
    if( self.delegate == nil )
        return CFRangeMake(kCFNotFound, 0);

    const auto global_byte_selection = [self.delegate textModeViewProvideSelection:self];
    const auto &ws = m_Frame->WorkingSet();
    const auto local_byte_selection = ws.ToLocalBytesRange(global_byte_selection);
    const auto head = ws.ToLocalCharIndex(int(local_byte_selection.location));
    if( head < 0 )
        return CFRangeMake(kCFNotFound, 0);
    const auto tail = ws.ToLocalCharIndex(int(local_byte_selection.location + local_byte_selection.length));
    if( tail < 0 )
        return CFRangeMake(kCFNotFound, 0);

    return CFRangeMake(head, tail - head);
}

- (void)drawRect:(NSRect)_dirty_rect
{
    const auto context = NSGraphicsContext.currentContext.CGContext;

    CGContextSetFillColorWithColor(context, m_Theme->ViewerBackgroundColor().CGColor);
    CGContextFillRect(context, NSRectToCGRect(self.bounds));
    const CGAffineTransform transform = CGAffineTransformMake(1., 0., 0., -1., 0., 0.);
    CGContextSetTextMatrix(context, transform);
    CGContextSetTextDrawingMode(context, kCGTextFill);
    CGContextSetShouldSmoothFonts(context, true);
    CGContextSetShouldAntialias(context, true);

    const auto view_width = self.bounds.size.width;
    const auto origin = [self textOrigin];
    const double line_height = m_FontInfo.LineHeight();

    const auto lines_per_screen = static_cast<int>(std::ceil(self.bounds.size.height / line_height));

    // both lines_start and lines_end are _not_ clamped regarding real Frame data!
    const int lines_start = static_cast<int>(std::floor((0. - origin.y) / line_height));

    // +1 to ensure that selection of a following line is also visible
    const int lines_end = lines_start + lines_per_screen + 1;

    auto line_pos = CGPointMake(origin.x, origin.y + (lines_start * line_height));

    const auto selection = [self localSelection];

    // Collect secondary search highlight ranges overlapping only the visible lines (in local UniChar coords).
    m_VisibleLocalHighlights.clear();
    const int frame_lines = m_Frame->LinesNumber();
    const int vis_first = std::max(0, lines_start);
    const int vis_last = std::min(frame_lines, lines_end);
    const auto &ws = m_Frame->WorkingSet();
    if( !m_SearchHighlightRanges.empty() && vis_first < vis_last ) {
        const int64_t ws_offset = ws.GlobalOffset();
        const int64_t vis_start = ws_offset + static_cast<int64_t>(m_Frame->Line(vis_first).BytesStart());
        const int64_t vis_end = ws_offset + static_cast<int64_t>(m_Frame->Line(vis_last - 1).BytesEnd());
        auto it = std::ranges::lower_bound(
            m_SearchHighlightRanges, vis_start, {}, [](const CFRange &_r) { return _r.location + _r.length; });
        while( it != m_SearchHighlightRanges.end() && (it->location + it->length) <= vis_start )
            ++it;
        for( ; it != m_SearchHighlightRanges.end() && it->location < vis_end; ++it ) {
            const auto local_bytes = ws.ToLocalBytesRange(*it);
            if( local_bytes.location < 0 || local_bytes.length <= 0 )
                continue;
            const int head = ws.ToLocalCharIndex(static_cast<int>(local_bytes.location));
            const int tail = ws.ToLocalCharIndex(static_cast<int>(local_bytes.location + local_bytes.length));
            if( head >= 0 && tail > head )
                m_VisibleLocalHighlights.push_back(CFRangeMake(head, tail - head));
        }
    }

    const CGColorRef secondary_hl_color = m_VisibleLocalHighlights.empty() ? nullptr : m_SecondaryHighlightColor.get();
    const CGColorRef selection_color = (selection.location >= 0) ? m_Theme->ViewerSelectionColor().CGColor : nullptr;

    const char16_t *const ws_chars = ws.Characters();
    const auto highlighting = m_Frame->Highlighting();
    const auto styles = highlighting ? highlighting->Styles() : std::span<const nc::viewer::hl::Style>{};
    const bool has_styles = !styles.empty();
    const double mono_w = m_GlyphAtlas.mono_width;
    const int tab_spaces = m_Frame->TabSpaces();
    const bool atlas_usable =
        m_GlyphAtlas.valid && m_GlyphAtlas.font && m_Frame->Font() != nullptr && tab_spaces > 0 &&
        (m_GlyphAtlas.font.get() == m_Frame->Font() || CFEqual(m_GlyphAtlas.font.get(), m_Frame->Font()) != 0);

    std::array<nc::base::CFPtr<CGColorRef>, nc::viewer::hl::kStyleCount> style_colors{};
    if( atlas_usable ) {
        for( size_t s = 0; s < style_colors.size(); ++s )
            style_colors[s] = m_Frame->ForegroundColor(static_cast<nc::viewer::hl::Style>(s));
    }

    for( auto &batch : m_StyleBatches )
        batch.clear();
    m_FallbackLines.clear();

    for( int line_no = lines_start; line_no < lines_end; ++line_no, line_pos.y += line_height ) {
        if( line_no < 0 || line_no >= frame_lines )
            continue;
        const auto &line = m_Frame->Line(line_no);
        const int line_start = line.UniCharsStart();
        const int line_len = line.UniCharsLen();
        const int line_end = line.UniCharsEnd();
        const auto text_origin = CGPointMake(line_pos.x, line_pos.y + line_height - m_FontInfo.Descent());

        int draw_len = line_len;
        bool has_tabs = false;
        bool ascii_fast = atlas_usable;
        if( ascii_fast ) {
            if( draw_len > 0 ) {
                const char16_t last_ch = ws_chars[line_start + draw_len - 1];
                if( last_ch == u'\n' || last_ch == u'\r' )
                    --draw_len;
            }
            for( int i = 0; i < draw_len; ++i ) {
                const char16_t ch = ws_chars[line_start + i];
                if( ch >= 0x0020 && ch <= 0x007E )
                    continue;
                if( ch == u'\t' ) {
                    has_tabs = true;
                    continue;
                }
                ascii_fast = false;
                break;
            }
        }

        nc::base::CFPtr<CTLineRef> ctline_holder;
        if( !ascii_fast )
            ctline_holder = m_Frame->MaterializeLine(line_no);
        const CTLineRef ctline = ctline_holder.get();

        const auto offset_for_local_index = [&](int _local_idx) noexcept -> double {
            if( ascii_fast ) {
                const int clamped = std::clamp(_local_idx, 0, draw_len);
                if( !has_tabs )
                    return static_cast<double>(clamped) * mono_w;
                int col = 0;
                for( int i = 0; i < clamped; ++i ) {
                    if( ws_chars[line_start + i] == u'\t' )
                        col += tab_spaces - (col % tab_spaces);
                    else
                        ++col;
                }
                return static_cast<double>(col) * mono_w;
            }
            return CTLineGetOffsetForStringIndex(ctline, _local_idx, nullptr);
        };

        // draw secondary all-match search highlights behind the active selection
        if( secondary_hl_color != nullptr ) {
            auto hl_it = std::ranges::lower_bound(
                m_VisibleLocalHighlights, line_start, {}, [](const CFRange &_r) { return _r.location + _r.length; });
            while( hl_it != m_VisibleLocalHighlights.end() && (hl_it->location + hl_it->length) <= line_start )
                ++hl_it;
            for( ; hl_it != m_VisibleLocalHighlights.end() && hl_it->location < line_end; ++hl_it ) {
                const int seg_start = std::max<int>(static_cast<int>(hl_it->location), line_start);
                const int seg_end = std::min<int>(static_cast<int>(hl_it->location + hl_it->length), line_end);
                if( seg_end <= seg_start )
                    continue;
                const double hx1 = line_pos.x + offset_for_local_index(seg_start - line_start);
                const double hx2 = line_pos.x + offset_for_local_index(seg_end - line_start);
                if( hx2 > hx1 ) {
                    CGContextSaveGState(context);
                    CGContextSetShouldAntialias(context, false);
                    CGContextSetFillColorWithColor(context, secondary_hl_color);
                    CGContextFillRect(context, CGRectMake(hx1, line_pos.y, hx2 - hx1, line_height));
                    CGContextRestoreGState(context);
                }
            }
        }

        // draw the selection background
        if( selection_color != nullptr ) {
            const auto selection_end = selection.location + selection.length;
            double x1 = 0.;
            double x2 = -1.;
            if( line_start <= selection.location && line_end > selection.location ) {
                x1 = line_pos.x + offset_for_local_index(static_cast<int>(selection.location - line_start));
                x2 = ((selection_end <= line_end)
                          ? line_pos.x + offset_for_local_index(static_cast<int>(selection_end - line_start))
                          : view_width);
            }
            else if( selection_end > line_start && selection_end <= line_end ) {
                x1 = line_pos.x;
                x2 = line_pos.x + offset_for_local_index(static_cast<int>(selection_end - line_start));
            }
            else if( selection.location < line_start && selection_end > line_end ) {
                x1 = line_pos.x;
                x2 = view_width;
            }

            if( x2 > x1 ) {
                CGContextSaveGState(context);
                CGContextSetShouldAntialias(context, false);
                CGContextSetFillColorWithColor(context, selection_color);
                CGContextFillRect(context, CGRectMake(x1, line_pos.y, x2 - x1, line_height));
                CGContextRestoreGState(context);
            }
        }

        if( ascii_fast ) {
            if( draw_len > 0 ) {
                const double glyph_y = -text_origin.y;
                const auto style_index_for = [&](int _ws_idx) noexcept -> size_t {
                    if( !has_styles || static_cast<size_t>(_ws_idx) >= styles.size() )
                        return 0;
                    const size_t idx = static_cast<size_t>(std::to_underlying(styles[static_cast<size_t>(_ws_idx)]));
                    if( idx >= style_colors.size() || !style_colors[idx] )
                        return 0;
                    return idx;
                };

                if( !has_tabs ) {
                    const int first_vis = std::max(0, static_cast<int>(std::floor((0.0 - line_pos.x) / mono_w)) - 1);
                    const int last_vis =
                        std::min(draw_len, static_cast<int>(std::ceil((view_width - line_pos.x) / mono_w)) + 1);
                    for( int i = first_vis; i < last_vis; ++i ) {
                        const char16_t ch = ws_chars[line_start + i];
                        if( ch == 0x0020 )
                            continue;
                        const double x = line_pos.x + (static_cast<double>(i) * mono_w);
                        m_StyleBatches[style_index_for(line_start + i)].push(
                            m_GlyphAtlas.GlyphForASCII(ch), x, glyph_y);
                    }
                }
                else {
                    int col = 0;
                    for( int i = 0; i < draw_len; ++i ) {
                        const char16_t ch = ws_chars[line_start + i];
                        if( ch == u'\t' ) {
                            col += tab_spaces - (col % tab_spaces);
                            continue;
                        }
                        const double x = line_pos.x + (static_cast<double>(col) * mono_w);
                        ++col;
                        if( x > view_width )
                            break;
                        if( ch == 0x0020 || (x + mono_w) < 0.0 )
                            continue;
                        m_StyleBatches[style_index_for(line_start + i)].push(
                            m_GlyphAtlas.GlyphForASCII(ch), x, glyph_y);
                    }
                }
            }
        }
        else {
            m_FallbackLines.emplace_back(std::move(ctline_holder), text_origin.y);
        }
    }

    if( atlas_usable ) {
        for( size_t s = 0; s < m_StyleBatches.size(); ++s )
            m_StyleBatches[s].flush(context, m_GlyphAtlas.font.get(), style_colors[s].get(), transform);
    }

    if( !m_FallbackLines.empty() ) {
        CGContextSetTextMatrix(context, transform);
        for( const auto &[ctline, origin_y] : m_FallbackLines ) {
            CGContextSetTextPosition(context, origin.x, origin_y);
            CTLineDraw(ctline.get(), context);
        }
        m_FallbackLines.clear();
    }
}

- (void)drawFocusRingMask
{
    NSRectFill(self.focusRingMaskBounds);
}

- (NSRect)focusRingMaskBounds
{
    return self.bounds;
}

- (void)cancelInFlightAsyncWindowMove
{
    ++m_AsyncWindowMoveGen;
    m_AsyncWindowMoveDirection = 0;
    m_PendingAsyncScrollDeltaRows = 0;
    if( m_AsyncWindowMoveInFlight ) {
        m_AsyncWindowMoveInFlight = false;
        if( [self.delegate
                respondsToSelector:@selector(textModeView:requestsAsyncBackendWindowMovementAt:completion:)] ) {
            [self.delegate textModeView:self
                requestsAsyncBackendWindowMovementAt:static_cast<int64_t>(m_Backend->FilePos())
                                          completion:nil];
        }
    }
}

- (bool)startAsyncWindowMoveForDirection:(int)_direction forceAtBoundary:(bool)_force initialDeltaRows:(int)_delta_rows
{
    using namespace nc::viewer;
    if( !m_Backend || !m_Frame || m_Frame->Empty() || _direction == 0 )
        return false;
    if( ![self.delegate respondsToSelector:@selector(textModeView:requestsAsyncBackendWindowMovementAt:completion:)] )
        return false;

    const auto accumulate_delta = [&](int _delta) {
        if( _delta == 0 )
            return;
        const int cap = std::max(1, m_Frame->LinesNumber() / 2);
        m_PendingAsyncScrollDeltaRows = std::clamp(m_PendingAsyncScrollDeltaRows + _delta, -cap, cap);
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

    const int lines_in_view = std::max(1, [self numberOfLinesFittingInView]);
    const int max_top = std::max(0, m_Frame->LinesNumber() - lines_in_view);
    const int prefetch_margin = (max_top >= 16) ? std::min(std::max(lines_in_view * 2, max_top / 4), max_top / 3) : 0;
    const int clamped_line = std::clamp(m_VerticalLineOffset, 0, m_Frame->LinesNumber() - 1);
    const int64_t anchor_glob =
        static_cast<int64_t>(m_Frame->Line(clamped_line).BytesStart()) + m_Frame->WorkingSet().GlobalOffset();
    const int64_t raw_size = static_cast<int64_t>(m_Backend->RawSize());
    const int64_t file_pos = static_cast<int64_t>(m_Backend->FilePos());
    const int64_t max_wnd_pos = (m_Backend->FileSize() > m_Backend->RawSize())
                                    ? static_cast<int64_t>(m_Backend->FileSize() - m_Backend->RawSize())
                                    : int64_t{0};

    int64_t desired_window_offset = file_pos;
    if( _direction > 0 ) {
        if( ![self canMoveFileWindowDown] )
            return false;
        if( !_force && m_VerticalLineOffset < max_top - prefetch_margin )
            return false;
        desired_window_offset = std::clamp(anchor_glob - (raw_size / 4), int64_t{0}, max_wnd_pos);
        if( desired_window_offset <= file_pos )
            return false;
    }
    else {
        if( ![self canMoveFileWindowUp] )
            return false;
        if( !_force && m_VerticalLineOffset > prefetch_margin )
            return false;
        desired_window_offset = std::clamp(anchor_glob - raw_size + (raw_size / 4), int64_t{0}, max_wnd_pos);
        if( desired_window_offset >= file_pos )
            return false;
    }

    const uint64_t move_gen = ++m_AsyncWindowMoveGen;
    m_AsyncWindowMoveInFlight = true;
    m_AsyncWindowMoveDirection = _direction;
    m_PendingAsyncScrollDeltaRows = 0;
    accumulate_delta(_delta_rows);
    __weak NCViewerTextModeView *const weak_self = self;
    [self.delegate textModeView:self
        requestsAsyncBackendWindowMovementAt:desired_window_offset
                                  completion:^(std::expected<void, nc::Error> _rc) {
                                    NCViewerTextModeView *const me = weak_self;
                                    if( me == nil || move_gen != me->m_AsyncWindowMoveGen )
                                        return;
                                    me->m_AsyncWindowMoveInFlight = false;
                                    const int completed_dir = std::exchange(me->m_AsyncWindowMoveDirection, 0);
                                    const int pending_rows = std::exchange(me->m_PendingAsyncScrollDeltaRows, 0);
                                    if( !_rc )
                                        return;

                                    const auto live_frame = me->m_Frame;
                                    const int live_line = me->m_VerticalLineOffset;
                                    [me rebuildWorkingSetAndHighlightingAndFrameNotify:false];

                                    const int base_line =
                                        FindEqualVerticalOffsetForRebuiltFrame(*live_frame, live_line, *me->m_Frame);
                                    const int max_line =
                                        std::max(0, me->m_Frame->LinesNumber() - [me numberOfLinesFittingInView]);
                                    const int unclamped_line = base_line + pending_rows;
                                    const int new_line = std::clamp(unclamped_line, 0, max_line);
                                    const int remaining_rows = unclamped_line - new_line;
                                    me->m_VerticalLineOffset = new_line;
                                    [me setNeedsDisplay:true];
                                    [me scrollPositionDidChange];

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

- (bool)doMoveUpByOneLine
{
    if( m_VerticalLineOffset > 0 ) {
        m_VerticalLineOffset--;
        [self startAsyncWindowMoveForDirection:-1 forceAtBoundary:false initialDeltaRows:0];
        [self setNeedsDisplay:true];
        return true;
    }
    else if( [self canMoveFileWindowUp] ) {
        assert(self.delegate);
        if( [self.delegate
                respondsToSelector:@selector(textModeView:requestsAsyncBackendWindowMovementAt:completion:)] ) {
            const uint64_t prev_file_pos = m_Backend->FilePos();
            [self startAsyncWindowMoveForDirection:-1 forceAtBoundary:true initialDeltaRows:-1];
            return m_Backend->FilePos() != prev_file_pos;
        }

        const auto old_frame = m_Frame;
        const auto old_anchor_line_index = std::clamp(m_VerticalLineOffset, 0, old_frame->LinesNumber() - 1);
        const auto old_anchor_glob_offset = static_cast<long>(old_frame->Line(old_anchor_line_index).BytesStart()) +
                                            old_frame->WorkingSet().GlobalOffset();
        const int64_t max_wnd_pos = (m_Backend->FileSize() > m_Backend->RawSize())
                                        ? static_cast<int64_t>(m_Backend->FileSize() - m_Backend->RawSize())
                                        : int64_t{0};
        const auto desired_window_offset =
            std::clamp(old_anchor_glob_offset - static_cast<int64_t>(m_Backend->RawSize()) +
                           (static_cast<int64_t>(m_Backend->RawSize()) / 4),
                       static_cast<int64_t>(0),
                       max_wnd_pos);

        const auto rc = [self.delegate textModeView:self requestsSyncBackendWindowMovementAt:desired_window_offset];
        if( !rc )
            return false;

        [self rebuildWorkingSetAndHighlightingAndFrameNotify:false];

        m_VerticalLineOffset = FindEqualVerticalOffsetForRebuiltFrame(*old_frame, m_VerticalLineOffset, *m_Frame);
        if( m_VerticalLineOffset > 0 )
            m_VerticalLineOffset--;
        [self setNeedsDisplay:true];
        return true;
    }
    else {
        return false;
    }
}

- (bool)canMoveFileWindowUp
{
    return m_Backend->FilePos() > 0;
}

- (bool)canMoveFileWindowDown
{
    return m_Backend->FilePos() + m_Backend->RawSize() < m_Backend->FileSize();
}

- (bool)doMoveDownByOneLine
{
    if( m_VerticalLineOffset + self.numberOfLinesFittingInView < m_Frame->LinesNumber() ) {
        m_VerticalLineOffset++;
        [self startAsyncWindowMoveForDirection:1 forceAtBoundary:false initialDeltaRows:0];
        [self setNeedsDisplay:true];
        return true;
    }
    else if( [self canMoveFileWindowDown] ) {
        assert(self.delegate);
        if( [self.delegate
                respondsToSelector:@selector(textModeView:requestsAsyncBackendWindowMovementAt:completion:)] ) {
            const uint64_t prev_file_pos = m_Backend->FilePos();
            [self startAsyncWindowMoveForDirection:1 forceAtBoundary:true initialDeltaRows:1];
            return m_Backend->FilePos() != prev_file_pos;
        }

        const auto old_frame = m_Frame;
        const auto old_anchor_line_index = std::clamp(m_VerticalLineOffset, 0, old_frame->LinesNumber() - 1);
        const auto old_anchor_glob_offset = static_cast<long>(old_frame->Line(old_anchor_line_index).BytesStart()) +
                                            old_frame->WorkingSet().GlobalOffset();
        const int64_t max_wnd_pos = (m_Backend->FileSize() > m_Backend->RawSize())
                                        ? static_cast<int64_t>(m_Backend->FileSize() - m_Backend->RawSize())
                                        : int64_t{0};
        const auto desired_window_offset =
            std::clamp(old_anchor_glob_offset - (static_cast<int64_t>(m_Backend->RawSize()) / 4),
                       static_cast<int64_t>(0),
                       max_wnd_pos);
        if( desired_window_offset <= static_cast<int64_t>(m_Backend->FilePos()) )
            return false; // singular situation. don't handle for now.

        const auto rc = [self.delegate textModeView:self requestsSyncBackendWindowMovementAt:desired_window_offset];
        if( !rc )
            return false;

        [self rebuildWorkingSetAndHighlightingAndFrameNotify:false];

        m_VerticalLineOffset = FindEqualVerticalOffsetForRebuiltFrame(*old_frame, m_VerticalLineOffset, *m_Frame);
        if( m_VerticalLineOffset + self.numberOfLinesFittingInView < m_Frame->LinesNumber() )
            m_VerticalLineOffset++;
        [self setNeedsDisplay:true];
        return true;
    }
    else {
        return false;
    }
}

- (void)moveUp:(id _Nullable) [[maybe_unused]] _sender
{
    [self doMoveUpByOneLine];
    [self scrollPositionDidChange];
}

- (void)moveDown:(id _Nullable) [[maybe_unused]] _sender
{
    [self doMoveDownByOneLine];
    [self scrollPositionDidChange];
}

- (void)moveLeft:(id _Nullable) [[maybe_unused]] _sender
{
    [self scrollWheelHorizontal:m_FontInfo.PreciseMonospaceWidth()];
}

- (void)moveRight:(id _Nullable) [[maybe_unused]] _sender
{
    [self scrollWheelHorizontal:-m_FontInfo.PreciseMonospaceWidth()];
}

- (void)pageDown:(nullable id) [[maybe_unused]] _sender
{
    int lines_to_scroll = [self numberOfLinesFittingInView];
    while( lines_to_scroll-- > 0 ) {
        if( ![self doMoveDownByOneLine] ) {
            if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection > 0 && lines_to_scroll > 0 ) {
                const int cap = std::max(1, m_Frame->LinesNumber() / 2);
                m_PendingAsyncScrollDeltaRows = std::min(cap, m_PendingAsyncScrollDeltaRows + lines_to_scroll);
            }
            break;
        }
    }
    [self scrollPositionDidChange];
}

- (void)pageUp:(nullable id) [[maybe_unused]] _sender
{
    int lines_to_scroll = [self numberOfLinesFittingInView];
    while( lines_to_scroll-- > 0 ) {
        if( ![self doMoveUpByOneLine] ) {
            if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection < 0 && lines_to_scroll > 0 ) {
                const int cap = std::max(1, m_Frame->LinesNumber() / 2);
                m_PendingAsyncScrollDeltaRows = std::max(-cap, m_PendingAsyncScrollDeltaRows - lines_to_scroll);
            }
            break;
        }
    }
    [self scrollPositionDidChange];
}

- (void)keyDown:(NSEvent *_Nonnull)event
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

/**
 * Returns true if either the line offset is greater than zero or
 * the backend window position is not at the beginning of the file.
 */
- (bool)canScrollUp
{
    return m_VerticalLineOffset > 0 || m_Backend->FilePos() > 0;
}

- (bool)isAtTheBeginning
{
    // Determines if the view shows the first line in the file, i.e. both its file window is at the
    // beginning of the file and the first portion of that window in shown.
    return ![self canScrollUp];
}

- (bool)canScrollDown
{
    return (m_Backend->FilePos() + m_Backend->RawSize() < m_Backend->FileSize()) ||
           (m_VerticalLineOffset + self.numberOfLinesFittingInView < m_Frame->LinesNumber());
}

- (bool)isAtTheEnd
{
    // Determines if the view shows the last line in the file, i.e. both its file window is at the
    // end of the file and the last portion of that window in shown.
    return ![self canScrollDown];
}

- (void)scrollWheelVertical:(double)_delta_y
{
    const auto delta_y = _delta_y;
    const double lh = m_FontInfo.LineHeight();
    if( delta_y > 0 ) { // going up
        if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection > 0 )
            [self cancelInFlightAsyncWindowMove];
        if( [self canScrollUp] ) {
            [self setNeedsDisplay:true];
            auto px_offset = m_PxOffset.y - delta_y;
            m_PxOffset.y = 0;
            while( px_offset <= -lh ) {
                const auto did_move = [self doMoveUpByOneLine];
                if( !did_move ) {
                    if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection < 0 ) {
                        const int total_rows = static_cast<int>(std::floor(-px_offset / lh));
                        const int extra = total_rows - 1;
                        if( extra > 0 ) {
                            const int cap = std::max(1, m_Frame->LinesNumber() / 2);
                            m_PendingAsyncScrollDeltaRows = std::max(-cap, m_PendingAsyncScrollDeltaRows - extra);
                        }
                        px_offset += static_cast<double>(total_rows) * lh;
                    }
                    break;
                }
                px_offset += lh;
            }
            m_PxOffset.y = std::clamp(px_offset, -lh, 0.);
        }
        else {
            m_PxOffset.y = std::max(m_PxOffset.y - delta_y, 0.0);
            [self setNeedsDisplay:true];
        }
    }
    if( delta_y < 0 ) { // going down
        if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection < 0 )
            [self cancelInFlightAsyncWindowMove];
        if( [self canScrollDown] ) {
            [self setNeedsDisplay:true];
            auto px_offset = m_PxOffset.y - delta_y;
            m_PxOffset.y = 0;
            while( px_offset >= lh ) {
                const auto did_move = [self doMoveDownByOneLine];
                if( !did_move ) {
                    if( m_AsyncWindowMoveInFlight && m_AsyncWindowMoveDirection > 0 ) {
                        const int total_rows = static_cast<int>(std::floor(px_offset / lh));
                        const int extra = total_rows - 1;
                        if( extra > 0 ) {
                            const int cap = std::max(1, m_Frame->LinesNumber() / 2);
                            m_PendingAsyncScrollDeltaRows = std::min(cap, m_PendingAsyncScrollDeltaRows + extra);
                        }
                        px_offset -= static_cast<double>(total_rows) * lh;
                    }
                    break;
                }
                px_offset -= lh;
            }
            m_PxOffset.y = std::clamp(px_offset, 0., lh);
        }
        else {
            m_PxOffset.y = std::clamp(m_PxOffset.y - delta_y, -lh, 0.);
            [self setNeedsDisplay:true];
        }
    }
}

- (void)scrollWheelHorizontal:(double)_delta_x
{
    const auto delta_x = _delta_x;
    if( delta_x > 0 ) { // going right
        auto px_offset = m_PxOffset.x - delta_x;
        m_PxOffset.x = 0;
        while( px_offset <= -m_FontInfo.PreciseMonospaceWidth() ) {
            m_HorizontalCharsOffset -= 1;
            px_offset += m_FontInfo.PreciseMonospaceWidth();
        }
        if( (m_HorizontalCharsOffset * m_FontInfo.PreciseMonospaceWidth()) + px_offset < 0. ) {
            // left-bound clamp
            m_HorizontalCharsOffset = 0;
            px_offset = 0.;
        }
        m_PxOffset.x = px_offset;

        [self setNeedsDisplay:true];
    }
    if( delta_x < 0 ) { // going left
        auto px_offset = m_PxOffset.x - delta_x;
        m_PxOffset.x = 0;
        while( px_offset >= m_FontInfo.PreciseMonospaceWidth() ) {
            m_HorizontalCharsOffset += 1;
            px_offset -= m_FontInfo.PreciseMonospaceWidth();
        }
        const auto gap = m_Frame->Bounds().width - self.contentsSize.width;
        if( gap <= 0 ) {
            m_HorizontalCharsOffset = 0;
            px_offset = 0.;
        }
        else if( (m_HorizontalCharsOffset * m_FontInfo.PreciseMonospaceWidth()) + px_offset > gap ) {
            // right-bound clamp
            m_HorizontalCharsOffset = static_cast<int>(std::floor(gap / m_FontInfo.PreciseMonospaceWidth()));
            px_offset = std::fmod(gap, m_FontInfo.PreciseMonospaceWidth());
        }
        m_PxOffset.x = px_offset;
        [self setNeedsDisplay:true];
    }
}

- (void)scrollWheel:(NSEvent *_Nonnull)_event
{
    const auto delta_y =
        _event.hasPreciseScrollingDeltas ? _event.scrollingDeltaY : _event.scrollingDeltaY * m_FontInfo.LineHeight();
    const auto delta_x = _event.hasPreciseScrollingDeltas ? _event.scrollingDeltaX
                                                          : _event.scrollingDeltaX * m_FontInfo.MonospaceWidth();

    // Emulate 'predominant axis scrolling' by picking only the greatest magnitude.
    // The implementation in NSScrollView is probably much more complex, but it's unclear
    // how it works under the hood.
    if( std::abs(delta_y) > std::abs(delta_x) ) {
        [self scrollWheelVertical:delta_y];
        if( !m_VerticalScroller.isHidden )
            [m_VerticalScroller flashScroller];
    }
    else {
        [self scrollWheelHorizontal:delta_x];
        if( !m_HorizontalScroller.isHidden )
            [m_HorizontalScroller flashScroller];
    }
    assert(std::abs(m_PxOffset.y) <= m_FontInfo.LineHeight());
    [self scrollPositionDidChange];
}

- (void)syncVerticalScrollerPosition
{
    const auto scroll_pos =
        CalculateScrollPosition(*m_Frame, *m_Backend, self.contentsSize, m_VerticalLineOffset, m_PxOffset.y);
    [m_VerticalScroller updateProportion:scroll_pos.proportion fraction:scroll_pos.position];
    m_VerticalScroller.hidden = scroll_pos.proportion >= 1.0 - 1e-4;
}

- (void)syncHorizontalScrollerPosition
{
    if( !m_Frame ) {
        m_HorizontalScroller.hidden = true;
        return;
    }
    if( m_LineWrap ) {
        m_HorizontalCharsOffset = 0;
        m_PxOffset.x = 0.;
        m_HorizontalScroller.hidden = true;
        return;
    }
    const double vis_w = self.contentsSize.width;
    const double content_w = m_Frame->Bounds().width;
    if( vis_w > 0. && content_w > vis_w + 0.5 ) {
        const double max_scroll = content_w - vis_w;
        const double cur_x = (m_HorizontalCharsOffset * m_FontInfo.PreciseMonospaceWidth()) + m_PxOffset.x;
        const double proportion = std::clamp(vis_w / content_w, 0., 1.);
        const double fraction = std::clamp(cur_x / max_scroll, 0., 1.);
        [m_HorizontalScroller updateProportion:proportion fraction:fraction];
        m_HorizontalScroller.hidden = false;
    }
    else {
        m_HorizontalScroller.hidden = true;
    }
}

- (void)scrollToHorizontalFraction:(CGFloat)_fraction
{
    if( !m_Frame || m_LineWrap )
        return;
    const double vis_w = self.contentsSize.width;
    const double content_w = m_Frame->Bounds().width;
    if( content_w <= vis_w + 0.5 )
        return;
    const double max_scroll = content_w - vis_w;
    const double target_x = std::clamp<double>(_fraction, 0., 1.) * max_scroll;
    const double mono_w = m_FontInfo.PreciseMonospaceWidth();
    if( mono_w > 0. ) {
        m_HorizontalCharsOffset = static_cast<int>(std::floor(target_x / mono_w));
        m_PxOffset.x = std::fmod(target_x, mono_w);
    }
    [self setNeedsDisplay:true];
    [self syncHorizontalScrollerPosition];
}

- (void)scrollToVerticalFraction:(CGFloat)_fraction
{
    if( m_Backend->IsFullCoverage() ) {
        const auto offset = CalculateVerticalPxPositionFromScrollPosition(*m_Frame, self.contentsSize, _fraction);
        [self scrollToVerticalPxPosition:offset];
    }
    else {
        const auto offset = CalculateGlobalBytesOffsetFromScrollPosition(
            *m_Frame, *m_Backend, self.contentsSize, m_VerticalLineOffset, _fraction);
        [self scrollToGlobalBytesOffset:offset];
    }
}

- (bool)scrollToVerticalPxPosition:(double)_position
{
    m_VerticalLineOffset = static_cast<int>(std::floor(_position / m_FontInfo.LineHeight()));
    m_PxOffset.y = std::fmod(_position, m_FontInfo.LineHeight());
    [self setNeedsDisplay:true];
    [self scrollPositionDidChange];
    return true;
}

- (bool)scrollToGlobalBytesOffset:(int64_t)_offset
{
    auto probe_instant =
        FindVerticalLineToScrollToBytesOffsetWithFrame(*m_Frame, *m_Backend, self.contentsSize, _offset);
    if( probe_instant != std::nullopt ) {
        // great, can satisfy the request instantly; cancel any in-flight async window move.
        [self cancelInFlightAsyncWindowMove];
        m_VerticalLineOffset = *probe_instant;
        m_PxOffset.y = 0.;
        [self setNeedsDisplay:true];
        [self scrollPositionDidChange];
        return true;
    }
    else {
        // nope, we need to perform I/O to move the file window
        if( !self.delegate )
            return false;

        const int64_t max_wnd_pos = (m_Backend->FileSize() > m_Backend->RawSize())
                                        ? static_cast<int64_t>(m_Backend->FileSize() - m_Backend->RawSize())
                                        : int64_t{0};
        const auto desired_wnd_pos = std::clamp(
            _offset - (static_cast<int64_t>(m_Backend->RawSize()) / 2), static_cast<int64_t>(0), max_wnd_pos);

        if( [self.delegate
                respondsToSelector:@selector(textModeView:requestsAsyncBackendWindowMovementAt:completion:)] ) {
            const uint64_t move_gen = ++m_AsyncWindowMoveGen;
            m_AsyncWindowMoveInFlight = true;
            m_AsyncWindowMoveDirection = 0;
            m_PendingAsyncScrollDeltaRows = 0;
            __weak NCViewerTextModeView *const weak_self = self;
            [self.delegate textModeView:self
                requestsAsyncBackendWindowMovementAt:desired_wnd_pos
                                          completion:^(std::expected<void, nc::Error> _rc) {
                                            NCViewerTextModeView *const me = weak_self;
                                            if( me == nil || move_gen != me->m_AsyncWindowMoveGen )
                                                return;
                                            me->m_AsyncWindowMoveInFlight = false;
                                            me->m_AsyncWindowMoveDirection = 0;
                                            me->m_PendingAsyncScrollDeltaRows = 0;
                                            if( !_rc )
                                                return;
                                            [me rebuildWorkingSetAndHighlightingAndFrameNotify:false];
                                            auto second_probe = FindVerticalLineToScrollToBytesOffsetWithFrame(
                                                *me->m_Frame, *me->m_Backend, me.contentsSize, _offset);
                                            if( second_probe != std::nullopt ) {
                                                me->m_VerticalLineOffset = *second_probe;
                                                me->m_PxOffset.y = 0.;
                                            }
                                            [me setNeedsDisplay:true];
                                            [me scrollPositionDidChange];
                                          }];
            return true;
        }

        ++m_AsyncWindowMoveGen;
        m_AsyncWindowMoveInFlight = false;
        m_AsyncWindowMoveDirection = 0;
        m_PendingAsyncScrollDeltaRows = 0;
        const auto rc = [self.delegate textModeView:self requestsSyncBackendWindowMovementAt:desired_wnd_pos];
        if( !rc )
            return false;

        [self rebuildWorkingSetAndHighlightingAndFrameNotify:false];

        auto second_probe =
            FindVerticalLineToScrollToBytesOffsetWithFrame(*m_Frame, *m_Backend, self.contentsSize, _offset);
        if( second_probe != std::nullopt ) {
            m_VerticalLineOffset = *second_probe;
            m_PxOffset.y = 0.;
            [self setNeedsDisplay:true];
            [self scrollPositionDidChange];
            return true;
        }
        else {
            // this shouldn't happen... famous last words.
            [self setNeedsDisplay:true];
            [self scrollPositionDidChange];
            return false;
        }
    }
}

- (void)frameDidChange
{
    if( [self shouldRebuilFrameForChangedFrame] ) {
        const auto new_frame = [self buildLayout];
        m_VerticalLineOffset = FindEqualVerticalOffsetForRebuiltFrame(*m_Frame, m_VerticalLineOffset, *new_frame);
        m_Frame = new_frame;
        [self scrollPositionDidChange];
    }
    [self setNeedsDisplay:true];
}

- (bool)shouldRebuilFrameForChangedFrame
{
    const auto current_wrapping_width = [self wrappingWidth];
    return m_Frame->WrappingWidth() != current_wrapping_width;
}

- (void)scrollPositionDidChange
{
    [self syncVerticalScrollerPosition];
    [self syncHorizontalScrollerPosition];

    if( self.delegate ) {
        const auto bytes_position = ((m_VerticalLineOffset >= 0 && m_VerticalLineOffset < m_Frame->LinesNumber())
                                         ? m_Frame->Line(m_VerticalLineOffset).BytesStart()
                                         : 0) +
                                    m_Frame->WorkingSet().GlobalOffset();
        const auto scroll_position = m_VerticalScroller.fraction;

        [self.delegate textModeView:self
            didScrollAtGlobalBytePosition:bytes_position
                     withScrollerPosition:scroll_position];
    }
}

- (void)selectionHasChanged
{
    [self setNeedsDisplay:true];
}

- (void)lineWrappingHasChanged
{
    if( !self.delegate )
        return;

    m_LineWrap = [self.delegate textModeViewProvideLineWrapping:self];
    const auto new_frame = [self buildLayout];
    m_VerticalLineOffset = FindEqualVerticalOffsetForRebuiltFrame(*m_Frame, m_VerticalLineOffset, *new_frame);
    m_Frame = new_frame;
    [self scrollPositionDidChange];
    [self setNeedsDisplay:true];
}

- (CGPoint)viewCoordsToTextFrameCoords:(CGPoint)_view_coords
{
    const auto left_upper = [self textOrigin];
    return CGPointMake(_view_coords.x - left_upper.x, _view_coords.y - left_upper.y);
}

- (void)mouseDown:(NSEvent *_Nonnull)_event
{
    if( !self.delegate )
        return;

    if( _event.clickCount > 2 )
        [self handleSelectionWithTripleClick:_event];
    else if( _event.clickCount == 2 )
        [self handleSelectionWithDoubleClick:_event];
    else
        [self handleSelectionWithMouseDragging:_event];
}

static int base_index_with_existing_selection(const CFRange _existing_selection,
                                              const int _first_mouse_hit_index,
                                              const int _current_mouse_hit_index) noexcept
{
    if( _existing_selection.location < 0 )
        return _first_mouse_hit_index;

    if( _first_mouse_hit_index > _existing_selection.location &&
        _first_mouse_hit_index <= _existing_selection.location + _existing_selection.length ) {
        const auto attach_top = _first_mouse_hit_index - _existing_selection.location >
                                _existing_selection.location + _existing_selection.length - _first_mouse_hit_index;
        return attach_top
                   ? static_cast<int>(_existing_selection.location)
                   : static_cast<int>(_existing_selection.location) + static_cast<int>(_existing_selection.length);
    }
    else if( _first_mouse_hit_index < _existing_selection.location + _existing_selection.length &&
             _current_mouse_hit_index < _existing_selection.location + _existing_selection.length ) {
        return static_cast<int>(_existing_selection.location) + static_cast<int>(_existing_selection.length);
    }
    else if( _first_mouse_hit_index > _existing_selection.location &&
             _current_mouse_hit_index > _existing_selection.location )
        return static_cast<int>(_existing_selection.location);
    else
        return _first_mouse_hit_index;
}

- (void)handleSelectionWithMouseDragging:(NSEvent *_Nonnull)_event
{
    if( !self.delegate )
        return;

    const auto modifying_existing_selection = bool(_event.modifierFlags & NSEventModifierFlagShift);
    const auto first_down_view_coords = [self convertPoint:_event.locationInWindow fromView:nil];
    const auto first_down_frame_coords = [self viewCoordsToTextFrameCoords:first_down_view_coords];
    const auto first_ind = m_Frame->CharIndexForPosition(first_down_frame_coords);
    const auto original_selection = [self localSelection];
    const auto event_mask = NSEventMaskLeftMouseDragged | NSEventMaskLeftMouseUp;
    for( auto event = _event; event && event.type != NSEventTypeLeftMouseUp;
         event = [self.window nextEventMatchingMask:event_mask] ) {

        const auto curr_view_coords = [self convertPoint:event.locationInWindow fromView:nil];
        const auto curr_frame_coords = [self viewCoordsToTextFrameCoords:curr_view_coords];
        const auto curr_ind = m_Frame->CharIndexForPosition(curr_frame_coords);

        const auto base_ind = modifying_existing_selection
                                  ? base_index_with_existing_selection(original_selection, first_ind, curr_ind)
                                  : first_ind;

        if( base_ind != curr_ind ) {
            const auto sel_start = std::min(base_ind, curr_ind);
            const auto sel_end = std::max(base_ind, curr_ind);
            const auto sel_start_byte = m_WorkingSet->ToGlobalByteOffset(sel_start);
            const auto sel_end_byte = m_WorkingSet->ToGlobalByteOffset(sel_end);
            [self.delegate textModeView:self setSelection:CFRangeMake(sel_start_byte, sel_end_byte - sel_start_byte)];
        }
        else
            [self.delegate textModeView:self setSelection:CFRangeMake(-1, 0)];
    }
}

- (void)handleSelectionWithDoubleClick:(NSEvent *_Nonnull)_event
{
    if( !self.delegate )
        return;

    const auto view_coords = [self convertPoint:_event.locationInWindow fromView:nil];
    const auto frame_coords = [self viewCoordsToTextFrameCoords:view_coords];
    const auto [sel_start, sel_end] = m_Frame->WordRangeForPosition(frame_coords);
    const auto sel_start_byte = m_WorkingSet->ToGlobalByteOffset(sel_start);
    const auto sel_end_byte = m_WorkingSet->ToGlobalByteOffset(sel_end);
    [self.delegate textModeView:self setSelection:CFRangeMake(sel_start_byte, sel_end_byte - sel_start_byte)];
}

- (void)handleSelectionWithTripleClick:(NSEvent *_Nonnull)_event
{
    if( !self.delegate )
        return;

    const auto view_coords = [self convertPoint:_event.locationInWindow fromView:nil];
    const auto frame_coords = [self viewCoordsToTextFrameCoords:view_coords];
    int line_no = m_Frame->LineIndexForPosition(frame_coords);
    if( line_no < 0 || line_no >= m_Frame->LinesNumber() )
        return;

    const auto &i = m_Frame->Line(line_no);
    const auto sel_start_byte = i.BytesStart();
    const auto sel_end_byte = i.BytesEnd();
    const auto global_selection = CFRangeMake(static_cast<long>(sel_start_byte) + m_Frame->WorkingSet().GlobalOffset(),
                                              static_cast<long>(sel_end_byte) - static_cast<long>(sel_start_byte));

    [self.delegate textModeView:self setSelection:global_selection];
}

- (void)refreshAppearanceColorsRebuildingAtlas:(bool)_rebuild_atlas
{
    if( m_Theme == nullptr )
        return;
    [self performWithEffectiveAppearance:^{
      if( _rebuild_atlas )
          self->m_GlyphAtlas =
              nc::viewer::MonospaceGlyphAtlas::Build((__bridge CTFontRef)self->m_Theme->Font(), self->m_FontInfo);
      self->m_SecondaryHighlightColor =
          nc::base::CFPtr<CGColorRef>{[NSColor.findHighlightColor colorWithAlphaComponent:0.28].CGColor};
      self->m_ResolvedAppearance = self.effectiveAppearance;
      if( self->m_Frame ) {
          const auto colors = [self themeForegroundColors];
          std::array<CGColorRef, nc::viewer::hl::kStyleCount> raw_colors{};
          for( size_t i = 0; i < raw_colors.size(); ++i )
              raw_colors[i] = colors[i].get();
          self->m_Frame->UpdateForegroundColors(raw_colors);
      }
    }];
    [self setNeedsDisplay:true];
}

- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    if( self.window == nil || m_Theme == nullptr )
        return;
    NSAppearance *const current = self.effectiveAppearance;
    if( m_ResolvedAppearance != current && ![m_ResolvedAppearance isEqual:current] )
        [self refreshAppearanceColorsRebuildingAtlas:false];
}

- (void)viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    [self refreshAppearanceColorsRebuildingAtlas:true];
}

- (void)themeHasChanged
{
    m_FontInfo = nc::utility::FontGeometryInfo{(__bridge CTFontRef)m_Theme->Font()};
    [self performWithEffectiveAppearance:^{
      self->m_GlyphAtlas =
          nc::viewer::MonospaceGlyphAtlas::Build((__bridge CTFontRef)self->m_Theme->Font(), self->m_FontInfo);
      self->m_SecondaryHighlightColor =
          nc::base::CFPtr<CGColorRef>{[NSColor.findHighlightColor colorWithAlphaComponent:0.28].CGColor};
      self->m_ResolvedAppearance = self.effectiveAppearance;
      self->m_VerticalScroller.backdropColor = self->m_Theme->ViewerBackgroundColor();
      self->m_HorizontalScroller.backdropColor = self->m_Theme->ViewerBackgroundColor();
    }];
    const auto new_frame = [self buildLayout];
    m_VerticalLineOffset = FindEqualVerticalOffsetForRebuiltFrame(*m_Frame, m_VerticalLineOffset, *new_frame);
    m_Frame = new_frame;
    [self scrollPositionDidChange];
    [self setNeedsDisplay:true];
}

- (void)highlightingHasChanged
{
    if( m_Frame && &m_Frame->WorkingSet() == m_WorkingSet.get() ) {
        m_Frame->UpdateHighlighting(m_WorkingSetHighlighting);
    }
    else {
        m_Frame = [self buildLayout];
    }
    [self setNeedsDisplay:true];
}

- (void)syntaxHighlightingEnabled:(bool)_enabled
{
    if( m_EnableSyntaxHighlighting == _enabled ) {
        return;
    }
    m_EnableSyntaxHighlighting = _enabled;
    [self rebuildHighlightingAndFrame];
}

- (void)setHighlightingLanguage:(const std::string &)_language
{
    if( m_Language == _language ) {
        return; // nothing to do
    }

    m_Language = _language;
    [self rebuildHighlightingAndFrame];
}

- (void)setSearchHighlightRanges:(const std::vector<CFRange> &)_ranges
{
    m_SearchHighlightRanges = _ranges;
    [self setNeedsDisplay:true];
}

@end

namespace nc::viewer {

static int FindEqualVerticalOffsetForRebuiltFrame(const TextModeFrame &old_frame,
                                                  const int old_vertical_offset,
                                                  const TextModeFrame &new_frame)
{
    if( &old_frame.WorkingSet() == &new_frame.WorkingSet() ) {
        if( old_vertical_offset < 0 ) {
            // offseting the old frame before the first line => offset remains the same
            return old_vertical_offset;
        }
        else if( old_vertical_offset >= old_frame.LinesNumber() ) {
            // offseting the old frame after the last line => keep the delta the same
            const auto delta_offset = old_vertical_offset - old_frame.LinesNumber();
            return new_frame.LinesNumber() + delta_offset;
        }
        else {
            // some old line was an offset target - find the closest equivalent line in the
            // new frame.
            const auto &old_line = old_frame.Line(old_vertical_offset);
            const auto old_byte_offset = old_line.BytesStart();
            const auto closest = FindClosestLineIndex(
                new_frame.Lines().data(), new_frame.Lines().data() + new_frame.LinesNumber(), old_byte_offset);
            return closest;
        }
    }
    else {
        const auto old_global_offset = old_frame.WorkingSet().GlobalOffset();
        const auto new_global_offset = new_frame.WorkingSet().GlobalOffset();

        if( old_vertical_offset < 0 ) {
            // this situation is rather weird, so let's just clamp the offset
            return 0;
        }
        else if( old_vertical_offset >= old_frame.LinesNumber() ) {
            // offseting the old frame after the last line => find the equivalent line
            // and offset that one by the same lines delta
            const auto delta_offset = old_vertical_offset - old_frame.LinesNumber();
            if( old_frame.LinesNumber() == 0 )
                return delta_offset;
            const auto &last_old_line = old_frame.Line(old_frame.LinesNumber() - 1);
            const auto old_byte_offset = last_old_line.BytesStart();
            const auto new_byte_offset = old_byte_offset + old_global_offset - new_global_offset;
            if( new_byte_offset < 0 || new_byte_offset > std::numeric_limits<int>::max() )
                return 0; // can't possibly satisfy
            const auto closest = FindClosestLineIndex(new_frame.Lines().data(),
                                                      new_frame.Lines().data() + new_frame.LinesNumber(),
                                                      static_cast<int>(new_byte_offset));
            return closest + delta_offset;
        }
        else {
            // general case - get the line and find the closest in the new frame
            const auto &old_line = old_frame.Line(old_vertical_offset);
            const auto old_byte_offset = old_line.BytesStart();
            const auto new_byte_offset = old_byte_offset + old_global_offset - new_global_offset;
            if( new_byte_offset < 0 || new_byte_offset > std::numeric_limits<int>::max() )
                return 0; // can't possibly satisfy
            const auto closest = FindClosestLineIndex(new_frame.Lines().data(),
                                                      new_frame.Lines().data() + new_frame.LinesNumber(),
                                                      static_cast<int>(new_byte_offset));
            return closest;
        }
    }
}

static TextModeScrollPosition CalculateScrollPosition(const TextModeFrame &_frame,
                                                      const DataBackend &_backend,
                                                      const NSSize _view_size,
                                                      const int _vertical_line_offset,
                                                      const double _vertical_px_offset)
{
    const auto line_height = _frame.FontGeometryInfo().LineHeight();
    assert(line_height > 0.);

    TextModeScrollPosition scroll_position;
    scroll_position.position = 0.;
    scroll_position.proportion = 1.;

    if( _backend.IsFullCoverage() ) {
        // calculate based on real pixel-wise position
        const auto full_height = _frame.LinesNumber() * line_height;
        if( full_height > _view_size.height ) {
            scroll_position.position =
                ((_vertical_line_offset * line_height) + _vertical_px_offset) / (full_height - _view_size.height);
            scroll_position.proportion = _view_size.height / full_height;
        }
        else { /* handled by the default initialization */
        }
    }
    else {
        // calculate based on byte-wise information
        if( _vertical_line_offset >= 0 && _vertical_line_offset < _frame.LinesNumber() ) {
            const auto first_line_index = _vertical_line_offset;
            const auto &first_line = _frame.Line(first_line_index);
            const auto lines_per_view = static_cast<int>(std::floor(_view_size.height / line_height));
            const auto last_line_index = std::min(first_line_index + lines_per_view - 1, _frame.LinesNumber() - 1);
            const auto &last_line = _frame.Line(last_line_index);
            const auto bytes_total = static_cast<int64_t>(_backend.FileSize());
            const auto bytes_on_screen = int64_t(last_line.BytesEnd() - first_line.BytesStart());
            const auto screen_start = first_line.BytesStart() + _frame.WorkingSet().GlobalOffset();
            scroll_position.position = double(screen_start) / double(bytes_total - bytes_on_screen);
            scroll_position.proportion = double(bytes_on_screen) / double(bytes_total);
        }
        else { /* handled by the default initialization */
        }
    }

    // Since this function doesn't fully trust the incoming parameters - this check in the end
    // to cause less confusion to AppKit in possible corner cases:
    scroll_position.position = std::clamp(scroll_position.position, 0., 1.);
    scroll_position.proportion = std::clamp(scroll_position.proportion, 0., 1.);
    return scroll_position;
}

static int64_t CalculateGlobalBytesOffsetFromScrollPosition(const TextModeFrame &_frame,
                                                            const DataBackend &_backend,
                                                            const NSSize _view_size,
                                                            int _vertical_line_offset,
                                                            const double _scroll_knob_position)
{
    const auto line_height = _frame.FontGeometryInfo().LineHeight();
    if( _vertical_line_offset >= 0 && _vertical_line_offset < _frame.LinesNumber() ) {
        const auto first_line_index = _vertical_line_offset;
        const auto &first_line = _frame.Line(first_line_index);
        const auto lines_per_view = static_cast<int>(std::floor(_view_size.height / line_height));
        const auto last_line_index = std::min(first_line_index + lines_per_view - 1, _frame.LinesNumber() - 1);
        const auto &last_line = _frame.Line(last_line_index);
        const auto bytes_total = static_cast<int64_t>(_backend.FileSize());
        const auto bytes_on_screen = static_cast<int64_t>(last_line.BytesEnd() - first_line.BytesStart());
        assert(bytes_total >= bytes_on_screen);
        return static_cast<int64_t>(_scroll_knob_position * double(bytes_total - bytes_on_screen));
    }
    else {
        return 0; // currently not handling in a reasonable manner.
    }
}

static std::optional<int> FindVerticalLineToScrollToBytesOffsetWithFrame(const TextModeFrame &_frame,
                                                                         const DataBackend &_backend,
                                                                         const NSSize _view_size,
                                                                         const int64_t _global_offset)
{
    if( _frame.Empty() ) {
        // edge-case - let's pretend that we found the line at the beginning
        return 0;
    }

    const auto line_height = _frame.FontGeometryInfo().LineHeight();
    const auto lines_per_view = static_cast<int>(std::floor(_view_size.height / line_height));
    const auto working_set_pos = _frame.WorkingSet().GlobalOffset();
    const auto working_set_len = static_cast<int64_t>(_frame.WorkingSet().BytesLength());
    const auto file_size = static_cast<int64_t>(_backend.FileSize());

    if( _global_offset >= working_set_pos && _global_offset < working_set_pos + working_set_len ) {
        // seems that we can satisfy this request immediately, without I/O
        const auto local_offset = static_cast<int>(_global_offset - working_set_pos);
        const auto first_line = _frame.Lines().data();
        const auto last_line = first_line + _frame.LinesNumber();
        const int closest = FindFloorClosestLineIndex(first_line, last_line, local_offset);
        if( closest + lines_per_view < _frame.LinesNumber() ) {
            // check that we will fill the whole screen after the scrolling
            return closest;
        }
        else if( working_set_pos + working_set_len == file_size ) {
            // special case if we're already at the bottom of the screen
            return std::clamp(_frame.LinesNumber() - lines_per_view, 0, _frame.LinesNumber() - 1);
        }
    }
    else if( _global_offset == file_size && working_set_pos + working_set_len == file_size ) {
        // special case if we're already at the bottom of the screen
        return std::clamp(_frame.LinesNumber() - lines_per_view, 0, _frame.LinesNumber() - 1);
    }
    return std::nullopt;
}

static double CalculateVerticalPxPositionFromScrollPosition(const TextModeFrame &_frame,
                                                            const NSSize _view_size,
                                                            const double _scroll_knob_position)
{
    const auto line_height = _frame.FontGeometryInfo().LineHeight();
    const auto full_height = _frame.LinesNumber() * line_height;
    if( full_height <= _view_size.height )
        return 0.;
    return _scroll_knob_position * (full_height - _view_size.height);
}

} // namespace nc::viewer
