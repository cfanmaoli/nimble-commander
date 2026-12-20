// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "Alert.h"
#include <Base/dispatch_cpp.h>
#include <Utility/StringExtras.h>

namespace nc::core {

void ShowExceptionAlert(const std::string &_message)
{
    if( dispatch_is_main_queue() ) {
        const auto alert = [[NCAlert alloc] init];
        alert.messageText =
            NSLocalizedString(@"Unexpected exception was caught:", "Alert message for an unhandled exception");
        alert.informativeText =
            !_message.empty() ? [NSString stringWithUTF8StdString:_message]
                              : NSLocalizedString(@"Unknown exception",
                                                  "Alert informative text when no exception details are available");
        [alert runModal];
    }
    else {
        dispatch_to_main_queue([_message] { ShowExceptionAlert(_message); });
    }
}

void ShowExceptionAlert(const std::exception &_exception)
{
    ShowExceptionAlert(_exception.what());
}

} // namespace nc::core
