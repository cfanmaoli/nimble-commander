// Copyright (C) 2023-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelDataFilter.h"
#include "Tests.h"

#define PREFIX "PanelDataFilter "

#include <VFS/VFS.h>
#include <VFS/VFSListingInput.h>

namespace {

using namespace nc;
using namespace nc::panel::data;

TEST_CASE(PREFIX "Fuzzy search")
{
    using RIL = std::initializer_list<QuickSearchHighlight::Range>;
    struct TC {
        NSString *filename;
        NSString *text;
        std::optional<QuickSearchHighlight> expected;
    } test_cases[] = {
        {.filename = @"", .text = @"", .expected = QuickSearchHighlight{}},
        {.filename = @"", .text = @"a", .expected = std::nullopt},
        {.filename = @"a", .text = @"", .expected = QuickSearchHighlight{}},
        {.filename = @"a", .text = @"b", .expected = std::nullopt},
        {.filename = @"a", .text = @"a", .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 1}}}},
        {.filename = @"a", .text = @"ab", .expected = std::nullopt},
        {.filename = @"ab", .text = @"ab", .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 2}}}},
        {.filename = @"ba", .text = @"ab", .expected = std::nullopt},
        {.filename = @"aaa", .text = @"a", .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 1}}}},
        {.filename = @"aaa", .text = @"aa", .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 2}}}},
        {.filename = @"aaa", .text = @"aaa", .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 3}}}},
        {.filename = @"abc",
         .text = @"ac",
         .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 1}, {.offset = 2, .length = 1}}}},
        {.filename = @"aab", .text = @"ab", .expected = QuickSearchHighlight{RIL{{.offset = 1, .length = 2}}}},
        {.filename = @"abcabc", .text = @"abc", .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 3}}}},
        {.filename = @"abcabc",
         .text = @"abab",
         .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 2}, {.offset = 3, .length = 2}}}},
        {.filename = @"abcabc", .text = @"cabc", .expected = QuickSearchHighlight{RIL{{.offset = 2, .length = 4}}}},
        {.filename = @"abcabc",
         .text = @"bbc",
         .expected = QuickSearchHighlight{RIL{{.offset = 1, .length = 1}, {.offset = 4, .length = 2}}}},
        {.filename = @"abcabc",
         .text = @"acc",
         .expected = QuickSearchHighlight{RIL{
             {.offset = 0, .length = 1}, {.offset = 2, .length = 1}, {.offset = 5, .length = 1}}}},
        {.filename = @"Calculator.app",
         .text = @"calap",
         .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 3}, {.offset = 11, .length = 2}}}},
        {.filename = @"Calculator.app",
         .text = @"calapp",
         .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 3}, {.offset = 11, .length = 3}}}},
        {.filename = @"Calculator.app",
         .text = @"calcapp",
         .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 4}, {.offset = 11, .length = 3}}}},
        {.filename = @"Calculator.app",
         .text = @"culap",
         .expected = QuickSearchHighlight{RIL{{.offset = 3, .length = 4}, {.offset = 12, .length = 1}}}},
        {.filename = @"Calculator.app",
         .text = @"app",
         .expected = QuickSearchHighlight{RIL{{.offset = 11, .length = 3}}}},
    };
    for( auto &tc : test_cases ) {
        auto hl = FuzzySearch(tc.filename, tc.text);
        CHECK(hl == tc.expected);
    }
}

namespace {

VFSListingPtr ProduceFilterTestListing(const std::vector<std::string> &_filenames)
{
    vfs::ListingInput l;
    l.directories.reset(variable_container<>::type::common);
    l.directories[0] = "/";
    l.hosts.reset(variable_container<>::type::common);
    l.hosts[0] = VFSHost::DummyHost();
    for( const std::string &filename : _filenames ) {
        l.filenames.emplace_back(filename);
        l.unix_modes.emplace_back(0);
        l.unix_types.emplace_back(0);
    }
    return VFSListing::Build(std::move(l));
}

} // namespace

TEST_CASE(PREFIX "A regular expression is matched against the name, not its transliteration")
{
    const VFSListingPtr listing = ProduceFilterTestListing({"ab", "abc", "下载"});
    TextualFilter filter;
    filter.type = TextualFilter::Regex;
    filter.ignore_dot_dot = true;

    // The expression doesn't have to be shorter than the name it matches.
    filter.text = @"a.*b";
    CHECK(filter.IsValidItem(listing->Item(0)));
    CHECK(filter.IsValidItem(listing->Item(1)));
    CHECK_FALSE(filter.IsValidItem(listing->Item(2)));

    // And the pinyin shortcut must not decide the match: "下载" doesn't contain an "x".
    filter.text = @"x";
    CHECK_FALSE(filter.IsValidItem(listing->Item(2)));
    filter.text = @"xz";
    CHECK_FALSE(filter.IsValidItem(listing->Item(2)));
}

TEST_CASE(PREFIX "Ideographs stay reachable through pinyin initials in the literal modes")
{
    const VFSListingPtr listing = ProduceFilterTestListing({"下载.txt", "plain.txt"});
    TextualFilter filter;
    filter.type = TextualFilter::Anywhere;
    filter.ignore_dot_dot = true;

    filter.text = @"xz";
    CHECK(filter.IsValidItem(listing->Item(0)));
    CHECK_FALSE(filter.IsValidItem(listing->Item(1)));

    filter.text = @"txt";
    CHECK(filter.IsValidItem(listing->Item(0)));
    CHECK(filter.IsValidItem(listing->Item(1)));
}

TEST_CASE(PREFIX "Regex search")
{
    using RIL = std::initializer_list<QuickSearchHighlight::Range>;
    struct TC {
        NSString *name;
        NSString *text;
        std::optional<QuickSearchHighlight> expected;
    } test_cases[] = {
        {.name = @"报告 2024.pdf", .text = @"^报告", .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 2}}}},
        {.name = @"报告 2024.pdf",
         .text = @"[0-9]{4}",
         .expected = QuickSearchHighlight{RIL{{.offset = 3, .length = 4}}}},
        // case-insensitive unless the pattern asks otherwise
        {.name = @"ABC.txt", .text = @"^abc", .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 3}}}},
        {.name = @"ABC.txt", .text = @"(?-i)^abc", .expected = std::nullopt},
        {.name = @"abc.txt", .text = @"^abc$", .expected = std::nullopt},
        {.name = @"abc.txt", .text = @"^abc\\.txt$", .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 7}}}},
        // every hit is highlighted, up to the storage limit
        {.name = @"a1b2",
         .text = @"[0-9]",
         .expected = QuickSearchHighlight{RIL{{.offset = 1, .length = 1}, {.offset = 3, .length = 1}}}},
        {.name = @"abc", .text = @"", .expected = QuickSearchHighlight{}},
        // an expression that doesn't compile yet is simply not a match
        {.name = @"abc", .text = @"[", .expected = std::nullopt},
        {.name = @"abc", .text = @"x", .expected = std::nullopt},
        // 4-byte emoji (UTF-16 surrogate pair) offsets stay aligned with NSString indices
        {.name = @"🔥report2026.pdf",
         .text = @"[0-9]{4}",
         .expected = QuickSearchHighlight{RIL{{.offset = 8, .length = 4}}}},
        // zero-length matches are skipped
        {.name = @"abc", .text = @"^", .expected = std::nullopt},
        {.name = @"bbbbbbbbba", .text = @"a*", .expected = QuickSearchHighlight{RIL{{.offset = 9, .length = 1}}}},
        // linear-time engine handles pathological backtracking patterns cleanly
        {.name = @"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaac", .text = @"(a+)+b", .expected = std::nullopt},
    };

    for( const auto &tc : test_cases ) {
        INFO("name: " << tc.name.UTF8String << ", text: " << tc.text.UTF8String);
        CHECK(RegexSearch(tc.name, tc.text) == tc.expected);
    }
}

TEST_CASE(PREFIX "Pinyin initials of a name")
{
    CHECK(PinyinInitialsForName(@"下载") == "xz");
    CHECK(PinyinInitialsForName(@"中文文档") == "zwwd");
    CHECK(PinyinInitialsForName(@"文档 abc") == "wdabc");
    CHECK(PinyinInitialsForName(@"下载.txt") == "xztxt");
    CHECK(PinyinInitialsForName(@"plain name.txt").empty());
    CHECK(PinyinInitialsForName(@"").empty());
    // the pinyin of a mixed name still comes out letter by letter
    CHECK(PinyinInitialsForName(@"日本語") == "rby");
}

TEST_CASE(PREFIX "Pinyin initials search")
{
    using RIL = std::initializer_list<QuickSearchHighlight::Range>;
    const auto anywhere = TextualFilter::Where::Anywhere;
    const auto beginning = TextualFilter::Where::Beginning;
    const auto ending = TextualFilter::Where::Ending;
    const auto fuzzy = TextualFilter::Where::Fuzzy;
    const auto both = TextualFilter::Where::BeginningOrEnding;

    struct TC {
        NSString *name;
        NSString *text;
        TextualFilter::Where type;
        std::optional<QuickSearchHighlight> expected;
    } test_cases[] = {
        // the whole point of it all
        {.name = @"下载",
         .text = @"xz",
         .type = anywhere,
         .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 2}}}},
        {.name = @"下载",
         .text = @"XZ",
         .type = anywhere,
         .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 2}}}},
        // a single initial highlights its own character
        {.name = @"下载",
         .text = @"z",
         .type = anywhere,
         .expected = QuickSearchHighlight{RIL{{.offset = 1, .length = 1}}}},
        // latin parts of a name stay reachable
        {.name = @"下载.txt",
         .text = @"txt",
         .type = anywhere,
         .expected = QuickSearchHighlight{RIL{{.offset = 3, .length = 3}}}},
        // anchors
        {.name = @"下载.txt",
         .text = @"xz",
         .type = beginning,
         .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 2}}}},
        {.name = @"下载.txt", .text = @"txt", .type = beginning, .expected = std::nullopt},
        {.name = @"下载.txt",
         .text = @"txt",
         .type = ending,
         .expected = QuickSearchHighlight{RIL{{.offset = 3, .length = 3}}}},
        {.name = @"下载.txt", .text = @"xz", .type = ending, .expected = std::nullopt},
        {.name = @"下载.txt",
         .text = @"xz",
         .type = both,
         .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 2}}}},
        // fuzzy over the initials
        {.name = @"中文文档",
         .text = @"zw",
         .type = fuzzy,
         .expected = QuickSearchHighlight{RIL{{.offset = 0, .length = 2}}}},
        {.name = @"中文文档", .text = @"zq", .type = fuzzy, .expected = std::nullopt},
        // nothing to do for names without ideographs or for non-latin criteria
        {.name = @"plain.txt", .text = @"pl", .type = anywhere, .expected = std::nullopt},
        {.name = @"下载", .text = @"下载", .type = anywhere, .expected = std::nullopt},
        {.name = @"下载", .text = @"abc", .type = anywhere, .expected = std::nullopt},
    };

    for( const auto &tc : test_cases ) {
        INFO("name: " << tc.name.UTF8String << ", text: " << tc.text.UTF8String
                      << ", type: " << static_cast<int>(tc.type));
        CHECK(PinyinInitialsSearch(tc.name, tc.text, tc.type) == tc.expected);
    }
}

TEST_CASE(PREFIX "TextualFilter ASCII Fuzzy fast path matches FuzzySearch and preserves Pinyin fallback")
{
    const std::vector<std::string> names = {
        "a",
        "ab",
        "ba",
        "aaa",
        "abc",
        "aab",
        "abcabc",
        "Calculator.app",
        "PanelDataFilter_UT.mm",
        "f001999.txt",
        "中文文档.txt",
    };

    vfs::ListingInput input;
    input.hosts.reset(base::variable_container<>::type::common);
    input.hosts.insert(0, VFSHost::DummyHost());
    input.directories.reset(base::variable_container<>::type::common);
    input.directories.insert(0, "/");
    input.filenames = names;
    input.unix_modes.assign(names.size(), S_IFREG | 0644);
    input.unix_types.assign(names.size(), DT_REG);
    const VFSListingPtr listing = VFSListing::Build(std::move(input));

    const NSArray<NSString *> *queries =
        @[@"a", @"ab", @"ac", @"abab", @"cabc", @"bbc", @"acc", @"CALC", @"pdfut", @"F199", @"zw", @"zq"];

    for( NSString *q in queries ) {
        TextualFilter tf;
        tf.type = TextualFilter::Where::Fuzzy;
        tf.text = q;

        for( unsigned i = 0; i < listing->Count(); ++i ) {
            const VFSListingItem item = listing->Item(i);
            QuickSearchHighlight got_hl;
            const bool got_match = tf.IsValidItem(item, got_hl);

            if( item.Filename() == "中文文档.txt" ) {
                if( [q isEqualToString:@"zw"] ) {
                    using RIL = std::initializer_list<QuickSearchHighlight::Range>;
                    CHECK(got_match);
                    CHECK(got_hl == QuickSearchHighlight{RIL{{.offset = 0, .length = 2}}});
                }
                else if( [q isEqualToString:@"zq"] ) {
                    CHECK_FALSE(got_match);
                }
                continue;
            }

            const auto oracle = FuzzySearch(item.DisplayNameNS(), q);
            INFO("file=" << item.Filename() << ", q=" << q.UTF8String);
            CHECK(got_match == oracle.has_value());
            if( oracle.has_value() )
                CHECK(got_hl == *oracle);
        }
    }
}

TEST_CASE(PREFIX "PreparedTextualFilter matches TextualFilter across Anywhere, Beginning, Ending, BeginningOrEnding")
{
    const std::vector<std::string> names = {
        "..",
        "Report2026.pdf",
        "readme.MD",
        "archive.tar.gz",
        "plainfile",
        "中文报告.txt",
    };

    vfs::ListingInput input;
    input.hosts.reset(base::variable_container<>::type::common);
    input.hosts.insert(0, VFSHost::DummyHost());
    input.directories.reset(base::variable_container<>::type::common);
    input.directories.insert(0, "/");
    input.filenames = names;
    input.unix_modes.assign(names.size(), S_IFREG | 0644);
    input.unix_types.assign(names.size(), DT_REG);
    const VFSListingPtr listing = VFSListing::Build(std::move(input));

    const TextualFilter::Where modes[] = {
        TextualFilter::Where::Anywhere,
        TextualFilter::Where::Beginning,
        TextualFilter::Where::Ending,
        TextualFilter::Where::BeginningOrEnding,
    };
    const NSArray<NSString *> *queries = @[@"rep", @"2026", @"md", @"tar", @"gz", @"plain", @"zwbg"];

    for( const auto mode : modes ) {
        for( NSString *q in queries ) {
            TextualFilter tf;
            tf.type = mode;
            tf.text = q;
            const PreparedTextualFilter prepared{tf};
            for( unsigned i = 0; i < listing->Count(); ++i ) {
                const auto item = listing->Item(i);
                QuickSearchHighlight hl1;
                QuickSearchHighlight hl2;
                const bool m1 = tf.IsValidItem(item, hl1);
                const bool m2 = prepared.IsValidItem(item, hl2);
                CHECK(m1 == m2);
                CHECK(hl1 == hl2);
            }
        }
    }
}

TEST_CASE(PREFIX "PreparedTextualFilter IsValidName matches modes and Pinyin initials")
{
    using RIL = std::initializer_list<QuickSearchHighlight::Range>;
    auto match_name = [](std::string_view _name,
                         bool _has_ext,
                         NSString *_query,
                         TextualFilter::Where _mode,
                         QuickSearchHighlight &_hl) {
        TextualFilter tf;
        tf.type = _mode;
        tf.text = _query;
        return PreparedTextualFilter{tf}.IsValidName(_name, _has_ext, _hl);
    };

    QuickSearchHighlight hl;
    CHECK(match_name("report_2026.pdf", true, @"2026", TextualFilter::Where::Anywhere, hl));
    CHECK(hl == QuickSearchHighlight{RIL{{.offset = 7, .length = 4}}});

    CHECK(match_name("report_2026.pdf", true, @"rep", TextualFilter::Where::Beginning, hl));
    CHECK_FALSE(match_name("report_2026.pdf", true, @"2026", TextualFilter::Where::Beginning, hl));

    CHECK(match_name("report_2026.pdf", true, @"2026", TextualFilter::Where::Ending, hl));
    CHECK(match_name("report_2026.pdf", true, @"pdf", TextualFilter::Where::Ending, hl));
    CHECK_FALSE(match_name("report_2026", false, @"rep", TextualFilter::Where::Ending, hl));

    CHECK(match_name("report_2026.pdf", true, @"r26", TextualFilter::Where::Fuzzy, hl));
    CHECK(match_name("report_2026.pdf", true, @"_[0-9]+\\.pdf$", TextualFilter::Where::Regex, hl));

    CHECK(match_name("报告.pdf", true, @"bg", TextualFilter::Where::Anywhere, hl));
    CHECK(hl == QuickSearchHighlight{RIL{{.offset = 0, .length = 2}}});
    CHECK_FALSE(match_name("报告.pdf", true, @"zz", TextualFilter::Where::Anywhere, hl));
}

TEST_CASE(PREFIX "PreparedTextualFilter IsValidListingItem matches IsValidItem including custom display names")
{
    vfs::ListingInput input;
    input.hosts.reset(base::variable_container<>::type::common);
    input.hosts.insert(0, VFSHost::DummyHost());
    input.directories.reset(base::variable_container<>::type::common);
    input.directories.insert(0, "/");
    input.display_filenames.reset(base::variable_container<>::type::sparse);

    const std::vector<std::string> names = {"..", "plain_ascii.txt", "raw_name.bin", "下载.txt", "fire🔥2026.log"};
    input.filenames = names;
    input.unix_modes.assign(names.size(), S_IFREG | 0644);
    input.unix_types.assign(names.size(), DT_REG);
    input.display_filenames.insert(2, "LocalizedDisplay.bin");
    const VFSListingPtr listing = VFSListing::Build(std::move(input));

    const TextualFilter::Where modes[] = {
        TextualFilter::Where::Anywhere,
        TextualFilter::Where::Beginning,
        TextualFilter::Where::Ending,
        TextualFilter::Where::BeginningOrEnding,
        TextualFilter::Where::Fuzzy,
        TextualFilter::Where::Regex,
    };
    const NSArray<NSString *> *queries = @[@"", @"ascii", @"loc", @"xz", @"[0-9]{4}", @"bin"];

    for( const auto mode : modes ) {
        for( NSString *q in queries ) {
            TextualFilter tf;
            tf.type = mode;
            tf.text = q;
            const PreparedTextualFilter prepared{tf};
            for( unsigned i = 0; i < listing->Count(); ++i ) {
                QuickSearchHighlight hl_item;
                QuickSearchHighlight hl_direct;
                const bool m_item = prepared.IsValidItem(listing->Item(i), hl_item);
                const bool m_direct = prepared.IsValidListingItem(*listing, i, hl_direct);
                CHECK(m_item == m_direct);
                CHECK(hl_item == hl_direct);
            }
        }
    }
}

} // namespace

#undef PREFIX
