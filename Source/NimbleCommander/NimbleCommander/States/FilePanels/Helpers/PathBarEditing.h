// Copyright (C) 2026 The Das Commander and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#pragma once

#include <VFS/VFSDeclarations.h>
#include <cstdint>
#include <string>
#include <string_view>

namespace nc::panel {

enum class PathBarDotSegmentPolicy : uint8_t {
    PreserveForHost,    // Native FS and POSIX SFTP: let kernel/server resolve symlinks & '..'
    NormalizeLexically, // Archives, FTP/WebDAV caches, virtual hosts: lexically resolve '.' / '..'
};

struct PathBarEditContext {
    std::string home;
    std::string cwd;
    bool is_native_fs = true;
    PathBarDotSegmentPolicy dot_segment_policy = PathBarDotSegmentPolicy::PreserveForHost;
};

enum class PathBarEditError : uint8_t {
    None,
    Empty,
    InvalidPath,
    NotFound,
    NotDirectory,
};

struct PathBarEditResult {
    bool valid = false;
    std::string resolved_path;
    PathBarEditError error = PathBarEditError::None;
};

[[nodiscard]] PathBarDotSegmentPolicy PathBarDotSegmentPolicyForHost(const VFSHost *_Nullable _host) noexcept;

[[nodiscard]] PathBarEditResult ResolvePathBarEditInput(std::string_view _raw, const PathBarEditContext &_ctx);

[[nodiscard]] PathBarEditResult ValidatePathBarTarget(std::string_view _resolved_path, bool _is_native_fs) noexcept;

} // namespace nc::panel
