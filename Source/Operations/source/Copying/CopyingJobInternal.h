// Copyright (C) 2017-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include "CopyingJob.h"
#include <Utility/NativeFSManager.h>
#include <Utility/PathManip.h>
#include <Utility/StringExtras.h>
#include <algorithm>
#include <atomic>
#include <filesystem>
#include <fmt/format.h>
#include <sys/param.h>
#include <sys/stat.h>

namespace nc::ops::copying {

// A permission of a newly created directory - 0755
inline constexpr mode_t g_NewDirectoryMode = S_IRUSR | S_IXUSR | S_IWUSR | // User:  r, x, w
                                             S_IRGRP | S_IXGRP |           // Group: r, x,
                                             S_IROTH | S_IXOTH;            // Other: r, x

// A bitmask of flags that have a meaning when passed to chmod()
inline constexpr mode_t g_ChModMask = S_IRWXU | S_IRWXG | S_IRWXO | S_ISUID | S_ISGID | S_ISVTX;

inline std::string_view TruncateUTF8Prefix(std::string_view _sv, size_t _max_bytes) noexcept
{
    if( _sv.size() <= _max_bytes )
        return _sv;
    size_t cut = _max_bytes;
    while( cut > 0 && (static_cast<unsigned char>(_sv[cut]) & 0xC0U) == 0x80U )
        --cut;
    return _sv.substr(0, cut);
}

inline std::string MakeSiblingStagingPath(const std::string &_dst_path)
{
    static std::atomic<uint32_t> seq{1};
    const std::string_view parent_sv = utility::PathManip::Parent(_dst_path);
    std::string parent{parent_sv};
    if( parent.empty() )
        parent = "/";
    else if( parent.back() != '/' )
        parent.push_back('/');

    const std::string_view filename = utility::PathManip::Filename(_dst_path);
    const uint64_t rand_part =
        (static_cast<uint64_t>(::arc4random()) << 32) | static_cast<uint64_t>(::arc4random() ^ seq.fetch_add(1));
    const std::string suffix = fmt::format(".{:016x}", rand_part);
    constexpr std::string_view prefix = ".nc.tmp.";

    size_t max_stem = 180;
    if( parent.size() + prefix.size() + suffix.size() < MAXPATHLEN - 1 ) {
        const size_t avail_path = (MAXPATHLEN - 1) - (parent.size() + prefix.size() + suffix.size());
        max_stem = std::min(max_stem, avail_path);
    }
    else {
        max_stem = 0;
    }

    const std::string_view stem = TruncateUTF8Prefix(filename, max_stem);
    std::string candidate = fmt::format("{}{}{}{}", parent, prefix, stem, suffix);
    if( candidate.size() >= MAXPATHLEN )
        candidate = fmt::format("{}.nc.{:08x}", parent, ::arc4random());
    return candidate;
}

inline bool EntryIsOlder(const struct stat &_1st, const struct stat &_2nd)
{
    if( _1st.st_mtimespec.tv_sec < _2nd.st_mtimespec.tv_sec )
        return true;
    if( _1st.st_mtimespec.tv_sec > _2nd.st_mtimespec.tv_sec )
        return false;
    return _1st.st_mtimespec.tv_nsec < _2nd.st_mtimespec.tv_nsec;
}

inline bool EntryIsOlder(const VFSStat &_1st, const VFSStat &_2nd)
{
    if( _1st.mtime.tv_sec < _2nd.mtime.tv_sec )
        return true;
    if( _1st.mtime.tv_sec > _2nd.mtime.tv_sec )
        return false;
    return _1st.mtime.tv_nsec < _2nd.mtime.tv_nsec;
}

inline utility::NativeFSManager::Info FindFirstFSInfoUpToRoot(const nc::utility::NativeFSManager &_fs_man,
                                                              const std::string &_path)
{
    auto info = _fs_man.VolumeFromPath(_path);
    if( info )
        return info;

    auto p = std::filesystem::path(_path).parent_path();
    while( true ) {
        info = _fs_man.VolumeFromPath(p.native());
        if( info )
            return info;
        if( p == "/" )
            break;
        p = p.parent_path();
    }
    return nullptr;
}

inline bool IsSingleDirectoryCaseRenaming(const CopyingOptions &_options,
                                          const std::vector<VFSListingItem> &_items,
                                          const VFSHost &_dest_host,
                                          const std::string &_dest_path,
                                          const VFSStat &_dest_stat)
{
    if( !S_ISDIR(_dest_stat.mode) )
        return false;

    if( _options.docopy )
        return false;

    if( _items.size() != 1 )
        return false;

    const auto &item = _items.front();

    if( !item.IsDir() )
        return false;

    if( item.Host().get() != &_dest_host )
        return false;

    if( item.Host()->IsNativeFS() ) {
        if( item.Inode() != _dest_stat.inode )
            return false;
    }
    else {
        if( _dest_host.IsCaseSensitiveAtPath(_dest_path) )
            return false;

        if( !LowercaseEqual(_dest_path, item.Path()) )
            return false;
    }
    return true;
}

} // namespace nc::ops::copying
