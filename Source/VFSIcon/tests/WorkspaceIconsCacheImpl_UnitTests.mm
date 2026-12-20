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
