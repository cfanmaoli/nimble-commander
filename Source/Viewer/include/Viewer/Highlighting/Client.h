// Copyright (C) 2024-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once
#include "Style.h"
#include <atomic>
#include <expected>
#include <functional>
#include <memory>
#include <string>
#include <string_view>
#include <dispatch/dispatch.h>

namespace nc::viewer::hl {

class Client
{
public:
    // Asynchronously highlights the specified text given the specified settings.
    // The callback will be executed once the request is fulfilled, providing either styles for the text or an error
    // message. A queue for the callback can be optionally provided, by default the main queue will be used.
    static void HighlightAsync(std::string_view _text,
                               std::string_view _settings,
                               std::function<void(std::expected<std::vector<Style>, std::string>)> _done,
                               dispatch_queue_t _queue = nullptr);

    // Move-owning overload avoiding an extra full-text copy, with optional cancellation token so superseded
    // queued requests are dropped before dispatching over XPC.
    static void HighlightAsync(std::string _text,
                               std::string _settings,
                               std::function<void(std::expected<std::vector<Style>, std::string>)> _done,
                               dispatch_queue_t _queue = nullptr,
                               std::shared_ptr<const std::atomic_bool> _cancel_token = nullptr);

private:
    static const char *DefaultServiceName() noexcept;
    static constexpr const char *m_ServiceName = "io.github.cfanmaoli.NCFork.Highlighter";
};

} // namespace nc::viewer::hl
