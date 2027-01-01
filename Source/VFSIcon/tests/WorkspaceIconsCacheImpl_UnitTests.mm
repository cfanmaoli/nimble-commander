// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/WorkspaceIconsCacheImpl.h>
#include "Tests.h"
#include <functional>
#include <sys/stat.h>

using namespace nc::vfsicon;
using base = detail::WorkspaceIconsCacheImplBase;

namespace {

struct FakeFileStateReader final : base::FileStateReader {
    std::function<std::optional<base::FileStateHint>(const std::string &)> on_read;
    int calls = 0;

    std::optional<base::FileStateHint> ReadState(const std::string &_file_path) override
    {
        ++calls;
        return on_read ? on_read(_file_path) : std::nullopt;
    }
};

struct FakeIconBuilder final : base::IconBuilder {
    std::function<NSImage *(const std::string &)> on_build;
    int calls = 0;

    NSImage *Build(const std::string &_file_path) override
    {
        ++calls;
        return on_build ? on_build(_file_path) : nil;
    }
};

} // namespace

TEST_CASE("WorkspaceIconsCacheImpl doesn't call IconBuilder when file is inaccessible")
{
    FakeFileStateReader file_state_reader;
    FakeIconBuilder icon_builder;
    file_state_reader.on_read = [](const std::string &) -> std::optional<base::FileStateHint> { return std::nullopt; };
    WorkspaceIconsCacheImpl cache{file_state_reader, icon_builder};
    cache.ProduceIcon("/Fake/Path.png");
    CHECK(file_state_reader.calls == 1);
    CHECK(icon_builder.calls == 0);
}

TEST_CASE("WorkspaceIconsCacheImpl calls IconBuilder when file is accessible")
{
    FakeFileStateReader file_state_reader;
    FakeIconBuilder icon_builder;
    file_state_reader.on_read = [](const std::string &) { return base::FileStateHint{}; };
    WorkspaceIconsCacheImpl cache{file_state_reader, icon_builder};
    cache.ProduceIcon("/Fake/Path.png");
    CHECK(file_state_reader.calls == 1);
    CHECK(icon_builder.calls == 1);
}

TEST_CASE("WorkspaceIconsCacheImpl calls IconBuilder only once if file wasn't changed")
{
    FakeFileStateReader file_state_reader;
    FakeIconBuilder icon_builder;
    file_state_reader.on_read = [](const std::string &) { return base::FileStateHint{}; };
    WorkspaceIconsCacheImpl cache{file_state_reader, icon_builder};
    cache.ProduceIcon("/Fake/Path.png");
    cache.ProduceIcon("/Fake/Path.png");
    CHECK(file_state_reader.calls == 2);
    CHECK(icon_builder.calls == 1);
}

TEST_CASE("WorkspaceIconsCacheImpl evicts the least recently used icons")
{
    FakeFileStateReader file_state_reader;
    FakeIconBuilder icon_builder;
    file_state_reader.on_read = [](const std::string &) { return base::FileStateHint{}; };
    WorkspaceIconsCacheImpl cache{file_state_reader, icon_builder};
    for( int i = 0; i < WorkspaceIconsCacheImpl::CacheMaxSize(); ++i )
        cache.ProduceIcon(std::to_string(i));
    for( int i = 0; i < WorkspaceIconsCacheImpl::CacheMaxSize(); ++i )
        cache.ProduceIcon(std::to_string(i));
    for( int i = 0; i < WorkspaceIconsCacheImpl::CacheMaxSize(); ++i )
        cache.ProduceIcon(std::to_string(-i - 1));
    for( int i = 0; i < WorkspaceIconsCacheImpl::CacheMaxSize(); ++i )
        cache.ProduceIcon(std::to_string(i));
    CHECK(file_state_reader.calls == WorkspaceIconsCacheImpl::CacheMaxSize() * 4);
    CHECK(icon_builder.calls == WorkspaceIconsCacheImpl::CacheMaxSize() * 3);
}

TEST_CASE("WorkspaceIconsCacheImpl rebuilds icon when unix flags change")
{
    FakeFileStateReader file_state_reader;
    FakeIconBuilder icon_builder;
    base::FileStateHint unlocked{};
    unlocked.size = 128;
    unlocked.mtime = 1000;
    unlocked.mode = S_IFREG | 0644;
    unlocked.flags = 0;

    base::FileStateHint locked = unlocked;
    locked.flags = UF_IMMUTABLE;

    file_state_reader.on_read = [&](const std::string &) -> std::optional<base::FileStateHint> {
        return file_state_reader.calls <= 2 ? unlocked : locked;
    };

    WorkspaceIconsCacheImpl cache{file_state_reader, icon_builder};
    cache.ProduceIcon("/Fake/Locked.txt");
    cache.ProduceIcon("/Fake/Locked.txt");
    cache.ProduceIcon("/Fake/Locked.txt");
    CHECK(file_state_reader.calls == 3);
    CHECK(icon_builder.calls == 2);
}

TEST_CASE("WorkspaceIconsCacheImpl caches icons independently per pixel-size bucket")
{
    struct SizedFakeIconBuilder final : base::IconBuilder {
        std::vector<int> built_px_sizes;
        NSImage *Build(const std::string &) override { return nil; }
        NSImage *Build(const std::string &, int _px_size) override
        {
            built_px_sizes.push_back(_px_size);
            return [[NSImage alloc] initWithSize:NSMakeSize(_px_size / 2.0, _px_size / 2.0)];
        }
    };

    FakeFileStateReader file_state_reader;
    SizedFakeIconBuilder icon_builder;
    base::FileStateHint hint{.size = 64, .mtime = 1000, .mode = S_IFREG | 0644, .flags = 0};
    file_state_reader.on_read = [&](const std::string &) { return hint; };

    WorkspaceIconsCacheImpl cache{file_state_reader, icon_builder};
    NSImage *const small_img = cache.ProduceIcon("/Fake/Doc.txt", 32);
    REQUIRE(small_img != nil);
    CHECK(small_img.size.width == 16.0);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32});

    // Repeat request in the same bucket (e.g. 24px -> 32px bucket) reuses the cached icon.
    CHECK(cache.ProduceIcon("/Fake/Doc.txt", 24) == small_img);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32});

    // Requesting a larger bucket (e.g. Gallery 256px) builds the 256px bucket without overwriting 32px.
    NSImage *const large_img = cache.ProduceIcon("/Fake/Doc.txt", 256);
    REQUIRE(large_img != nil);
    CHECK(large_img != small_img);
    CHECK(large_img.size.width == 128.0);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32, 256});
    CHECK(cache.IconIfHas("/Fake/Doc.txt", 32) == small_img);
    CHECK(cache.IconIfHas("/Fake/Doc.txt", 256) == large_img);

    // Changing file state invalidates all cached buckets and rebuilds only the requested bucket.
    hint.mtime = 2000;
    NSImage *const refreshed_small = cache.ProduceIcon("/Fake/Doc.txt", 32);
    REQUIRE(refreshed_small != nil);
    CHECK(refreshed_small != small_img);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32, 256, 32});
}

TEST_CASE("WorkspaceIconsCacheImpl skips FileStateReader stat on valid FileStateHint cache hits")
{
    struct SizedFakeIconBuilder final : base::IconBuilder {
        std::vector<int> built_px_sizes;
        NSImage *Build(const std::string &) override { return nil; }
        NSImage *Build(const std::string &, int _px_size) override
        {
            built_px_sizes.push_back(_px_size);
            return [[NSImage alloc] initWithSize:NSMakeSize(_px_size / 2.0, _px_size / 2.0)];
        }
    };

    FakeFileStateReader file_state_reader;
    SizedFakeIconBuilder icon_builder;
    base::FileStateHint hint{.size = 1024, .mtime = 5000, .mode = S_IFREG | 0644, .flags = 0};
    file_state_reader.on_read = [&](const std::string &) { return hint; };

    WorkspaceIconsCacheImpl cache{file_state_reader, icon_builder};

    // Initial production with caller-provided FileStateHint skips stat().
    NSImage *const small1 = cache.ProduceIcon("/Fake/Hinted.bin", 32, hint);
    REQUIRE(small1 != nil);
    CHECK(file_state_reader.calls == 0);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32});

    // Valid cache hit with matching FileStateHint skips both stat() and IconBuilder::Build().
    NSImage *const small2 = cache.ProduceIcon("/Fake/Hinted.bin", 32, hint);
    CHECK(small2 == small1);
    CHECK(file_state_reader.calls == 0);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32});

    // Different size bucket with same hint builds only the new bucket without stat().
    NSImage *const large = cache.ProduceIcon("/Fake/Hinted.bin", 256, hint);
    REQUIRE(large != nil);
    CHECK(large != small1);
    CHECK(file_state_reader.calls == 0);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32, 256});

    // Changed FileStateHint invalidates cache and rebuilds without stat().
    base::FileStateHint modified = hint;
    modified.mtime = 6000;
    NSImage *const refreshed = cache.ProduceIcon("/Fake/Hinted.bin", 32, modified);
    REQUIRE(refreshed != nil);
    CHECK(refreshed != small1);
    CHECK(file_state_reader.calls == 0);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32, 256, 32});

    // Calling without a hint still falls back to FileStateReader::ReadState().
    hint = modified;
    CHECK(cache.ProduceIcon("/Fake/Hinted.bin", 32) == refreshed);
    CHECK(file_state_reader.calls == 1);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32, 256, 32});
}

TEST_CASE("WorkspaceIconsCacheImpl ignores directory st_size mismatch between listing hints and stat")
{
    struct SizedFakeIconBuilder final : base::IconBuilder {
        std::vector<int> built_px_sizes;
        NSImage *Build(const std::string &) override { return nil; }
        NSImage *Build(const std::string &, int _px_size) override
        {
            built_px_sizes.push_back(_px_size);
            return [[NSImage alloc] initWithSize:NSMakeSize(_px_size / 2.0, _px_size / 2.0)];
        }
    };

    FakeFileStateReader file_state_reader;
    SizedFakeIconBuilder icon_builder;
    // stat() reports non-zero directory block size (128), while listing hint reports size 0.
    base::FileStateHint stat_dir{.size = 128, .mtime = 7000, .mode = S_IFDIR | 0755, .flags = 0};
    base::FileStateHint hint_dir{.size = 0, .mtime = 7000, .mode = S_IFDIR | 0755, .flags = 0};
    file_state_reader.on_read = [&](const std::string &) { return stat_dir; };

    WorkspaceIconsCacheImpl cache{file_state_reader, icon_builder};

    // List/Brief caches 32px with hint size=0.
    NSImage *const small = cache.ProduceIcon("/Fake/Dir", 32, hint_dir);
    REQUIRE(small != nil);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32});

    // Gallery requests 256px without hint (uses stat size=128): must build 256px WITHOUT wiping 32px.
    NSImage *const large = cache.ProduceIcon("/Fake/Dir", 256);
    REQUIRE(large != nil);
    CHECK(large != small);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32, 256});
    CHECK(cache.IconIfHas("/Fake/Dir", 32) == small);
    CHECK(cache.IconIfHas("/Fake/Dir", 256) == large);

    // List/Brief re-checks 32px with hint size=0: must be an immediate cache hit without rebuilding.
    CHECK(cache.ProduceIcon("/Fake/Dir", 32, hint_dir) == small);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32, 256});

    // Modifying directory mtime still invalidates and rebuilds.
    hint_dir.mtime = 8000;
    NSImage *const rebuilt = cache.ProduceIcon("/Fake/Dir", 32, hint_dir);
    REQUIRE(rebuilt != nil);
    CHECK(rebuilt != small);
    CHECK(icon_builder.built_px_sizes == std::vector<int>{32, 256, 32});
}
