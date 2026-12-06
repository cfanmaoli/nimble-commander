// Copyright (C) 2017-2018 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <memory>

#ifdef __OBJC__
@class NSWindow;
#endif

namespace nc::term {

class Settings;
class ShellTask;

std::shared_ptr<Settings> TerminalSettings();
void ConfigureTerminalShell(ShellTask &_shell);
#ifdef __OBJC__
void ReportTerminalLaunchFailure(NSWindow *_window, bool _supported_shell);
#endif

} // namespace nc::term
