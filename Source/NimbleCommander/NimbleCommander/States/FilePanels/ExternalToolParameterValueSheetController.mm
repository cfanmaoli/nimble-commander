// Copyright (C) 2016-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include "ExternalToolParameterValueSheetController.h"
#include <Utility/StringExtras.h>
#include <Utility/ObjCpp.h>

@interface ExternalToolParameterValueSheetController ()

@property(nonatomic) NSButton *okButton;
@property(nonatomic, strong) NSStackView *stackView;
@property(nonatomic, strong) NSTextField *promptLabel;

@end

@implementation ExternalToolParameterValueSheetController {
    std::vector<std::string> m_ValueNames;
    std::vector<std::string> m_Values;
    std::vector<NSTextField *> m_ValueFields;
    std::string m_ToolName;
}

@synthesize values = m_Values;
@synthesize okButton;
@synthesize stackView;
@synthesize promptLabel;

- (id)initWithValueNames:(std::vector<std::string>)_names toolName:(const std::string &)_name
{
    self = [super init];
    if( self ) {
        assert(!_names.empty());
        m_ValueNames = std::move(_names);
        m_ToolName = _name;
    }
    return self;
}

- (void)loadWindow
{
    NSWindow *const win =
        [[NSWindow alloc] initWithContentRect:NSMakeRect(0., 0., 438., 193.)
                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                              NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                      backing:NSBackingStoreBuffered
                                        defer:true];
    win.releasedWhenClosed = false;
    win.autorecalculatesKeyViewLoop = true;
    win.allowsToolTipsWhenApplicationIsInactive = false;

    NSView *const content = win.contentView;

    NSTextField *const prompt = [NSTextField labelWithString:@""];
    prompt.translatesAutoresizingMaskIntoConstraints = false;
    prompt.alignment = NSTextAlignmentCenter;
    prompt.lineBreakMode = NSLineBreakByTruncatingTail;
    [content addSubview:prompt];
    self.promptLabel = prompt;

    NSStackView *const stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    stack.translatesAutoresizingMaskIntoConstraints = false;
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.distribution = NSStackViewDistributionFill;
    stack.spacing = 10.;
    [content addSubview:stack];
    self.stackView = stack;

    NSButton *const ok_btn = [NSButton buttonWithTitle:NSLocalizedString(@"OK", "")
                                                target:self
                                                action:@selector(onOK:)];
    ok_btn.translatesAutoresizingMaskIntoConstraints = false;
    ok_btn.bezelStyle = NSBezelStyleRounded;
    ok_btn.keyEquivalent = @"\r";
    [content addSubview:ok_btn];
    self.okButton = ok_btn;

    NSButton *const cancel_btn = [NSButton buttonWithTitle:NSLocalizedString(@"Cancel", "")
                                                    target:self
                                                    action:@selector(onCancel:)];
    cancel_btn.translatesAutoresizingMaskIntoConstraints = false;
    cancel_btn.bezelStyle = NSBezelStyleRounded;
    cancel_btn.keyEquivalent = @"\x1b";
    [content addSubview:cancel_btn];

    [NSLayoutConstraint activateConstraints:@[
        [prompt.topAnchor constraintEqualToAnchor:content.topAnchor constant:20.],
        [prompt.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [prompt.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],

        [stack.topAnchor constraintEqualToAnchor:prompt.bottomAnchor constant:14.],
        [stack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20.],
        [stack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [stack.widthAnchor constraintGreaterThanOrEqualToConstant:398.],

        [ok_btn.topAnchor constraintEqualToAnchor:stack.bottomAnchor constant:20.],
        [ok_btn.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20.],
        [ok_btn.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-20.],
        [ok_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],

        [cancel_btn.trailingAnchor constraintEqualToAnchor:ok_btn.leadingAnchor constant:-12.],
        [cancel_btn.centerYAnchor constraintEqualToAnchor:ok_btn.centerYAnchor],
        [cancel_btn.widthAnchor constraintGreaterThanOrEqualToConstant:80.],
    ]];

    self.window = win;
}

- (void)windowDidLoad
{
    [super windowDidLoad];

    auto prompt_fmt = NSLocalizedString(@"Please provide parameters to run \"%@\"", "");
    self.promptLabel.stringValue =
        [NSString localizedStringWithFormat:prompt_fmt, [NSString stringWithUTF8StdString:m_ToolName]];

    m_Values.resize(m_ValueNames.size());
    int index = 0;
    for( auto &value_name : m_ValueNames ) {
        const auto label = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 0, 0)];
        label.stringValue =
            !value_name.empty()
                ? [NSString stringWithUTF8StdString:(value_name + ":")]
                : [NSString stringWithFormat:NSLocalizedString(@"Parameter #%d:", "Fallback parameter label"), index];
        label.bordered = false;
        label.editable = false;
        label.drawsBackground = false;
        [self.stackView addView:label inGravity:NSStackViewGravityBottom];

        const auto value = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 0, 0)];
        value.stringValue = @"";
        value.bordered = true;
        value.editable = true;
        value.drawsBackground = true;
        value.continuous = true;
        m_ValueFields.emplace_back(value);
        [self.stackView addView:value inGravity:NSStackViewGravityBottom];

        [self.stackView setCustomSpacing:4. afterView:label];
        ++index;
    }
}

- (IBAction)onOK:(id) [[maybe_unused]] _sender
{
    for( size_t index = 0; index != m_Values.size(); ++index ) {
        m_Values[index] = m_ValueFields[index].stringValue.UTF8String;
    }

    [self endSheet:NSModalResponseOK];
}

- (IBAction)onCancel:(id) [[maybe_unused]] _sender
{
    [self endSheet:NSModalResponseCancel];
}

@end
