// Copyright (C) 2023-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "algo.h"
#include "UnitTests_main.h"
#include <Base/dispatch_cpp.h>
#include <cstdio>
#include <stdexcept>
#include <unistd.h>

using namespace nc::base;

#define PREFIX "nc::base::"

TEST_CASE(PREFIX "SplitByDelimiters")
{
    using VS = std::vector<std::string>;
    CHECK(SplitByDelimiters("", "", true).empty());
    CHECK(SplitByDelimiters("", "", false).empty());
    CHECK(SplitByDelimiters("", ",", true).empty());
    CHECK(SplitByDelimiters("", ",", false).empty());
    CHECK(SplitByDelimiters("1", "", true) == VS{"1"});
    CHECK(SplitByDelimiters("1", "", false) == VS{"1"});
    CHECK(SplitByDelimiters("12", "", true) == VS{"12"});
    CHECK(SplitByDelimiters("12", "", false) == VS{"12"});
    CHECK(SplitByDelimiters("123", "", true) == VS{"123"});
    CHECK(SplitByDelimiters("123", "", false) == VS{"123"});
    CHECK(SplitByDelimiters(",1,2,3,", ",", true) == VS{"1", "2", "3"});
    CHECK(SplitByDelimiters(",1,2,3,", ",", false) == VS{"", "1", "2", "3", ""});
    CHECK(SplitByDelimiters(",,1,,2,,3,,", ",", true) == VS{"1", "2", "3"});
    CHECK(SplitByDelimiters(",,1,,2,,3,,", ",", false) == VS{"", "", "1", "", "2", "", "3", "", ""});
    CHECK(SplitByDelimiters(",", ",", true).empty());
    CHECK(SplitByDelimiters(",", ",", false) == VS{"", ""});
    CHECK(SplitByDelimiters(",,", ",", true).empty());
    CHECK(SplitByDelimiters(",,", ",", false) == VS{"", "", ""});
    CHECK(SplitByDelimiters(",1.2,3,", ",.", true) == VS{"1", "2", "3"});
    CHECK(SplitByDelimiters(",1.2,3,", ",.", false) == VS{"", "1", "2", "3", ""});
    CHECK(SplitByDelimiters(",,..", ",.", true).empty());
    CHECK(SplitByDelimiters(",,..", ",.", false) == VS{"", "", "", "", ""});
}

TEST_CASE(PREFIX "SplitByDelimiter")
{
    using VS = std::vector<std::string>;
    CHECK(SplitByDelimiter("", '\0', true).empty());
    CHECK(SplitByDelimiter("", '\0', false).empty());
    CHECK(SplitByDelimiter("", ',', true).empty());
    CHECK(SplitByDelimiter("", ',', false).empty());
    CHECK(SplitByDelimiter("1", '\0', true) == VS{"1"});
    CHECK(SplitByDelimiter("1", '\0', false) == VS{"1"});
    CHECK(SplitByDelimiter("12", '\0', true) == VS{"12"});
    CHECK(SplitByDelimiter("12", '\0', false) == VS{"12"});
    CHECK(SplitByDelimiter("123", '\0', true) == VS{"123"});
    CHECK(SplitByDelimiter("123", '\0', false) == VS{"123"});
    CHECK(SplitByDelimiter(",1,2,3,", ',', true) == VS{"1", "2", "3"});
    CHECK(SplitByDelimiter(",1,2,3,", ',', false) == VS{"", "1", "2", "3", ""});
    CHECK(SplitByDelimiter(",,1,,2,,3,,", ',', true) == VS{"1", "2", "3"});
    CHECK(SplitByDelimiter(",,1,,2,,3,,", ',', false) == VS{"", "", "1", "", "2", "", "3", "", ""});
    CHECK(SplitByDelimiter(",", ',', true).empty());
    CHECK(SplitByDelimiter(",", ',', false) == VS{"", ""});
    CHECK(SplitByDelimiter(",,", ',', true).empty());
    CHECK(SplitByDelimiter(",,", ',', false) == VS{"", "", ""});
    CHECK(SplitByDelimiter(",1.2,3,", '.', true) == VS{",1", "2,3,"});
    CHECK(SplitByDelimiter(",1.2,3,", '.', false) == VS{",1", "2,3,"});
    CHECK(SplitByDelimiter(".,1.2,3,.", '.', true) == VS{",1", "2,3,"});
    CHECK(SplitByDelimiter(".,1.2,3,.", '.', false) == VS{"", ",1", "2,3,", ""});
}

TEST_CASE(PREFIX "ReplaceAll(..., std::string_view, ...)")
{
    CHECK(ReplaceAll("", "", "").empty());
    CHECK(ReplaceAll("a", "", "") == "a");
    CHECK(ReplaceAll("a", "", "b") == "a");
    CHECK(ReplaceAll("a", "b", "c") == "a");
    CHECK(ReplaceAll("a", "a", "b") == "b");
    CHECK(ReplaceAll("a", "a", "").empty());
    CHECK(ReplaceAll("aaaa", "a", "").empty());
    CHECK(ReplaceAll("aaaa", "a", "b") == "bbbb");
    CHECK(ReplaceAll("aaaa", "aa", "b") == "bb");
    CHECK(ReplaceAll("aaaaa", "aa", "b") == "bba");
    CHECK(ReplaceAll("a", "aa", "b") == "a");
    CHECK(ReplaceAll("aaaaa", "aa", "") == "a");
    CHECK(ReplaceAll("aaaaa", "a", "bb") == "bbbbbbbbbb");
    CHECK(ReplaceAll("aaaaa", "", "bb") == "aaaaa");
}

TEST_CASE(PREFIX "wrapped_call and at_scope_end do not terminate when stderr is closed")
{
    std::fflush(stderr);
    const int saved_stderr = dup(STDERR_FILENO);
    REQUIRE(saved_stderr >= 0);
    const auto restore_stderr = at_scope_end([saved_stderr] {
        dup2(saved_stderr, STDERR_FILENO);
        close(saved_stderr);
        std::clearerr(stderr);
    });
    REQUIRE(close(STDERR_FILENO) == 0);

    bool deleted_std_exc = false;
    bool deleted_unknown = false;
    auto throw_std_exc = [](void * /*_ctx*/) { throw std::runtime_error("boom"); };
    auto throw_unknown = [](void * /*_ctx*/) { throw 42; };
    auto mark_deleted = [](void *_ctx) { *static_cast<bool *>(_ctx) = true; };

    dispatch_cpp_support::wrapped_call(throw_std_exc, &deleted_std_exc);
    dispatch_cpp_support::wrapped_call(throw_unknown, &deleted_unknown);
    dispatch_cpp_support::wrapped_call(throw_std_exc, mark_deleted, &deleted_std_exc);
    dispatch_cpp_support::wrapped_call(throw_unknown, mark_deleted, &deleted_unknown);
    CHECK(deleted_std_exc);
    CHECK(deleted_unknown);

    {
        const auto failing_guard = at_scope_end([] { throw std::runtime_error("scope"); });
        (void)failing_guard;
    }
}

#undef PREFIX
