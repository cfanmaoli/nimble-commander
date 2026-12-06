// Copyright (C) 2026 The Das Commander contributors. Subject to GNU General Public License version 3.
#include <Panel/DeepFolderComparison.h>
#include <Base/algo.h>
#include <CoreFoundation/CoreFoundation.h>
#include <VFS/NetFTP.h>
#include <VFS/NetWebDAV.h>
#include <algorithm>
#include <cerrno>
#include <tuple>
#include <string_view>
#include <sys/stat.h>

namespace nc::panel::deep_compare {

std::string MatchingKey(std::string_view _name, bool _fold_case)
{
    const CFStringRef source = CFStringCreateWithBytes(nullptr,
                                                       reinterpret_cast<const UInt8 *>(_name.data()),
                                                       static_cast<CFIndex>(_name.size()),
                                                       kCFStringEncodingUTF8,
                                                       false);
    if( source == nullptr )
        return std::string(_name);
    const CFMutableStringRef key = CFStringCreateMutableCopy(nullptr, 0, source);
    CFRelease(source);
    if( key == nullptr )
        return std::string(_name);
    const auto release_key = at_scope_end([key] { CFRelease(key); });
    CFStringNormalize(key, kCFStringNormalizationFormC);
    if( _fold_case ) {
        CFStringFold(key, kCFCompareCaseInsensitive, nullptr);
        // Folding can leave a sequence that is no longer in form C (canonical caseless matching).
        CFStringNormalize(key, kCFStringNormalizationFormC);
    }
    const CFIndex length = CFStringGetLength(key);
    CFIndex bytes = 0;
    CFStringGetBytes(key, CFRangeMake(0, length), kCFStringEncodingUTF8, 0, false, nullptr, 0, &bytes);
    std::string result(static_cast<size_t>(bytes), '\0');
    CFStringGetBytes(key,
                     CFRangeMake(0, length),
                     kCFStringEncodingUTF8,
                     0,
                     false,
                     reinterpret_cast<UInt8 *>(result.data()),
                     bytes,
                     nullptr);
    return result;
}

static Kind KindOf(const VFSListing &_listing, unsigned _ind)
{
    if( _listing.IsSymlink(_ind) )
        return Kind::Symlink;
    const mode_t mode = _listing.UnixMode(_ind);
    if( S_ISDIR(mode) || _listing.IsDir(_ind) )
        return Kind::Folder;
    if( S_ISREG(mode) || (mode & S_IFMT) == 0 )
        return Kind::RegularFile; // some VFS don't report a type for plain files
    return Kind::Special;
}

Side SideOf(const VFSListing &_listing, unsigned _index, const std::string &_relative_dir)
{
    Side side;
    side.path = _relative_dir.empty() ? std::string(_listing.Filename(_index))
                                      : _relative_dir + "/" + std::string(_listing.Filename(_index));
    side.kind = KindOf(_listing, _index);
    if( side.kind == Kind::RegularFile && _listing.HasSize(_index) )
        side.size = _listing.Size(_index);
    if( _listing.HasMTime(_index) )
        side.mtime = _listing.MTime(_index);
    if( side.kind == Kind::Symlink && _listing.HasSymlink(_index) )
        side.symlink_target = _listing.Symlink(_index);
    return side;
}

FolderSnapshot::FolderSnapshot(VFSListingPtr _listing, bool _case_insensitive)
    : m_Listing(std::move(_listing)), m_CaseInsensitive(_case_insensitive)
{
    for( unsigned i = 0, e = m_Listing->Count(); i != e; ++i )
        m_ByKey[MatchingKey(m_Listing->Filename(i), m_CaseInsensitive)].push_back(i);
}

std::span<const unsigned> FolderSnapshot::Matching(std::string_view _name) const
{
    const auto it = m_ByKey.find(MatchingKey(_name, m_CaseInsensitive));
    if( it == m_ByKey.end() )
        return {};
    return it->second;
}

const VFSListing &FolderSnapshot::Listing() const noexcept
{
    return *m_Listing;
}

const VFSListingPtr &FolderSnapshot::ListingPtr() const noexcept
{
    return m_Listing;
}

static bool Unchanged(const Side &_now, const Side &_then)
{
    if( _now.kind != _then.kind || _now.size != _then.size || _now.symlink_target != _then.symlink_target )
        return false;
    return _now.kind == Kind::Folder || _now.mtime == _then.mtime; // a folder's time changes with its contents
}

static std::string_view LeafName(std::string_view _path)
{
    const auto slash = _path.rfind('/');
    return slash == std::string_view::npos ? _path : _path.substr(slash + 1);
}

std::optional<unsigned> StillAsCompared(const FolderSnapshot &_source_folder,
                                        const Side &_source,
                                        const FolderSnapshot &_destination_folder,
                                        const std::optional<Side> &_destination,
                                        std::string_view _destination_name)
{
    const std::string_view source_name = LeafName(_source.path);
    const auto sources = _source_folder.Matching(source_name);
    if( sources.size() != 1 || _source_folder.Listing().Filename(sources[0]) != source_name ||
        !Unchanged(SideOf(_source_folder.Listing(), sources[0], {}), _source) )
        return std::nullopt;
    const unsigned source = sources[0];

    const auto destinations = _destination_folder.Matching(_destination_name);
    if( !_destination ) {
        if( !destinations.empty() )
            return std::nullopt;
        return source;
    }
    // Exactly one item, spelled as before: a renamed or an added namesake would make the copy create a second
    // item next to it on a case-sensitive file system.
    if( destinations.size() != 1 || _destination_folder.Listing().Filename(destinations[0]) != _destination_name ||
        !Unchanged(SideOf(_destination_folder.Listing(), destinations[0], {}), *_destination) )
        return std::nullopt;
    return source;
}

std::optional<CopyRootIdentity>
IdentifyCopyRoot(VFSHost &_host, std::string_view _root, const VFSCancelChecker &_cancel)
{
    while( _root.size() > 1 && _root.back() == '/' )
        _root.remove_suffix(1);
    auto info = _host.Stat(_root, VFSFlags::F_NoFollow | VFSFlags::F_ForceRefresh, _cancel);
    if( !info ) {
        // These backends stat a folder via its parent listing. The selected folder may be
        // readable even when its parent is hidden. The caller still has to list the root itself.
        const std::string_view tag = _host.Tag();
        if( tag == nc::vfs::FTPHost::UniqueTag || tag == nc::vfs::WebDAVHost::UniqueTag )
            return CopyRootIdentity{};
        return std::nullopt;
    }
    CopyRootIdentity identity;
    if( S_ISLNK(info->mode) ) {
        auto target = _host.ReadSymlink(_root, _cancel);
        if( !target )
            return std::nullopt;
        identity.link_target = std::move(*target);
        info = _host.Stat(_root, VFSFlags::F_ForceRefresh, _cancel);
    }
    if( !info || !S_ISDIR(info->mode) )
        return std::nullopt;
    if( info->meaning.inode )
        identity.inode = info->inode;
    if( info->meaning.dev )
        identity.device = info->dev;
    return identity;
}

bool CopyDirectoryIsSafe(VFSHost &_host,
                         std::string_view _root,
                         const std::optional<CopyRootIdentity> &_identity,
                         std::string_view _directory,
                         const VFSCancelChecker &_cancel)
{
    if( _root.empty() || _root.back() != '/' || !_directory.starts_with(_root) || _directory.back() != '/' )
        return false;
    if( !_identity || IdentifyCopyRoot(_host, _root, _cancel) != _identity )
        return false;
    for( size_t slash = _directory.find('/', _root.size()); slash != std::string_view::npos;
         slash = _directory.find('/', slash + 1) ) {
        const auto info =
            _host.Stat(_directory.substr(0, slash), VFSFlags::F_NoFollow | VFSFlags::F_ForceRefresh, _cancel);
        if( !info || !S_ISDIR(info->mode) )
            return false;
    }
    return true;
}

namespace {

struct Item {
    std::string name;
    Kind kind = Kind::RegularFile;
    std::optional<uint64_t> size;
    std::optional<time_t> mtime;
    std::optional<std::string> symlink_target;
};

std::string Join(const std::string &_dir, std::string_view _name)
{
    std::string path = _dir;
    if( path.empty() || path.back() != '/' )
        path += '/';
    path += _name;
    return path;
}

std::string JoinRelative(const std::string &_relative_dir, std::string_view _name)
{
    return _relative_dir.empty() ? std::string(_name) : _relative_dir + "/" + std::string(_name);
}

std::expected<std::vector<Item>, Error>
ReadFolder(VFSHost &_host, const std::string &_dir, const VFSCancelChecker &_cancel)
{
    // A fresh listing: some hosts cache listings, and copies are about to be based on this result. The FTP cache
    // only recognizes folder paths that end with a slash.
    const std::string dir = _dir.ends_with('/') ? _dir : _dir + "/";
    const auto listing = _host.FetchDirectoryListing(dir, VFSFlags::F_NoDotDot | VFSFlags::F_ForceRefresh, _cancel);
    if( !listing )
        return std::unexpected(listing.error());
    const auto &l = **listing;
    std::vector<Item> items;
    items.reserve(l.Count());
    for( unsigned i = 0, e = l.Count(); i != e; ++i ) {
        Side side = SideOf(l, i, {});
        items.push_back(Item{.name = std::move(side.path),
                             .kind = side.kind,
                             .size = side.size,
                             .mtime = side.mtime,
                             .symlink_target = std::move(side.symlink_target)});
    }
    return items;
}

Side ToSide(const Item &_item, const std::string &_relative_dir)
{
    return Side{.path = JoinRelative(_relative_dir, _item.name),
                .kind = _item.kind,
                .size = _item.size,
                .mtime = _item.mtime,
                .symlink_target = _item.symlink_target};
}

bool IsCancelled(const Error &_error) noexcept
{
    return _error == Error{Error::POSIX, ECANCELED};
}

struct Walker {
    VFSHost &left_host;
    VFSHost &right_host;
    const Options &options;
    VFSCancelChecker cancel;
    std::vector<Entry> result;
    // Read buffers reused for every content comparison.
    std::vector<std::byte> left_buffer;
    std::vector<std::byte> right_buffer;

    [[nodiscard]] bool Cancelled() const { return cancel && cancel(); }

    std::expected<void, Error> Walk(const std::string &_left_dir,
                                    const std::string &_right_dir,
                                    const std::string &_left_rel,
                                    const std::string &_right_rel,
                                    bool _is_root)
    {
        if( Cancelled() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        if( options.progress )
            options.progress(_left_rel);

        auto left = ReadFolder(left_host, _left_dir, cancel);
        auto right = left ? ReadFolder(right_host, _right_dir, cancel) : std::expected<std::vector<Item>, Error>{};
        if( !left || !right ) {
            const Error error = left ? right.error() : left.error();
            if( _is_root || IsCancelled(error) )
                return std::unexpected(error);
            // Report the unreadable folder and go on with the rest of the tree. With report_common_folders, the
            // caller has just listed this folder as Same: turn that entry into this one instead of adding another.
            if( !result.empty() && result.back().path == _left_rel && result.back().difference == Difference::Same )
                result.pop_back();
            Entry entry{.path = _left_rel,
                        .difference = Difference::Unreadable,
                        .left = Side{.path = _left_rel, .kind = Kind::Folder},
                        .right = Side{.path = _right_rel, .kind = Kind::Folder},
                        .error = error.LocalizedFailureReason()};
            result.push_back(std::move(entry));
            return {};
        }

        // Keep matching groups contiguous. This avoids separate map nodes and vectors for every
        // unique name, which dominate the allocation count in very large folders.
        struct KeyedItem {
            std::string key;
            const Item *item;
            bool right;
        };
        std::vector<KeyedItem> keyed;
        keyed.reserve(left->size() + right->size());
        for( const Item &item : *left )
            keyed.push_back({.key = MatchingKey(item.name, options.case_insensitive), .item = &item, .right = false});
        for( const Item &item : *right )
            keyed.push_back({.key = MatchingKey(item.name, options.case_insensitive), .item = &item, .right = true});
        std::ranges::sort(keyed, [](const KeyedItem &_a, const KeyedItem &_b) {
            return std::tie(_a.key, _a.right, _a.item->name) < std::tie(_b.key, _b.right, _b.item->name);
        });

        for( auto first = keyed.begin(); first != keyed.end(); ) {
            if( Cancelled() )
                return std::unexpected(Error{Error::POSIX, ECANCELED});
            const auto end =
                std::find_if(first, keyed.end(), [&](const KeyedItem &_item) { return _item.key != first->key; });
            const auto middle = std::partition_point(first, end, [](const KeyedItem &_item) { return !_item.right; });
            const std::span l(first, middle);
            const std::span r(middle, end);
            first = end;
            if( l.size() > 1 || r.size() > 1 ) {
                // Names the other side can't tell apart: never pair them up or copy them.
                for( const auto &item : l )
                    result.push_back(Entry{.path = JoinRelative(_left_rel, item.item->name),
                                           .difference = Difference::NameClash,
                                           .left = ToSide(*item.item, _left_rel),
                                           .right = std::nullopt});
                for( const auto &item : r )
                    result.push_back(Entry{.path = JoinRelative(_right_rel, item.item->name),
                                           .difference = Difference::NameClash,
                                           .left = std::nullopt,
                                           .right = ToSide(*item.item, _right_rel)});
                continue;
            }
            if( r.empty() ) {
                const Item &li = *l.front().item;
                result.push_back(Entry{.path = JoinRelative(_left_rel, li.name),
                                       .difference = Difference::LeftOnly,
                                       .left = ToSide(li, _left_rel),
                                       .right = std::nullopt,
                                       .error = {},
                                       .other_side_dir = _right_rel});
                continue;
            }
            if( l.empty() ) {
                const Item &ri = *r.front().item;
                result.push_back(Entry{.path = JoinRelative(_right_rel, ri.name),
                                       .difference = Difference::RightOnly,
                                       .left = std::nullopt,
                                       .right = ToSide(ri, _right_rel),
                                       .error = {},
                                       .other_side_dir = _left_rel});
                continue;
            }

            const Item &li = *l.front().item;
            const Item &ri = *r.front().item;
            Entry entry{.path = JoinRelative(_left_rel, li.name),
                        .difference = Difference::Same,
                        .left = ToSide(li, _left_rel),
                        .right = ToSide(ri, _right_rel)};
            if( li.kind != ri.kind ) {
                entry.difference = Difference::TypeDiffers;
                result.push_back(std::move(entry));
                continue;
            }
            switch( li.kind ) {
                case Kind::Folder: {
                    if( options.report_common_folders )
                        result.push_back(std::move(entry));
                    if( auto rc = Walk(Join(_left_dir, li.name),
                                       Join(_right_dir, ri.name),
                                       JoinRelative(_left_rel, li.name),
                                       JoinRelative(_right_rel, ri.name),
                                       false);
                        !rc )
                        return rc;
                    break;
                }
                case Kind::Symlink:
                    if( !li.symlink_target || !ri.symlink_target ) {
                        entry.difference = Difference::Unreadable;
                        entry.error = "The symlink target could not be read.";
                    }
                    else
                        entry.difference =
                            *li.symlink_target == *ri.symlink_target ? Difference::Same : Difference::LinkDiffers;
                    result.push_back(std::move(entry));
                    break;
                case Kind::Special:
                    // Never opened: a FIFO would block the reader forever.
                    result.push_back(std::move(entry));
                    break;
                case Kind::RegularFile: {
                    auto difference = CompareFiles(Join(_left_dir, li.name), Join(_right_dir, ri.name), li, ri);
                    if( !difference ) {
                        if( IsCancelled(difference.error()) )
                            return std::unexpected(difference.error());
                        entry.difference = Difference::Unreadable;
                        entry.error = difference.error().LocalizedFailureReason();
                    }
                    else
                        entry.difference = *difference;
                    result.push_back(std::move(entry));
                    break;
                }
            }
        }
        return {};
    }

    std::expected<Difference, Error>
    CompareFiles(const std::string &_left_path, const std::string &_right_path, const Item &_left, const Item &_right)
    {
        if( _left.mtime && _right.mtime ) {
            // Widen before adding the tolerance, so that a bogus timestamp near the limits can't overflow.
            const __int128 l = *_left.mtime;
            const __int128 r = *_right.mtime;
            const __int128 tolerance = options.time_tolerance;
            if( l > r + tolerance )
                return Difference::LeftNewer;
            if( r > l + tolerance )
                return Difference::RightNewer;
        }
        // A size that one side doesn't report says nothing.
        if( _left.size && _right.size && *_left.size != *_right.size )
            return Difference::SizeDiffers;
        if( options.compare_contents ) {
            auto same = SameContents(_left_path, _right_path);
            if( !same )
                return std::unexpected(same.error());
            if( !*same )
                return Difference::ContentDiffers;
        }
        return Difference::Same;
    }

    // Compares the bytes of two regular files. Returns true if they are equal.
    std::expected<bool, Error> SameContents(const std::string &_left_path, const std::string &_right_path)
    {
        const auto open = [&](VFSHost &_host, const std::string &_path) -> std::expected<VFSFilePtr, Error> {
            auto file = _host.CreateFile(_path, cancel);
            if( !file )
                return std::unexpected(file.error());
            if( auto rc = (*file)->Open(VFSFlags::OF_Read | VFSFlags::OF_NoCache, cancel); !rc )
                return std::unexpected(rc.error());
            return *file;
        };
        auto left = open(left_host, _left_path);
        if( !left )
            return std::unexpected(left.error());
        auto right = open(right_host, _right_path);
        if( !right )
            return std::unexpected(right.error());

        constexpr size_t chunk = 256uz * 1024;
        left_buffer.resize(chunk);
        right_buffer.resize(chunk);
        // Fills the buffer as far as the file allows, as Read() may return less than asked for.
        const auto fill = [this](VFSFile &_file, std::vector<std::byte> &_buf) -> std::expected<size_t, Error> {
            size_t total = 0;
            while( total < _buf.size() ) {
                if( Cancelled() )
                    return std::unexpected(Error{Error::POSIX, ECANCELED});
                const auto read = _file.Read(_buf.data() + total, _buf.size() - total);
                if( !read )
                    return std::unexpected(read.error());
                if( *read == 0 )
                    break;
                total += *read;
            }
            return total;
        };
        while( true ) {
            const auto left_read = fill(**left, left_buffer);
            if( !left_read )
                return std::unexpected(left_read.error());
            const auto right_read = fill(**right, right_buffer);
            if( !right_read )
                return std::unexpected(right_read.error());
            if( *left_read != *right_read || !std::equal(left_buffer.begin(),
                                                         left_buffer.begin() + static_cast<std::ptrdiff_t>(*left_read),
                                                         right_buffer.begin()) )
                return false;
            if( *left_read == 0 )
                return true;
        }
    }
};

} // namespace

std::expected<std::vector<Entry>, Error> Compare(VFSHost &_left_host,
                                                 const std::string &_left_dir,
                                                 VFSHost &_right_host,
                                                 const std::string &_right_dir,
                                                 const Options &_options)
{
    Walker walker{.left_host = _left_host,
                  .right_host = _right_host,
                  .options = _options,
                  .cancel = {},
                  .result = {},
                  .left_buffer = {},
                  .right_buffer = {}};
    if( _options.cancel )
        walker.cancel = [&_options] { return _options.cancel(); };
    if( auto rc = walker.Walk(_left_dir, _right_dir, {}, {}, true); !rc )
        return std::unexpected(rc.error());
    return std::move(walker.result);
}

bool CopiesToRight(Difference _difference) noexcept
{
    return _difference == Difference::LeftOnly || _difference == Difference::LeftNewer ||
           _difference == Difference::SizeDiffers || _difference == Difference::ContentDiffers ||
           _difference == Difference::LinkDiffers;
}

bool CopiesToLeft(Difference _difference) noexcept
{
    return _difference == Difference::RightOnly || _difference == Difference::RightNewer ||
           _difference == Difference::SizeDiffers || _difference == Difference::ContentDiffers ||
           _difference == Difference::LinkDiffers;
}

SyncDirection SyncBothWays(Difference _difference) noexcept
{
    switch( _difference ) {
        case Difference::LeftOnly:
        case Difference::LeftNewer:
            return SyncDirection::ToRight;
        case Difference::RightOnly:
        case Difference::RightNewer:
            return SyncDirection::ToLeft;
        default:
            return SyncDirection::None;
    }
}

ExistingItemPolicy PolicyForCopy(Difference _difference) noexcept
{
    switch( _difference ) {
        case Difference::LeftOnly:
        case Difference::RightOnly:
            return ExistingItemPolicy::Skip;
        case Difference::LeftNewer:
        case Difference::RightNewer:
            return ExistingItemPolicy::ReplaceIfOlder;
        default:
            return ExistingItemPolicy::Ask;
    }
}

} // namespace nc::panel::deep_compare
