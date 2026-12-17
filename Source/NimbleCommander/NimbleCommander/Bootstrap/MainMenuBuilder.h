// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#ifdef __OBJC__
#include <Cocoa/Cocoa.h>
#endif

namespace nc::bootstrap {

#ifdef __OBJC__
struct MainMenuRefs {
    NSMenu *main_menu = nil;
    NSMenu *services_menu = nil;
    NSMenu *windows_menu = nil;
    NSMenu *help_menu = nil;
    NSMenu *recently_closed_menu = nil;
    NSMenu *tools_menu = nil;
};

MainMenuRefs BuildMainMenu(NSApplication *_app, id _app_delegate);
#endif

int RunApplication();

} // namespace nc::bootstrap
