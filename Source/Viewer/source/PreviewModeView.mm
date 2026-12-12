// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PreviewModeView.h"
#include <Quartz/Quartz.h>
#include <Utility/StringExtras.h>
#include <atomic>

@implementation NCViewerPreviewModeView {
    std::filesystem::path m_Path;
    const nc::viewer::Theme *m_Theme;
    QLPreviewView *m_Preview;
    std::atomic_bool m_Closed;
}

- (instancetype)initWithFrame:(NSRect)_frame
                         path:(const std::filesystem::path &)_path
                        theme:(const nc::viewer::Theme &)_theme
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        m_Path = _path;
        m_Theme = &_theme;
        m_Closed = false;

        m_Preview = [[QLPreviewView alloc] initWithFrame:NSMakeRect(0, 0, _frame.size.width, _frame.size.height)];
        m_Preview.shouldCloseWithWindow = false;
        m_Preview.translatesAutoresizingMaskIntoConstraints = false;
        [self addFillingSubview:m_Preview];

        if( !m_Path.empty() ) {
            if( NSString *const ns_path = [NSString stringWithUTF8StdString:m_Path]; ns_path.length > 0 )
                m_Preview.previewItem = [NSURL fileURLWithPath:ns_path];
        }
    }
    return self;
}

- (void)closePreviewIfNeeded
{
    if( m_Closed.exchange(true) )
        return;
    m_Preview.previewItem = nil;
    [m_Preview close];
}

- (void)dealloc
{
    [self closePreviewIfNeeded];
}

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];
    if( self.superview == nil )
        [self closePreviewIfNeeded];
}

- (void)attachToNewFilepath:(std::filesystem::path)_path
{
    if( m_Closed )
        return;
    m_Path = std::move(_path);
    m_Preview.previewItem = nil;
    if( !m_Path.empty() ) {
        if( NSString *const ns_path = [NSString stringWithUTF8StdString:m_Path]; ns_path.length > 0 )
            m_Preview.previewItem = [NSURL fileURLWithPath:ns_path];
    }
}

- (void)addFillingSubview:(NSView *)_view
{
    [self addSubview:_view];
    const auto views = NSDictionaryOfVariableBindings(_view);
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(==0)-[_view]-(==0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|-(==0)-[_view]-(==0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
}

- (void)drawRect:(NSRect)_dirty_rect
{
    const auto context = NSGraphicsContext.currentContext.CGContext;
    CGContextSetFillColorWithColor(context, m_Theme->ViewerBackgroundColor().CGColor);
    CGContextFillRect(context, NSRectToCGRect(self.bounds));
}

- (void)themeHasChanged
{
    [self setNeedsDisplay:true];
}

@end
