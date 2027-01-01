// Copyright (C) 2021-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "UnitTests_main.h"
#include "ExtensionLowercaseComparison.h"
#include <string_view>

#define PREFIX "nc::utility::ExtensionLowercaseComparison "

using nc::utility::ExtensionsLowercaseList;

TEST_CASE(PREFIX "ExtensionsLowercaseList - empty")
{
    const ExtensionsLowercaseList l({});
    CHECK(l.contains("png") == false);
    CHECK(l.contains("") == false);
}

TEST_CASE(PREFIX "ExtensionsLowercaseList - Basic usage scenario")
{
    const ExtensionsLowercaseList l("    ,jpg    ,    PNG   ,TxT");
    CHECK(l.contains("png") == true);
    CHECK(l.contains("Png") == true);
    CHECK(l.contains("PNG") == true);
    CHECK(l.contains("jpg") == true);
    CHECK(l.contains("JPG") == true);
    CHECK(l.contains("jpG") == true);
    CHECK(l.contains("txt") == true);
    CHECK(l.contains("TxT") == true);
    CHECK(l.contains("TXT") == true);
    CHECK(l.contains("") == false);
    CHECK(l.contains(",") == false);
}

TEST_CASE(PREFIX "ExtensionsLowercaseList - Long ext")
{
    const ExtensionsLowercaseList l("This_Is_A_Very_Long_Extension_That_Cannot_For_Sure_Fit_Into_SBO");
    CHECK(l.contains("this_is_a_very_long_extension_that_cannot_for_sure_fit_into_sbo") == true);

    const std::string over_64(80, 'A');
    const std::string over_64_lc(80, 'a');
    const ExtensionsLowercaseList l_over64(over_64);
    CHECK(l_over64.contains(over_64_lc) == true);
    CHECK(l_over64.contains(over_64) == true);
}

TEST_CASE(PREFIX "Equal and non-ASCII normalization")
{
    auto &cmp = nc::utility::ExtensionLowercaseComparison::Instance();
    CHECK(cmp.Equal("JPG", "jpg"));
    CHECK(cmp.Equal("mp4", "mp4"));
    CHECK(cmp.Equal("MP4", "mp4"));
    CHECK_FALSE(cmp.Equal("JPG", "png"));
    CHECK_FALSE(cmp.Equal("JPEG", "jpg"));
    CHECK(cmp.Equal("", ""));
    CHECK_FALSE(cmp.Equal("jpg", ""));
    CHECK_FALSE(cmp.Equal("", "jpg"));

    // NFD vs NFC and Cyrillic case folding
    CHECK(cmp.Equal("e\xCC\x81", "\xC3\xA9"));
    CHECK(cmp.Equal("E\xCC\x81", "\xC3\xA9"));
    CHECK(cmp.Equal("\xD0\x99\xD0\x99", "\xD0\xB9\xD0\xB9")); // ЙЙ == йй

    const ExtensionsLowercaseList unicode_list("\xC3\xA9, \xD0\xB9\xD0\xB9, mp4");
    CHECK(unicode_list.contains("E\xCC\x81"));
    CHECK(unicode_list.contains("\xD0\x99\xD0\xB9"));
    CHECK(unicode_list.contains("MP4"));
    CHECK_FALSE(unicode_list.contains("txt"));
}

#undef PREFIX
