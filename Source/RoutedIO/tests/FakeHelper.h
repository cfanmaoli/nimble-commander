// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <xpc/xpc.h>
#include <dispatch/dispatch.h>
#include <algorithm>
#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <vector>

namespace nc::routedio::tests {

// An in-process stand-in for the privileged helper: an anonymous XPC listener whose behaviour the
// tests script. Client connections created via Connect() talk to it over real XPC, so the client
// side code is exercised exactly as with the launchd-managed helper.
class FakeHelper
{
public:
    enum class Mode : uint8_t {
        Healthy,         // replies to everything like the current helper
        Outdated,        // replies like an older helper (protocol 4)
        Silent,          // never replies - like a Mach port held by launchd that cannot spawn the helper
        SilentHeartbeat, // answers the handshake but never the heartbeat
        Drop             // cancels the peer connection on the first message
    };

    // Called for "operation" requests; fill in the reply and return true to send it, false to
    // leave the request unanswered.
    using OperationHandler =
        std::function<bool(const std::string &_operation, xpc_object_t _request, xpc_object_t _reply)>;

    FakeHelper()
    {
        m_Queue = dispatch_queue_create("nc.routedio.tests.fakehelper", DISPATCH_QUEUE_SERIAL);
        m_Listener = xpc_connection_create(nullptr, m_Queue);
        xpc_connection_set_event_handler(m_Listener, ^(xpc_object_t _peer) {
          if( xpc_get_type(_peer) != XPC_TYPE_CONNECTION )
              return;
          xpc_connection_t peer = static_cast<xpc_connection_t>(_peer);
          {
              const std::lock_guard lock{m_Lock};
              m_Peers.push_back(static_cast<xpc_connection_t>(xpc_retain(peer)));
          }
          xpc_connection_set_target_queue(peer, m_Queue);
          xpc_connection_set_event_handler(peer, ^(xpc_object_t _message) {
            if( xpc_get_type(_message) == XPC_TYPE_DICTIONARY )
                Handle(peer, _message);
          });
          xpc_connection_resume(peer);
        });
        xpc_connection_resume(m_Listener);
        m_Endpoint = xpc_endpoint_create(m_Listener);
    }

    ~FakeHelper()
    {
        xpc_connection_cancel(m_Listener);
        std::vector<xpc_connection_t> peers;
        {
            const std::lock_guard lock{m_Lock};
            peers.swap(m_Peers);
        }
        for( xpc_connection_t peer : peers )
            xpc_connection_cancel(peer);
        // Drain the queue so that no handler runs after the members are gone.
        dispatch_sync(m_Queue,
                      ^{
                      });
        for( xpc_connection_t peer : peers )
            xpc_release(peer);
        for( xpc_object_t message : m_Unanswered )
            xpc_release(message);
        xpc_release(m_Endpoint);
        xpc_release(m_Listener);
        dispatch_release(m_Queue);
    }

    FakeHelper(const FakeHelper &) = delete;
    FakeHelper &operator=(const FakeHelper &) = delete;

    // A new, not yet resumed, client connection (+1 retained).
    xpc_connection_t Connect() const { return xpc_connection_create_from_endpoint(m_Endpoint); }

    void SetMode(Mode _mode) { m_Mode = _mode; }
    Mode GetMode() const { return m_Mode; }

    void SetOperationHandler(OperationHandler _handler)
    {
        const std::lock_guard lock{m_Lock};
        m_Handler = std::move(_handler);
    }

    // Everything received, in order: "auth" for the authentication handshake, otherwise the
    // value of the "operation" key.
    std::vector<std::string> Received() const
    {
        const std::lock_guard lock{m_Lock};
        return m_Received;
    }

    size_t Count(const std::string &_what) const
    {
        const std::lock_guard lock{m_Lock};
        return std::ranges::count(m_Received, _what);
    }

private:
    void Handle(xpc_connection_t _peer, xpc_object_t _message)
    {
        const char *const op = xpc_dictionary_get_string(_message, "operation");
        const std::string what = op ? op : "auth";
        OperationHandler handler;
        {
            const std::lock_guard lock{m_Lock};
            m_Received.push_back(what);
            handler = m_Handler;
        }

        const Mode mode = m_Mode;
        if( mode == Mode::Silent || (mode == Mode::SilentHeartbeat && what == "heartbeat") ) {
            // Keep the request alive: releasing it would destroy the reply port and the client
            // would immediately get an error instead of waiting, unlike a port held by launchd.
            const std::lock_guard lock{m_Lock};
            m_Unanswered.push_back(xpc_retain(_message));
            return;
        }
        if( mode == Mode::Drop ) {
            xpc_connection_cancel(_peer);
            return;
        }

        xpc_object_t reply = xpc_dictionary_create_reply(_message);
        bool send = true;
        if( what == "auth" ) {
            xpc_dictionary_set_bool(reply, "ok", xpc_dictionary_get_bool(_message, "auth"));
        }
        else if( what == "heartbeat" ) {
            xpc_dictionary_set_bool(reply, "ok", true);
            xpc_dictionary_set_int64(reply, "protocol", mode == Mode::Outdated ? 4 : 5);
            xpc_dictionary_set_string(reply,
                                      "path",
                                      "/Applications/Nimble Commander-Fork.app/Contents/Library/LaunchServices/"
                                      "io.github.cfanmaoli.NCFork.PrivilegedIOHelper");
        }
        else if( handler ) {
            send = handler(what, _message, reply);
        }
        else {
            xpc_dictionary_set_bool(reply, "ok", true);
        }
        if( send )
            xpc_connection_send_message(_peer, reply);
        xpc_release(reply);
    }

    dispatch_queue_t m_Queue = nullptr;
    xpc_connection_t m_Listener = nullptr;
    xpc_endpoint_t m_Endpoint = nullptr;
    std::atomic<Mode> m_Mode{Mode::Healthy};
    mutable std::mutex m_Lock;
    std::vector<std::string> m_Received;
    std::vector<xpc_connection_t> m_Peers;
    std::vector<xpc_object_t> m_Unanswered;
    OperationHandler m_Handler;
};

} // namespace nc::routedio::tests
