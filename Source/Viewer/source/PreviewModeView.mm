// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PreviewModeView.h"
#include <Quartz/Quartz.h>
#include <Utility/StringExtras.h>
#include <atomic>

@implementation NCViewerPreviewModeView {
    std::filesystem::path m_Path;
    const nc::viewer::Theme *m_Theme;
    QLPreviewView *m_Preview;
    NSTextField *m_StatusLabel;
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

        [self ensurePreviewView];

        m_StatusLabel = [NSTextField labelWithString:@""];
        m_StatusLabel.translatesAutoresizingMaskIntoConstraints = false;
        m_StatusLabel.alignment = NSTextAlignmentCenter;
        m_StatusLabel.textColor = NSColor.secondaryLabelColor;
        m_StatusLabel.lineBreakMode = NSLineBreakByWordWrapping;
        m_StatusLabel.maximumNumberOfLines = 0;
        m_StatusLabel.hidden = true;
        [self addSubview:m_StatusLabel];
        [NSLayoutConstraint activateConstraints:@[
            [m_StatusLabel.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [m_StatusLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_StatusLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:24.],
            [m_StatusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-24.],
        ]];

        if( !m_Path.empty() ) {
            if( NSString *const ns_path = [NSString stringWithUTF8StdString:m_Path]; ns_path.length > 0 )
                m_Preview.previewItem = [NSURL fileURLWithPath:ns_path];
        }
    }
    return self;
}

- (void)ensurePreviewView
{
    if( m_Preview != nil )
        return;
    m_Preview = [[QLPreviewView alloc] initWithFrame:NSMakeRect(0, 0, self.bounds.size.width, self.bounds.size.height)];
    m_Preview.shouldCloseWithWindow = false;
    m_Preview.translatesAutoresizingMaskIntoConstraints = false;
    [self addFillingSubview:m_Preview];
    if( m_StatusLabel != nil )
        [self addSubview:m_StatusLabel positioned:NSWindowAbove relativeTo:m_Preview];
}

- (void)closePreviewIfNeeded
{
    if( m_Closed.exchange(true) )
        return;
    m_Preview.previewItem = nil;
    [m_Preview close];
}

- (void)releasePreviewForUnmount
{
    m_Path.clear();
    if( m_Preview != nil ) {
        m_Preview.previewItem = nil;
        [m_Preview close];
        [m_Preview removeFromSuperview];
        m_Preview = nil;
    }
    m_Closed.store(false);
    m_StatusLabel.hidden = true;
}

- (void)showStatusMessage:(NSString *)_message
{
    if( m_Closed )
        return;
    m_Path.clear();
    m_Preview.previewItem = nil;
    m_Preview.hidden = (_message.length > 0);
    m_StatusLabel.stringValue = _message ?: @"";
    m_StatusLabel.hidden = (_message.length == 0);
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
    m_StatusLabel.hidden = true;
    m_StatusLabel.stringValue = @"";
    if( !m_Path.empty() ) {
        [self ensurePreviewView];
        m_Preview.hidden = false;
        m_Preview.previewItem = nil;
        if( NSString *const ns_path = [NSString stringWithUTF8StdString:m_Path]; ns_path.length > 0 )
            m_Preview.previewItem = [NSURL fileURLWithPath:ns_path];
    }
    else if( m_Preview != nil ) {
        m_Preview.previewItem = nil;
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
