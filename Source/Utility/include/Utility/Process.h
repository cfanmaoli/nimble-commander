// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <string>
#include <vector>

namespace nc::utility {

// Launches an executable in a detached child process after closing inherited file descriptors >= 3.
// _process_path must be an executable file path. Returns the child PID on success, or -1 on error (with errno set).
int RunDetachedProcess(const std::string &_process_path, const std::vector<std::string> &_args);

} // namespace nc::utility
