// Copyright (C) 2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <VFS/VFS.h>
#include <cstdint>
#include <functional>
#include <string>
#include <sys/stat.h>
#include <vector>

namespace nc::ops {

enum class BulkScanAttrs : uint8_t {
    // NAME | DEVID | OBJTYPE | ACCESSMASK | FILEID | DATALENGTH
    Basic,
    // Basic + MODTIME | OWNERID | GRPID | FLAGS
    Full
};

enum class BulkScanStatus : uint8_t {
    Ok,
    Cancelled,
    AccessError,
    Unsupported
};

struct BulkScanEntry {
    std::string name;
    VFSStat stat{};
    int error = 0; // non-zero POSIX errno if per-entry retrieval or symlink resolution failed
};

struct BulkScanResult {
    BulkScanStatus status = BulkScanStatus::Ok;
    int error_code = 0; // POSIX errno when status == AccessError
    std::vector<BulkScanEntry> entries;
};

struct NativeFDStatWithHints {
    struct ::stat st{};
    // True iff kernel explicitly reported EF_NO_XATTRS on the live open FD.
    bool known_no_xattrs = false;
    // True iff fgetattrlist() succeeded without truncation and omitted ATTR_CMN_EXTENDED_SECURITY.
    bool known_no_acl = false;
};

// Returns true iff `_host` is a concrete NativeHost (not a mock subclass) and RoutedIO is inactive.
[[nodiscard]] bool CanUseNativeBulkScan(const VFSHost &_host) noexcept;

// Enumerates a native directory using getattrlistbulk(FSOPT_NOFOLLOW).
// Closes the directory FD before returning so recursive callers never hold open FDs across depth.
// When `_follow_symlinks` is true, invokes fstatat() ONLY for VLNK entries.
// `_scratch_buf` is reused across calls to avoid per-directory buffer allocations.
[[nodiscard]] BulkScanResult ReadNativeDirBulk(const std::string &_dir_path,
                                               BulkScanAttrs _attrs,
                                               bool _follow_symlinks,
                                               std::vector<char> &_scratch_buf,
                                               const std::function<bool()> &_should_stop);

// Queries live open-FD metadata via fgetattrlist(FSOPT_ATTR_CMN_EXTENDED) to retrieve stat fields
// plus EF_NO_XATTRS and ATTR_CMN_EXTENDED_SECURITY hints in a single syscall. Falls back to
// fstat() with conservative (false) hints if fgetattrlist() fails, truncates, or omits fields.
// Returns 0 on success, or -1 with errno set on failure.
int FStatNativeFDWithHints(int _fd, NativeFDStatWithHints &_out) noexcept;

// Queries path metadata without following symlinks via getattrlist(FSOPT_NOFOLLOW |
// FSOPT_ATTR_CMN_EXTENDED) to retrieve stat fields plus EF_NO_XATTRS in a single syscall.
// Falls back to lstat() with `_known_no_xattrs = false` if getattrlist() is unsupported or omits
// required fields. Returns 0 on success, or -1 with errno set on failure.
int LStatNativePathWithXAttrHint(const char *_path, struct ::stat &_st, bool &_known_no_xattrs) noexcept;

} // namespace nc::ops
