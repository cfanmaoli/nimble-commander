// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <CUI/Alert.h>
#include <catch2/catch_all.hpp>

#define PREFIX "CUI::NCAlert "

TEST_CASE(PREFIX "forwards properties, accessoryView, and buttons to backing NSAlert")
{
    NCAlert *const alert = [[NCAlert alloc] init];
    REQUIRE(alert != nil);

    alert.messageText = @"Test Message";
    alert.informativeText = @"More details";
    alert.alertStyle = NSAlertStyleCritical;
    alert.showsHelp = YES;
    alert.helpAnchor = @"help-anchor";
    NSView *const accessory = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 40, 20)];
    alert.accessoryView = accessory;

    CHECK([alert.messageText isEqualToString:@"Test Message"]);
    CHECK([alert.informativeText isEqualToString:@"More details"]);
    CHECK(alert.alertStyle == NSAlertStyleCritical);
    CHECK(alert.showsHelp == YES);
    CHECK([alert.helpAnchor isEqualToString:@"help-anchor"]);
    CHECK(alert.accessoryView == accessory);
    alert.accessoryView = nil;
    CHECK(alert.accessoryView == nil);

    NSButton *const ok = [alert addButtonWithTitle:@"OK"];
    NSButton *const cancel = [alert addButtonWithTitle:@"Cancel"];
    REQUIRE(alert.buttons.count == 2);
    CHECK(alert.buttons[0] == ok);
    CHECK(alert.buttons[1] == cancel);
}

TEST_CASE(PREFIX "attaches window controller handling arrow navigation")
{
    NCAlert *const alert = [[NCAlert alloc] init];
    [alert addButtonWithTitle:@"First"];
    [alert addButtonWithTitle:@"Second"];

    NSWindowController *const wc = alert.window.windowController;
    REQUIRE(wc != nil);
    CHECK([wc respondsToSelector:@selector(moveLeft:)]);
    CHECK([wc respondsToSelector:@selector(moveRight:)]);

    REQUIRE_NOTHROW([wc moveRight:nil]);
    REQUIRE_NOTHROW([wc moveLeft:nil]);
}

TEST_CASE(PREFIX "alertWithError creates Alert populated from NSError")
{
    NSError *const err = [NSError errorWithDomain:@"CUIUTDomain"
                                             code:42
                                         userInfo:@{NSLocalizedDescriptionKey: @"Something failed"}];
    NCAlert *const alert = [NCAlert alertWithError:err];
    REQUIRE(alert != nil);
    CHECK([alert.messageText isEqualToString:@"Something failed"]);
    CHECK(alert.window.windowController != nil);
}
