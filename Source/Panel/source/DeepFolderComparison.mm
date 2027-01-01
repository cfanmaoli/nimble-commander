// Copyright (C) 2026 The Das Commander contributors and Nimble Commander-Fork contributors.
// Subject to GNU General Public License version 3.
#include <Panel/DeepFolderComparison.h>
#include <Base/BulkAttrCursor.h>
#include <Base/DispatchGroup.h>
#include <Base/algo.h>
#include <CoreFoundation/CoreFoundation.h>
#include <RoutedIO/RoutedIO.h>
#include <VFS/Native.h>
#include <algorithm>
#include <atomic>
#include <cctype>
#include <cerrno>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <fcntl.h>
#include <map>
#include <memory>
#include <mutex>
#include <pthread.h>
#include <string_view>
#include <sys/attr.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <thread>
#include <tuple>
#include <typeinfo>
#include <unistd.h>
#include <unordered_set>
#include <variant>

namespace nc::panel::deep_compare {

namespace {

std::string_view TrimASCII(std::string_view _s) noexcept
{
    while( !_s.empty() && std::isspace(static_cast<unsigned char>(_s.front())) != 0 )
        _s.remove_prefix(1);
    while( !_s.empty() && std::isspace(static_cast<unsigned char>(_s.back())) != 0 )
        _s.remove_suffix(1);
    return _s;
}

std::vector<std::string> SplitMaskTokens(std::string_view _part)
{
    std::vector<std::string> tokens;
    size_t pos = 0;
    while( pos < _part.size() ) {
        const size_t sep = _part.find_first_of(";,", pos);
        const std::string_view raw = sep == std::string_view::npos ? _part.substr(pos) : _part.substr(pos, sep - pos);
        const std::string_view trimmed = TrimASCII(raw);
        if( !trimmed.empty() ) {
            if( trimmed == "*.*" )
                tokens.emplace_back("*");
            else
                tokens.emplace_back(trimmed);
        }
        if( sep == std::string_view::npos )
            break;
        pos = sep + 1;
    }
    return tokens;
}

std::string JoinCommas(const std::vector<std::string> &_tokens)
{
    std::string joined;
    for( size_t i = 0; i < _tokens.size(); ++i ) {
        if( i != 0 )
            joined += ',';
        joined += _tokens[i];
    }
    return joined;
}

std::string_view LeafName(std::string_view _path) noexcept
{
    const auto slash = _path.rfind('/');
    return slash == std::string_view::npos ? _path : _path.substr(slash + 1);
}

bool SameLeafSpelling(const Entry &_entry) noexcept
{
    if( !_entry.left || !_entry.right )
        return true;
    return LeafName(_entry.left->path) == LeafName(_entry.right->path);
}

} // namespace

FilterSpec FilterSpec::Parse(std::string_view _spec)
{
    FilterSpec result;
    const size_t pipe = _spec.find('|');
    const std::string_view include_part = pipe == std::string_view::npos ? _spec : _spec.substr(0, pipe);
    const std::string_view exclude_part = pipe == std::string_view::npos ? std::string_view{} : _spec.substr(pipe + 1);

    const std::vector<std::string> include_tokens = SplitMaskTokens(include_part);
    if( include_tokens.empty() ||
        std::ranges::any_of(include_tokens, [](const std::string &_t) { return _t == "*"; }) ) {
        result.m_MatchAllIncludes = true;
    }
    else {
        result.m_MatchAllIncludes = false;
        result.m_IncludeMask = utility::FileMask(JoinCommas(include_tokens), utility::FileMask::Type::Mask);
    }

    std::vector<std::string> file_excludes;
    std::vector<std::string> dir_excludes;
    for( std::string token : SplitMaskTokens(exclude_part) ) {
        if( token.ends_with('/') ) {
            while( !token.empty() && token.back() == '/' )
                token.pop_back();
            if( !token.empty() )
                dir_excludes.push_back(std::move(token));
        }
        else {
            file_excludes.push_back(token);
            dir_excludes.push_back(std::move(token));
        }
    }
    if( !file_excludes.empty() ) {
        result.m_HasFileExcludes = true;
        result.m_FileExcludeMask = utility::FileMask(JoinCommas(file_excludes), utility::FileMask::Type::Mask);
    }
    if( !dir_excludes.empty() ) {
        result.m_HasDirExcludes = true;
        result.m_DirExcludeMask = utility::FileMask(JoinCommas(dir_excludes), utility::FileMask::Type::Mask);
    }
    return result;
}

bool FilterSpec::MatchesFile(std::string_view _filename) const noexcept
{
    if( m_HasFileExcludes && m_FileExcludeMask.MatchName(_filename) )
        return false;
    if( m_MatchAllIncludes )
        return true;
    return m_IncludeMask.MatchName(_filename);
}

bool FilterSpec::IsDirectoryExcluded(std::string_view _dirname) const noexcept
{
    return m_HasDirExcludes && m_DirExcludeMask.MatchName(_dirname);
}

bool FilterSpec::IsUnrestricted() const noexcept
{
    return m_MatchAllIncludes && !m_HasFileExcludes && !m_HasDirExcludes;
}

std::string MatchingKey(std::string_view _name, bool _fold_case)
{
    bool is_ascii = true;
    for( const unsigned char ch : _name ) {
        if( ch >= 0x80 ) {
            is_ascii = false;
            break;
        }
    }
    if( is_ascii ) {
        std::string result(_name);
        if( _fold_case ) {
            for( char &ch : result ) {
                if( ch >= 'A' && ch <= 'Z' )
                    ch = static_cast<char>(ch + ('a' - 'A'));
            }
        }
        return result;
    }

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

std::optional<unsigned> StillAsComparedForDelete(const FolderSnapshot &_folder, const Side &_target)
{
    const std::string_view target_name = LeafName(_target.path);
    const auto matches = _folder.Matching(target_name);
    if( matches.size() != 1 || _folder.Listing().Filename(matches[0]) != target_name ||
        !Unchanged(SideOf(_folder.Listing(), matches[0], {}), _target) )
        return std::nullopt;
    return matches[0];
}

std::optional<CopyRootIdentity>
IdentifyCopyRoot(VFSHost &_host, std::string_view _root, const VFSCancelChecker &_cancel)
{
    while( _root.size() > 1 && _root.back() == '/' )
        _root.remove_suffix(1);
    auto info = _host.Stat(_root, VFSFlags::F_NoFollow | VFSFlags::F_ForceRefresh, _cancel);
    if( !info ) {
        // Backends that stat folders via parent listings may fail to stat a root whose parent is
        // hidden even though the selected folder itself is readable. The caller still lists the root.
        if( (_host.Features() & nc::vfs::HostFeatures::StatsViaParentListing) != 0 )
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

bool TargetPathIsSafeForCreation(VFSHost &_host,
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
        if( !info )
            return info.error() == Error{Error::POSIX, ENOENT};
        if( !S_ISDIR(info->mode) )
            return false;
    }
    return true;
}

namespace {
namespace deep_compare_detail {

constexpr size_t kBulkReadBufSize = 256uz * 1024;
constexpr size_t kProbeChunkSize = 64uz * 1024;
constexpr size_t kLargeChunkSize = 2uz * 1024 * 1024;
constexpr off_t kNoCacheThreshold = 4LL * 1024 * 1024;

struct Item {
    std::string name;
    Kind kind = Kind::RegularFile;
    std::optional<uint64_t> size;
    std::optional<time_t> mtime;
    std::optional<std::string> symlink_target;
};

struct WorkerBuffers {
    std::vector<std::byte> left;
    std::vector<std::byte> right;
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

bool IsBulkFallbackErrno(const int _err) noexcept
{
    return _err == ENOTSUP || _err == EOPNOTSUPP || _err == ENOSYS || _err == EINVAL || _err == ENAMETOOLONG;
}

char *AcquireBulkReadBuffer() noexcept
{
    static const pthread_key_t key = [] {
        pthread_key_t k = 0;
        pthread_key_create(&k, std::free);
        return k;
    }();
    auto *buf = static_cast<char *>(pthread_getspecific(key));
    if( buf == nullptr ) {
        buf = static_cast<char *>(std::malloc(kBulkReadBufSize));
        if( buf != nullptr )
            pthread_setspecific(key, buf);
    }
    return buf;
}

std::optional<std::string> ReadLinkAtSafe(const int _dir_fd, const char *_name)
{
    char small_buf[MAXPATHLEN];
    ssize_t n = ::readlinkat(_dir_fd, _name, small_buf, sizeof(small_buf));
    if( n < 0 )
        return std::nullopt;
    if( static_cast<size_t>(n) < sizeof(small_buf) )
        return std::string(small_buf, static_cast<size_t>(n));
    for( size_t cap = sizeof(small_buf) * 2; cap <= 65536; cap *= 2 ) {
        std::string big(cap, '\0');
        n = ::readlinkat(_dir_fd, _name, big.data(), cap);
        if( n < 0 )
            return std::nullopt;
        if( static_cast<size_t>(n) < cap ) {
            big.resize(static_cast<size_t>(n));
            return big;
        }
    }
    return std::nullopt;
}

Kind KindFromStatMode(const mode_t _mode) noexcept
{
    if( S_ISLNK(_mode) )
        return Kind::Symlink;
    if( S_ISDIR(_mode) )
        return Kind::Folder;
    if( S_ISREG(_mode) || (_mode & S_IFMT) == 0 )
        return Kind::RegularFile;
    return Kind::Special;
}

bool CanUseNativeFastPath(const VFSHost &_host) noexcept
{
    return _host.IsNativeFS() && typeid(_host) == typeid(nc::vfs::NativeHost) &&
           !nc::routedio::RoutedIO::Default.isrouted();
}

// Fast native-FS directory reader via getattrlistbulk(FSOPT_NOFOLLOW), requesting only the
// attributes DeepFolderComparison needs (name, objtype, mtime, datalength) and invoking
// readlinkat() strictly for symlinks. Returns std::nullopt to signal fallback to FetchDirectoryListing().
std::optional<std::expected<std::vector<Item>, Error>>
TryReadFolderNativeBulk(const std::string &_dir, const bool _is_root, const VFSCancelChecker &_cancel)
{
    if( _cancel && _cancel() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});

    int open_flags = O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC;
    if( !_is_root )
        open_flags |= O_NOFOLLOW;
    int dir_fd = -1;
    do {
        dir_fd = ::open(_dir.c_str(), open_flags);
    } while( dir_fd < 0 && errno == EINTR );
    if( dir_fd < 0 ) {
        const int err = errno;
        if( IsBulkFallbackErrno(err) )
            return std::nullopt;
        return std::unexpected(Error{Error::POSIX, err});
    }
    const auto close_dir = at_scope_end([dir_fd] { ::close(dir_fd); });

    char *const buf = AcquireBulkReadBuffer();
    if( buf == nullptr )
        return std::nullopt;

    attrlist al{};
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_ERROR | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME;
    al.fileattr = ATTR_FILE_DATALENGTH;
    constexpr uint64_t bulk_opts = FSOPT_NOFOLLOW;

    std::vector<Item> items;
    bool first_batch = true;
    while( true ) {
        if( _cancel && _cancel() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});

        const int count = ::getattrlistbulk(dir_fd, &al, buf, kBulkReadBufSize, bulk_opts);
        if( count < 0 ) {
            const int err = errno;
            if( err == EINTR )
                continue;
            if( first_batch && IsBulkFallbackErrno(err) )
                return std::nullopt;
            return std::unexpected(Error{Error::POSIX, err});
        }
        first_batch = false;
        if( count == 0 )
            break;

        nc::base::BulkAttrBatch batch{buf, kBulkReadBufSize, count};
        nc::base::BulkAttrEntry entry;
        while( batch.Next(entry) ) {
            const uint32_t entry_err = entry.ReadError();
            const char *name_c = nullptr;
            std::string_view name_sv;
            if( entry.HasCommon(ATTR_CMN_NAME) )
                name_sv = entry.ReadStringRef(&name_c);

            if( entry_err != 0 ) {
                if( name_sv.empty() || name_c == nullptr )
                    return std::nullopt;
                if( name_sv == "." || name_sv == ".." )
                    continue;
                struct stat st{};
                if( ::fstatat(dir_fd, name_c, &st, AT_SYMLINK_NOFOLLOW) != 0 ) {
                    const int err = errno;
                    if( err == ENOENT )
                        continue; // vanished concurrently
                    return std::unexpected(Error{Error::POSIX, err});
                }
                Item item;
                item.name.assign(name_sv);
                item.kind = KindFromStatMode(st.st_mode);
                if( item.kind == Kind::RegularFile )
                    item.size = static_cast<uint64_t>(std::max<off_t>(st.st_size, 0));
                item.mtime = st.st_mtimespec.tv_sec;
                if( item.kind == Kind::Symlink )
                    item.symlink_target = ReadLinkAtSafe(dir_fd, name_c);
                items.push_back(std::move(item));
                continue;
            }

            if( name_sv.empty() || name_c == nullptr )
                return std::nullopt;
            if( name_sv == "." || name_sv == ".." )
                continue;

            fsobj_type_t obj_type = VNON;
            bool has_obj_type = false;
            if( entry.HasCommon(ATTR_CMN_OBJTYPE) ) {
                if( !entry.Read(obj_type) )
                    return std::nullopt;
                has_obj_type = (obj_type != VNON);
            }

            std::optional<time_t> mtime;
            if( entry.HasCommon(ATTR_CMN_MODTIME) ) {
                struct timespec ts{};
                if( !entry.Read(ts) )
                    return std::nullopt;
                mtime = ts.tv_sec;
            }

            std::optional<uint64_t> data_len;
            if( entry.HasFile(ATTR_FILE_DATALENGTH) ) {
                off_t len = 0;
                if( !entry.Read(len) )
                    return std::nullopt;
                if( len >= 0 )
                    data_len = static_cast<uint64_t>(len);
            }

            Kind kind = Kind::RegularFile;
            bool need_fstat = !has_obj_type || !mtime.has_value();
            if( has_obj_type ) {
                switch( obj_type ) {
                    case VDIR:
                        kind = Kind::Folder;
                        break;
                    case VREG:
                        kind = Kind::RegularFile;
                        if( !data_len.has_value() )
                            need_fstat = true;
                        break;
                    case VLNK:
                        kind = Kind::Symlink;
                        break;
                    default:
                        kind = Kind::Special;
                        break;
                }
            }

            if( need_fstat ) {
                struct stat st{};
                if( ::fstatat(dir_fd, name_c, &st, AT_SYMLINK_NOFOLLOW) != 0 ) {
                    const int err = errno;
                    if( err == ENOENT )
                        continue; // vanished concurrently
                    return std::unexpected(Error{Error::POSIX, err});
                }
                if( !has_obj_type )
                    kind = KindFromStatMode(st.st_mode);
                if( !mtime.has_value() )
                    mtime = st.st_mtimespec.tv_sec;
                if( kind == Kind::RegularFile && !data_len.has_value() )
                    data_len = static_cast<uint64_t>(std::max<off_t>(st.st_size, 0));
            }

            Item item;
            item.name.assign(name_sv);
            item.kind = kind;
            if( kind == Kind::RegularFile )
                item.size = data_len;
            item.mtime = mtime;
            if( kind == Kind::Symlink )
                item.symlink_target = ReadLinkAtSafe(dir_fd, name_c);
            items.push_back(std::move(item));
        }
        if( batch.Malformed() )
            return std::nullopt;
    }

    return items;
}

std::expected<std::vector<Item>, Error>
ReadFolderViaListing(VFSHost &_host, const std::string &_dir, const VFSCancelChecker &_cancel)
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

std::expected<std::vector<Item>, Error>
ReadFolder(VFSHost &_host, const std::string &_dir, const bool _is_root, const VFSCancelChecker &_cancel)
{
    if( CanUseNativeFastPath(_host) ) {
        if( auto fast = TryReadFolderNativeBulk(_dir, _is_root, _cancel) )
            return std::move(*fast);
    }
    return ReadFolderViaListing(_host, _dir, _cancel);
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

struct DirNode {
    struct Slot {
        enum class Type : uint8_t {
            Entry,
            SubDir
        };
        Type type = Type::Entry;
        Entry entry;
        std::unique_ptr<DirNode> subdir;
        bool has_common_folder_entry = false;
    };
    std::vector<Slot> slots;
    bool unreadable = false;
    Entry unreadable_entry;
};

struct PairedDirTask {
    DirNode *node = nullptr;
    std::string left_dir;
    std::string right_dir;
    std::string left_rel;
    std::string right_rel;
    bool is_root = false;
};

struct SingleSideDirTask {
    DirNode *node = nullptr;
    bool is_left = false;
    std::string abs_dir;
    std::string rel_dir;
    std::string other_rel_dir;
    std::string parent_other_rel_dir;
    Item folder_item;
};

struct FileCompareTask {
    DirNode *node = nullptr;
    size_t slot_index = 0;
    std::string left_path;
    std::string right_path;
    Item left_item;
    Item right_item;
};

using CompareTask = std::variant<PairedDirTask, SingleSideDirTask, FileCompareTask>;

void FlattenDirNode(DirNode &_node, std::vector<Entry> &_out)
{
    for( auto &slot : _node.slots ) {
        if( slot.type == DirNode::Slot::Type::Entry ) {
            _out.push_back(std::move(slot.entry));
        }
        else {
            if( slot.subdir && slot.subdir->unreadable ) {
                // With report_common_folders, an unreadable subfolder replaces its Same entry.
                _out.push_back(std::move(slot.subdir->unreadable_entry));
            }
            else {
                if( slot.has_common_folder_entry )
                    _out.push_back(std::move(slot.entry));
                if( slot.subdir )
                    FlattenDirNode(*slot.subdir, _out);
            }
        }
    }
}

struct Walker {
    VFSHost &left_host;
    VFSHost &right_host;
    const Options &options;
    FilterSpec filter;
    std::unordered_set<std::string> selected_keys;
    VFSCancelChecker cancel;
    mutable std::atomic_bool cancelled_flag{false};
    mutable std::mutex cancel_mutex;
    mutable std::mutex progress_mutex;
    std::atomic_int inflight_side_reads{0};
    int max_side_reads = 8;

    [[nodiscard]] bool Cancelled() const
    {
        if( cancelled_flag.load(std::memory_order_acquire) )
            return true;
        if( options.cancel ) {
            const std::lock_guard<std::mutex> lock(cancel_mutex);
            if( cancelled_flag.load(std::memory_order_relaxed) )
                return true;
            if( options.cancel() ) {
                cancelled_flag.store(true, std::memory_order_release);
                return true;
            }
        }
        return false;
    }

    void MarkCancelled() const noexcept { cancelled_flag.store(true, std::memory_order_release); }

    void ReportProgress(const std::string &_rel_dir) const
    {
        if( !options.progress )
            return;
        const std::lock_guard<std::mutex> lock(progress_mutex);
        if( !cancelled_flag.load(std::memory_order_relaxed) )
            options.progress(_rel_dir);
    }

    [[nodiscard]] std::expected<bool, Error> IsFolderEmptyOnDisk(VFSHost &_host, const std::string &_abs_dir) const
    {
        auto items = ReadFolder(_host, _abs_dir, /*_is_root=*/false, cancel);
        if( !items )
            return std::unexpected(items.error());
        for( const Item &child : *items ) {
            if( child.kind == Kind::Folder ) {
                if( !filter.IsDirectoryExcluded(child.name) )
                    return false;
            }
            else {
                return false;
            }
        }
        return true;
    }

    [[nodiscard]] std::optional<Difference> NewerSide(const Item &_left, const Item &_right) const noexcept
    {
        if( options.ignore_date || !_left.mtime || !_right.mtime )
            return std::nullopt;
        // Widen before adding the tolerance, so that a bogus timestamp near the limits can't overflow.
        const __int128 l = *_left.mtime;
        const __int128 r = *_right.mtime;
        const __int128 tolerance = options.time_tolerance;
        if( l > r + tolerance )
            return Difference::LeftNewer;
        if( r > l + tolerance )
            return Difference::RightNewer;
        return std::nullopt;
    }

    // Native regular-file byte comparison:
    // - Opens with O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC to stay symlink- and FIFO-safe.
    // - Verifies S_ISREG() via fstat(); handles SF_DATALESS by reopening without O_NONBLOCK (keeping O_NOFOLLOW).
    // - Short-circuits identical (st_dev, st_ino) pairs and empty files.
    // - Uses adaptive 64 KiB mismatch probe -> 2 MiB overlapped left/right reads, applying F_NOCACHE only >= 4 MiB.
    // Returns std::nullopt if caller should fall back to VFSFile (e.g. ENAMETOOLONG).
    std::optional<std::expected<bool, Error>>
    TrySameContentsNative(const std::string &_left_path, const std::string &_right_path, WorkerBuffers &_bufs) const
    {
        auto open_reg = [&](const std::string &_path, struct stat &_st) -> std::optional<std::expected<int, Error>> {
            if( Cancelled() )
                return std::unexpected(Error{Error::POSIX, ECANCELED});

            int fd = -1;
            do {
                fd = ::open(_path.c_str(), O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
            } while( fd < 0 && errno == EINTR );
            if( fd < 0 ) {
                const int err = errno;
                if( err == ENAMETOOLONG )
                    return std::nullopt;
                return std::unexpected(Error{Error::POSIX, err});
            }

            if( ::fstat(fd, &_st) != 0 ) {
                const int err = errno;
                ::close(fd);
                return std::unexpected(Error{Error::POSIX, err});
            }

            if( !S_ISREG(_st.st_mode) ) {
                ::close(fd);
                return std::unexpected(Error{Error::POSIX, EINVAL});
            }

            if( (_st.st_flags & SF_DATALESS) != 0 ) {
                ::close(fd);
                if( Cancelled() )
                    return std::unexpected(Error{Error::POSIX, ECANCELED});
                do {
                    fd = ::open(_path.c_str(), O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
                } while( fd < 0 && errno == EINTR );
                if( fd < 0 ) {
                    const int err = errno;
                    if( err == ENAMETOOLONG )
                        return std::nullopt;
                    return std::unexpected(Error{Error::POSIX, err});
                }
                if( ::fstat(fd, &_st) != 0 ) {
                    const int err = errno;
                    ::close(fd);
                    return std::unexpected(Error{Error::POSIX, err});
                }
                if( !S_ISREG(_st.st_mode) ) {
                    ::close(fd);
                    return std::unexpected(Error{Error::POSIX, EINVAL});
                }
                if( (_st.st_flags & SF_DATALESS) != 0 && _st.st_size == 0 ) {
                    ::close(fd);
                    return std::unexpected(Error{Error::POSIX, EIO});
                }
            }
            else {
                const int fl = ::fcntl(fd, F_GETFL);
                if( fl >= 0 && (fl & O_NONBLOCK) != 0 )
                    ::fcntl(fd, F_SETFL, fl & ~O_NONBLOCK);
            }
            return fd;
        };

        struct stat left_st{};
        auto left_res = open_reg(_left_path, left_st);
        if( !left_res )
            return std::nullopt;
        if( !*left_res )
            return std::unexpected(left_res->error());
        const int left_fd = **left_res;
        const auto close_left = at_scope_end([left_fd] { ::close(left_fd); });

        struct stat right_st{};
        auto right_res = open_reg(_right_path, right_st);
        if( !right_res )
            return std::nullopt;
        if( !*right_res )
            return std::unexpected(right_res->error());
        const int right_fd = **right_res;
        const auto close_right = at_scope_end([right_fd] { ::close(right_fd); });

        if( left_st.st_size != right_st.st_size )
            return false;

        // Hardlinks / identical file on the same volume are guaranteed byte-identical.
        if( left_st.st_dev != 0 && left_st.st_ino != 0 && left_st.st_dev == right_st.st_dev &&
            left_st.st_ino == right_st.st_ino )
            return true;

        if( left_st.st_size == 0 )
            return true;

        // Keep OS read-ahead active for small/medium files; bypass page cache for large files (>= 4 MiB).
        if( left_st.st_size >= kNoCacheThreshold ) {
            ::fcntl(left_fd, F_NOCACHE, 1);
            ::fcntl(right_fd, F_NOCACHE, 1);
        }

        const auto read_full =
            [this](const int _fd, std::byte *_buf, const size_t _to_read) -> std::expected<size_t, Error> {
            size_t total = 0;
            while( total < _to_read ) {
                if( Cancelled() )
                    return std::unexpected(Error{Error::POSIX, ECANCELED});
                const ssize_t n = ::read(_fd, _buf + total, _to_read - total);
                if( n < 0 ) {
                    if( errno == EINTR )
                        continue;
                    return std::unexpected(Error{Error::POSIX, errno});
                }
                if( n == 0 )
                    break;
                total += static_cast<size_t>(n);
            }
            return total;
        };

        bool first_chunk = true;
        while( true ) {
            const size_t chunk = first_chunk ? kProbeChunkSize : kLargeChunkSize;
            if( _bufs.left.size() < chunk )
                _bufs.left.resize(chunk);
            if( _bufs.right.size() < chunk )
                _bufs.right.resize(chunk);

            std::expected<size_t, Error> left_read;
            std::expected<size_t, Error> right_read;
            if( !first_chunk ) {
                const nc::base::DispatchGroup group{nc::base::DispatchGroup::Default};
                group.Run([&] { right_read = read_full(right_fd, _bufs.right.data(), chunk); });
                left_read = read_full(left_fd, _bufs.left.data(), chunk);
                group.Wait();
            }
            else {
                left_read = read_full(left_fd, _bufs.left.data(), chunk);
                if( left_read )
                    right_read = read_full(right_fd, _bufs.right.data(), chunk);
            }

            if( !left_read )
                return std::unexpected(left_read.error());
            if( !right_read )
                return std::unexpected(right_read.error());
            if( *left_read != *right_read )
                return false;
            if( *left_read == 0 )
                return true;
            if( std::memcmp(_bufs.left.data(), _bufs.right.data(), *left_read) != 0 )
                return false;
            if( *left_read < chunk )
                return true;
            first_chunk = false;
        }
    }

    // Generic VFSFile byte comparison fallback (non-native hosts, RoutedIO, or long paths).
    std::expected<bool, Error> SameContentsVFS(const std::string &_left_path,
                                               const std::string &_right_path,
                                               const std::optional<uint64_t> _known_size,
                                               WorkerBuffers &_bufs) const
    {
        const unsigned long cache_flag =
            (!_known_size || *_known_size >= static_cast<uint64_t>(kNoCacheThreshold)) ? VFSFlags::OF_NoCache : 0UL;
        const auto open = [&](VFSHost &_host, const std::string &_path) -> std::expected<VFSFilePtr, Error> {
            auto file = _host.CreateFile(_path, cancel);
            if( !file )
                return std::unexpected(file.error());
            if( auto rc = (*file)->Open(VFSFlags::OF_Read | cache_flag, cancel); !rc )
                return std::unexpected(rc.error());
            return *file;
        };
        auto left = open(left_host, _left_path);
        if( !left )
            return std::unexpected(left.error());
        auto right = open(right_host, _right_path);
        if( !right )
            return std::unexpected(right.error());

        const auto fill =
            [this](VFSFile &_file, std::byte *_buf, const size_t _to_read) -> std::expected<size_t, Error> {
            size_t total = 0;
            while( total < _to_read ) {
                if( Cancelled() )
                    return std::unexpected(Error{Error::POSIX, ECANCELED});
                const auto read = _file.Read(_buf + total, _to_read - total);
                if( !read )
                    return std::unexpected(read.error());
                if( *read == 0 )
                    break;
                total += *read;
            }
            return total;
        };

        const bool can_overlap = (&left_host != &right_host) || (left_host.IsNativeFS() && right_host.IsNativeFS());
        bool first_chunk = true;
        while( true ) {
            const size_t chunk = first_chunk ? kProbeChunkSize : kLargeChunkSize;
            if( _bufs.left.size() < chunk )
                _bufs.left.resize(chunk);
            if( _bufs.right.size() < chunk )
                _bufs.right.resize(chunk);

            std::expected<size_t, Error> left_read;
            std::expected<size_t, Error> right_read;
            if( !first_chunk && can_overlap ) {
                const nc::base::DispatchGroup group{nc::base::DispatchGroup::Default};
                group.Run([&] { right_read = fill(**right, _bufs.right.data(), chunk); });
                left_read = fill(**left, _bufs.left.data(), chunk);
                group.Wait();
            }
            else {
                left_read = fill(**left, _bufs.left.data(), chunk);
                if( left_read )
                    right_read = fill(**right, _bufs.right.data(), chunk);
            }

            if( !left_read )
                return std::unexpected(left_read.error());
            if( !right_read )
                return std::unexpected(right_read.error());
            if( *left_read != *right_read )
                return false;
            if( *left_read == 0 )
                return true;
            if( std::memcmp(_bufs.left.data(), _bufs.right.data(), *left_read) != 0 )
                return false;
            if( *left_read < chunk )
                return true;
            first_chunk = false;
        }
    }

    std::expected<bool, Error> SameContents(const std::string &_left_path,
                                            const std::string &_right_path,
                                            const std::optional<uint64_t> _known_size,
                                            WorkerBuffers &_bufs) const
    {
        if( CanUseNativeFastPath(left_host) && CanUseNativeFastPath(right_host) ) {
            if( auto fast = TrySameContentsNative(_left_path, _right_path, _bufs) )
                return std::move(*fast);
        }
        return SameContentsVFS(_left_path, _right_path, _known_size, _bufs);
    }

    void ProcessFileCompare(const FileCompareTask &_task, WorkerBuffers &_bufs) const
    {
        if( Cancelled() )
            return;
        Entry &entry = _task.node->slots[_task.slot_index].entry;
        auto same = SameContents(_task.left_path, _task.right_path, _task.left_item.size, _bufs);
        if( !same ) {
            if( IsCancelled(same.error()) ) {
                MarkCancelled();
                return;
            }
            entry.difference = Difference::Unreadable;
            entry.error = same.error().LocalizedFailureReason();
            return;
        }
        if( *same ) {
            entry.difference = Difference::Same;
        }
        else if( const auto newer = NewerSide(_task.left_item, _task.right_item) ) {
            entry.difference = *newer;
        }
        else {
            entry.difference = Difference::ContentDiffers;
        }
    }

    void ProcessSingleSideDir(const SingleSideDirTask &_task, std::vector<CompareTask> &_new_tasks) const
    {
        if( Cancelled() )
            return;
        ReportProgress(_task.rel_dir);

        VFSHost &host = _task.is_left ? left_host : right_host;
        auto items = ReadFolder(host, _task.abs_dir, /*_is_root=*/false, cancel);
        if( !items ) {
            if( IsCancelled(items.error()) ) {
                MarkCancelled();
                return;
            }
            _task.node->unreadable = true;
            _task.node->unreadable_entry =
                Entry{.path = _task.rel_dir,
                      .difference = Difference::Unreadable,
                      .left = _task.is_left ? std::optional<Side>{Side{.path = _task.rel_dir, .kind = Kind::Folder}}
                                            : std::nullopt,
                      .right = !_task.is_left ? std::optional<Side>{Side{.path = _task.rel_dir, .kind = Kind::Folder}}
                                              : std::nullopt,
                      .error = items.error().LocalizedFailureReason(),
                      .other_side_dir = _task.parent_other_rel_dir};
            return;
        }

        std::vector<std::pair<std::string, size_t>> keyed;
        keyed.reserve(items->size());
        for( size_t i = 0; i < items->size(); ++i )
            keyed.emplace_back(MatchingKey((*items)[i].name, options.case_insensitive), i);
        std::ranges::sort(keyed, [&](const auto &_a, const auto &_b) {
            if( _a.first != _b.first )
                return _a.first < _b.first;
            return (*items)[_a.second].name < (*items)[_b.second].name;
        });

        bool has_any_non_excluded_child = false;
        std::vector<CompareTask> pending_children;
        for( const auto &[key, idx] : keyed ) {
            if( Cancelled() )
                return;
            const Item &child = (*items)[idx];
            if( child.kind == Kind::Folder ) {
                if( filter.IsDirectoryExcluded(child.name) )
                    continue;
                has_any_non_excluded_child = true;
                auto child_node = std::make_unique<DirNode>();
                DirNode *const child_ptr = child_node.get();
                _task.node->slots.push_back(DirNode::Slot{.type = DirNode::Slot::Type::SubDir,
                                                          .entry = {},
                                                          .subdir = std::move(child_node),
                                                          .has_common_folder_entry = false});
                pending_children.emplace_back(
                    SingleSideDirTask{.node = child_ptr,
                                      .is_left = _task.is_left,
                                      .abs_dir = Join(_task.abs_dir, child.name),
                                      .rel_dir = JoinRelative(_task.rel_dir, child.name),
                                      .other_rel_dir = JoinRelative(_task.other_rel_dir, child.name),
                                      .parent_other_rel_dir = _task.other_rel_dir,
                                      .folder_item = child});
            }
            else {
                if( !filter.MatchesFile(child.name) ) {
                    // Track whether the directory is truly empty on disk (excluding explicitly excluded files).
                    has_any_non_excluded_child = true;
                    continue;
                }
                has_any_non_excluded_child = true;
                Side side = ToSide(child, _task.rel_dir);
                Entry entry{.path = side.path,
                            .difference = _task.is_left ? Difference::LeftOnly : Difference::RightOnly,
                            .left = _task.is_left ? std::optional<Side>{side} : std::nullopt,
                            .right = !_task.is_left ? std::optional<Side>{side} : std::nullopt,
                            .error = {},
                            .other_side_dir = _task.other_rel_dir};
                _task.node->slots.push_back(DirNode::Slot{.type = DirNode::Slot::Type::Entry,
                                                          .entry = std::move(entry),
                                                          .subdir = nullptr,
                                                          .has_common_folder_entry = false});
            }
        }

        if( !has_any_non_excluded_child && options.include_empty_dirs ) {
            Side folder_side{.path = _task.rel_dir,
                             .kind = Kind::Folder,
                             .size = std::nullopt,
                             .mtime = _task.folder_item.mtime,
                             .symlink_target = std::nullopt};
            _task.node->slots.push_back(
                DirNode::Slot{.type = DirNode::Slot::Type::Entry,
                              .entry = Entry{.path = _task.rel_dir,
                                             .difference = _task.is_left ? Difference::LeftOnly : Difference::RightOnly,
                                             .left = _task.is_left ? std::optional<Side>{folder_side} : std::nullopt,
                                             .right = !_task.is_left ? std::optional<Side>{folder_side} : std::nullopt,
                                             .error = {},
                                             .other_side_dir = _task.parent_other_rel_dir},
                              .subdir = nullptr,
                              .has_common_folder_entry = false});
        }

        // Enqueue child tasks only after _task.node->slots is finalized so slot addresses never move.
        for( auto &child_task : pending_children )
            _new_tasks.push_back(std::move(child_task));
    }

    std::expected<void, Error> ProcessPairedDir(const PairedDirTask &_task, std::vector<CompareTask> &_new_tasks)
    {
        if( Cancelled() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        ReportProgress(_task.left_rel);

        std::expected<std::vector<Item>, Error> left;
        std::expected<std::vector<Item>, Error> right;
        const bool can_read_both_sides =
            (&left_host != &right_host) || (left_host.IsNativeFS() && right_host.IsNativeFS());
        bool ran_concurrent = false;
        if( can_read_both_sides ) {
            const int prev = inflight_side_reads.fetch_add(1, std::memory_order_relaxed);
            const auto release_slot =
                at_scope_end([&] { inflight_side_reads.fetch_sub(1, std::memory_order_relaxed); });
            if( prev < max_side_reads ) {
                ran_concurrent = true;
                const nc::base::DispatchGroup group{nc::base::DispatchGroup::Default};
                group.Run([&] { right = ReadFolder(right_host, _task.right_dir, _task.is_root, cancel); });
                left = ReadFolder(left_host, _task.left_dir, _task.is_root, cancel);
                group.Wait();
            }
        }
        if( !ran_concurrent ) {
            left = ReadFolder(left_host, _task.left_dir, _task.is_root, cancel);
            if( left )
                right = ReadFolder(right_host, _task.right_dir, _task.is_root, cancel);
        }

        if( !left || !right ) {
            Error error = left ? right.error() : left.error();
            if( (!left && IsCancelled(left.error())) || (!right && IsCancelled(right.error())) )
                error = Error{Error::POSIX, ECANCELED};
            if( IsCancelled(error) ) {
                MarkCancelled();
                return std::unexpected(error);
            }
            if( _task.is_root )
                return std::unexpected(error);
            _task.node->unreadable = true;
            _task.node->unreadable_entry = Entry{.path = _task.left_rel,
                                                 .difference = Difference::Unreadable,
                                                 .left = Side{.path = _task.left_rel, .kind = Kind::Folder},
                                                 .right = Side{.path = _task.right_rel, .kind = Kind::Folder},
                                                 .error = error.LocalizedFailureReason()};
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
        const auto accept_item = [&](const Item &_item, const std::string &_key) {
            if( _task.is_root && !selected_keys.empty() && !selected_keys.contains(_key) )
                return false;
            if( _item.kind == Kind::Folder )
                return !filter.IsDirectoryExcluded(_item.name);
            return filter.MatchesFile(_item.name);
        };
        for( const Item &item : *left ) {
            std::string key = MatchingKey(item.name, options.case_insensitive);
            if( accept_item(item, key) )
                keyed.push_back({.key = std::move(key), .item = &item, .right = false});
        }
        for( const Item &item : *right ) {
            std::string key = MatchingKey(item.name, options.case_insensitive);
            if( accept_item(item, key) )
                keyed.push_back({.key = std::move(key), .item = &item, .right = true});
        }
        std::ranges::sort(keyed, [](const KeyedItem &_a, const KeyedItem &_b) {
            return std::tie(_a.key, _a.right, _a.item->name) < std::tie(_b.key, _b.right, _b.item->name);
        });

        std::vector<CompareTask> pending_tasks;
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
                    _task.node->slots.push_back(
                        DirNode::Slot{.type = DirNode::Slot::Type::Entry,
                                      .entry = Entry{.path = JoinRelative(_task.left_rel, item.item->name),
                                                     .difference = Difference::NameClash,
                                                     .left = ToSide(*item.item, _task.left_rel),
                                                     .right = std::nullopt}});
                for( const auto &item : r )
                    _task.node->slots.push_back(
                        DirNode::Slot{.type = DirNode::Slot::Type::Entry,
                                      .entry = Entry{.path = JoinRelative(_task.right_rel, item.item->name),
                                                     .difference = Difference::NameClash,
                                                     .left = std::nullopt,
                                                     .right = ToSide(*item.item, _task.right_rel)}});
                continue;
            }
            if( r.empty() ) {
                const Item &li = *l.front().item;
                if( li.kind == Kind::Folder && options.expand_single_side_folders ) {
                    if( options.include_subfolders ) {
                        auto child_node = std::make_unique<DirNode>();
                        DirNode *const child_ptr = child_node.get();
                        _task.node->slots.push_back(DirNode::Slot{.type = DirNode::Slot::Type::SubDir,
                                                                  .entry = {},
                                                                  .subdir = std::move(child_node),
                                                                  .has_common_folder_entry = false});
                        pending_tasks.emplace_back(
                            SingleSideDirTask{.node = child_ptr,
                                              .is_left = true,
                                              .abs_dir = Join(_task.left_dir, li.name),
                                              .rel_dir = JoinRelative(_task.left_rel, li.name),
                                              .other_rel_dir = JoinRelative(_task.right_rel, li.name),
                                              .parent_other_rel_dir = _task.right_rel,
                                              .folder_item = li});
                    }
                    else if( options.include_empty_dirs ) {
                        auto empty = IsFolderEmptyOnDisk(left_host, Join(_task.left_dir, li.name));
                        if( !empty && IsCancelled(empty.error()) ) {
                            MarkCancelled();
                            return std::unexpected(empty.error());
                        }
                        if( empty && *empty ) {
                            _task.node->slots.push_back(
                                DirNode::Slot{.type = DirNode::Slot::Type::Entry,
                                              .entry = Entry{.path = JoinRelative(_task.left_rel, li.name),
                                                             .difference = Difference::LeftOnly,
                                                             .left = ToSide(li, _task.left_rel),
                                                             .right = std::nullopt,
                                                             .error = {},
                                                             .other_side_dir = _task.right_rel}});
                        }
                    }
                    continue;
                }
                _task.node->slots.push_back(DirNode::Slot{.type = DirNode::Slot::Type::Entry,
                                                          .entry = Entry{.path = JoinRelative(_task.left_rel, li.name),
                                                                         .difference = Difference::LeftOnly,
                                                                         .left = ToSide(li, _task.left_rel),
                                                                         .right = std::nullopt,
                                                                         .error = {},
                                                                         .other_side_dir = _task.right_rel}});
                continue;
            }
            if( l.empty() ) {
                const Item &ri = *r.front().item;
                if( ri.kind == Kind::Folder && options.expand_single_side_folders ) {
                    if( options.include_subfolders ) {
                        auto child_node = std::make_unique<DirNode>();
                        DirNode *const child_ptr = child_node.get();
                        _task.node->slots.push_back(DirNode::Slot{.type = DirNode::Slot::Type::SubDir,
                                                                  .entry = {},
                                                                  .subdir = std::move(child_node),
                                                                  .has_common_folder_entry = false});
                        pending_tasks.emplace_back(
                            SingleSideDirTask{.node = child_ptr,
                                              .is_left = false,
                                              .abs_dir = Join(_task.right_dir, ri.name),
                                              .rel_dir = JoinRelative(_task.right_rel, ri.name),
                                              .other_rel_dir = JoinRelative(_task.left_rel, ri.name),
                                              .parent_other_rel_dir = _task.left_rel,
                                              .folder_item = ri});
                    }
                    else if( options.include_empty_dirs ) {
                        auto empty = IsFolderEmptyOnDisk(right_host, Join(_task.right_dir, ri.name));
                        if( !empty && IsCancelled(empty.error()) ) {
                            MarkCancelled();
                            return std::unexpected(empty.error());
                        }
                        if( empty && *empty ) {
                            _task.node->slots.push_back(
                                DirNode::Slot{.type = DirNode::Slot::Type::Entry,
                                              .entry = Entry{.path = JoinRelative(_task.right_rel, ri.name),
                                                             .difference = Difference::RightOnly,
                                                             .left = std::nullopt,
                                                             .right = ToSide(ri, _task.right_rel),
                                                             .error = {},
                                                             .other_side_dir = _task.left_rel}});
                        }
                    }
                    continue;
                }
                _task.node->slots.push_back(DirNode::Slot{.type = DirNode::Slot::Type::Entry,
                                                          .entry = Entry{.path = JoinRelative(_task.right_rel, ri.name),
                                                                         .difference = Difference::RightOnly,
                                                                         .left = std::nullopt,
                                                                         .right = ToSide(ri, _task.right_rel),
                                                                         .error = {},
                                                                         .other_side_dir = _task.left_rel}});
                continue;
            }

            const Item &li = *l.front().item;
            const Item &ri = *r.front().item;
            Entry entry{.path = JoinRelative(_task.left_rel, li.name),
                        .difference = Difference::Same,
                        .left = ToSide(li, _task.left_rel),
                        .right = ToSide(ri, _task.right_rel)};
            if( li.kind != ri.kind ) {
                entry.difference = Difference::TypeDiffers;
                _task.node->slots.push_back(
                    DirNode::Slot{.type = DirNode::Slot::Type::Entry, .entry = std::move(entry)});
                continue;
            }
            switch( li.kind ) {
                case Kind::Folder: {
                    if( options.include_subfolders ) {
                        auto child_node = std::make_unique<DirNode>();
                        DirNode *const child_ptr = child_node.get();
                        _task.node->slots.push_back(
                            DirNode::Slot{.type = DirNode::Slot::Type::SubDir,
                                          .entry = options.report_common_folders ? std::move(entry) : Entry{},
                                          .subdir = std::move(child_node),
                                          .has_common_folder_entry = options.report_common_folders});
                        pending_tasks.emplace_back(PairedDirTask{.node = child_ptr,
                                                                 .left_dir = Join(_task.left_dir, li.name),
                                                                 .right_dir = Join(_task.right_dir, ri.name),
                                                                 .left_rel = JoinRelative(_task.left_rel, li.name),
                                                                 .right_rel = JoinRelative(_task.right_rel, ri.name),
                                                                 .is_root = false});
                    }
                    else if( options.report_common_folders ) {
                        _task.node->slots.push_back(
                            DirNode::Slot{.type = DirNode::Slot::Type::Entry, .entry = std::move(entry)});
                    }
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
                    _task.node->slots.push_back(
                        DirNode::Slot{.type = DirNode::Slot::Type::Entry, .entry = std::move(entry)});
                    break;
                case Kind::Special:
                    // Never opened: a FIFO would block the reader forever.
                    _task.node->slots.push_back(
                        DirNode::Slot{.type = DirNode::Slot::Type::Entry, .entry = std::move(entry)});
                    break;
                case Kind::RegularFile: {
                    const bool sizes_differ = li.size && ri.size && *li.size != *ri.size;
                    if( options.compare_contents && !sizes_differ ) {
                        const size_t slot_idx = _task.node->slots.size();
                        _task.node->slots.push_back(
                            DirNode::Slot{.type = DirNode::Slot::Type::Entry, .entry = std::move(entry)});
                        pending_tasks.emplace_back(FileCompareTask{.node = _task.node,
                                                                   .slot_index = slot_idx,
                                                                   .left_path = Join(_task.left_dir, li.name),
                                                                   .right_path = Join(_task.right_dir, ri.name),
                                                                   .left_item = li,
                                                                   .right_item = ri});
                    }
                    else {
                        if( const auto newer = NewerSide(li, ri) )
                            entry.difference = *newer;
                        else if( sizes_differ )
                            entry.difference = Difference::SizeDiffers;
                        else
                            entry.difference = Difference::Same;
                        _task.node->slots.push_back(
                            DirNode::Slot{.type = DirNode::Slot::Type::Entry, .entry = std::move(entry)});
                    }
                    break;
                }
            }
        }

        // Enqueue subtasks only after _task.node->slots is completely populated.
        for( auto &t : pending_tasks )
            _new_tasks.push_back(std::move(t));
        return {};
    }

    std::expected<std::vector<Entry>, Error> Run(const std::string &_left_dir, const std::string &_right_dir)
    {
        DirNode root_node;
        std::vector<CompareTask> initial_tasks;
        const PairedDirTask root_task{.node = &root_node,
                                      .left_dir = _left_dir,
                                      .right_dir = _right_dir,
                                      .left_rel = {},
                                      .right_rel = {},
                                      .is_root = true};
        if( auto rc = ProcessPairedDir(root_task, initial_tasks); !rc )
            return std::unexpected(rc.error());

        if( !initial_tasks.empty() ) {
            const bool parallel_allowed = left_host.IsNativeFS() && right_host.IsNativeFS();
            const unsigned max_workers = std::clamp(std::thread::hardware_concurrency(), 2u, 8u);
            const bool has_dir_task = std::ranges::any_of(
                initial_tasks, [](const CompareTask &_t) { return !std::holds_alternative<FileCompareTask>(_t); });
            const unsigned helper_threads =
                (parallel_allowed && (has_dir_task || initial_tasks.size() > 1))
                    ? std::min<unsigned>(max_workers - 1,
                                         has_dir_task ? (max_workers - 1)
                                                      : static_cast<unsigned>(initial_tasks.size() - 1))
                    : 0u;

            if( helper_threads == 0 ) {
                // Single-threaded drain (small compare or non-native VFS hosts).
                WorkerBuffers bufs;
                std::deque<CompareTask> queue;
                for( auto &t : initial_tasks )
                    queue.push_back(std::move(t));
                while( !queue.empty() ) {
                    if( Cancelled() )
                        return std::unexpected(Error{Error::POSIX, ECANCELED});
                    CompareTask task = std::move(queue.front());
                    queue.pop_front();
                    std::vector<CompareTask> new_tasks;
                    if( auto *paired = std::get_if<PairedDirTask>(&task) ) {
                        std::ignore = ProcessPairedDir(*paired, new_tasks);
                    }
                    else if( auto *single = std::get_if<SingleSideDirTask>(&task) ) {
                        ProcessSingleSideDir(*single, new_tasks);
                    }
                    else if( auto *file = std::get_if<FileCompareTask>(&task) ) {
                        ProcessFileCompare(*file, bufs);
                    }
                    for( auto &nt : new_tasks )
                        queue.push_back(std::move(nt));
                }
            }
            else {
                std::mutex queue_mutex;
                std::condition_variable queue_cv;
                std::deque<CompareTask> queue;
                for( auto &t : initial_tasks )
                    queue.push_back(std::move(t));
                size_t active_tasks = 0;

                auto worker_loop = [&] {
                    WorkerBuffers bufs;
                    while( true ) {
                        CompareTask task;
                        {
                            std::unique_lock<std::mutex> lock(queue_mutex);
                            queue_cv.wait(lock, [&] {
                                return !queue.empty() || active_tasks == 0 ||
                                       cancelled_flag.load(std::memory_order_acquire);
                            });
                            if( cancelled_flag.load(std::memory_order_acquire) ) {
                                queue.clear();
                                queue_cv.notify_all();
                                return;
                            }
                            if( queue.empty() )
                                return;
                            task = std::move(queue.front());
                            queue.pop_front();
                            ++active_tasks;
                        }

                        const auto finish_task = at_scope_end([&] {
                            const std::lock_guard<std::mutex> lock(queue_mutex);
                            --active_tasks;
                            if( (active_tasks == 0 && queue.empty()) || cancelled_flag.load(std::memory_order_acquire) )
                                queue_cv.notify_all();
                        });

                        if( Cancelled() )
                            continue;

                        std::vector<CompareTask> new_tasks;
                        if( auto *paired = std::get_if<PairedDirTask>(&task) ) {
                            std::ignore = ProcessPairedDir(*paired, new_tasks);
                        }
                        else if( auto *single = std::get_if<SingleSideDirTask>(&task) ) {
                            ProcessSingleSideDir(*single, new_tasks);
                        }
                        else if( auto *file = std::get_if<FileCompareTask>(&task) ) {
                            ProcessFileCompare(*file, bufs);
                        }

                        if( !new_tasks.empty() && !cancelled_flag.load(std::memory_order_acquire) ) {
                            const std::lock_guard<std::mutex> lock(queue_mutex);
                            for( auto &nt : new_tasks )
                                queue.push_back(std::move(nt));
                            if( new_tasks.size() == 1 )
                                queue_cv.notify_one();
                            else
                                queue_cv.notify_all();
                        }
                    }
                };

                std::vector<std::thread> workers;
                workers.reserve(helper_threads);
                const auto join_workers = at_scope_end([&] {
                    for( auto &w : workers ) {
                        if( w.joinable() )
                            w.join();
                    }
                });
                for( unsigned i = 0; i != helper_threads; ++i )
                    workers.emplace_back(worker_loop);
                worker_loop();
            }
        }

        if( Cancelled() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});

        std::vector<Entry> result;
        FlattenDirNode(root_node, result);
        return result;
    }
};

} // namespace deep_compare_detail
} // namespace

std::expected<std::vector<Entry>, Error> Compare(VFSHost &_left_host,
                                                 const std::string &_left_dir,
                                                 VFSHost &_right_host,
                                                 const std::string &_right_dir,
                                                 const Options &_options)
{
    deep_compare_detail::Walker walker{.left_host = _left_host,
                                       .right_host = _right_host,
                                       .options = _options,
                                       .filter = FilterSpec::Parse(_options.filter_mask),
                                       .selected_keys = {},
                                       .cancel = {}};
    for( const std::string &name : _options.only_selected_names )
        walker.selected_keys.insert(MatchingKey(name, _options.case_insensitive));
    if( _options.cancel )
        walker.cancel = [&walker] { return walker.Cancelled(); };
    return walker.Run(_left_dir, _right_dir);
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

bool IsActionAllowed(const Entry &_entry, SyncAction _action, bool _left_writable, bool _right_writable) noexcept
{
    if( _action == SyncAction::None )
        return true;

    if( _entry.difference == Difference::NameClash || _entry.difference == Difference::Unreadable )
        return false;

    switch( _action ) {
        case SyncAction::CopyToRight:
            if( !_right_writable || !_entry.left || _entry.left->kind == Kind::Special )
                return false;
            if( _entry.difference == Difference::TypeDiffers )
                return false;
            return SameLeafSpelling(_entry);
        case SyncAction::CopyToLeft:
            if( !_left_writable || !_entry.right || _entry.right->kind == Kind::Special )
                return false;
            if( _entry.difference == Difference::TypeDiffers )
                return false;
            return SameLeafSpelling(_entry);
        case SyncAction::DeleteRight:
            return _right_writable && _entry.right.has_value();
        case SyncAction::DeleteLeft:
            return _left_writable && _entry.left.has_value();
        case SyncAction::DeleteBoth:
            return _left_writable && _right_writable && _entry.left.has_value() && _entry.right.has_value();
        case SyncAction::None:
            return true;
    }
    return false;
}

SyncAction DefaultSyncAction(const Entry &_entry, bool _asymmetric, bool _left_writable, bool _right_writable) noexcept
{
    if( _asymmetric ) {
        switch( _entry.difference ) {
            case Difference::LeftOnly:
            case Difference::LeftNewer:
            case Difference::RightNewer:
            case Difference::SizeDiffers:
            case Difference::ContentDiffers:
            case Difference::LinkDiffers:
                return IsActionAllowed(_entry, SyncAction::CopyToRight, _left_writable, _right_writable)
                           ? SyncAction::CopyToRight
                           : SyncAction::None;
            case Difference::RightOnly:
                return IsActionAllowed(_entry, SyncAction::DeleteRight, _left_writable, _right_writable)
                           ? SyncAction::DeleteRight
                           : SyncAction::None;
            default:
                return SyncAction::None;
        }
    }

    switch( _entry.difference ) {
        case Difference::LeftOnly:
        case Difference::LeftNewer:
            return IsActionAllowed(_entry, SyncAction::CopyToRight, _left_writable, _right_writable)
                       ? SyncAction::CopyToRight
                       : SyncAction::None;
        case Difference::RightOnly:
        case Difference::RightNewer:
            return IsActionAllowed(_entry, SyncAction::CopyToLeft, _left_writable, _right_writable)
                       ? SyncAction::CopyToLeft
                       : SyncAction::None;
        default:
            return SyncAction::None;
    }
}

SyncAction NextSyncAction(const Entry &_entry,
                          SyncAction _current,
                          bool _asymmetric,
                          bool _left_writable,
                          bool _right_writable) noexcept
{
    std::vector<SyncAction> cycle;
    const auto push_if_allowed = [&](SyncAction _act) {
        if( IsActionAllowed(_entry, _act, _left_writable, _right_writable) &&
            std::ranges::find(cycle, _act) == cycle.end() )
            cycle.push_back(_act);
    };

    const SyncAction def = DefaultSyncAction(_entry, _asymmetric, _left_writable, _right_writable);
    if( def != SyncAction::None )
        push_if_allowed(def);

    if( _entry.left && _entry.right ) {
        if( _entry.difference != Difference::Same ) {
            push_if_allowed(SyncAction::CopyToRight);
            push_if_allowed(SyncAction::CopyToLeft);
        }
        push_if_allowed(SyncAction::None);
    }
    else if( _entry.left ) {
        push_if_allowed(SyncAction::CopyToRight);
        push_if_allowed(SyncAction::None);
    }
    else if( _entry.right ) {
        if( _asymmetric ) {
            push_if_allowed(SyncAction::DeleteRight);
            push_if_allowed(SyncAction::None);
            push_if_allowed(SyncAction::CopyToLeft);
        }
        else {
            push_if_allowed(SyncAction::CopyToLeft);
            push_if_allowed(SyncAction::None);
        }
    }
    else {
        push_if_allowed(SyncAction::None);
    }

    if( cycle.empty() )
        return SyncAction::None;

    const auto it = std::ranges::find(cycle, _current);
    if( it == cycle.end() )
        return cycle.front();
    const auto next = std::next(it);
    return next == cycle.end() ? cycle.front() : *next;
}

bool MatchesDisplayFilter(const Entry &_entry, SyncAction _action, const DisplayFilter &_filter) noexcept
{
    const bool is_duplicate = _entry.left.has_value() && _entry.right.has_value();
    if( is_duplicate && !_filter.show_duplicates )
        return false;
    if( !is_duplicate && !_filter.show_singles )
        return false;

    switch( _action ) {
        case SyncAction::CopyToRight:
        case SyncAction::DeleteLeft:
            return _filter.show_to_right;
        case SyncAction::CopyToLeft:
        case SyncAction::DeleteRight:
            return _filter.show_to_left;
        case SyncAction::DeleteBoth:
            return _filter.show_unequal || _filter.show_to_left || _filter.show_to_right;
        case SyncAction::None:
            switch( _entry.difference ) {
                case Difference::Same:
                    return _filter.show_equal;
                case Difference::LeftOnly:
                    return _filter.show_to_right;
                case Difference::RightOnly:
                    return _filter.show_to_left;
                case Difference::LeftNewer:
                    return _filter.show_to_right || _filter.show_unequal;
                case Difference::RightNewer:
                    return _filter.show_to_left || _filter.show_unequal;
                default:
                    return _filter.show_unequal;
            }
    }
    return true;
}

namespace {

int ActionSortRank(const Entry &_entry, SyncAction _action) noexcept
{
    switch( _action ) {
        case SyncAction::CopyToRight:
            return 0;
        case SyncAction::CopyToLeft:
            return 1;
        case SyncAction::DeleteRight:
            return 2;
        case SyncAction::DeleteLeft:
            return 3;
        case SyncAction::DeleteBoth:
            return 4;
        case SyncAction::None:
            return _entry.difference == Difference::Same ? 6 : 5;
    }
    return 7;
}

} // namespace

std::vector<DisplayRow> BuildDisplayRows(std::span<const Entry> _entries,
                                         std::span<const SyncAction> _actions,
                                         const DisplayFilter &_filter,
                                         DisplaySortColumn _sort_column,
                                         bool _ascending)
{
    assert(_entries.size() == _actions.size());

    struct Group {
        std::string display_dir;
        std::string sort_key;
        std::vector<size_t> indices;
    };
    std::unordered_map<std::string, size_t> group_by_key;
    std::vector<Group> groups;
    std::string last_raw_dir;
    size_t last_group_idx = std::string::npos;
    bool has_last_dir = false;

    for( size_t i = 0; i < _entries.size(); ++i ) {
        if( !MatchesDisplayFilter(_entries[i], _actions[i], _filter) )
            continue;
        const std::string_view dir_sv = [&]() -> std::string_view {
            const auto pos = _entries[i].path.rfind('/');
            return pos == std::string::npos ? std::string_view{} : std::string_view{_entries[i].path}.substr(0, pos);
        }();
        size_t group_idx = 0;
        if( has_last_dir && dir_sv == last_raw_dir ) {
            group_idx = last_group_idx;
        }
        else {
            std::string dir{dir_sv};
            std::string key = dir.empty() ? std::string{} : MatchingKey(dir, true);
            const auto [it, inserted] = group_by_key.try_emplace(key, groups.size());
            if( inserted )
                groups.push_back(Group{.display_dir = std::move(dir), .sort_key = std::move(key), .indices = {}});
            group_idx = it->second;
            last_raw_dir = dir_sv;
            last_group_idx = group_idx;
            has_last_dir = true;
        }
        groups[group_idx].indices.push_back(i);
    }

    std::ranges::sort(groups, [](const Group &_a, const Group &_b) {
        if( _a.display_dir.empty() != _b.display_dir.empty() )
            return _a.display_dir.empty();
        return std::tie(_a.sort_key, _a.display_dir) < std::tie(_b.sort_key, _b.display_dir);
    });

    struct KeyedRow {
        size_t entry_index = 0;
        std::string tie_key;
        std::string col_key;
    };

    const bool need_left_key = (_sort_column == DisplaySortColumn::LeftName);
    const bool need_right_key = (_sort_column == DisplaySortColumn::RightName);

    std::vector<DisplayRow> rows;
    rows.reserve(_entries.size() + groups.size());
    std::vector<KeyedRow> keyed;
    for( Group &g : groups ) {
        keyed.clear();
        keyed.reserve(g.indices.size());
        for( const size_t idx : g.indices ) {
            const Entry &e = _entries[idx];
            KeyedRow kr;
            kr.entry_index = idx;
            const std::string_view tie_leaf = LeafName(e.path);
            kr.tie_key = MatchingKey(tie_leaf, true);
            if( need_left_key && e.left ) {
                const std::string_view leaf = LeafName(e.left->path);
                kr.col_key = (leaf == tie_leaf) ? kr.tie_key : MatchingKey(leaf, true);
            }
            else if( need_right_key && e.right ) {
                const std::string_view leaf = LeafName(e.right->path);
                kr.col_key = (leaf == tie_leaf) ? kr.tie_key : MatchingKey(leaf, true);
            }
            keyed.push_back(std::move(kr));
        }

        std::ranges::sort(keyed, [&](const KeyedRow &_ka, const KeyedRow &_kb) {
            const Entry &a = _entries[_ka.entry_index];
            const Entry &b = _entries[_kb.entry_index];
            const auto cmp_three_way = [](const auto &_x, const auto &_y) -> int {
                if( _x < _y )
                    return -1;
                if( _x > _y )
                    return 1;
                return 0;
            };
            const auto cmp_opt_str = [&](const std::optional<Side> &_sa,
                                         const std::optional<Side> &_sb,
                                         const std::string &_key_a,
                                         const std::string &_key_b) -> int {
                if( _sa.has_value() != _sb.has_value() )
                    return _sa.has_value() ? -1 : 1;
                if( !_sa )
                    return 0;
                if( _key_a != _key_b )
                    return cmp_three_way(_key_a, _key_b);
                return cmp_three_way(LeafName(_sa->path), LeafName(_sb->path));
            };
            const auto cmp_opt_u64 = [&](const std::optional<Side> &_sa, const std::optional<Side> &_sb) -> int {
                const bool ha = _sa && _sa->size.has_value();
                const bool hb = _sb && _sb->size.has_value();
                if( ha != hb )
                    return ha ? -1 : 1;
                if( !ha )
                    return 0;
                return cmp_three_way(*_sa->size, *_sb->size);
            };
            const auto cmp_opt_time = [&](const std::optional<Side> &_sa, const std::optional<Side> &_sb) -> int {
                const bool ha = _sa && _sa->mtime.has_value();
                const bool hb = _sb && _sb->mtime.has_value();
                if( ha != hb )
                    return ha ? -1 : 1;
                if( !ha )
                    return 0;
                return cmp_three_way(*_sa->mtime, *_sb->mtime);
            };

            int c = 0;
            switch( _sort_column ) {
                case DisplaySortColumn::LeftName:
                    c = cmp_opt_str(a.left, b.left, _ka.col_key, _kb.col_key);
                    break;
                case DisplaySortColumn::LeftSize:
                    c = cmp_opt_u64(a.left, b.left);
                    break;
                case DisplaySortColumn::LeftDate:
                    c = cmp_opt_time(a.left, b.left);
                    break;
                case DisplaySortColumn::Action: {
                    const int ra = ActionSortRank(a, _actions[_ka.entry_index]);
                    const int rb = ActionSortRank(b, _actions[_kb.entry_index]);
                    c = cmp_three_way(ra, rb);
                    break;
                }
                case DisplaySortColumn::RightDate:
                    c = cmp_opt_time(a.right, b.right);
                    break;
                case DisplaySortColumn::RightSize:
                    c = cmp_opt_u64(a.right, b.right);
                    break;
                case DisplaySortColumn::RightName:
                    c = cmp_opt_str(a.right, b.right, _ka.col_key, _kb.col_key);
                    break;
            }
            if( c != 0 )
                return _ascending ? (c < 0) : (c > 0);

            if( _ka.tie_key != _kb.tie_key )
                return _ka.tie_key < _kb.tie_key;
            return a.path < b.path;
        });

        if( !g.display_dir.empty() )
            rows.push_back(
                DisplayRow{.is_group_header = true, .group_dir = std::move(g.display_dir), .entry_index = 0});
        for( const KeyedRow &kr : keyed )
            rows.push_back(DisplayRow{.is_group_header = false, .group_dir = {}, .entry_index = kr.entry_index});
    }
    return rows;
}

SyncStats ComputeSyncStats(std::span<const Entry> _entries,
                           std::span<const SyncAction> _actions,
                           std::span<const size_t> _actionable_indices) noexcept
{
    assert(_entries.size() == _actions.size());
    SyncStats stats;
    stats.total_items = _entries.size();
    for( const Entry &e : _entries ) {
        switch( e.difference ) {
            case Difference::Same:
                ++stats.same_count;
                break;
            case Difference::LeftOnly:
                ++stats.left_only_count;
                break;
            case Difference::RightOnly:
                ++stats.right_only_count;
                break;
            default:
                ++stats.different_count;
                break;
        }
    }

    const auto add_side = [](const std::optional<Side> &_side, size_t &_files, size_t &_dirs, uint64_t &_bytes) {
        if( !_side )
            return;
        if( _side->kind == Kind::Folder )
            ++_dirs;
        else {
            ++_files;
            if( _side->size )
                _bytes += *_side->size;
        }
    };

    for( const size_t idx : _actionable_indices ) {
        if( idx >= _entries.size() )
            continue;
        const Entry &e = _entries[idx];
        switch( _actions[idx] ) {
            case SyncAction::CopyToRight:
                add_side(e.left, stats.copy_to_right_files, stats.copy_to_right_dirs, stats.copy_to_right_bytes);
                break;
            case SyncAction::CopyToLeft:
                add_side(e.right, stats.copy_to_left_files, stats.copy_to_left_dirs, stats.copy_to_left_bytes);
                break;
            case SyncAction::DeleteRight:
                add_side(e.right, stats.delete_right_files, stats.delete_right_dirs, stats.delete_right_bytes);
                break;
            case SyncAction::DeleteLeft:
                add_side(e.left, stats.delete_left_files, stats.delete_left_dirs, stats.delete_left_bytes);
                break;
            case SyncAction::DeleteBoth:
                add_side(e.left, stats.delete_left_files, stats.delete_left_dirs, stats.delete_left_bytes);
                add_side(e.right, stats.delete_right_files, stats.delete_right_dirs, stats.delete_right_bytes);
                break;
            case SyncAction::None:
                break;
        }
    }
    return stats;
}

} // namespace nc::panel::deep_compare
