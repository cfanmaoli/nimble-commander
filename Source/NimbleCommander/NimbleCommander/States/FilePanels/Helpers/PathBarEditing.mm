// Copyright (C) 2026 The Das Commander and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include "PathBarEditing.h"
#include <VFS/ArcLA.h>
#include <VFS/ArcLARaw.h>
#include <VFS/Host.h>
#include <VFS/NetFTP.h>
#include <VFS/NetSFTP.h>
#include <VFS/NetWebDAV.h>
#include <VFS/PS.h>
#include <VFS/RarHelper.h>
#include <VFS/XAttr.h>
#include <cerrno>
#include <cstdlib>
#include <pwd.h>
#include <sys/stat.h>
#include <vector>

namespace nc::panel {

namespace {

std::string_view TrimASCIIWhitespace(std::string_view _s) noexcept
{
    while( !_s.empty() && (_s.front() == ' ' || _s.front() == '\t') )
        _s.remove_prefix(1);
    while( !_s.empty() && (_s.back() == ' ' || _s.back() == '\t') )
        _s.remove_suffix(1);
    return _s;
}

bool HasForbiddenControlChars(std::string_view _s) noexcept
{
    for( const char ch : _s ) {
        if( ch == '\0' || ch == '\r' || ch == '\n' )
            return true;
    }
    return false;
}

bool IsMatchingQuotedPath(std::string_view _s) noexcept
{
    if( _s.size() < 2 )
        return false;
    const char first = _s.front();
    return (first == '\'' || first == '"') && _s.back() == first && (_s[1] == '/' || _s[1] == '~');
}

bool HasDotOrDotDotComponent(std::string_view _path) noexcept
{
    size_t start = 0;
    while( start < _path.size() ) {
        const size_t slash = _path.find('/', start);
        const std::string_view part =
            (slash == std::string_view::npos) ? _path.substr(start) : _path.substr(start, slash - start);
        if( part == "." || part == ".." )
            return true;
        if( slash == std::string_view::npos )
            break;
        start = slash + 1;
    }
    return false;
}

std::string CollapseDuplicateSlashesAndStripTrailing(std::string_view _path)
{
    std::string out;
    out.reserve(_path.size());
    bool prev_slash = false;
    for( const char ch : _path ) {
        if( ch == '/' ) {
            if( !prev_slash )
                out.push_back('/');
            prev_slash = true;
        }
        else {
            out.push_back(ch);
            prev_slash = false;
        }
    }
    while( out.size() > 1 && out.back() == '/' )
        out.pop_back();
    return out.empty() ? std::string{"/"} : out;
}

std::string NormalizeLexicalPOSIXPath(std::string_view _path)
{
    std::vector<std::string_view> components;
    size_t start = 0;
    while( start < _path.size() ) {
        const size_t slash = _path.find('/', start);
        const std::string_view part =
            (slash == std::string_view::npos) ? _path.substr(start) : _path.substr(start, slash - start);
        if( part == ".." ) {
            if( !components.empty() )
                components.pop_back();
        }
        else if( !part.empty() && part != "." ) {
            components.push_back(part);
        }
        if( slash == std::string_view::npos )
            break;
        start = slash + 1;
    }
    if( components.empty() )
        return "/";
    std::string out;
    out.reserve(_path.size());
    for( const auto comp : components ) {
        out.push_back('/');
        out.append(comp);
    }
    return out;
}

} // namespace

PathBarDotSegmentPolicy PathBarDotSegmentPolicyForHost(const VFSHost *_Nullable _host) noexcept
{
    if( !_host || _host->IsNativeFS() )
        return PathBarDotSegmentPolicy::PreserveForHost;
    const char *const raw_tag = _host->Tag();
    const std::string_view tag = raw_tag != nullptr ? raw_tag : "";
    if( tag == vfs::SFTPHost::UniqueTag )
        return PathBarDotSegmentPolicy::PreserveForHost;
    if( _host->IsImmutableFS() || tag == vfs::ArchiveHost::UniqueTag || tag == vfs::ArchiveRawHost::UniqueTag ||
        tag == vfs::rar::RarHelperHostTag() || tag == vfs::FTPHost::UniqueTag || tag == vfs::WebDAVHost::UniqueTag ||
        tag == vfs::PSHost::UniqueTag || tag == vfs::XAttrHost::UniqueTag ) {
        return PathBarDotSegmentPolicy::NormalizeLexically;
    }
    return PathBarDotSegmentPolicy::PreserveForHost;
}

PathBarEditResult ResolvePathBarEditInput(const std::string_view _raw, const PathBarEditContext &_ctx)
{
    if( HasForbiddenControlChars(_raw) )
        return {.valid = false, .resolved_path = {}, .error = PathBarEditError::InvalidPath};

    std::string_view input = TrimASCIIWhitespace(_raw);
    if( input.empty() )
        return {.valid = false, .resolved_path = {}, .error = PathBarEditError::Empty};

    if( IsMatchingQuotedPath(input) )
        input = input.substr(1, input.size() - 2);

    const bool lexically_normalize =
        !_ctx.is_native_fs && _ctx.dot_segment_policy == PathBarDotSegmentPolicy::NormalizeLexically;
    auto finalize = [&](std::string_view _p) -> PathBarEditResult {
        return {
            .valid = true,
            .resolved_path =
                lexically_normalize ? NormalizeLexicalPOSIXPath(_p) : CollapseDuplicateSlashesAndStripTrailing(_p),
            .error = PathBarEditError::None,
        };
    };

    if( input.front() == '/' )
        return finalize(input);

    if( input == "~" || input.starts_with("~/") ) {
        const std::string_view home =
            (_ctx.is_native_fs && !_ctx.home.empty()) ? std::string_view{_ctx.home} : std::string_view{"/"};
        std::string combined{home};
        if( input.size() > 1 ) {
            if( !combined.empty() && combined.back() != '/' )
                combined.push_back('/');
            combined.append(input.substr(2));
        }
        return finalize(combined);
    }

    if( input.front() == '~' ) {
        if( !_ctx.is_native_fs )
            return {.valid = false, .resolved_path = {}, .error = PathBarEditError::InvalidPath};
        const size_t slash = input.find('/');
        const std::string username{slash == std::string_view::npos ? input.substr(1) : input.substr(1, slash - 1)};
        if( username.empty() )
            return {.valid = false, .resolved_path = {}, .error = PathBarEditError::InvalidPath};
        const passwd *const pw = ::getpwnam(username.c_str());
        if( pw == nullptr || pw->pw_dir == nullptr || pw->pw_dir[0] == '\0' )
            return {.valid = false, .resolved_path = {}, .error = PathBarEditError::InvalidPath};
        std::string combined{pw->pw_dir};
        if( slash != std::string_view::npos )
            combined.append(input.substr(slash));
        return finalize(combined);
    }

    const std::string_view base = _ctx.cwd.empty() ? std::string_view{"/"} : std::string_view{_ctx.cwd};
    std::string combined{base};
    if( combined.front() != '/' )
        combined.insert(combined.begin(), '/');
    if( combined.back() != '/' )
        combined.push_back('/');
    combined.append(input);
    return finalize(combined);
}

PathBarEditResult ValidatePathBarTarget(const std::string_view _resolved_path, const bool _is_native_fs) noexcept
{
    if( _resolved_path.empty() || _resolved_path.front() != '/' )
        return {.valid = false, .resolved_path = {}, .error = PathBarEditError::InvalidPath};
    if( !_is_native_fs )
        return {.valid = true, .resolved_path = std::string{_resolved_path}, .error = PathBarEditError::None};

    const std::string path_str{_resolved_path};
    struct stat st{};
    if( ::stat(path_str.c_str(), &st) != 0 ) {
        if( errno == EACCES || errno == EPERM )
            return {.valid = true, .resolved_path = path_str, .error = PathBarEditError::None};
        return {.valid = false, .resolved_path = {}, .error = PathBarEditError::NotFound};
    }
    if( !S_ISDIR(st.st_mode) )
        return {.valid = false, .resolved_path = {}, .error = PathBarEditError::NotDirectory};

    if( HasDotOrDotDotComponent(_resolved_path) ) {
        char *const real = ::realpath(path_str.c_str(), nullptr);
        if( real == nullptr )
            return {.valid = false, .resolved_path = {}, .error = PathBarEditError::NotFound};
        std::string canonical{real};
        std::free(real);
        return {.valid = true, .resolved_path = std::move(canonical), .error = PathBarEditError::None};
    }
    return {.valid = true, .resolved_path = path_str, .error = PathBarEditError::None};
}

} // namespace nc::panel
