// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "QLVFSThumbnailsCache.h"
#include <Utility/BriefOnDiskStorage.h>
#include <Base/LRUCache.h>
#include <Base/UnorderedUtil.h>
#include <memory>
#include <mutex>
#include <vector>

namespace nc::vfsicon {

class QLVFSThumbnailsCacheImpl : public QLVFSThumbnailsCache
{
public:
    QLVFSThumbnailsCacheImpl(const std::shared_ptr<utility::BriefOnDiskStorage> &_temp_storage);
    ~QLVFSThumbnailsCacheImpl() override;

    NSImage *ThumbnailIfHas(const std::string &_file_path, VFSHost &_host, int _px_size) override;

    void ProduceThumbnailAsync(const std::string &_file_path,
                               VFSHost &_host,
                               int _px_size,
                               ThumbnailCallback _callback) override;

private:
    static constexpr size_t m_CacheSize = 1024;
    using Container = base::LRUCache<std::string, NSImage *, m_CacheSize>;
    using InFlightMap = ankerl::unordered_dense::
        map<std::string, std::vector<ThumbnailCallback>, UnorderedStringHashEqual, UnorderedStringHashEqual>;

    struct State {
        Container thumbnails;
        InFlightMap in_flight;
        mutable std::mutex lock;
    };

    static std::string MakeKey(const std::string &_file_path, VFSHost &_host, int _px_size);
    static std::expected<std::vector<uint8_t>, Error> ReadEntireFile(const std::string &_path, VFSHost &_host);

    std::shared_ptr<State> m_State;
    std::shared_ptr<utility::BriefOnDiskStorage> m_TempStorage;
};

} // namespace nc::vfsicon
