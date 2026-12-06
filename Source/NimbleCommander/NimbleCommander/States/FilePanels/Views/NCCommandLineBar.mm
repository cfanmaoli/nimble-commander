// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include "NCCommandLineBar.h"
#include "../Helpers/PanelCommandLine.h"
#include <Utility/ObjCpp.h>
#include <Utility/StringExtras.h>

using nc::panel::cmdline::History;
using nc::panel::cmdline::HistoryCursor;

static const double g_Height = 28.;
static const double g_Margin = 8.;
static const double g_MessageSpacing = 6.;

@implementation NCCommandLineBar {
    const History *m_History;
    HistoryCursor m_Cursor;
    NSTextField *m_Prompt;
    NSTextField *m_Field;
    NSTextField *m_Message;
    // While a message is shown, it sits between the field and the right edge; otherwise the field reaches the edge.
    NSArray<NSLayoutConstraint *> *m_WithMessage;
    NSLayoutConstraint *m_WithoutMessage;
}

@synthesize delegate;

- (instancetype)initWithHistory:(const History &)_history
{
    self = [super initWithFrame:NSMakeRect(0, 0, 400, g_Height)];
    if( self ) {
        m_History = &_history;

        m_Prompt = [NSTextField labelWithString:@""];
        m_Prompt.translatesAutoresizingMaskIntoConstraints = false;
        m_Prompt.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        m_Prompt.textColor = NSColor.secondaryLabelColor;
        m_Prompt.lineBreakMode = NSLineBreakByTruncatingHead;
        m_Prompt.cell.usesSingleLineMode = true;
        [m_Prompt setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow - 1
                                           forOrientation:NSLayoutConstraintOrientationHorizontal];
        [m_Prompt setContentHuggingPriority:NSLayoutPriorityDefaultHigh
                             forOrientation:NSLayoutConstraintOrientationHorizontal];
        [self addSubview:m_Prompt];

        m_Field = [NSTextField textFieldWithString:@""];
        m_Field.translatesAutoresizingMaskIntoConstraints = false;
        m_Field.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        m_Field.bezelStyle = NSTextFieldSquareBezel;
        m_Field.usesSingleLineMode = true;
        m_Field.cell.scrollable = true;
        m_Field.cell.wraps = false;
        m_Field.placeholderString = NSLocalizedString(@"Folder or file to go to, or !command to run in the terminal",
                                                      "Placeholder of the command line below the panels");
        m_Field.delegate = self;
        [m_Field setContentHuggingPriority:NSLayoutPriorityDefaultLow - 1
                            forOrientation:NSLayoutConstraintOrientationHorizontal];
        [self addSubview:m_Field];

        m_Message = [NSTextField labelWithString:@""];
        m_Message.translatesAutoresizingMaskIntoConstraints = false;
        m_Message.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
        m_Message.textColor = NSColor.systemRedColor;
        m_Message.lineBreakMode = NSLineBreakByTruncatingTail;
        m_Message.cell.usesSingleLineMode = true;
        m_Message.hidden = true;
        [m_Message setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow - 2
                                            forOrientation:NSLayoutConstraintOrientationHorizontal];
        [self addSubview:m_Message];

        const auto views = NSDictionaryOfVariableBindings(m_Prompt, m_Field);
        [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(8)-[m_Prompt]-(4)-[m_Field(>=120)]"
                                                                     options:NSLayoutFormatAlignAllCenterY
                                                                     metrics:nil
                                                                       views:views]];
        [m_Field.centerYAnchor constraintEqualToAnchor:self.centerYAnchor].active = true;
        [m_Message.centerYAnchor constraintEqualToAnchor:m_Field.centerYAnchor].active = true;
        m_WithMessage = @[
            [m_Message.leadingAnchor constraintEqualToAnchor:m_Field.trailingAnchor constant:g_MessageSpacing],
            [m_Message.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-g_Margin]
        ];
        m_WithoutMessage = [m_Field.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-g_Margin];
        m_WithoutMessage.active = true;

        // Long folders and messages are truncated rather than squeezing the field.
        for( NSView *view in @[m_Prompt, m_Message] )
            [view.widthAnchor constraintLessThanOrEqualToAnchor:self.widthAnchor multiplier:0.4].active = true;
    }
    return self;
}

- (double)preferredHeight
{
    return g_Height;
}

- (NSString *)prompt
{
    return m_Prompt.stringValue;
}

- (void)setPrompt:(NSString *)_prompt
{
    m_Prompt.stringValue = _prompt ? _prompt : @"";
    m_Prompt.toolTip = _prompt;
}

- (NSString *)text
{
    return m_Field.stringValue;
}

- (void)setText:(NSString *)_text
{
    m_Cursor.Reset();
    [self setFieldText:_text];
}

// Sets the text without ending a walk through the history.
- (void)setFieldText:(NSString *)_text
{
    m_Field.stringValue = _text ? _text : @"";
    [self moveCaretToEnd];
}

- (bool)isEditing
{
    NSResponder *const responder = self.window.firstResponder;
    if( responder == m_Field )
        return true;
    // While editing, the window's field editor is the first responder, and the field is its delegate.
    if( auto text_view = nc::objc_cast<NSTextView>(responder) )
        return text_view.isFieldEditor && text_view.delegate == static_cast<id>(m_Field);
    return false;
}

- (void)focus
{
    if( !self.isEditing )
        [self.window makeFirstResponder:m_Field];
    [self moveCaretToEnd];
}

- (void)moveCaretToEnd
{
    if( NSText *const editor = m_Field.currentEditor )
        editor.selectedRange = NSMakeRange(m_Field.stringValue.length, 0);
}

- (void)showMessage:(NSString *)_message
{
    const bool show = _message.length != 0;
    m_Message.stringValue = show ? _message : @"";
    m_Message.toolTip = _message;
    m_Message.hidden = !show;
    if( show ) {
        m_WithoutMessage.active = false;
        [NSLayoutConstraint activateConstraints:m_WithMessage];
    }
    else {
        [NSLayoutConstraint deactivateConstraints:m_WithMessage];
        m_WithoutMessage.active = true;
    }
}

- (void)clearMessage
{
    [self showMessage:nil];
}

- (void)controlTextDidChange:(NSNotification *) [[maybe_unused]] _notification
{
    // An edited line is a new one: Up starts again from the newest entry.
    m_Cursor.Reset();
    [self clearMessage];
}

- (void)controlTextDidEndEditing:(NSNotification *) [[maybe_unused]] _notification
{
    m_Cursor.Reset();
}

- (void)showHistoryEntry:(const std::optional<std::string> &)_entry
{
    if( !_entry )
        return;
    [self setFieldText:[NSString stringWithUTF8StdStringFallback:*_entry]];
    [self clearMessage];
}

- (BOOL)control:(NSControl *) [[maybe_unused]] _control
               textView:(NSTextView *)_text_view
    doCommandBySelector:(SEL)_selector
{
    // While an input method composes text, Return, Escape and the arrows belong to it.
    if( _text_view.hasMarkedText )
        return false;

    if( _selector == @selector(insertNewline:) ) {
        [self.delegate commandLineBar:self didSubmitLine:m_Field.stringValue];
        return true;
    }
    if( _selector == @selector(cancelOperation:) ) {
        [self.delegate commandLineBarDidCancel:self];
        return true;
    }
    if( _selector == @selector(moveUp:) ) {
        const std::string current = nc::panel::cmdline::ToUTF8(m_Field.stringValue).value_or(std::string{});
        [self showHistoryEntry:m_Cursor.Previous(*m_History, current)];
        return true;
    }
    if( _selector == @selector(moveDown:) ) {
        [self showHistoryEntry:m_Cursor.Next(*m_History)];
        return true;
    }
    if( _selector == @selector(insertTab:) || _selector == @selector(insertBacktab:) ) {
        // Tab would move the focus somewhere along the key view loop; keep it in the command line.
        return true;
    }
    return false;
}

@end
