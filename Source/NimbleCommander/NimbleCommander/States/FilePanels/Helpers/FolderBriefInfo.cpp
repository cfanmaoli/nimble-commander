// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "FolderBriefInfo.h"
#include <Base/BulkAttrCursor.h>
#include <Base/algo.h>
#include <RoutedIO/RoutedIO.h>
#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <cstring>
#include <fcntl.h>
#include <fmt/core.h>
#include <sys/attr.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <unistd.h>

namespace nc::panel {

bool ShouldShowFolderBriefInfo(const VFSListingItem &_item, bool _is_package) noexcept
{
    return _item && _item.IsDir() && !_item.IsDotDot() && !_is_package;
}

std::string FormatPosixPermissions(mode_t _mode)
{
    char perms[11];
    switch( _mode & S_IFMT ) {
        case S_IFDIR:
            perms[0] = 'd';
            break;
        case S_IFLNK:
            perms[0] = 'l';
            break;
        case S_IFCHR:
            perms[0] = 'c';
            break;
        case S_IFBLK:
            perms[0] = 'b';
            break;
        case S_IFIFO:
            perms[0] = 'p';
            break;
        case S_IFSOCK:
            perms[0] = 's';
            break;
        default:
            perms[0] = '-';
            break;
    }
    const auto exec_char = [](bool _exec, bool _special, char _lower, char _upper) noexcept {
        if( _special )
            return _exec ? _lower : _upper;
        return _exec ? 'x' : '-';
    };
    perms[1] = (_mode & S_IRUSR) ? 'r' : '-';
    perms[2] = (_mode & S_IWUSR) ? 'w' : '-';
    perms[3] = exec_char((_mode & S_IXUSR) != 0, (_mode & S_ISUID) != 0, 's', 'S');
    perms[4] = (_mode & S_IRGRP) ? 'r' : '-';
    perms[5] = (_mode & S_IWGRP) ? 'w' : '-';
    perms[6] = exec_char((_mode & S_IXGRP) != 0, (_mode & S_ISGID) != 0, 's', 'S');
    perms[7] = (_mode & S_IROTH) ? 'r' : '-';
    perms[8] = (_mode & S_IWOTH) ? 'w' : '-';
    perms[9] = exec_char((_mode & S_IXOTH) != 0, (_mode & S_ISVTX) != 0, 't', 'T');
    perms[10] = '\0';

    const unsigned octal = static_cast<unsigned>(_mode & 07777);
    return fmt::format("{} ({:04o})", perms, octal);
}

static bool CaseInsensitiveEqual(std::string_view _a, std::string_view _b) noexcept
{
    if( _a.size() != _b.size() )
        return false;
    for( size_t i = 0; i < _a.size(); ++i ) {
        const auto ca = static_cast<unsigned char>(std::tolower(static_cast<unsigned char>(_a[i])));
        const auto cb = static_cast<unsigned char>(std::tolower(static_cast<unsigned char>(_b[i])));
        if( ca != cb )
            return false;
    }
    return true;
}

bool IsSystemMetadataEntry(std::string_view _filename) noexcept
{
    static constexpr std::array<std::string_view, 15> kEntries = {
        "$recycle.bin",
        "system volume information",
        "thumbs.db",
        "desktop.ini",
        "$extend",
        "$mft",
        "$mftmirr",
        "$logfile",
        "$volume",
        "$attrdef",
        "$bitmap",
        "$boot",
        "$badclus",
        "$secure",
        "$upcase",
    };
    return std::ranges::any_of(
        kEntries, [_filename](std::string_view _entry) { return CaseInsensitiveEqual(_filename, _entry); });
}

static bool CaseInsensitiveLess(std::string_view _a, std::string_view _b) noexcept
{
    const size_t n = std::min(_a.size(), _b.size());
    for( size_t i = 0; i < n; ++i ) {
        const auto ca = static_cast<unsigned char>(std::tolower(static_cast<unsigned char>(_a[i])));
        const auto cb = static_cast<unsigned char>(std::tolower(static_cast<unsigned char>(_b[i])));
        if( ca != cb )
            return ca < cb;
    }
    if( _a.size() != _b.size() )
        return _a.size() < _b.size();
    return _a < _b;
}

namespace {

bool PreviewItemLess(const FolderDirectContents::PreviewItem &_lhs,
                     const FolderDirectContents::PreviewItem &_rhs) noexcept
{
    if( _lhs.is_dir != _rhs.is_dir )
        return _lhs.is_dir;
    return CaseInsensitiveLess(_lhs.name, _rhs.name);
}

void ConsiderPreviewCandidate(std::vector<FolderDirectContents::PreviewItem> &_top_heap,
                              size_t _max_preview,
                              bool &_truncated,
                              std::string_view _name,
                              bool _is_dir,
                              bool _is_symlink,
                              uint64_t _size)
{
    if( _max_preview == 0 ) {
        _truncated = true;
        return;
    }

    FolderDirectContents::PreviewItem candidate{
        .name = std::string{_name},
        .is_dir = _is_dir,
        .is_symlink = _is_symlink,
        .size = _is_dir ? 0 : _size,
    };

    if( _top_heap.size() < _max_preview ) {
        _top_heap.push_back(std::move(candidate));
        if( _top_heap.size() == _max_preview )
            std::ranges::make_heap(_top_heap, PreviewItemLess);
        return;
    }

    _truncated = true;
    if( PreviewItemLess(candidate, _top_heap.front()) ) {
        std::ranges::pop_heap(_top_heap, PreviewItemLess);
        _top_heap.back() = std::move(candidate);
        std::ranges::push_heap(_top_heap, PreviewItemLess);
    }
}

std::optional<FolderDirectContents> CollectNativeFolderDirectContentsFast(std::string_view _path,
                                                                          bool _show_hidden,
                                                                          size_t _max_preview,
                                                                          const VFSCancelChecker &_cancel)
{
    if( nc::routedio::RoutedIO::Instance().Enabled() )
        return std::nullopt; // Defer to VFS host when privileged helper routing is active

    const std::string dir_path{_path};
    const int dir_fd = ::open(dir_path.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if( dir_fd < 0 ) {
        FolderDirectContents unreadable;
        unreadable.unreadable = true;
        return unreadable;
    }
    const auto close_dir = at_scope_end([dir_fd] { ::close(dir_fd); });

    struct attrlist attr_list{};
    attr_list.bitmapcount = ATTR_BIT_MAP_COUNT;
    attr_list.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_ERROR | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS;
    attr_list.fileattr = ATTR_FILE_TOTALSIZE;

    constexpr size_t kBufSize = size_t{64} * 1024;
    constexpr size_t kMaxScannedItems = 50'000;
    constexpr auto kMaxScanDuration = std::chrono::milliseconds{15};
    auto attr_buf = std::make_unique<char[]>(kBufSize);

    FolderDirectContents result;
    std::vector<FolderDirectContents::PreviewItem> top_heap;
    top_heap.reserve(std::min<size_t>(_max_preview, 64));
    const auto scan_start = std::chrono::steady_clock::now();
    size_t scanned_raw = 0;

    while( true ) {
        if( _cancel && _cancel() )
            return FolderDirectContents{};

        const int retcount = ::getattrlistbulk(dir_fd, &attr_list, attr_buf.get(), kBufSize, 0);
        if( retcount < 0 ) {
            if( errno == EINTR )
                continue;
            return std::nullopt; // Fall back to generic VFS listing (e.g. ENOTSUP on custom FS)
        }
        if( retcount == 0 )
            break;

        nc::base::BulkAttrBatch batch{attr_buf.get(), kBufSize, retcount};
        nc::base::BulkAttrEntry entry;
        bool hit_budget = false;
        while( batch.Next(entry) ) {
            if( entry.ReadError() != 0 )
                continue;

            const char *filename_cstr = nullptr;
            const std::string_view filename =
                entry.HasCommon(ATTR_CMN_NAME) ? entry.ReadStringRef(&filename_cstr) : std::string_view{};
            if( filename.empty() || filename == "." || filename == ".." )
                continue;

            fsobj_type_t obj_type = VNON;
            if( entry.HasCommon(ATTR_CMN_OBJTYPE) && !entry.Read(obj_type) )
                continue;

            uint32_t flags = 0;
            if( entry.HasCommon(ATTR_CMN_FLAGS) && !entry.Read(flags) )
                continue;

            uint64_t file_size = 0;
            if( entry.HasFile(ATTR_FILE_TOTALSIZE) ) {
                off_t raw_sz = 0;
                if( !entry.Read(raw_sz) )
                    continue;
                if( raw_sz > 0 )
                    file_size = static_cast<uint64_t>(raw_sz);
            }

            if( IsSystemMetadataEntry(filename) )
                continue;

            if( (scanned_raw & 63u) == 0 ) {
                if( _cancel && _cancel() )
                    return FolderDirectContents{};
                if( scanned_raw > 0 && (std::chrono::steady_clock::now() - scan_start) >= kMaxScanDuration ) {
                    result.count_capped = true;
                    result.truncated = true;
                    hit_budget = true;
                    break;
                }
            }
            ++scanned_raw;

            const bool is_symlink = (obj_type == VLNK);
            bool is_dir = (obj_type == VDIR);
            bool is_hidden = filename.starts_with('.') || ((flags & UF_HIDDEN) != 0);

            if( is_symlink ) {
                if( _cancel && _cancel() )
                    return FolderDirectContents{};
                std::string owned_name;
                const char *link_cstr = filename_cstr;
                if( link_cstr == nullptr ) {
                    owned_name.assign(filename);
                    link_cstr = owned_name.c_str();
                }
                struct stat target_st{};
                if( ::fstatat(dir_fd, link_cstr, &target_st, 0) == 0 ) {
                    is_dir = S_ISDIR(target_st.st_mode);
                    is_hidden = is_hidden || ((target_st.st_flags & UF_HIDDEN) != 0);
                    file_size = (!is_dir && target_st.st_size > 0) ? static_cast<uint64_t>(target_st.st_size) : 0;
                }
            }

            if( !_show_hidden && is_hidden )
                continue;

            // Only mark count_capped when an additional visible entry exists beyond kMaxScannedItems,
            // so a folder with exactly kMaxScannedItems entries is reported as an exact count.
            if( result.total_items >= kMaxScannedItems ) {
                result.count_capped = true;
                result.truncated = true;
                hit_budget = true;
                break;
            }

            ++result.total_items;
            if( is_symlink )
                ++result.symlink_count;
            if( is_dir )
                ++result.folder_count;
            else
                ++result.file_count;

            ConsiderPreviewCandidate(top_heap, _max_preview, result.truncated, filename, is_dir, is_symlink, file_size);
        }
        if( batch.Malformed() )
            return std::nullopt;
        if( hit_budget )
            break;
    }

    std::ranges::sort(top_heap, PreviewItemLess);
    result.preview_items = std::move(top_heap);
    return result;
}

} // namespace

FolderDirectContents CollectFolderDirectContents(VFSHost &_host,
                                                 std::string_view _path,
                                                 bool _show_hidden,
                                                 size_t _max_preview,
                                                 const VFSCancelChecker &_cancel)
{
    FolderDirectContents result;
    if( _cancel && _cancel() )
        return result;

    if( _host.IsNativeFS() ) {
        if( auto fast = CollectNativeFolderDirectContentsFast(_path, _show_hidden, _max_preview, _cancel) )
            return std::move(*fast);
    }

    const auto listing = _host.FetchDirectoryListing(_path, VFSFlags::F_NoDotDot, _cancel);
    if( !listing ) {
        result.unreadable = true;
        return result;
    }

    const auto &l = **listing;
    const size_t count = l.Count();
    std::vector<FolderDirectContents::PreviewItem> top_heap;
    top_heap.reserve(std::min<size_t>(_max_preview, 64));

    for( unsigned i = 0; i < count; ++i ) {
        if( _cancel && _cancel() )
            return {};
        const auto item = l.Item(i);
        if( item.IsDotDot() )
            continue;
        if( IsSystemMetadataEntry(item.Filename()) )
            continue;
        if( !_show_hidden && item.IsHidden() )
            continue;

        ++result.total_items;
        const bool is_symlink = item.IsSymlink();
        const bool is_dir = item.IsDir();
        if( is_symlink )
            ++result.symlink_count;
        if( is_dir )
            ++result.folder_count;
        else
            ++result.file_count;

        ConsiderPreviewCandidate(
            top_heap, _max_preview, result.truncated, item.Filename(), is_dir, is_symlink, is_dir ? 0 : item.Size());
    }

    std::ranges::sort(top_heap, PreviewItemLess);
    result.preview_items = std::move(top_heap);
    return result;
}

} // namespace nc::panel
