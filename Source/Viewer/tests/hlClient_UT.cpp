// Copyright (C) 2024-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "../source/Highlighting/ClientInternal.h"
#include <Base/mach_time.h>
#include <CoreFoundation/CoreFoundation.h>
#include <array>
#include <atomic>
#include <chrono>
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

static std::expected<std::vector<Style>, std::string> HighlightSyncViaAsync(std::string_view _text,
                                                                            std::string_view _settings)
{
    std::expected<std::vector<Style>, std::string> hl;
    bool done = false;
    Client::HighlightAsync(_text, _settings, [&](std::expected<std::vector<Style>, std::string> _styles) {
        hl = std::move(_styles);
        done = true;
    });
    REQUIRE(WaitWithRunloop(std::chrono::seconds{60}, std::chrono::milliseconds{1}, [&] { return done; }));
    return hl;
}

TEST_CASE(PREFIX "Connectivity test")
{
    const std::string settings = R"({"grammar": "cpp"})";
    const std::string text = "#pragma once\n/*Hey!*/\nint hello = 10;\n";

    const auto hl = HighlightSyncViaAsync(text, settings).value();
    REQUIRE(hl.size() == text.size());
    CHECK(hl[text.find("/*Hey!*/")] == Style::Comment);
    CHECK(hl[text.find("int")] == Style::Type);
    CHECK(hl[text.find("10")] == Style::Number);
}

TEST_CASE(PREFIX "Async connectivity test")
{
    const std::string settings = R"({"grammar": "diff"})";
    const std::string text = "-removed\n+added\n";

    const auto hl = HighlightSyncViaAsync(text, settings);
    REQUIRE(hl);
    REQUIRE(hl->size() == text.size());
    CHECK(hl->at(1) == Style::DiffDelete);
    CHECK(hl->at(text.find("+added") + 1) == Style::DiffAdd);
}

TEST_CASE(PREFIX "Reacting to broken JSON")
{
    const std::string settings = "definitely not a JSON";
    const std::string text;
    const auto hl = HighlightSyncViaAsync(text, settings);
    REQUIRE(!hl.has_value());
    CHECK(hl.error().contains("Unable to parse the lexing settings"));
}

TEST_CASE(PREFIX "Reacting to non-existing grammar")
{
    const std::string settings = R"({"grammar": "totally_non_existing_grammar"})";
    const std::string text = "hello";
    const auto hl = HighlightSyncViaAsync(text, settings);
    REQUIRE(!hl.has_value());
    CHECK(hl.error().contains("Unable to highlight the document"));
}

TEST_CASE(PREFIX "Reacting to invalid mapping target style")
{
    const std::string settings = R"({"grammar": "cpp", "mapping": {"comment": "no_such_style"}})";
    const std::string text = "int x = 1;";
    const auto hl = HighlightSyncViaAsync(text, settings);
    REQUIRE(!hl.has_value());
    CHECK(hl.error().contains("Unable to parse the lexing settings"));
}

namespace {

xpc_object_t AsXPCObject(const void *_obj) noexcept
{
    return const_cast<xpc_object_t>(_obj);
}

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

TEST_CASE(PREFIX "Pre-cancelled HighlightAsync returns cancellation error without touching XPC")
{
    auto cancel = std::make_shared<std::atomic_bool>(true);
    std::expected<std::vector<Style>, std::string> result;
    bool done = false;
    Client::HighlightAsync(
        std::string{"int x = 1;"},
        std::string{R"({"grammar": "cpp"})"},
        [&](std::expected<std::vector<Style>, std::string> _res) {
            result = std::move(_res);
            done = true;
        },
        dispatch_get_main_queue(),
        cancel);
    REQUIRE(WaitWithRunloop(std::chrono::seconds{5}, std::chrono::milliseconds{1}, [&] { return done; }));
    REQUIRE_FALSE(result.has_value());
    CHECK(result.error().contains("cancelled"));
}

} // namespace HLClientTests

#undef PREFIX
