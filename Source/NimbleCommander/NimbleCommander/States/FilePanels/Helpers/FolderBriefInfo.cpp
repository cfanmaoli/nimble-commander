// Copyright (C) 2026 Nimble Commander-Fork contributors. Subject to GNU General Public License version 3.
#include "FolderBriefInfo.h"
#include <algorithm>
#include <array>
#include <cctype>
#include <fmt/core.h>
#include <sys/stat.h>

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

FolderDirectContents CollectFolderDirectContents(VFSHost &_host,
                                                 std::string_view _path,
                                                 bool _show_hidden,
                                                 size_t _max_preview,
                                                 const VFSCancelChecker &_cancel)
{
    FolderDirectContents result;
    if( _cancel && _cancel() )
        return result;

    const auto listing = _host.FetchDirectoryListing(_path, VFSFlags::F_NoDotDot, _cancel);
    if( !listing ) {
        result.unreadable = true;
        return result;
    }

    const auto &l = **listing;
    const size_t count = l.Count();
    std::vector<FolderDirectContents::PreviewItem> all_items;
    all_items.reserve(count);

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

        all_items.push_back({
            .name = std::string{item.Filename()},
            .is_dir = is_dir,
            .is_symlink = is_symlink,
            .size = is_dir ? 0 : item.Size(),
        });
    }

    const auto cmp = [](const FolderDirectContents::PreviewItem &_lhs, const FolderDirectContents::PreviewItem &_rhs) {
        if( _lhs.is_dir != _rhs.is_dir )
            return _lhs.is_dir;
        return CaseInsensitiveLess(_lhs.name, _rhs.name);
    };

    if( all_items.size() > _max_preview ) {
        std::ranges::partial_sort(all_items, all_items.begin() + static_cast<std::ptrdiff_t>(_max_preview), cmp);
        all_items.resize(_max_preview);
        result.truncated = true;
    }
    else {
        std::ranges::sort(all_items, cmp);
    }

    result.preview_items = std::move(all_items);
    return result;
}

} // namespace nc::panel
