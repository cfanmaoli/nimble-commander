// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include "ClientInternal.h"
#include <Viewer/Log.h>
#include <cassert>
#include <mutex>
#include <xpc/xpc.h>

namespace nc::viewer::hl {

namespace {

static_assert(sizeof(Style) == 1);
constexpr int64_t kSyncHighlightTimeoutNs = 5LL * NSEC_PER_SEC;
constexpr uint8_t kMaxValidStyleValue = static_cast<uint8_t>(kStyleCount - 1);

struct SyncReplyState {
    dispatch_semaphore_t sem = nullptr;
    std::mutex lock;
    xpc_object_t reply = nullptr;
    bool timed_out = false;

    SyncReplyState() : sem(dispatch_semaphore_create(0)) {}
    ~SyncReplyState()
    {
        if( reply != nullptr )
            xpc_release(reply);
#if !OS_OBJECT_USE_OBJC
        if( sem != nullptr )
            dispatch_release(sem);
#endif
    }
    SyncReplyState(const SyncReplyState &) = delete;
    SyncReplyState &operator=(const SyncReplyState &) = delete;
};

} // namespace

namespace detail {

// Sends an XPC request synchronously with a bounded timeout so an unresponsive XPC service cannot
// hang the caller indefinitely. Returns {reply, timed_out}; caller owns non-null reply.
std::pair<xpc_object_t, bool>
SendMessageWithReplyTimeout(xpc_connection_t _connection, xpc_object_t _message, int64_t _timeout_ns)
{
    auto state = std::make_shared<SyncReplyState>();
    const dispatch_queue_t reply_queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    xpc_connection_send_message_with_reply(_connection, _message, reply_queue, ^(xpc_object_t _reply) {
      {
          const std::lock_guard lock{state->lock};
          if( !state->timed_out && _reply != nullptr ) {
              xpc_retain(_reply);
              state->reply = _reply;
          }
      }
      dispatch_semaphore_signal(state->sem);
    });

    const long wait_res = dispatch_semaphore_wait(state->sem, dispatch_time(DISPATCH_TIME_NOW, _timeout_ns));
    const std::lock_guard lock{state->lock};
    if( wait_res != 0 ) {
        state->timed_out = true;
        return {nullptr, true};
    }
    const xpc_object_t result = state->reply;
    state->reply = nullptr;
    return {result, false};
}

} // namespace detail

namespace {

class PersistentXPCChannel
{
public:
    static PersistentXPCChannel &Instance()
    {
        [[clang::no_destroy]] static PersistentXPCChannel inst;
        return inst;
    }

    std::pair<xpc_connection_t, uint64_t> RetainedConnection(const char *_service_name) noexcept
    {
        const std::lock_guard lock{m_Lock};
        if( m_Connection == nullptr ) {
            if( m_EventQueue == nullptr )
                m_EventQueue =
                    dispatch_queue_create("com.magnumbytes.NimbleCommander.HighlighterXPC", DISPATCH_QUEUE_SERIAL);

            xpc_connection_t conn = xpc_connection_create(_service_name, m_EventQueue);
            if( conn == nullptr )
                return {nullptr, 0};

            const uint64_t conn_id = m_NextConnectionId++;
            xpc_connection_set_event_handler(conn, ^(xpc_object_t _event) {
              if( xpc_get_type(_event) == XPC_TYPE_ERROR ) {
                  if( _event == XPC_ERROR_CONNECTION_INTERRUPTED ) {
                      Log::Warn("Highlighter XPC connection interrupted (will auto-reconnect)");
                  }
                  else if( _event == XPC_ERROR_CONNECTION_INVALID ) {
                      Log::Error("Highlighter XPC connection invalidated");
                      InvalidateIfMatching(conn_id);
                  }
              }
            });
            xpc_connection_resume(conn);
            m_Connection = conn;
            m_ConnectionId = conn_id;
        }
        xpc_retain(m_Connection);
        return {m_Connection, m_ConnectionId};
    }

    void InvalidateIfMatching(uint64_t _conn_id) noexcept
    {
        xpc_connection_t to_release = nullptr;
        {
            const std::lock_guard lock{m_Lock};
            if( m_ConnectionId == _conn_id && m_Connection != nullptr ) {
                to_release = m_Connection;
                m_Connection = nullptr;
                m_ConnectionId = 0;
            }
        }
        if( to_release != nullptr ) {
            xpc_connection_cancel(to_release);
            xpc_release(to_release);
        }
    }

private:
    std::mutex m_Lock;
    dispatch_queue_t m_EventQueue = nullptr;
    xpc_connection_t m_Connection = nullptr;
    uint64_t m_ConnectionId = 0;
    uint64_t m_NextConnectionId = 1;
};

} // namespace

namespace detail {

bool IsRetryableXPCError(xpc_object_t _reply) noexcept
{
    if( _reply == nullptr || xpc_get_type(_reply) != XPC_TYPE_ERROR )
        return false;
    return _reply == XPC_ERROR_CONNECTION_INTERRUPTED || _reply == XPC_ERROR_CONNECTION_INVALID;
}

std::expected<std::vector<Style>, std::string> DecodeStylesRLE(const uint8_t *_data, size_t _size, size_t _expected_len)
{
    if( _expected_len > kMaxDecodedStylesBytes )
        return std::unexpected<std::string>("RLE styles payload exceeds safety limit");
    if( _data == nullptr && _size != 0 )
        return std::unexpected<std::string>("Null RLE styles payload");
    std::vector<Style> out;
    out.reserve(_expected_len);
    size_t pos = 0;
    while( pos < _size ) {
        const uint8_t raw_st = _data[pos++];
        if( raw_st > kMaxValidStyleValue )
            return std::unexpected<std::string>("Invalid style enum value in RLE payload");
        const auto st = static_cast<Style>(raw_st);
        size_t count = 0;
        unsigned shift = 0;
        bool terminated = false;
        while( pos < _size && shift < 63 ) {
            const uint8_t byte = _data[pos++];
            count |= static_cast<size_t>(byte & 0x7Fu) << shift;
            if( (byte & 0x80u) == 0 ) {
                terminated = true;
                break;
            }
            shift += 7;
        }
        if( !terminated || count == 0 || count > _expected_len - out.size() )
            return std::unexpected<std::string>("Corrupted RLE styles payload");
        out.insert(out.end(), count, st);
    }
    if( out.size() != _expected_len )
        return std::unexpected<std::string>("RLE styles length mismatch");
    return out;
}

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

    if( xpc_object_t rle_val = xpc_dictionary_get_value(_reply, "response_rle"); rle_val != nullptr ) {
        if( xpc_get_type(rle_val) != XPC_TYPE_DATA )
            return std::unexpected<std::string>("Invalid 'response_rle' field");
        size_t rle_size = 0;
        const void *rle_data = xpc_dictionary_get_data(_reply, "response_rle", &rle_size);
        const uint64_t expected_len = xpc_dictionary_get_uint64(_reply, "response_len");
        if( rle_data == nullptr && rle_size != 0 )
            return std::unexpected<std::string>("Invalid 'response_rle' field");
        Log::Info("Got RLE styles from the XPC service: {}b compressed -> {}b", rle_size, expected_len);
        return DecodeStylesRLE(static_cast<const uint8_t *>(rle_data), rle_size, static_cast<size_t>(expected_len));
    }

    xpc_object_t resp_val = xpc_dictionary_get_value(_reply, "response");
    if( resp_val == nullptr || xpc_get_type(resp_val) != XPC_TYPE_DATA ) {
        Log::Error("The reply doesn't contain a valid 'response' field");
        return std::unexpected<std::string>("The reply doesn't contain a valid 'response' field");
    }

    size_t styles_size = 0;
    const void *styles = xpc_dictionary_get_data(_reply, "response", &styles_size);
    if( styles == nullptr && styles_size != 0 ) {
        Log::Error("The reply doesn't contain a valid 'response' field");
        return std::unexpected<std::string>("The reply doesn't contain a 'response' field");
    }

    Log::Info("Got styles from the XPC service, {}b long", styles_size);
    if( styles_size == 0 )
        return std::vector<Style>{};
    if( styles_size > kMaxDecodedStylesBytes )
        return std::unexpected<std::string>("Styles payload exceeds safety limit");

    const auto *raw_bytes = static_cast<const uint8_t *>(styles);
    for( size_t i = 0; i < styles_size; ++i ) {
        if( raw_bytes[i] > kMaxValidStyleValue )
            return std::unexpected<std::string>("Invalid style enum value in XPC payload");
    }

    const auto *begin = static_cast<const Style *>(styles);
    return std::vector<Style>(begin, begin + styles_size);
}

} // namespace detail

namespace {

xpc_object_t BuildHighlightMessage(std::string_view _text, std::string_view _settings) noexcept
{
    xpc_object_t message = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_data(message, "text", _text.data(), _text.size());
    xpc_dictionary_set_data(message, "settings", _settings.data(), _settings.size());
    return message;
}

struct AsyncHighlightRequest {
    const char *service_name = nullptr;
    dispatch_queue_t queue = nullptr;
    std::string text;
    std::string settings;
    std::function<void(std::expected<std::vector<Style>, std::string>)> done;

    ~AsyncHighlightRequest()
    {
#if !OS_OBJECT_USE_OBJC
        if( queue != nullptr )
            dispatch_release(queue);
#endif
    }
};

void SendHighlightAsyncAttempt(std::shared_ptr<AsyncHighlightRequest> _req, int _attempt)
{
    const auto retained = PersistentXPCChannel::Instance().RetainedConnection(_req->service_name);
    const xpc_connection_t connection = retained.first;
    const uint64_t conn_id = retained.second;
    if( connection == nullptr ) {
        Log::Error("Failed to create an XPC connection");
        dispatch_async(_req->queue, [_req] {
            if( _req->done )
                _req->done(std::unexpected<std::string>("Failed to create an XPC connection"));
        });
        return;
    }

    xpc_object_t message = BuildHighlightMessage(_req->text, _req->settings);
    xpc_connection_send_message_with_reply(connection, message, _req->queue, ^(xpc_object_t _reply) {
      Log::Trace("Got a response from the XPC service");
      if( _attempt == 0 && detail::IsRetryableXPCError(_reply) ) {
          if( _reply == XPC_ERROR_CONNECTION_INVALID )
              PersistentXPCChannel::Instance().InvalidateIfMatching(conn_id);
          xpc_release(connection);
          SendHighlightAsyncAttempt(_req, 1);
          return;
      }
      xpc_release(connection);
      if( _req->done )
          _req->done(detail::DecodeHighlightReply(_reply));
    });
    xpc_release(message);
}

} // namespace

std::expected<std::vector<Style>, std::string> Client::Highlight(std::string_view _text, std::string_view _settings)
{
    Log::Trace("Client::Highlight called");

    for( int attempt = 0; attempt < 2; ++attempt ) {
        auto [connection, conn_id] = PersistentXPCChannel::Instance().RetainedConnection(m_ServiceName);
        if( connection == nullptr ) {
            Log::Error("Failed to create an XPC connection");
            return std::unexpected<std::string>("Failed to create an XPC connection");
        }
        const auto release_connection = at_scope_end([&] { xpc_release(connection); });

        xpc_object_t message = BuildHighlightMessage(_text, _settings);
        const auto release_message = at_scope_end([&] { xpc_release(message); });

        auto [reply, timed_out] = detail::SendMessageWithReplyTimeout(connection, message, kSyncHighlightTimeoutNs);
        const auto release_reply = at_scope_end([&] {
            if( reply != nullptr )
                xpc_release(reply);
        });
        if( timed_out ) {
            Log::Error("Highlighter XPC request timed out");
            PersistentXPCChannel::Instance().InvalidateIfMatching(conn_id);
            return std::unexpected<std::string>("XPC highlighting timed out");
        }
        Log::Trace("Got a response from the XPC service");

        if( attempt == 0 && detail::IsRetryableXPCError(reply) ) {
            if( reply == XPC_ERROR_CONNECTION_INVALID )
                PersistentXPCChannel::Instance().InvalidateIfMatching(conn_id);
            continue;
        }
        return detail::DecodeHighlightReply(reply);
    }
    return std::unexpected<std::string>("XPC highlighting failed");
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

    auto req = std::make_shared<AsyncHighlightRequest>();
    req->service_name = m_ServiceName;
#if !OS_OBJECT_USE_OBJC
    dispatch_retain(_queue);
#endif
    req->queue = _queue;
    req->text.assign(_text);
    req->settings.assign(_settings);
    req->done = std::move(_done);
    SendHighlightAsyncAttempt(std::move(req), 0);
}

} // namespace nc::viewer::hl
