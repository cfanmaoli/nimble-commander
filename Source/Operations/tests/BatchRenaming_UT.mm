// Copyright (C) 2017-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Tests.h"
#include "TestEnv.h"
#include "../source/BatchRenaming/BatchRenamingScheme.h"
#include "../source/BatchRenaming/BatchRenamingJob.h"
#include <condition_variable>
#include <fstream>
#include <mutex>
#include <sys/stat.h>
#include <unistd.h>

#define PREFIX "Operations::BatchRenaming "

namespace BatchRenamingTests {

using namespace nc;
using namespace nc::ops;

static VFSListingItem GetRegListingItem(const std::string &_filename, const std::filesystem::path &_at);

// [N] old file name, WITHOUT extension
// [N1] The first character of the original name
// [N2-5] Characters 2 to 5 from the old name (totals to 4 characters). Double byte characters (e.g.
// Chinese, Japanese) are counted as 1 character! The first letter is accessed with '1'.
// [N2,5] 5 characters starting at character 2
// [N2-] All characters starting at character 2
// [N02-9] Characters 2-9, fill from left with zeroes if name shorter than requested (8 in this
// example): "abc" -> "000000bc"
// [N 2-9] Characters 2-9, fill from left with spaces if name shorter
// than requested (8 in this example): "abc" -> "      bc"
// [N-8,5] 5 characters starting at the 8-last character (counted from the end of the name)
// [N-8-5] Characters from the 8th-last to the 5th-last character
// [N2--5] Characters from the 2nd to the 5th-last character
// [N-5-] Characters from the 5th-last character to the end of the name
TEST_CASE(PREFIX "Name placeholders")
{ // [N.....
    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_TextExtraction(@"", 0); // [N
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 0);
            auto a = v->first;
            REQUIRE(a.direct_range);
            REQUIRE(a.direct_range->location == 0);
            REQUIRE(a.direct_range->length == BatchRenamingScheme::Range::max_length());
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_TextExtraction(@"364", 0); //[N364]
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 3);
            auto a = v->first;
            REQUIRE(a.direct_range);
            REQUIRE(a.direct_range->location == 363);
            REQUIRE(a.direct_range->length == 1);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_TextExtraction(@"364 ", 0); //[N364 ]
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 3);
            auto a = v->first;
            REQUIRE(a.direct_range);
            REQUIRE(a.direct_range->location == 363);
            REQUIRE(a.direct_range->length == 1);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_TextExtraction(@"364-365 ", 0); //[N364-365  ]
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 7);
            auto a = v->first;
            REQUIRE(a.direct_range);
            REQUIRE(a.direct_range->location == 363);
            REQUIRE(a.direct_range->length == 2);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_TextExtraction(@"364,10 ", 0); //[364,10  ]
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 6);
            auto a = v->first;
            REQUIRE(a.direct_range);
            REQUIRE(a.direct_range->location == 363);
            REQUIRE(a.direct_range->length == 10);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_TextExtraction(@"-10-", 0); // [N-10-]
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 4);
            auto a = v->first;
            REQUIRE(!a.direct_range);
            REQUIRE(a.reverse_range);
            REQUIRE(a.reverse_range->location == 9);
            REQUIRE(a.reverse_range->length == BatchRenamingScheme::Range::max_length());
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_TextExtraction(@"-10-2", 0); // [N-10-1]
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 5);
            auto a = v->first;
            REQUIRE(!a.direct_range);
            REQUIRE(a.reverse_range);
            REQUIRE(a.reverse_range->location == 9);
            REQUIRE(a.reverse_range->length == 9);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_TextExtraction(@"-10,3", 0); // [N-10-1]
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 5);
            auto a = v->first;
            REQUIRE(!a.direct_range);
            REQUIRE(a.reverse_range);
            REQUIRE(a.reverse_range->location == 9);
            REQUIRE(a.reverse_range->length == 3);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_TextExtraction(@"12--15", 0); // [N4--3]
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 6);
            const auto a = v->first;
            REQUIRE(!a.direct_range);
            REQUIRE(!a.reverse_range);
            REQUIRE(a.from_first == 11);
            REQUIRE(a.to_last == 14);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_TextExtraction(@"02,8", 0); // [N02,8]
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 4);
            auto a = v->first;
            REQUIRE(a.direct_range);
            REQUIRE(a.direct_range->location == 1);
            REQUIRE(a.direct_range->length == 8);
            REQUIRE(a.zero_flag == true);
            REQUIRE(a.space_flag == false);
        }
    }
}

TEST_CASE(PREFIX "Counter Placeholders")
{ // [C.....
    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_Counter(@"-763+3/99:7", 0, 1, 1, 1, 1);
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 11);
            const auto a = v->first;
            REQUIRE(a.start == -763);
            REQUIRE(a.step == 3);
            REQUIRE(a.stripe == 99);
            REQUIRE(a.width == 7);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_Counter(@"-763", 0, 1, 1, 1, 1);
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 4);
            const auto a = v->first;
            REQUIRE(a.start == -763);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_Counter(@"763", 0, 1, 1, 1, 1);
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 3);
            const auto a = v->first;
            REQUIRE(a.start == 763);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_Counter(@"+-13", 0, 1, 1, 1, 1);
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 4);
            const auto a = v->first;
            REQUIRE(a.step == -13);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_Counter(@"/71", 0, 1, 1, 1, 1);
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 3);
            const auto a = v->first;
            REQUIRE(a.stripe == 71);
        }
    }

    {
        const auto v = BatchRenamingScheme::ParsePlaceholder_Counter(@":12", 0, 1, 1, 1, 1);
        REQUIRE(v);
        if( v ) {
            REQUIRE(v->second == 3);
            const auto a = v->first;
            REQUIRE(a.width == 12);
        }
    }
}

TEST_CASE(PREFIX "Text extraction")
{
    {
        const BatchRenamingScheme::TextExtraction te;
        const auto r = BatchRenamingScheme::ExtractText(@"1234567890", te);
        REQUIRE([r isEqualToString:@"1234567890"]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range->location = 4;
        te.direct_range->length = 1;
        const auto r = BatchRenamingScheme::ExtractText(@"1234567890", te);
        REQUIRE([r isEqualToString:@"5"]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range->location = 4;
        const auto r = BatchRenamingScheme::ExtractText(@"1234567890", te);
        REQUIRE([r isEqualToString:@"567890"]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range->location = 10000;
        const auto r = BatchRenamingScheme::ExtractText(@"1234567890", te);
        REQUIRE([r isEqualToString:@""]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range->location = 0;
        te.direct_range->length = 0;
        const auto r = BatchRenamingScheme::ExtractText(@"1234567890", te);
        REQUIRE([r isEqualToString:@""]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range->location = 1;
        te.direct_range->length = 8;
        te.zero_flag = true;
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@"000000bc"]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range->location = 1;
        te.direct_range->length = 8;
        te.space_flag = true;
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@"      bc"]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range = std::nullopt;
        te.reverse_range = BatchRenamingScheme::Range(0, 1);
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@"c"]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range = std::nullopt;
        te.reverse_range = BatchRenamingScheme::Range(0, BatchRenamingScheme::Range::max_length());
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@"c"]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range = std::nullopt;
        te.reverse_range = BatchRenamingScheme::Range(100, BatchRenamingScheme::Range::max_length());
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@"abc"]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range = std::nullopt;
        te.reverse_range = BatchRenamingScheme::Range(2, 3);
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@"abc"]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range = std::nullopt;
        te.reverse_range = BatchRenamingScheme::Range(2, 0);
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@""]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range = std::nullopt;
        te.from_first = 0;
        te.to_last = 0;
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@"abc"]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range = std::nullopt;
        te.from_first = 2;
        te.to_last = 0;
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@"c"]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range = std::nullopt;
        te.from_first = 3;
        te.to_last = 0;
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@""]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range = std::nullopt;
        te.from_first = 0;
        te.to_last = 5;
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@""]);
    }

    {
        BatchRenamingScheme::TextExtraction te;
        te.direct_range = std::nullopt;
        te.from_first = 100;
        te.to_last = 100;
        const auto r = BatchRenamingScheme::ExtractText(@"abc", te);
        REQUIRE([r isEqualToString:@""]);
    }
}

TEST_CASE(PREFIX "DecomposeMaskIntoPlaceholders")
{
    using MD = BatchRenamingScheme::MaskDecomposition;
    struct TC {
        NSString *input;
        std::optional<std::vector<MD>> expected;
    } const tcs[] = {
        {.input = @"", .expected = std::vector<MD>{}},
        {.input = @"[", .expected = std::nullopt},
        {.input = @"]", .expected = std::nullopt},
        {.input = @"a", .expected = std::vector<MD>{{@"a", false}}},
        {.input = @"[[", .expected = std::vector<MD>{{@"[", false}}},
        {.input = @"[[[[", .expected = std::vector<MD>{{@"[[", false}}},
        {.input = @"]]", .expected = std::vector<MD>{{@"]", false}}},
        {.input = @"]]]]", .expected = std::vector<MD>{{@"]]", false}}},
        {.input = @"[[[[]]]]", .expected = std::vector<MD>{{@"[[]]", false}}},
    };
    for( const auto &tc : tcs ) {
        auto decomposed = BatchRenamingScheme::DecomposeMaskIntoPlaceholders(tc.input);
        CHECK(decomposed == tc.expected);
    }
}

TEST_CASE(PREFIX "Renaming - simple cases")
{
    const TempTestDir tmp_dir;
    const auto item_dir = tmp_dir.directory / "grandparent_dir" / "parent_dir";
    REQUIRE(std::filesystem::create_directories(item_dir));
    const auto item = GetRegListingItem("filename.txt", item_dir);
    struct Case {
        NSString *pattern;
        bool parsed;
        NSString *expected;
    };
    const Case test_cases[] = {
        {.pattern = @"", .parsed = false, .expected = @""},
        // A - filename
        {.pattern = @"[A]", .parsed = true, .expected = @"filename.txt"},
        {.pattern = @"[A-5-2]", .parsed = true, .expected = @"e.tx"},
        {.pattern = @"[A-5,100]", .parsed = true, .expected = @"e.txt"},
        {.pattern = @"[A05-14]", .parsed = true, .expected = @"00name.txt"},
        {.pattern = @"[A 5-14]", .parsed = true, .expected = @"  name.txt"},
        // N - name
        {.pattern = @"[N]", .parsed = true, .expected = @"filename"},
        {.pattern = @"[N2-]", .parsed = true, .expected = @"ilename"},
        {.pattern = @"[N2-3]", .parsed = true, .expected = @"il"},
        {.pattern = @"[N-4-]", .parsed = true, .expected = @"name"},
        {.pattern = @"[N5]", .parsed = true, .expected = @"n"},
        {.pattern = @"[N-5,4]", .parsed = true, .expected = @"enam"},
        // E - extension
        {.pattern = @"[E]", .parsed = true, .expected = @"txt"},
        {.pattern = @"[E-2-]", .parsed = true, .expected = @"xt"},
        {.pattern = @"[E3-]", .parsed = true, .expected = @"t"},
        {.pattern = @"[E4-]", .parsed = true, .expected = @""},
        // E - parent filename
        {.pattern = @"[P]", .parsed = true, .expected = @"parent_dir"},
        {.pattern = @"[P1-6]", .parsed = true, .expected = @"parent"},
        // E - grandparent filename
        {.pattern = @"[G]", .parsed = true, .expected = @"grandparent_dir"},
        {.pattern = @"[G1-5]", .parsed = true, .expected = @"grand"},
        // Escaping
        {.pattern = @"[[", .parsed = true, .expected = @"["},
        {.pattern = @"]]", .parsed = true, .expected = @"]"},
        {.pattern = @"[N][[1]]", .parsed = true, .expected = @"filename[1]"},
    };

    const BatchRenamingScheme::FileInfo file_info(item);
    for( const auto &test_case : test_cases ) {
        INFO(test_case.pattern.UTF8String);
        BatchRenamingScheme scheme;
        const bool parsed = scheme.BuildActionsScript(test_case.pattern);
        REQUIRE(parsed == test_case.parsed);
        if( parsed ) {
            NSString *const renamed = scheme.Rename(file_info, 0);
            INFO(test_case.expected.UTF8String);
            INFO(renamed.UTF8String);
            REQUIRE([renamed isEqualToString:test_case.expected]);
        }
    }
}

static VFSListingItem GetRegListingItem(const std::string &_filename, const std::filesystem::path &_at)
{
    REQUIRE(close(creat((_at / _filename).c_str(), 0755)) == 0);
    std::expected<std::vector<VFSListingItem>, Error> items =
        TestEnv().vfs_native->FetchFlexibleListingItems(_at, {_filename}, 0);
    REQUIRE(items);
    REQUIRE(items->size() == 1);
    return items->front();
}

static void WriteText(const std::filesystem::path &_p, std::string_view _text)
{
    std::ofstream out(_p, std::ios::binary | std::ios::trunc);
    REQUIRE(static_cast<bool>(out));
    out.write(_text.data(), static_cast<std::streamsize>(_text.size()));
    REQUIRE(static_cast<bool>(out));
}

static std::string ReadText(const std::filesystem::path &_p)
{
    std::ifstream in(_p, std::ios::binary);
    REQUIRE(static_cast<bool>(in));
    return std::string{std::istreambuf_iterator<char>{in}, std::istreambuf_iterator<char>{}};
}

static void RunJobAndWait(Job &_job)
{
    std::mutex m;
    std::condition_variable cv;
    bool finished = false;
    _job.SetAfterExecuteCallback([&] {
        {
            std::lock_guard lk{m};
            finished = true;
        }
        cv.notify_all();
    });
    _job.Run();
    std::unique_lock lk{m};
    cv.wait(lk, [&] { return finished; });
}

TEST_CASE(PREFIX "BatchRenamingJob - shift chains, swap cycles, and exclusive no-overwrite")
{
    const TempTestDir tmp_dir;
    const auto host = TestEnv().vfs_native;

    SECTION("Forward shift chain a->b, b->c preserves contents without clobbering")
    {
        const auto a = tmp_dir.directory / "a.txt";
        const auto b = tmp_dir.directory / "b.txt";
        const auto c = tmp_dir.directory / "c.txt";
        WriteText(a, "content-A");
        WriteText(b, "content-B");

        BatchRenamingJob job({a.native(), b.native()}, {b.native(), c.native()}, host);
        RunJobAndWait(job);

        CHECK(!job.IsStopped());
        CHECK(!std::filesystem::exists(a));
        CHECK(ReadText(b) == "content-A");
        CHECK(ReadText(c) == "content-B");
    }

    SECTION("Swap cycle a->b, b->a and 3-cycle rotate contents cleanly with zero temp files")
    {
        const auto a = tmp_dir.directory / "x1.txt";
        const auto b = tmp_dir.directory / "x2.txt";
        const auto c = tmp_dir.directory / "x3.txt";
        WriteText(a, "first");
        WriteText(b, "second");
        WriteText(c, "third");

        BatchRenamingJob job({a.native(), b.native(), c.native()}, {b.native(), c.native(), a.native()}, host);
        RunJobAndWait(job);

        CHECK(!job.IsStopped());
        CHECK(ReadText(b) == "first");
        CHECK(ReadText(c) == "second");
        CHECK(ReadText(a) == "third");

        for( const auto &entry : std::filesystem::directory_iterator(tmp_dir.directory) )
            CHECK(!entry.path().filename().native().starts_with(".nc.batchtmp."));
    }

    SECTION("Refuses to overwrite pre-existing file or dangling symlink")
    {
        const auto src = tmp_dir.directory / "src.txt";
        const auto existing_reg = tmp_dir.directory / "existing.txt";
        const auto dangling_lnk = tmp_dir.directory / "dangling.lnk";
        WriteText(src, "new-data");
        WriteText(existing_reg, "must-survive");
        REQUIRE(::symlink("nonexistent_target_xyz", dangling_lnk.c_str()) == 0);

        int errors = 0;
        {
            BatchRenamingJob job({src.native()}, {existing_reg.native()}, host);
            job.m_OnRenameError = [&](Error _err, const std::string &, VFSHost &) {
                CHECK(_err == Error{Error::POSIX, EEXIST});
                ++errors;
                return BatchRenamingJobCallbacks::RenameErrorResolution::Skip;
            };
            RunJobAndWait(job);
        }
        CHECK(errors == 1);
        CHECK(ReadText(src) == "new-data");
        CHECK(ReadText(existing_reg) == "must-survive");

        {
            BatchRenamingJob job({src.native()}, {dangling_lnk.native()}, host);
            job.m_OnRenameError = [&](Error _err, const std::string &, VFSHost &) {
                CHECK(_err == Error{Error::POSIX, EEXIST});
                ++errors;
                return BatchRenamingJobCallbacks::RenameErrorResolution::Skip;
            };
            RunJobAndWait(job);
        }
        CHECK(errors == 2);
        CHECK(std::filesystem::symlink_status(dangling_lnk).type() == std::filesystem::file_type::symlink);
        CHECK(ReadText(src) == "new-data");
    }

    SECTION("Lollipop graph (a->b feeding into b<->c cycle) swaps cycle and rejects colliding tail without data loss")
    {
        const auto a = tmp_dir.directory / "l_a.txt";
        const auto b = tmp_dir.directory / "l_b.txt";
        const auto c = tmp_dir.directory / "l_c.txt";
        WriteText(a, "A");
        WriteText(b, "B");
        WriteText(c, "C");

        int errors = 0;
        BatchRenamingJob job({a.native(), b.native(), c.native()}, {b.native(), c.native(), b.native()}, host);
        job.m_OnRenameError = [&](Error _err, const std::string &, VFSHost &) {
            CHECK(_err == Error{Error::POSIX, EEXIST});
            ++errors;
            return BatchRenamingJobCallbacks::RenameErrorResolution::Skip;
        };
        RunJobAndWait(job);

        CHECK(!job.IsStopped());
        CHECK(errors == 1);
        CHECK(ReadText(a) == "A");
        CHECK(ReadText(b) == "C");
        CHECK(ReadText(c) == "B");
    }

    SECTION("Fan-in duplicate target (a->dst, b->dst) renames first and preserves second")
    {
        const auto a = tmp_dir.directory / "f_a.txt";
        const auto b = tmp_dir.directory / "f_b.txt";
        const auto dst = tmp_dir.directory / "f_dst.txt";
        WriteText(a, "first");
        WriteText(b, "second");

        int errors = 0;
        BatchRenamingJob job({a.native(), b.native()}, {dst.native(), dst.native()}, host);
        job.m_OnRenameError = [&](Error _err, const std::string &, VFSHost &) {
            CHECK(_err == Error{Error::POSIX, EEXIST});
            ++errors;
            return BatchRenamingJobCallbacks::RenameErrorResolution::Skip;
        };
        RunJobAndWait(job);

        CHECK(!job.IsStopped());
        CHECK(errors == 1);
        CHECK(!std::filesystem::exists(a));
        CHECK(ReadText(dst) == "first");
        CHECK(ReadText(b) == "second");
    }

    SECTION("Notifies native host DirectoryCache after direct rename")
    {
        const auto src = tmp_dir.directory / "cached_old.txt";
        const auto dst = tmp_dir.directory / "cached_new.txt";
        WriteText(src, "payload");

        // Prime directory cache
        const auto before = host->FetchDirectoryListing(tmp_dir.directory.native(), 0);
        REQUIRE(before.has_value());

        BatchRenamingJob job({src.native()}, {dst.native()}, host);
        RunJobAndWait(job);
        CHECK(!job.IsStopped());

        const auto after = host->FetchDirectoryListing(tmp_dir.directory.native(), 0);
        REQUIRE(after.has_value());
        bool saw_old = false;
        bool saw_new = false;
        for( unsigned i = 0; i < (*after)->Count(); ++i ) {
            if( (*after)->Filename(i) == "cached_old.txt" )
                saw_old = true;
            if( (*after)->Filename(i) == "cached_new.txt" )
                saw_new = true;
        }
        CHECK(!saw_old);
        CHECK(saw_new);
    }

    SECTION("Cancelling mid-cycle with blocked rollback still reports stranded paths")
    {
        // Cycle a->b, b->c, c->a (reversed execution order: pivot c is staged, b moves to c,
        // then a->b fails on UF_IMMUTABLE and returns Stop). Rollback of b->c is blocked by an
        // intruder at b, leaving both c and the hidden staging path stranded.
        const auto a = tmp_dir.directory / "c1.txt";
        const auto b = tmp_dir.directory / "c2.txt";
        const auto c = tmp_dir.directory / "c3.txt";
        WriteText(a, "first");
        WriteText(b, "second");
        WriteText(c, "third");
        REQUIRE(::chflags(a.c_str(), UF_IMMUTABLE) == 0);

        std::vector<std::string> reported;
        BatchRenamingJob job({a.native(), b.native(), c.native()}, {b.native(), c.native(), a.native()}, host);
        job.m_OnRenameError = [&](Error, const std::string &_path, VFSHost &) {
            if( reported.empty() )
                WriteText(b, "intruder");
            reported.push_back(_path);
            return BatchRenamingJobCallbacks::RenameErrorResolution::Stop;
        };
        RunJobAndWait(job);
        REQUIRE(::chflags(a.c_str(), 0) == 0);

        std::filesystem::path staged_path;
        for( const auto &entry : std::filesystem::directory_iterator(tmp_dir.directory) )
            if( entry.path().filename().native().starts_with(".nc.batchtmp.") )
                staged_path = entry.path();
        REQUIRE(!staged_path.empty());
        CHECK(ReadText(staged_path) == "third");
        CHECK(ReadText(b) == "intruder");
        CHECK(ReadText(c) == "second");
        CHECK(ReadText(a) == "first");
        // Even though the job was already stopped, both the blocked path and the hidden staging file must be reported.
        REQUIRE(reported.size() == 3);
        CHECK(reported[1] == c.native());
        CHECK(reported[2] == staged_path.native());
    }
}

TEST_CASE(PREFIX "BatchRenamingScheme precompiled regex search and replace")
{
    BatchRenamingScheme::FileInfo fi;
    fi.filename = @"img_12_34.jpg";
    fi.name = @"img_12_34";
    fi.extension = @"jpg";

    BatchRenamingScheme scheme;
    REQUIRE(scheme.BuildActionsScript(@"[N].[E]"));

    scheme.SetReplacingOptions(@"([0-9]+)", @"[$1]", false, false, false, true);
    CHECK([scheme.Rename(fi, 0) isEqualToString:@"img_[12]_[34].jpg"]);

    scheme.SetReplacingOptions(@"([0-9]+)", @"[$1]", false, true, false, true);
    CHECK([scheme.Rename(fi, 0) isEqualToString:@"img_[12]_34.jpg"]);

    scheme.SetReplacingOptions(@"[0-9]+", @"X", false, true, false, true);
    CHECK([scheme.Rename(fi, 0) isEqualToString:@"img_X_34.jpg"]);

    scheme.SetReplacingOptions(@"[unclosed", @"X", false, false, false, true);
    CHECK([scheme.Rename(fi, 0) isEqualToString:@"img_12_34.jpg"]);
}

} // namespace BatchRenamingTests

#undef PREFIX
