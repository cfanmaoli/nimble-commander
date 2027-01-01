// Copyright (C) 2013-2024 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <functional>
#include <string_view>
#include <sys/types.h>

namespace nc::routedio {
class PosixIOInterface;
}

namespace nc::vfs::native {

class Fetching
{
public:
    struct CallbackParams {
        const char *filename = nullptr;
        time_t crt_time = 0;
        time_t mod_time = 0;
        time_t chg_time = 0;
        time_t acc_time = 0;
        time_t add_time = 0; // may be -1 if absent
        uid_t uid = 0;
        gid_t gid = 0;
        mode_t mode = 0;
        dev_t dev = 0;
        uint64_t inode = 0;
        uint32_t flags = 0;
        uint64_t ext_flags = 0; // EF_xxx
        int64_t size = 0;       // will be -1 if absent
        bool no_xattrs = false; // true iff EF_NO_XATTRS was explicitly reported by kernel
    };

    using Callback = std::function<void(const CallbackParams &_params)>;

    /**
     * will not set .filename field.
     * Uses fgetattrlist() on an already-open file descriptor to retrieve the data.
     * returns 0 on success or errno value on error
     */
    static int ReadSingleEntryAttributesByFD(int _fd, const Callback &_cb);

    /**
     * will not set .filename field.
     * Initially, tries to open() path and use fgetattrlist() to retrieve the data.
     * In case of symlinks falls back to lstat() call.
     * returns 0 on success or errno value on error
     */
    static int
    ReadSingleEntryAttributesByPath(routedio::PosixIOInterface &_io, std::string_view _path, const Callback &_cb);

    /** assuming this will be called when Admin Mode is on
     * returns 0 on success or errno value on error
     */
    static int ReadDirAttributesStat(const int _dir_fd,
                                     const char *_dir_path,
                                     const std::function<bool(size_t _fetched_now)> &_cb_fetch,
                                     const Callback &_cb_param,
                                     const std::function<bool()> &_cancelled = {},
                                     size_t _max_entries = 0);

    /**
     * the most performant way to fetch data
     * returns 0 on success or errno value on error
     * '_max_entries' can be used to stop the enumeration early, e.g. to get a preview of a
     * directory with a million items. Zero means "no limit".
     * '_cb_fetch' is called once per batch of entries; returning false stops the enumeration
     * there and then, and the function still returns 0 - the caller knows why it asked to stop.
     */
    static int ReadDirAttributesBulk(const int _dir_fd,
                                     const std::function<bool(size_t _fetched_now)> &_cb_fetch,
                                     const Callback &_cb_param,
                                     size_t _max_entries = 0);

    static int ReadDirAttributesBulk(routedio::PosixIOInterface &_io,
                                     const int _dir_fd,
                                     const std::function<bool(size_t _fetched_now)> &_cb_fetch,
                                     const Callback &_cb_param,
                                     size_t _max_entries = 0,
                                     bool _prefer_helper = false);
};

} // namespace nc::vfs::native
