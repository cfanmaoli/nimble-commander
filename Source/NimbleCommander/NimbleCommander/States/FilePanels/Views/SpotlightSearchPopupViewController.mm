// Copyright (C) 2016-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#include <NimbleCommander/Core/SimpleComboBoxPersistentDataSource.h>
#include "SpotlightSearchPopupViewController.h"

static const auto g_ConfigHistoryPath = "filePanel.findWithSpotlightPopup.queries";

@interface SpotlightSearchPopupViewController ()

@property(nonatomic) IBOutlet NSComboBox *queryComboBox;

@end

@implementation SpotlightSearchPopupViewController {
    SimpleComboBoxPersistentDataSource *m_QueryHistory;
    std::function<void(const std::string &)> m_Handler;
}

@synthesize handler = m_Handler;
@synthesize queryComboBox;

- (instancetype)init
{
    return [super initWithNibName:nil bundle:nil];
}

- (void)loadView
{
    NSView *const root = [[NSView alloc] initWithFrame:NSMakeRect(0., 0., 290., 85.)];
    root.translatesAutoresizingMaskIntoConstraints = false;

    NSTextField *const label = [NSTextField labelWithString:NSLocalizedString(@"Find with Spotlight:", "")];
    label.translatesAutoresizingMaskIntoConstraints = false;
    [root addSubview:label];

    NSComboBox *const combo = [[NSComboBox alloc] initWithFrame:NSZeroRect];
    combo.translatesAutoresizingMaskIntoConstraints = false;
    combo.placeholderString = NSLocalizedString(@"Enter search criteria", "");
    combo.usesSingleLineMode = true;
    combo.target = self;
    combo.action = @selector(onQueryComboBox:);
    [root addSubview:combo];
    self.queryComboBox = combo;

    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:root.topAnchor constant:20.],
        [label.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.],
        [label.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.],

        [combo.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:8.],
        [combo.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20.],
        [combo.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20.],
        [combo.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-20.],
        [combo.widthAnchor constraintEqualToConstant:250.],
    ]];

    self.view = root;
}

- (void)viewDidLoad
{
    [super viewDidLoad];

    m_QueryHistory = [[SimpleComboBoxPersistentDataSource alloc] initWithStateConfigPath:g_ConfigHistoryPath];
    self.queryComboBox.usesDataSource = true;
    self.queryComboBox.dataSource = m_QueryHistory;
}

- (IBAction)onQueryComboBox:(id) [[maybe_unused]] _sender
{
    NSString *query = self.queryComboBox.stringValue;

    if( query == nil || query.length == 0 )
        return;

    [m_QueryHistory reportEnteredItem:query];

    if( m_Handler )
        m_Handler(query.UTF8String);

    [self.view.window performClose:nil];
}

- (void)popoverDidClose:(NSNotification *)notification
{
    static_cast<NSPopover *>(notification.object).contentViewController = nil; // here we are
}

@end
