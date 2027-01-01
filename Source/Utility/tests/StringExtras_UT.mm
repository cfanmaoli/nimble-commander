// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "UnitTests_main.h"
#include <Utility/StringExtras.h>
#include <string_view>

#define PREFIX "StringExtras "

TEST_CASE(PREFIX "LowercaseEqual handles ASCII fast path, Unicode folding, and nullptrs")
{
    // nullptr handling
    CHECK(LowercaseEqual(std::string_view{}, std::string_view{}) == true);
    CHECK(LowercaseEqual(std::string_view{}, "") == false);
    CHECK(LowercaseEqual("", std::string_view{}) == false);
    CHECK(LowercaseEqual("", "") == true);

    // Pure ASCII
    CHECK(LowercaseEqual("HelloWorld123.TXT", "helloworld123.txt") == true);
    CHECK(LowercaseEqual("ABC", "abc") == true);
    CHECK(LowercaseEqual("ABC", "abd") == false);
    CHECK(LowercaseEqual("ABC", "ab") == false);
    CHECK(LowercaseEqual("ab", "ABC") == false);
    CHECK(LowercaseEqual("[\\]^_`", "[\\]^_`") == true);
    CHECK(LowercaseEqual("@", "`") == false);

    // Non-ASCII fallback: Cyrillic, accented, Kelvin sign, NFC vs NFD matches CFStringCompare
    CHECK(LowercaseEqual(reinterpret_cast<const char *>(u8"Привет"), reinterpret_cast<const char *>(u8"ПРИВЕТ")) ==
          true);
    CHECK(LowercaseEqual(reinterpret_cast<const char *>(u8"caf\u00E9"),
                         reinterpret_cast<const char *>(u8"CAF\u00C9")) == true);
    CHECK(LowercaseEqual(reinterpret_cast<const char *>(u8"cafe\u0301"),
                         reinterpret_cast<const char *>(u8"CAFE\u0301")) == true);
    CHECK(LowercaseEqual("k", reinterpret_cast<const char *>(u8"\u212A")) == true);
    CHECK(LowercaseEqual(reinterpret_cast<const char *>(u8"\u212A"), "K") == true);
    CHECK(LowercaseEqual(reinterpret_cast<const char *>(u8"Привет"), reinterpret_cast<const char *>(u8"Мир")) == false);
}

#undef PREFIX
