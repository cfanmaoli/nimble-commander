// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include "ClientInternal.h"
#include <CoreFoundation/CoreFoundation.h>
#include <Viewer/Log.h>
#include <cassert>
#include <deque>
#include <mutex>
#include <vector>
#include <xpc/xpc.h>

namespace nc::viewer::hl {

namespace {

static_assert(sizeof(Style) == 1);
constexpr uint8_t kMaxValidStyleValue = static_cast<uint8_t>(kStyleCount - 1);

struct AsyncHighlightRequest {
    const char *service_name = nullptr;
    dispatch_queue_t queue = nullptr;
    std::string text;
    std::string settings;
    std::function<void(std::expected<std::vector<Style>, std::string>)> done;
    std::shared_ptr<const std::atomic_bool> cancel_token;

    [[nodiscard]] bool IsCancelled() const noexcept
    {
        return cancel_token != nullptr && cancel_token->load(std::memory_order_acquire);
    }

    ~AsyncHighlightRequest()
    {
#if !OS_OBJECT_USE_OBJC
        if( queue != nullptr )
            dispatch_release(queue);
#endif
    }
};

void DispatchCancelled(std::shared_ptr<AsyncHighlightRequest> _req)
{
    if( !_req || !_req->done )
        return;
    const dispatch_queue_t queue = _req->queue;
    dispatch_async(queue, [req = std::move(_req)] {
        if( req->done )
            req->done(std::unexpected<std::string>("Highlight request cancelled"));
    });
}

void SendHighlightAsyncAttempt(std::shared_ptr<AsyncHighlightRequest> _req, int _attempt);

class PersistentXPCChannel
{
public:
    static PersistentXPCChannel &Instance()
    {
        [[clang::no_destroy]] static PersistentXPCChannel inst;
        return inst;
    }

    void Submit(std::shared_ptr<AsyncHighlightRequest> _req)
    {
        if( !_req )
            return;
        if( _req->IsCancelled() ) {
            DispatchCancelled(std::move(_req));
            return;
        }

        std::shared_ptr<AsyncHighlightRequest> to_dispatch;
        std::vector<std::shared_ptr<AsyncHighlightRequest>> dropped;
        {
            const std::lock_guard lock{m_SchedulerLock};
            PruneCancelledPendingLocked(dropped);
            if( !m_InFlight ) {
                m_InFlight = true;
                to_dispatch = std::move(_req);
            }
            else {
                m_Pending.push_back(std::move(_req));
            }
        }

        for( auto &d : dropped )
            DispatchCancelled(std::move(d));
        if( to_dispatch )
            SendHighlightAsyncAttempt(std::move(to_dispatch), 0);
    }

    void OnInFlightCompleted()
    {
        std::shared_ptr<AsyncHighlightRequest> next;
        std::vector<std::shared_ptr<AsyncHighlightRequest>> dropped;
        {
            const std::lock_guard lock{m_SchedulerLock};
            while( !m_Pending.empty() ) {
                auto cand = std::move(m_Pending.front());
                m_Pending.pop_front();
                if( cand->IsCancelled() ) {
                    dropped.push_back(std::move(cand));
                    continue;
                }
                next = std::move(cand);
                break;
            }
            if( !next )
                m_InFlight = false;
        }

        for( auto &d : dropped )
            DispatchCancelled(std::move(d));
        if( next )
            SendHighlightAsyncAttempt(std::move(next), 0);
    }

    std::pair<xpc_connection_t, uint64_t> RetainedConnection(const char *_service_name) noexcept
    {
        const std::lock_guard lock{m_Lock};
        if( m_Connection == nullptr ) {
            if( m_EventQueue == nullptr )
                m_EventQueue =
                    dispatch_queue_create("io.github.cfanmaoli.NCFork.HighlighterXPC", DISPATCH_QUEUE_SERIAL);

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
    void PruneCancelledPendingLocked(std::vector<std::shared_ptr<AsyncHighlightRequest>> &_dropped)
    {
        auto it = m_Pending.begin();
        while( it != m_Pending.end() ) {
            if( (*it)->IsCancelled() ) {
                _dropped.push_back(std::move(*it));
                it = m_Pending.erase(it);
            }
            else {
                ++it;
            }
        }
    }

    std::mutex m_Lock;
    dispatch_queue_t m_EventQueue = nullptr;
    xpc_connection_t m_Connection = nullptr;
    uint64_t m_ConnectionId = 0;
    uint64_t m_NextConnectionId = 1;

    std::mutex m_SchedulerLock;
    bool m_InFlight = false;
    std::deque<std::shared_ptr<AsyncHighlightRequest>> m_Pending;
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

void SendHighlightAsyncAttempt(std::shared_ptr<AsyncHighlightRequest> _req, int _attempt)
{
    if( _req->IsCancelled() ) {
        DispatchCancelled(std::move(_req));
        PersistentXPCChannel::Instance().OnInFlightCompleted();
        return;
    }

    const auto retained = PersistentXPCChannel::Instance().RetainedConnection(_req->service_name);
    const xpc_connection_t connection = retained.first;
    const uint64_t conn_id = retained.second;
    if( connection == nullptr ) {
        Log::Error("Failed to create an XPC connection");
        dispatch_async(_req->queue, [_req] {
            if( _req->done )
                _req->done(std::unexpected<std::string>("Failed to create an XPC connection"));
        });
        PersistentXPCChannel::Instance().OnInFlightCompleted();
        return;
    }

    xpc_object_t message = BuildHighlightMessage(_req->text, _req->settings);
    xpc_connection_send_message_with_reply(connection, message, _req->queue, ^(xpc_object_t _reply) {
      Log::Trace("Got a response from the XPC service");
      if( _attempt == 0 && detail::IsRetryableXPCError(_reply) ) {
          if( _reply == XPC_ERROR_CONNECTION_INVALID )
              PersistentXPCChannel::Instance().InvalidateIfMatching(conn_id);
          xpc_release(connection);
          if( _req->IsCancelled() ) {
              PersistentXPCChannel::Instance().OnInFlightCompleted();
              if( _req->done )
                  _req->done(std::unexpected<std::string>("Highlight request cancelled"));
              return;
          }
          SendHighlightAsyncAttempt(_req, 1);
          return;
      }
      xpc_release(connection);
      PersistentXPCChannel::Instance().OnInFlightCompleted();
      if( _req->done ) {
          if( _req->IsCancelled() )
              _req->done(std::unexpected<std::string>("Highlight request cancelled"));
          else
              _req->done(detail::DecodeHighlightReply(_reply));
      }
    });
    xpc_release(message);
}

} // namespace

const char *Client::DefaultServiceName() noexcept
{
    if( CFBundleRef main_bundle = CFBundleGetMainBundle() ) {
        if( CFStringRef bundle_id = CFBundleGetIdentifier(main_bundle) ) {
            if( CFStringCompare(bundle_id, CFSTR("io.github.cfanmaoli.NCFork-Lite"), 0) == kCFCompareEqualTo )
                return "io.github.cfanmaoli.NCFork-Lite.Highlighter";
        }
    }
    return m_ServiceName;
}

void Client::HighlightAsync(std::string_view _text,
                            std::string_view _settings,
                            std::function<void(std::expected<std::vector<Style>, std::string>)> _done,
                            dispatch_queue_t _queue)
{
    HighlightAsync(std::string{_text}, std::string{_settings}, std::move(_done), _queue, nullptr);
}

void Client::HighlightAsync(std::string _text,
                            std::string _settings,
                            std::function<void(std::expected<std::vector<Style>, std::string>)> _done,
                            dispatch_queue_t _queue,
                            std::shared_ptr<const std::atomic_bool> _cancel_token)
{
    assert(_done);
    Log::Trace("Client::HighlightAsync called");

    if( _queue == nullptr ) {
        _queue = dispatch_get_main_queue();
    }

    auto req = std::make_shared<AsyncHighlightRequest>();
    req->service_name = DefaultServiceName();
#if !OS_OBJECT_USE_OBJC
    dispatch_retain(_queue);
#endif
    req->queue = _queue;
    req->text = std::move(_text);
    req->settings = std::move(_settings);
    req->done = std::move(_done);
    req->cancel_token = std::move(_cancel_token);
    PersistentXPCChannel::Instance().Submit(std::move(req));
}

} // namespace nc::viewer::hl
