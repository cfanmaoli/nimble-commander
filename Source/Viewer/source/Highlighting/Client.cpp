// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/algo.h>
#include <Viewer/Highlighting/Client.h>
#include <Viewer/Log.h>
#include <cassert>
#include <mutex>
#include <xpc/xpc.h>

namespace nc::viewer::hl {

namespace {

static_assert(sizeof(Style) == 1);

class PersistentXPCChannel
{
public:
    static PersistentXPCChannel &Instance()
    {
        [[clang::no_destroy]] static PersistentXPCChannel inst;
        return inst;
    }

    xpc_connection_t RetainedConnection(const char *_service_name) noexcept
    {
        const std::lock_guard lock{m_Lock};
        if( m_Connection == nullptr ) {
            if( m_EventQueue == nullptr )
                m_EventQueue =
                    dispatch_queue_create("com.magnumbytes.NimbleCommander.HighlighterXPC", DISPATCH_QUEUE_SERIAL);

            xpc_connection_t conn = xpc_connection_create(_service_name, m_EventQueue);
            if( conn == nullptr )
                return nullptr;

            xpc_connection_set_event_handler(conn, ^(xpc_object_t _event) {
              if( xpc_get_type(_event) == XPC_TYPE_ERROR ) {
                  if( _event == XPC_ERROR_CONNECTION_INTERRUPTED ) {
                      Log::Warn("Highlighter XPC connection interrupted (will auto-reconnect)");
                  }
                  else if( _event == XPC_ERROR_CONNECTION_INVALID ) {
                      Log::Error("Highlighter XPC connection invalidated");
                      InvalidateIfMatching(conn);
                  }
              }
            });
            xpc_connection_resume(conn);
            m_Connection = conn;
        }
        xpc_retain(m_Connection);
        return m_Connection;
    }

private:
    void InvalidateIfMatching(xpc_connection_t _conn) noexcept
    {
        xpc_connection_t to_release = nullptr;
        {
            const std::lock_guard lock{m_Lock};
            if( m_Connection == _conn ) {
                to_release = m_Connection;
                m_Connection = nullptr;
            }
        }
        if( to_release != nullptr )
            xpc_release(to_release);
    }

    std::mutex m_Lock;
    dispatch_queue_t m_EventQueue = nullptr;
    xpc_connection_t m_Connection = nullptr;
};

std::expected<std::vector<Style>, std::string> DecodeHighlightReply(xpc_object_t _reply)
{
    if( _reply == nullptr )
        return std::unexpected<std::string>("Null XPC reply");

    const xpc_type_t reply_type = xpc_get_type(_reply);
    if( reply_type == XPC_TYPE_ERROR ) {
        if( _reply == XPC_ERROR_CONNECTION_INTERRUPTED ) {
            Log::Error("XPC connection interrupted");
            return std::unexpected<std::string>("XPC connection interrupted");
        }
        if( _reply == XPC_ERROR_CONNECTION_INVALID ) {
            Log::Error("XPC connection invalid");
            return std::unexpected<std::string>("XPC connection invalid");
        }
        Log::Error("XPC unknown error");
        return std::unexpected<std::string>("XPC unknown error");
    }

    if( reply_type != XPC_TYPE_DICTIONARY ) {
        Log::Error("XPC reply is not a dictionary");
        return std::unexpected<std::string>("XPC reply is not a dictionary");
    }

    if( const char *error_str = xpc_dictionary_get_string(_reply, "error") ) {
        Log::Error("Error while highlighting: {}", error_str);
        return std::unexpected<std::string>(error_str);
    }

    size_t styles_size = 0;
    const void *styles = xpc_dictionary_get_data(_reply, "response", &styles_size);
    if( styles == nullptr && styles_size != 0 ) {
        Log::Error("The reply doesn't contain a valid 'response' field");
        return std::unexpected<std::string>("The reply doesn't contain a 'response' field");
    }
    if( styles == nullptr && xpc_dictionary_get_value(_reply, "response") == nullptr ) {
        Log::Error("The reply doesn't contain a 'response' field");
        return std::unexpected<std::string>("The reply doesn't contain a 'response' field");
    }

    Log::Info("Got styles from the XPC service, {}b long", styles_size);
    if( styles_size == 0 )
        return std::vector<Style>{};

    const auto *begin = static_cast<const Style *>(styles);
    return std::vector<Style>(begin, begin + styles_size);
}

} // namespace

std::expected<std::vector<Style>, std::string> Client::Highlight(std::string_view _text, std::string_view _settings)
{
    Log::Trace("Client::Highlight called");

    xpc_connection_t connection = PersistentXPCChannel::Instance().RetainedConnection(m_ServiceName);
    if( connection == nullptr ) {
        Log::Error("Failed to create an XPC connection");
        return std::unexpected<std::string>("Failed to create an XPC connection");
    }
    const auto release_connection = at_scope_end([&] { xpc_release(connection); });

    xpc_object_t message = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_data(message, "text", _text.data(), _text.size());
    xpc_dictionary_set_data(message, "settings", _settings.data(), _settings.size());
    const auto release_message = at_scope_end([&] { xpc_release(message); });

    xpc_object_t reply = xpc_connection_send_message_with_reply_sync(connection, message);
    const auto release_reply = at_scope_end([&] {
        if( reply != nullptr )
            xpc_release(reply);
    });
    Log::Trace("Got a response from the XPC service");

    return DecodeHighlightReply(reply);
}

void Client::HighlightAsync(std::string_view _text,
                            std::string_view _settings,
                            std::function<void(std::expected<std::vector<Style>, std::string>)> _done,
                            dispatch_queue_t _queue)
{
    assert(_done);
    Log::Trace("Client::HighlightAsync called");

    if( _queue == nullptr ) {
        _queue = dispatch_get_main_queue();
    }

    xpc_connection_t connection = PersistentXPCChannel::Instance().RetainedConnection(m_ServiceName);
    if( connection == nullptr ) {
        Log::Error("Failed to create an XPC connection");
        auto done = std::move(_done);
        dispatch_async(_queue, [done = std::move(done)] {
            done(std::unexpected<std::string>("Failed to create an XPC connection"));
        });
        return;
    }
    const auto release_connection = at_scope_end([&] { xpc_release(connection); });

    xpc_object_t message = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_data(message, "text", _text.data(), _text.size());
    xpc_dictionary_set_data(message, "settings", _settings.data(), _settings.size());
    const auto release_message = at_scope_end([&] { xpc_release(message); });

    auto done_holder =
        std::make_shared<std::function<void(std::expected<std::vector<Style>, std::string>)>>(std::move(_done));
    xpc_connection_send_message_with_reply(connection, message, _queue, ^(xpc_object_t _reply) {
      Log::Trace("Got a response from the XPC service");
      if( *done_holder )
          (*done_holder)(DecodeHighlightReply(_reply));
    });
}

} // namespace nc::viewer::hl
