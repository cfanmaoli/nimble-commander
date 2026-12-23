// Copyright (C) 2018-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Helpers.h"
#include <Base/UnorderedUtil.h>
#include <ankerl/unordered_dense.h>
#include <filesystem>
#include <fmt/format.h>

namespace nc::ops::copying {

std::string
FindNonExistingItemPath(const std::string &_orig_existing_path, VFSHost &_host, const VFSCancelChecker &_cancel_checker)
{
    const auto p = std::filesystem::path{_orig_existing_path};
    const auto [stem_prefix, ext] = [&] {
        if( p.has_extension() )
            return std::make_pair(p.stem().native() + ' ', p.extension().native());
        return std::make_pair(p.filename().native() + ' ', std::string{});
    }();
    const std::string parent = p.parent_path().native();
    const std::string full_prefix =
        (parent.empty() || parent.back() == '/') ? (parent + stem_prefix) : (parent + '/' + stem_prefix);

    constexpr int kFastProbeLimit = 8;
    constexpr int kMaxCandidateIndex = 1'000'000;
    for( int check_index = 2; check_index <= kFastProbeLimit; ++check_index ) {
        if( _cancel_checker && _cancel_checker() )
            return "";
        auto path = fmt::format("{}{}{}", full_prefix, check_index, ext);
        if( !_host.Exists(path, _cancel_checker) ) {
            if( _cancel_checker && _cancel_checker() )
                return "";
            return path;
        }
    }

    // Fall back to a single directory scan to avoid O(N^2) Exists() RPCs/syscalls when many copies exist.
    ankerl::unordered_dense::set<std::string, UnorderedStringHashEqual, UnorderedStringHashEqual> existing;
    const std::string list_dir = parent.empty() ? std::string{"/"} : parent;
    const auto rc = _host.IterateDirectoryListing(list_dir, [&](const VFSDirEnt &_ent) {
        if( _cancel_checker && _cancel_checker() )
            return false;
        existing.emplace(_ent.name);
        return true;
    });
    if( _cancel_checker && _cancel_checker() )
        return "";

    if( rc ) {
        for( int check_index = kFastProbeLimit + 1; check_index <= kMaxCandidateIndex; ++check_index ) {
            if( _cancel_checker && _cancel_checker() )
                return "";
            const auto candidate_name = fmt::format("{}{}{}", stem_prefix, check_index, ext);
            if( existing.contains(candidate_name) )
                continue;
            // Re-verify with Exists() so case-insensitive / Unicode-normalized collisions (e.g.
            // APFS "FOO 9.TXT" vs "foo 9.txt" or NFD vs NFC) can never overwrite an existing file.
            auto path = fmt::format("{}{}{}", full_prefix, check_index, ext);
            if( !_host.Exists(path, _cancel_checker) ) {
                if( _cancel_checker && _cancel_checker() )
                    return "";
                return path;
            }
        }
        return "";
    }

    for( int check_index = kFastProbeLimit + 1; check_index <= kMaxCandidateIndex; ++check_index ) {
        if( _cancel_checker && _cancel_checker() )
            return "";
        auto path = fmt::format("{}{}{}", full_prefix, check_index, ext);
        if( !_host.Exists(path, _cancel_checker) ) {
            if( _cancel_checker && _cancel_checker() )
                return "";
            return path;
        }
    }
    return "";
}

} // namespace nc::ops::copying
