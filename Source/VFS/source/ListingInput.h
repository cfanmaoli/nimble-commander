// Copyright (C) 2016-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Base/variable_container.h>
#include <Utility/Tags.h>
#include "../include/VFS/VFSDeclarations.h"
#include <cstdint>
#include <limits>
#include <stdexcept>
#include <string_view>
#include <sys/types.h>
#include <ankerl/unordered_dense.h>

namespace nc::vfs {

struct ListingInput {
    /**
     * Optional title for the listing. Useful for temporary listings, where semantic meaning
     * couldn't be easily derived from the contents.
     */
    std::string title;

    /**
     * host for file.
     * can be common or dense. On sparse will throw an extension (every filename should have it's host).
     * this will extenend host's lifetime till any corresponding listings are alive.
     */
    base::variable_container<VFSHostPtr> hosts{base::variable_container<>::type::common};

    /**
     * directory path for filename. should contain a trailing slash (and thus be non-empty).
     * can be common or dense. On sparse will throw an exception (every filename should have it's directory).
     */
    base::variable_container<std::string> directories{base::variable_container<>::type::common};

    /**
     * required for every element and is a cornerstone by which decisions are made within Listing itself.
     * filename can't be empty.
     * Callers may populate either 'filenames' OR the pre-packed NUL-terminated arena below
     * ('filename_arena' + 'filename_offsets'), which Listing::Build adopts in O(1) without copying.
     */
    std::vector<std::string> filenames;
    std::vector<char> filename_arena;
    std::vector<uint32_t> filename_offsets;

    [[nodiscard]] bool HasFilenameArena() const noexcept { return !filename_offsets.empty(); }

    [[nodiscard]] size_t ItemCount() const noexcept
    {
        return HasFilenameArena() ? (filename_offsets.size() - 1) : filenames.size();
    }

    [[nodiscard]] std::string_view FilenameAt(const size_t _index) const noexcept
    {
        if( HasFilenameArena() ) {
            const uint32_t begin = filename_offsets[_index];
            const uint32_t end = filename_offsets[_index + 1];
            return {filename_arena.data() + begin, end > begin ? static_cast<size_t>(end - begin - 1) : 0};
        }
        return filenames[_index];
    }

    [[nodiscard]] const char *FilenameCAt(const size_t _index) const noexcept
    {
        if( HasFilenameArena() )
            return filename_arena.data() + filename_offsets[_index];
        return filenames[_index].c_str();
    }

    void AppendArenaFilename(const std::string_view _name)
    {
        if( filename_offsets.empty() )
            filename_offsets.push_back(0);
        const size_t next_end = filename_arena.size() + _name.size() + 1;
        if( next_end > std::numeric_limits<uint32_t>::max() )
            throw std::length_error("ListingInput::AppendArenaFilename: filename arena exceeds 4 GiB");
        filename_arena.insert(filename_arena.end(), _name.begin(), _name.end());
        filename_arena.push_back('\0');
        filename_offsets.push_back(static_cast<uint32_t>(next_end));
    }

    /**
     * used for HFS+/APFS, can be localized.
     * can be dense or sparse. on common size will throw an exception.
     */
    base::variable_container<std::string> display_filenames{base::variable_container<>::type::sparse};

    /**
     * can be dense or sparse. on common size will throw an exception.
     * client can treat entries with value of undefined_size as an ebsent ones (useful for dirs).
     */
    base::variable_container<uint64_t> sizes{base::variable_container<>::type::sparse};
    enum {
        unknown_size = std::numeric_limits<uint64_t>::max()
    };

    /**
     * can be dense or sparse. on common size will throw an exception
     */
    base::variable_container<uint64_t> inodes{base::variable_container<>::type::sparse};

    /**
     * can be dense, sparse or common.
     * if client ask for an item's time with no such information - listing will return it's creation time.
     */
    base::variable_container<time_t> atimes{base::variable_container<>::type::common};
    base::variable_container<time_t> mtimes{base::variable_container<>::type::common};
    base::variable_container<time_t> ctimes{base::variable_container<>::type::common};
    base::variable_container<time_t> btimes{base::variable_container<>::type::common};
    base::variable_container<time_t> add_times{base::variable_container<>::type::sparse};

    /**
     * unix modes should be present for every item in listing.
     * for symlinks should contain target's modes (a-la with stat(), not lstat()).
     */
    std::vector<mode_t> unix_modes;

    /**
     * type is an original directory entry, without symlinks resolving. Like .d_type in readdir().
     */
    std::vector<uint8_t> unix_types;

    /**
     * can be dense, sparse or common.
     */
    base::variable_container<uid_t> uids{base::variable_container<>::type::sparse};
    base::variable_container<gid_t> gids{base::variable_container<>::type::sparse};

    /**
     * st_flags field from stat, see chflags(2).
     * can be dense, sparse or common.
     * if client ask for an item's flags with no such information - listing will return zero.
     */
    base::variable_container<uint32_t> unix_flags{base::variable_container<>::type::sparse};

    /**
     * symlink values for such directory entries.
     * can be sparse or dense. on common type will throw an exception.
     */
    base::variable_container<std::string> symlinks{base::variable_container<>::type::sparse};

    /**
     * finder tags of the listing entries.
     */
    ankerl::unordered_dense::map<size_t, std::vector<utility::Tags::Tag>> tags;
};

// Produces a standalone input that carries only the entries [_begin, _end) of '_src', with the
// per-item data shifted accordingly. Used by the incremental enumeration, which delivers the
// entries in chunks while the rest of the directory is still being read.
[[nodiscard]] ListingInput MakeListingInputRange(const ListingInput &_src, size_t _begin, size_t _end);

} // namespace nc::vfs
