// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "FakeHelper.h"
#include "../source/Internal.h"
#include <catch2/catch_all.hpp>
#include <chrono>
#include <thread>

#define PREFIX "nc::routedio::SendMessageWithReplyTimeout "

using namespace nc::routedio;
using namespace nc::routedio::tests;
using namespace std::chrono_literals;

namespace {

struct Client {
    explicit Client(const FakeHelper &_helper) : connection(_helper.Connect())
    {
        xpc_connection_set_event_handler(connection,
                                         ^(xpc_object_t){
                                         });
        xpc_connection_resume(connection);
    }
    ~Client()
    {
        xpc_connection_cancel(connection);
        xpc_release(connection);
    }
    Client(const Client &) = delete;
    Client &operator=(const Client &) = delete;
    xpc_connection_t connection;
};

xpc_object_t MakeOperation(const char *_operation)
{
    xpc_object_t message = xpc_dictionary_create(nullptr, nullptr, 0);
    xpc_dictionary_set_string(message, "operation", _operation);
    return message;
}

} // namespace

TEST_CASE(PREFIX "returns the reply when the peer answers")
{
    FakeHelper helper;
    helper.SetOperationHandler([](const std::string &, xpc_object_t _request, xpc_object_t _reply) {
        xpc_dictionary_set_int64(_reply, "echo", xpc_dictionary_get_int64(_request, "value"));
        return true;
    });
    const Client client{helper};

    xpc_object_t message = MakeOperation("ping");
    xpc_dictionary_set_int64(message, "value", 42);
    xpc_object_t reply = SendMessageWithReplyTimeout(client.connection, message, 2s);
    xpc_release(message);

    REQUIRE(reply != nullptr);
    CHECK(xpc_get_type(reply) == XPC_TYPE_DICTIONARY);
    CHECK(xpc_dictionary_get_int64(reply, "echo") == 42);
    xpc_release(reply);
}

TEST_CASE(PREFIX "gives up after the timeout when the peer never answers")
{
    // Regression: xpc_connection_send_message_with_reply_sync() blocked the main thread forever
    // when launchd held the helper's Mach port but could not spawn the helper.
    FakeHelper helper;
    helper.SetMode(FakeHelper::Mode::Silent);
    const Client client{helper};

    xpc_object_t message = MakeOperation("heartbeat");
    const auto started = std::chrono::steady_clock::now();
    xpc_object_t reply = SendMessageWithReplyTimeout(client.connection, message, 200ms);
    const auto elapsed = std::chrono::steady_clock::now() - started;
    xpc_release(message);

    CHECK(reply == nullptr);
    CHECK(elapsed >= 200ms);
    CHECK(elapsed < 2s);
}

TEST_CASE(PREFIX "returns an XPC error object when the peer drops the connection")
{
    FakeHelper helper;
    helper.SetMode(FakeHelper::Mode::Drop);
    const Client client{helper};

    xpc_object_t message = MakeOperation("heartbeat");
    xpc_object_t reply = SendMessageWithReplyTimeout(client.connection, message, 2s);
    xpc_release(message);

    REQUIRE(reply != nullptr);
    CHECK(xpc_get_type(reply) == XPC_TYPE_ERROR);
    xpc_release(reply);
}

TEST_CASE(PREFIX "a reply arriving after the timeout is discarded safely")
{
    FakeHelper helper;
    helper.SetOperationHandler([](const std::string &, xpc_object_t, xpc_object_t) {
        std::this_thread::sleep_for(300ms);
        return true;
    });
    const Client client{helper};

    xpc_object_t message = MakeOperation("slow");
    xpc_object_t reply = SendMessageWithReplyTimeout(client.connection, message, 50ms);
    xpc_release(message);
    CHECK(reply == nullptr);

    // Let the late reply arrive - it must neither crash nor leak into a later call.
    std::this_thread::sleep_for(500ms);
    helper.SetOperationHandler({});
    xpc_object_t message2 = MakeOperation("fast");
    xpc_object_t reply2 = SendMessageWithReplyTimeout(client.connection, message2, 2s);
    xpc_release(message2);
    REQUIRE(reply2 != nullptr);
    CHECK(xpc_dictionary_get_bool(reply2, "ok"));
    xpc_release(reply2);
}

TEST_CASE(PREFIX "rejects null arguments")
{
    CHECK(SendMessageWithReplyTimeout(nullptr, nullptr, 10ms) == nullptr);
    FakeHelper helper;
    const Client client{helper};
    CHECK(SendMessageWithReplyTimeout(client.connection, nullptr, 10ms) == nullptr);
}
