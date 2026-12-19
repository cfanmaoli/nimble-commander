// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <CUI/Alert.h>
#include <string>
#include <exception>

namespace nc::core {

void ShowExceptionAlert(const std::string &_message = "");
void ShowExceptionAlert(const std::exception &_exception);

} // namespace nc::core
