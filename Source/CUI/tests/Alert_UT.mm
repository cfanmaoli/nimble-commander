// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <CUI/Alert.h>
#include <catch2/catch_all.hpp>

#define PREFIX "CUI::Alert "

TEST_CASE(PREFIX "forwards properties and buttons to backing NSAlert")
{
    Alert *const alert = [[Alert alloc] init];
    REQUIRE(alert != nil);

    alert.messageText = @"Test Message";
    alert.informativeText = @"More details";
    alert.alertStyle = NSAlertStyleCritical;
    alert.showsHelp = YES;
    alert.helpAnchor = @"help-anchor";

    CHECK([alert.messageText isEqualToString:@"Test Message"]);
    CHECK([alert.informativeText isEqualToString:@"More details"]);
    CHECK(alert.alertStyle == NSAlertStyleCritical);
    CHECK(alert.showsHelp == YES);
    CHECK([alert.helpAnchor isEqualToString:@"help-anchor"]);

    NSButton *const ok = [alert addButtonWithTitle:@"OK"];
    NSButton *const cancel = [alert addButtonWithTitle:@"Cancel"];
    REQUIRE(alert.buttons.count == 2);
    CHECK(alert.buttons[0] == ok);
    CHECK(alert.buttons[1] == cancel);
}

TEST_CASE(PREFIX "attaches window controller handling arrow navigation")
{
    Alert *const alert = [[Alert alloc] init];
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
    Alert *const alert = [Alert alertWithError:err];
    REQUIRE(alert != nil);
    CHECK([alert.messageText isEqualToString:@"Something failed"]);
    CHECK(alert.window.windowController != nil);
}
