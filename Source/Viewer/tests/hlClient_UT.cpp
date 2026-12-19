// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "../source/Highlighting/ClientInternal.h"
#include <Base/mach_time.h>
#include <CoreFoundation/CoreFoundation.h>
#include <array>
#include <chrono>
#include <mutex>
#include <vector>
#include <xpc/xpc.h>

#define PREFIX "hl::Client "

namespace HLClientTests {

using namespace nc::viewer::hl;
using nc::viewer::hl::Style;

static bool
WaitWithRunloop(std::chrono::nanoseconds _timeout, std::chrono::nanoseconds _slice, std::function<bool()> _done)
{
    const auto deadline = nc::base::machtime() + _timeout;
    do {
        if( _done() ) {
            return true;
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, std::chrono::duration<double>(_slice).count(), false);
    } while( deadline > nc::base::machtime() );
    return false;
}

TEST_CASE(PREFIX "Connectivity test")
{
    const std::string settings = R"({"grammar": "cpp"})";
    const std::string text = "#pragma once\n/*Hey!*/\nint hello = 10;\n";

    const auto hl = Client::Highlight(text, settings).value();
    REQUIRE(hl.size() == text.size());
    CHECK(hl[text.find("/*Hey!*/")] == Style::Comment);
    CHECK(hl[text.find("int")] == Style::Type);
    CHECK(hl[text.find("10")] == Style::Number);
}

TEST_CASE(PREFIX "Async connectivity test")
{
    const std::string settings = R"({"grammar": "diff"})";
    const std::string text = "-removed\n+added\n";

    std::expected<std::vector<Style>, std::string> hl;
    bool done = false;

    Client::HighlightAsync(text, settings, [&](std::expected<std::vector<Style>, std::string> _styles) {
        hl = std::move(_styles);
        done = true;
    });

    REQUIRE(WaitWithRunloop(std::chrono::seconds{60}, std::chrono::milliseconds{1}, [&] { return done; }));
    REQUIRE(hl);
    REQUIRE(hl->size() == text.size());
    CHECK(hl->at(1) == Style::DiffDelete);
    CHECK(hl->at(text.find("+added") + 1) == Style::DiffAdd);
}

TEST_CASE(PREFIX "Reacting to broken JSON")
{
    const std::string settings = "definitely not a JSON";
    const std::string text;
    const auto hl = Client::Highlight(text, settings);
    REQUIRE(!hl.has_value());
    CHECK(hl.error().contains("Unable to parse the lexing settings"));
}

TEST_CASE(PREFIX "Reacting to non-existing grammar")
{
    const std::string settings = R"({"grammar": "totally_non_existing_grammar"})";
    const std::string text = "hello";
    const auto hl = Client::Highlight(text, settings);
    REQUIRE(!hl.has_value());
    CHECK(hl.error().contains("Unable to highlight the document"));
}

TEST_CASE(PREFIX "Reacting to invalid mapping target style")
{
    const std::string settings = R"({"grammar": "cpp", "mapping": {"comment": "no_such_style"}})";
    const std::string text = "int x = 1;";
    const auto hl = Client::Highlight(text, settings);
    REQUIRE(!hl.has_value());
    CHECK(hl.error().contains("Unable to parse the lexing settings"));
}

namespace {

xpc_object_t AsXPCObject(const void *_obj) noexcept
{
    return const_cast<xpc_object_t>(_obj);
}

enum class PeerMode : uint8_t {
    EchoReply,
    Silent,
    Drop,
};

struct AnonymousXPCPeer {
    struct State {
        PeerMode mode = PeerMode::EchoReply;
        std::mutex lock;
        bool closed = false;
        std::vector<xpc_connection_t> peers;
        std::vector<xpc_object_t> retained_msgs;
    };

    dispatch_queue_t queue = dispatch_queue_create("nc.viewer.hlclient.ut.peer", DISPATCH_QUEUE_SERIAL);
    xpc_connection_t listener = nullptr;
    std::shared_ptr<State> state = std::make_shared<State>();

    explicit AnonymousXPCPeer(PeerMode _mode)
    {
        state->mode = _mode;
        listener = xpc_connection_create(nullptr, queue);
        const auto st = state;
        const dispatch_queue_t target_queue = queue;
        xpc_connection_set_event_handler(listener, ^(xpc_object_t _event) {
          if( xpc_get_type(_event) != XPC_TYPE_CONNECTION )
              return;
          auto peer = static_cast<xpc_connection_t>(_event);
          {
              const std::lock_guard guard{st->lock};
              if( st->closed ) {
                  xpc_connection_cancel(peer);
                  return;
              }
              xpc_retain(peer);
              st->peers.push_back(peer);
          }
          xpc_connection_set_target_queue(peer, target_queue);
          xpc_connection_set_event_handler(peer, ^(xpc_object_t _msg) {
            if( xpc_get_type(_msg) != XPC_TYPE_DICTIONARY )
                return;
            if( st->mode == PeerMode::Silent ) {
                // Keep the message alive so libxpc does not immediately fail the sender's reply.
                const std::lock_guard guard{st->lock};
                if( !st->closed ) {
                    xpc_retain(_msg);
                    st->retained_msgs.push_back(_msg);
                }
                return;
            }
            if( st->mode == PeerMode::Drop ) {
                xpc_connection_cancel(peer);
                return;
            }
            xpc_object_t reply = xpc_dictionary_create_reply(_msg);
            if( reply != nullptr ) {
                xpc_dictionary_set_int64(reply, "echo", xpc_dictionary_get_int64(_msg, "value"));
                xpc_connection_send_message(peer, reply);
                xpc_release(reply);
            }
          });
          xpc_connection_resume(peer);
        });
        xpc_connection_resume(listener);
    }

    ~AnonymousXPCPeer()
    {
        xpc_connection_cancel(listener);
        {
            const std::lock_guard guard{state->lock};
            state->closed = true;
            for( auto msg : state->retained_msgs )
                xpc_release(msg);
            state->retained_msgs.clear();
            for( auto peer : state->peers ) {
                xpc_connection_cancel(peer);
                xpc_release(peer);
            }
            state->peers.clear();
        }
        // Drain all queued listener/peer blocks before releasing the queue and returning.
        dispatch_sync(queue,
                      ^{
                      });
        xpc_release(listener);
#if !OS_OBJECT_USE_OBJC
        dispatch_release(queue);
#endif
    }

    [[nodiscard]] xpc_connection_t Connect() const
    {
        xpc_endpoint_t ep = xpc_endpoint_create(listener);
        xpc_connection_t conn = xpc_connection_create_from_endpoint(ep);
        xpc_release(ep);
        xpc_connection_set_event_handler(conn,
                                         ^([[maybe_unused]] xpc_object_t _event){
                                         });
        xpc_connection_resume(conn);
        return conn;
    }
};

} // namespace

TEST_CASE(PREFIX "DecodeStylesRLE edge cases")
{
    using detail::DecodeStylesRLE;
    using detail::kMaxDecodedStylesBytes;

    // Empty payload with expected_len == 0
    {
        const auto res = DecodeStylesRLE(nullptr, 0, 0);
        REQUIRE(res.has_value());
        CHECK(res->empty());
    }

    // Multi-run roundtrip
    {
        const std::array<uint8_t, 6> rle = {
            static_cast<uint8_t>(Style::Comment),
            3,
            static_cast<uint8_t>(Style::Type),
            2,
            static_cast<uint8_t>(Style::Number),
            1,
        };
        const auto res = DecodeStylesRLE(rle.data(), rle.size(), 6);
        REQUIRE(res.has_value());
        CHECK(*res == std::vector<Style>{
                          Style::Comment, Style::Comment, Style::Comment, Style::Type, Style::Type, Style::Number});
    }

    // Multi-byte LEB128 count (> 127): 300 = 0xAC 0x02 (0x2C | 0x80, 0x02)
    {
        const std::array<uint8_t, 3> rle = {static_cast<uint8_t>(Style::String), 0xAC, 0x02};
        const auto res = DecodeStylesRLE(rle.data(), rle.size(), 300);
        REQUIRE(res.has_value());
        REQUIRE(res->size() == 300);
        CHECK(res->front() == Style::String);
        CHECK(res->back() == Style::String);
    }

    // Truncated varint (MSB set at EOF)
    {
        const std::array<uint8_t, 2> rle = {static_cast<uint8_t>(Style::Comment), 0x80};
        CHECK_FALSE(DecodeStylesRLE(rle.data(), rle.size(), 10).has_value());
    }

    // Zero run count
    {
        const std::array<uint8_t, 2> rle = {static_cast<uint8_t>(Style::Comment), 0};
        CHECK_FALSE(DecodeStylesRLE(rle.data(), rle.size(), 0).has_value());
    }

    // Invalid style enum value (>= kStyleCount)
    {
        const std::array<uint8_t, 2> rle = {static_cast<uint8_t>(kStyleCount), 1};
        CHECK_FALSE(DecodeStylesRLE(rle.data(), rle.size(), 1).has_value());
    }

    // Run count exceeds expected_len / overflow guard
    {
        const std::array<uint8_t, 2> rle = {static_cast<uint8_t>(Style::Keyword), 5};
        CHECK_FALSE(DecodeStylesRLE(rle.data(), rle.size(), 4).has_value());
    }

    // Length mismatch (short decode)
    {
        const std::array<uint8_t, 2> rle = {static_cast<uint8_t>(Style::Keyword), 2};
        CHECK_FALSE(DecodeStylesRLE(rle.data(), rle.size(), 5).has_value());
    }

    // Expected length exceeds safety limit
    {
        CHECK_FALSE(DecodeStylesRLE(nullptr, 0, kMaxDecodedStylesBytes + 1).has_value());
    }

    // Null data with non-zero size
    {
        CHECK_FALSE(DecodeStylesRLE(nullptr, 4, 4).has_value());
    }
}

TEST_CASE(PREFIX "DecodeHighlightReply edge cases")
{
    using detail::DecodeHighlightReply;

    // Null reply
    CHECK_FALSE(DecodeHighlightReply(nullptr).has_value());

    // XPC error objects
    {
        const auto res = DecodeHighlightReply(AsXPCObject(XPC_ERROR_CONNECTION_INTERRUPTED));
        REQUIRE_FALSE(res.has_value());
        CHECK(res.error() == "XPC connection interrupted");
    }
    {
        const auto res = DecodeHighlightReply(AsXPCObject(XPC_ERROR_CONNECTION_INVALID));
        REQUIRE_FALSE(res.has_value());
        CHECK(res.error() == "XPC connection invalid");
    }

    // Non-dictionary object
    {
        xpc_object_t str = xpc_string_create("not a dict");
        const auto res = DecodeHighlightReply(str);
        xpc_release(str);
        CHECK_FALSE(res.has_value());
    }

    // Dictionary with error string
    {
        xpc_object_t dict = xpc_dictionary_create(nullptr, nullptr, 0);
        xpc_dictionary_set_string(dict, "error", "boom");
        const auto res = DecodeHighlightReply(dict);
        xpc_release(dict);
        REQUIRE_FALSE(res.has_value());
        CHECK(res.error() == "boom");
    }

    // Dictionary missing response and response_rle
    {
        xpc_object_t dict = xpc_dictionary_create(nullptr, nullptr, 0);
        const auto res = DecodeHighlightReply(dict);
        xpc_release(dict);
        CHECK_FALSE(res.has_value());
    }

    // Wrong-typed response and response_rle must fail instead of returning empty success
    {
        xpc_object_t dict = xpc_dictionary_create(nullptr, nullptr, 0);
        xpc_dictionary_set_string(dict, "response", "not-data");
        const auto res = DecodeHighlightReply(dict);
        xpc_release(dict);
        CHECK_FALSE(res.has_value());
    }
    {
        xpc_object_t dict = xpc_dictionary_create(nullptr, nullptr, 0);
        xpc_dictionary_set_string(dict, "response_rle", "not-data");
        const auto res = DecodeHighlightReply(dict);
        xpc_release(dict);
        CHECK_FALSE(res.has_value());
    }

    // Empty response data
    {
        xpc_object_t dict = xpc_dictionary_create(nullptr, nullptr, 0);
        xpc_dictionary_set_data(dict, "response", "", 0);
        const auto res = DecodeHighlightReply(dict);
        xpc_release(dict);
        REQUIRE(res.has_value());
        CHECK(res->empty());
    }

    // Valid raw response
    {
        const std::array<uint8_t, 2> raw = {static_cast<uint8_t>(Style::Comment),
                                            static_cast<uint8_t>(Style::Operator)};
        xpc_object_t dict = xpc_dictionary_create(nullptr, nullptr, 0);
        xpc_dictionary_set_data(dict, "response", raw.data(), raw.size());
        const auto res = DecodeHighlightReply(dict);
        xpc_release(dict);
        REQUIRE(res.has_value());
        CHECK(*res == std::vector<Style>{Style::Comment, Style::Operator});
    }

    // Invalid style byte in raw response
    {
        const std::array<uint8_t, 1> raw = {static_cast<uint8_t>(kStyleCount)};
        xpc_object_t dict = xpc_dictionary_create(nullptr, nullptr, 0);
        xpc_dictionary_set_data(dict, "response", raw.data(), raw.size());
        const auto res = DecodeHighlightReply(dict);
        xpc_release(dict);
        CHECK_FALSE(res.has_value());
    }

    // Valid RLE response
    {
        const std::array<uint8_t, 2> rle = {static_cast<uint8_t>(Style::Number), 4};
        xpc_object_t dict = xpc_dictionary_create(nullptr, nullptr, 0);
        xpc_dictionary_set_data(dict, "response_rle", rle.data(), rle.size());
        xpc_dictionary_set_uint64(dict, "response_len", 4);
        const auto res = DecodeHighlightReply(dict);
        xpc_release(dict);
        REQUIRE(res.has_value());
        CHECK(*res == std::vector<Style>(4, Style::Number));
    }
}

TEST_CASE(PREFIX "IsRetryableXPCError classification")
{
    using detail::IsRetryableXPCError;

    CHECK_FALSE(IsRetryableXPCError(nullptr));
    xpc_object_t dict = xpc_dictionary_create(nullptr, nullptr, 0);
    CHECK_FALSE(IsRetryableXPCError(dict));
    xpc_release(dict);

    CHECK(IsRetryableXPCError(AsXPCObject(XPC_ERROR_CONNECTION_INTERRUPTED)));
    CHECK(IsRetryableXPCError(AsXPCObject(XPC_ERROR_CONNECTION_INVALID)));
    CHECK_FALSE(IsRetryableXPCError(AsXPCObject(XPC_ERROR_TERMINATION_IMMINENT)));
}

TEST_CASE(PREFIX "SendMessageWithReplyTimeout with anonymous XPC peer")
{
    using detail::SendMessageWithReplyTimeout;

    // Normal reply
    {
        AnonymousXPCPeer peer(PeerMode::EchoReply);
        xpc_connection_t conn = peer.Connect();
        xpc_object_t msg = xpc_dictionary_create(nullptr, nullptr, 0);
        xpc_dictionary_set_int64(msg, "value", 123);

        auto [reply, timed_out] = SendMessageWithReplyTimeout(conn, msg, 2LL * NSEC_PER_SEC);
        xpc_release(msg);
        xpc_connection_cancel(conn);
        xpc_release(conn);

        CHECK_FALSE(timed_out);
        REQUIRE(reply != nullptr);
        CHECK(xpc_get_type(reply) == XPC_TYPE_DICTIONARY);
        CHECK(xpc_dictionary_get_int64(reply, "echo") == 123);
        xpc_release(reply);
    }

    // Silent peer triggers timeout (~100ms)
    {
        AnonymousXPCPeer peer(PeerMode::Silent);
        xpc_connection_t conn = peer.Connect();
        xpc_object_t msg = xpc_dictionary_create(nullptr, nullptr, 0);

        const auto started = std::chrono::steady_clock::now();
        auto [reply, timed_out] = SendMessageWithReplyTimeout(conn, msg, 100LL * NSEC_PER_MSEC);
        const auto elapsed = std::chrono::steady_clock::now() - started;
        xpc_release(msg);
        xpc_connection_cancel(conn);
        xpc_release(conn);

        CHECK(timed_out);
        CHECK(reply == nullptr);
        CHECK(elapsed >= std::chrono::milliseconds(80));
        CHECK(elapsed < std::chrono::seconds(2));
    }

    // Dropped peer returns XPC error promptly
    {
        AnonymousXPCPeer peer(PeerMode::Drop);
        xpc_connection_t conn = peer.Connect();
        xpc_object_t msg = xpc_dictionary_create(nullptr, nullptr, 0);

        auto [reply, timed_out] = SendMessageWithReplyTimeout(conn, msg, 2LL * NSEC_PER_SEC);
        xpc_release(msg);
        xpc_connection_cancel(conn);
        xpc_release(conn);

        CHECK_FALSE(timed_out);
        REQUIRE(reply != nullptr);
        CHECK(xpc_get_type(reply) == XPC_TYPE_ERROR);
        xpc_release(reply);
    }
}

} // namespace HLClientTests

#undef PREFIX
