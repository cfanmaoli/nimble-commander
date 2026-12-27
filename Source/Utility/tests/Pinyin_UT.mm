// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "UnitTests_main.h"
#include <Utility/Pinyin.h>

#ifdef PREFIX
#undef PREFIX
#endif
#define PREFIX "nc::utility::Pinyin "

using namespace nc::utility;

TEST_CASE(PREFIX "IsIdeograph and ASCII query classifiers")
{
    CHECK(IsIdeograph(u'中'));
    CHECK(IsIdeograph(u'文'));
    CHECK(IsIdeograph(u'あ'));
    CHECK_FALSE(IsIdeograph(u'a'));
    CHECK_FALSE(IsIdeograph(u'5'));
    CHECK_FALSE(IsIdeograph(u' '));

    CHECK(IsAsciiLetters(std::string_view{"abcXYZ"}));
    CHECK_FALSE(IsAsciiLetters(std::string_view{""}));
    CHECK_FALSE(IsAsciiLetters(std::string_view{"ab1"}));
    CHECK_FALSE(IsAsciiLetters(std::string_view{"a b"}));

    CHECK(IsAsciiLetters(@"yfgl"));
    CHECK(IsAsciiLetters(@"YFGL"));
    CHECK_FALSE(IsAsciiLetters(@""));
    CHECK_FALSE(IsAsciiLetters(@"yf1"));
    CHECK_FALSE(IsAsciiLetters(@"语法"));
    CHECK_FALSE(IsAsciiLetters(static_cast<NSString *>(nil)));

    CHECK(IsPinyinQuery(u"yfgl"));
    CHECK(IsPinyinQuery(u"2026xm"));
    CHECK(IsPinyinQuery(u"ckq wgsz"));
    CHECK_FALSE(IsPinyinQuery(u""));
    CHECK_FALSE(IsPinyinQuery(u"1234"));
    CHECK_FALSE(IsPinyinQuery(u"语法"));
}

TEST_CASE(PREFIX "compact initials and source offsets")
{
    CHECK(PinyinInitialsForText(@"启用语法高亮") == "qyyfgl");
    CHECK(PinyinInitialsForText(@"使用 NC Fork 打开文件夹") == "syncforkdkwjj");
    CHECK(PinyinInitialsForText(@"plain ascii 123").empty());
    CHECK(PinyinInitialsForText(@"").empty());
    CHECK(PinyinInitialsForText(nil).empty());

    const PinyinInitials &with_src = PinyinInitialsWithSources(@"文档 abc");
    CHECK(with_src.text == "wdabc");
    REQUIRE(with_src.sources.size() == 5);
    CHECK(with_src.sources[0] == 0);
    CHECK(with_src.sources[1] == 1);
    CHECK(with_src.sources[2] == 3);
    CHECK(with_src.sources[3] == 4);
    CHECK(with_src.sources[4] == 5);
}

TEST_CASE(PREFIX "structure-preserving initials keep digits, spaces, and separators")
{
    CHECK(PinyinInitialsPreservingNonIdeographs(u"文件 › 拷贝 2026") == u"wj › kb 2026");
    CHECK(PinyinInitialsPreservingNonIdeographs(u"plain ascii 2026").empty());
    CHECK(PinyinInitialsPreservingNonIdeographs(u"").empty());
}

TEST_CASE(PREFIX "bounded LRU handles eviction past capacity and small-batch stability")
{
    const PinyinInitials &first_ref = PinyinInitialsWithSources(@"测试文件_0");
    CHECK(first_ref.text == "cswj");
    for( int i = 1; i <= 1000; ++i ) {
        NSString *const name = [NSString stringWithFormat:@"测试文件_%d", i];
        CHECK(PinyinInitialsForText(name) == "cswj");
    }
    CHECK(first_ref.text == "cswj");

    // Push past the 32768-entry cap for both compact and preserving caches without retaining evicted refs.
    for( int i = 0; i < 33000; ++i ) {
        NSString *const name = [NSString stringWithFormat:@"测%d", i];
        CHECK(PinyinInitialsForText(name) == "c");
        const std::u16string folded = u"测" + std::u16string{static_cast<char16_t>('0' + (i % 10))};
        if( i < 512 )
            CHECK(PinyinInitialsPreservingNonIdeographs(folded) ==
                  std::u16string{u'c', static_cast<char16_t>('0' + (i % 10))});
    }
    CHECK(PinyinInitialsForText(@"测试文件_0") == "cswj");
    CHECK(PinyinInitialsPreservingNonIdeographs(u"文件 › 拷贝 2026") == u"wj › kb 2026");
    CHECK(PinyinInitialsForText(@"纯英文文件名_abc") == "cywwjmabc");
    CHECK(PinyinInitialsForText(@"plain_ascii_only").empty());
}

#undef PREFIX
