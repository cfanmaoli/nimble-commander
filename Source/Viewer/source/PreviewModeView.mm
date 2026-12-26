// Copyright (C) 2019-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PreviewModeView.h"
#include <Quartz/Quartz.h>
#include <Utility/ExtensionLowercaseComparison.h>
#include <Utility/PathManip.h>
#include <Utility/StringExtras.h>
#include <Utility/TemporaryFileStorage.h>
#include <VFS/VFS.h>
#include <algorithm>
#include <atomic>
#include <optional>
#include <unistd.h>

namespace nc::viewer {

namespace {

uint64_t ComputePreviewLocalDiskUsage(const std::filesystem::path &_path) noexcept
{
    std::error_code ec;
    const auto status = std::filesystem::symlink_status(_path, ec);
    if( ec )
        return 0;
    if( std::filesystem::is_regular_file(status) ) {
        const auto sz = std::filesystem::file_size(_path, ec);
        return ec ? 0 : static_cast<uint64_t>(sz);
    }
    if( std::filesystem::is_directory(status) ) {
        uint64_t sum = 0;
        for( std::filesystem::recursive_directory_iterator it(_path, ec), end; !ec && it != end; it.increment(ec) ) {
            std::error_code item_ec;
            if( it->is_regular_file(item_ec) && !item_ec ) {
                const auto sz = it->file_size(item_ec);
                if( !item_ec )
                    sum += static_cast<uint64_t>(sz);
            }
        }
        return sum;
    }
    return 0;
}

void RemovePreviewTempPaths(const std::vector<std::filesystem::path> &_paths) noexcept
{
    for( const auto &p : _paths ) {
        if( p.empty() )
            continue;
        std::error_code ec;
        std::filesystem::remove_all(p, ec);
    }
}

} // namespace

VFSPreviewCache::VFSPreviewCache(nc::utility::TemporaryFileStorage &_storage,
                                 uint64_t _max_size,
                                 uint64_t _max_cached_bytes,
                                 size_t _max_cached_items)
    : m_TempStorage(_storage), m_MaxSize(_max_size), m_MaxCachedBytes(_max_cached_bytes),
      m_MaxCachedItems(_max_cached_items)
{
}

VFSPreviewCache::~VFSPreviewCache()
{
    Purge();
}

void VFSPreviewCache::Purge() noexcept
{
    std::vector<std::filesystem::path> to_remove;
    {
        const std::lock_guard lock{m_CacheLock};
        to_remove.reserve(m_Cache.size() + m_UncachedTempPaths.size() + m_DeferredRemovals.size());
        for( auto &entry : m_Cache )
            to_remove.push_back(std::move(entry.local_path));
        for( auto &path : m_UncachedTempPaths )
            to_remove.push_back(std::move(path));
        for( const auto &deferred : m_DeferredRemovals )
            to_remove.emplace_back(deferred);
        m_Cache.clear();
        m_UncachedTempPaths.clear();
        m_DeferredRemovals.clear();
        m_PinnedPaths.clear();
        m_TotalCachedBytes = 0;
    }
    RemovePreviewTempPaths(to_remove);
}

bool VFSPreviewCache::IsPinnedLocked(const std::filesystem::path &_local_path) const noexcept
{
    if( _local_path.empty() )
        return false;
    return m_PinnedPaths.contains(_local_path.native());
}

void VFSPreviewCache::ScheduleRemovalLocked(std::filesystem::path _local_path,
                                            std::vector<std::filesystem::path> &_to_remove)
{
    if( _local_path.empty() )
        return;
    if( IsPinnedLocked(_local_path) )
        m_DeferredRemovals.insert(_local_path.native());
    else
        _to_remove.push_back(std::move(_local_path));
}

void VFSPreviewCache::PinPath(const std::filesystem::path &_local_path) noexcept
{
    if( _local_path.empty() )
        return;
    const std::lock_guard lock{m_CacheLock};
    ++m_PinnedPaths[_local_path.native()];
}

void VFSPreviewCache::UnpinPath(const std::filesystem::path &_local_path) noexcept
{
    if( _local_path.empty() )
        return;
    std::vector<std::filesystem::path> to_remove;
    {
        const std::lock_guard lock{m_CacheLock};
        const auto pin_it = m_PinnedPaths.find(_local_path.native());
        if( pin_it == m_PinnedPaths.end() )
            return;
        if( pin_it->second > 1 ) {
            --pin_it->second;
            return;
        }
        m_PinnedPaths.erase(pin_it);

        if( const auto def_it = m_DeferredRemovals.find(_local_path.native()); def_it != m_DeferredRemovals.end() ) {
            to_remove.emplace_back(*def_it);
            m_DeferredRemovals.erase(def_it);
        }
        else if( const auto unc_it = std::ranges::find(m_UncachedTempPaths, _local_path);
                 unc_it != m_UncachedTempPaths.end() ) {
            to_remove.push_back(std::move(*unc_it));
            m_UncachedTempPaths.erase(unc_it);
        }
    }
    RemovePreviewTempPaths(to_remove);
}

size_t VFSPreviewCache::CachedItemsCount() const noexcept
{
    const std::lock_guard lock{m_CacheLock};
    return m_Cache.size();
}

uint64_t VFSPreviewCache::CachedBytes() const noexcept
{
    const std::lock_guard lock{m_CacheLock};
    return m_TotalCachedBytes;
}

std::optional<std::filesystem::path> VFSPreviewCache::LookupCached(const VFSHostPtr &_host,
                                                                   const std::string &_path,
                                                                   bool _is_dir,
                                                                   uint64_t _size,
                                                                   time_t _mtime_sec,
                                                                   long _mtime_nsec)
{
    if( !_host || m_MaxCachedItems == 0 )
        return std::nullopt;

    std::vector<std::filesystem::path> stale_to_remove;
    std::optional<std::filesystem::path> hit_path;
    {
        const std::lock_guard lock{m_CacheLock};
        for( auto it = m_Cache.begin(); it != m_Cache.end(); ) {
            const auto locked = it->host.lock();
            if( !locked ) {
                if( m_TotalCachedBytes >= it->disk_bytes )
                    m_TotalCachedBytes -= it->disk_bytes;
                else
                    m_TotalCachedBytes = 0;
                ScheduleRemovalLocked(std::move(it->local_path), stale_to_remove);
                it = m_Cache.erase(it);
                continue;
            }
            if( locked == _host && it->vfs_path == _path && it->is_dir == _is_dir ) {
                if( it->size == _size && it->mtime_sec == _mtime_sec && it->mtime_nsec == _mtime_nsec &&
                    ::access(it->local_path.c_str(), R_OK) == 0 ) {
                    m_Cache.splice(m_Cache.begin(), m_Cache, it);
                    hit_path = m_Cache.front().local_path;
                }
                else {
                    if( m_TotalCachedBytes >= it->disk_bytes )
                        m_TotalCachedBytes -= it->disk_bytes;
                    else
                        m_TotalCachedBytes = 0;
                    ScheduleRemovalLocked(std::move(it->local_path), stale_to_remove);
                    m_Cache.erase(it);
                }
                break;
            }
            ++it;
        }
    }

    RemovePreviewTempPaths(stale_to_remove);
    return hit_path;
}

void VFSPreviewCache::StoreCached(const VFSHostPtr &_host,
                                  const std::string &_path,
                                  bool _is_dir,
                                  uint64_t _size,
                                  time_t _mtime_sec,
                                  long _mtime_nsec,
                                  const std::filesystem::path &_local_path,
                                  uint64_t _disk_bytes)
{
    if( !_host || m_MaxCachedItems == 0 || _disk_bytes > m_MaxCachedBytes ) {
        std::vector<std::filesystem::path> pruned;
        if( !_local_path.empty() ) {
            const std::lock_guard lock{m_CacheLock};
            m_UncachedTempPaths.push_back(_local_path);
            constexpr size_t kMaxUnpinnedUncached = 4;
            size_t unpinned_count = 0;
            for( const auto &p : m_UncachedTempPaths ) {
                if( !IsPinnedLocked(p) )
                    ++unpinned_count;
            }
            for( auto it = m_UncachedTempPaths.begin();
                 it != m_UncachedTempPaths.end() && unpinned_count > kMaxUnpinnedUncached; ) {
                if( !IsPinnedLocked(*it) && *it != _local_path ) {
                    pruned.push_back(std::move(*it));
                    it = m_UncachedTempPaths.erase(it);
                    --unpinned_count;
                }
                else {
                    ++it;
                }
            }
        }
        RemovePreviewTempPaths(pruned);
        return;
    }

    std::vector<std::filesystem::path> evicted;
    {
        const std::lock_guard lock{m_CacheLock};
        for( auto it = m_Cache.begin(); it != m_Cache.end(); ) {
            const auto locked = it->host.lock();
            if( !locked || (locked == _host && it->vfs_path == _path) ) {
                if( m_TotalCachedBytes >= it->disk_bytes )
                    m_TotalCachedBytes -= it->disk_bytes;
                else
                    m_TotalCachedBytes = 0;
                ScheduleRemovalLocked(std::move(it->local_path), evicted);
                it = m_Cache.erase(it);
            }
            else {
                ++it;
            }
        }

        m_Cache.push_front(CacheEntry{
            .host = _host,
            .vfs_path = _path,
            .is_dir = _is_dir,
            .size = _size,
            .mtime_sec = _mtime_sec,
            .mtime_nsec = _mtime_nsec,
            .local_path = _local_path,
            .disk_bytes = _disk_bytes,
        });
        m_TotalCachedBytes += _disk_bytes;

        while( m_Cache.size() > 1 && (m_Cache.size() > m_MaxCachedItems || m_TotalCachedBytes > m_MaxCachedBytes) ) {
            // Find the least-recently-used entry that is not currently pinned by an active Quick Look viewer.
            auto victim = m_Cache.end();
            for( auto it = std::prev(m_Cache.end()); it != m_Cache.begin(); --it ) {
                if( !IsPinnedLocked(it->local_path) ) {
                    victim = it;
                    break;
                }
            }
            if( victim == m_Cache.end() )
                break; // All older entries are pinned by active previews; defer eviction until unpinned.

            if( m_TotalCachedBytes >= victim->disk_bytes )
                m_TotalCachedBytes -= victim->disk_bytes;
            else
                m_TotalCachedBytes = 0;
            evicted.push_back(std::move(victim->local_path));
            m_Cache.erase(victim);
        }
    }
    RemovePreviewTempPaths(evicted);
}

std::optional<std::filesystem::path>
VFSPreviewCache::FetchItem(const std::string &_path, VFSHost &_host, const std::function<bool()> &_cancel_checker)
{
    if( _cancel_checker && _cancel_checker() )
        return std::nullopt;

    const std::expected<VFSStat, Error> st = _host.Stat(_path, 0, _cancel_checker);
    if( !st )
        return std::nullopt;

    const VFSHostPtr host_ptr = _host.SharedPtr();
    const bool is_dir = st->mode_bits.dir;

    if( !is_dir ) {
        if( st->size > m_MaxSize )
            return std::nullopt;

        if( auto cached = LookupCached(host_ptr, _path, false, st->size, st->mtime.tv_sec, st->mtime.tv_nsec) )
            return cached;

        const std::optional<std::filesystem::path> copied_path =
            nc::vfs::easy::CopyFileToTempStorage(_path, _host, m_TempStorage, _cancel_checker, m_MaxSize);
        if( !copied_path )
            return std::nullopt;

        const uint64_t disk_bytes = ComputePreviewLocalDiskUsage(*copied_path);
        StoreCached(host_ptr, _path, false, st->size, st->mtime.tv_sec, st->mtime.tv_nsec, *copied_path, disk_bytes);
        return copied_path;
    }
    else {
        // Basic check that directory looks like a bundle.
        const std::filesystem::path fs_path(_path);
        if( !fs_path.has_extension() || fs_path.filename() == fs_path.extension() )
            return std::nullopt;

        if( auto cached = LookupCached(host_ptr, _path, true, st->size, st->mtime.tv_sec, st->mtime.tv_nsec) )
            return cached;

        const std::optional<std::filesystem::path> copied_path =
            nc::vfs::easy::CopyDirectoryToTempStorage(_path, _host, m_MaxSize, m_TempStorage, _cancel_checker);
        if( !copied_path )
            return std::nullopt;

        const uint64_t disk_bytes = ComputePreviewLocalDiskUsage(*copied_path);
        StoreCached(host_ptr, _path, true, st->size, st->mtime.tv_sec, st->mtime.tv_nsec, *copied_path, disk_bytes);
        return copied_path;
    }
}

} // namespace nc::viewer

@implementation NCViewerPreviewModeView {
    std::filesystem::path m_Path;
    const nc::viewer::Theme *m_Theme;
    QLPreviewView *m_Preview;
    NSTextField *m_StatusLabel;
    std::optional<nc::utility::ExtensionsLowercaseList> m_HazardousExtsList;
    bool m_AllHazardous;
    bool m_CurrentPreviewIsHazardous;
    std::atomic_bool m_Closed;
}

- (BOOL)acceptsFirstResponder
{
    return true;
}

- (instancetype)initWithFrame:(NSRect)_frame
                         path:(const std::filesystem::path &)_path
                        theme:(const nc::viewer::Theme &)_theme
{
    return [self initWithFrame:_frame path:_path theme:_theme hazardousExtensionsList:"pdf"];
}

- (instancetype)initWithFrame:(NSRect)_frame
                         path:(const std::filesystem::path &)_path
                        theme:(const nc::viewer::Theme &)_theme
      hazardousExtensionsList:(std::string_view)_hazardous_extensions_list
{
    self = [super initWithFrame:_frame];
    if( self ) {
        self.translatesAutoresizingMaskIntoConstraints = false;
        m_Path = _path;
        m_Theme = &_theme;
        m_AllHazardous = (_hazardous_extensions_list == "*");
        m_CurrentPreviewIsHazardous = false;
        m_Closed = false;

        if( !m_AllHazardous && !_hazardous_extensions_list.empty() )
            m_HazardousExtsList.emplace(_hazardous_extensions_list);

        [self ensurePreviewView];

        m_StatusLabel = [NSTextField labelWithString:@""];
        m_StatusLabel.translatesAutoresizingMaskIntoConstraints = false;
        m_StatusLabel.alignment = NSTextAlignmentCenter;
        m_StatusLabel.textColor = NSColor.secondaryLabelColor;
        m_StatusLabel.lineBreakMode = NSLineBreakByWordWrapping;
        m_StatusLabel.maximumNumberOfLines = 0;
        m_StatusLabel.hidden = true;
        [self addSubview:m_StatusLabel];
        [NSLayoutConstraint activateConstraints:@[
            [m_StatusLabel.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [m_StatusLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
            [m_StatusLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:24.],
            [m_StatusLabel.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-24.],
        ]];

        if( !m_Path.empty() ) {
            if( NSString *const ns_path = [NSString stringWithUTF8StdString:m_Path]; ns_path.length > 0 ) {
                m_Preview.previewItem = [NSURL fileURLWithPath:ns_path];
                m_CurrentPreviewIsHazardous = [self isHazardousPath:m_Path];
            }
        }
    }
    return self;
}

- (bool)isHazardousPath:(const std::filesystem::path &)_path
{
    if( _path.empty() )
        return false;
    if( m_AllHazardous )
        return true;
    if( !m_HazardousExtsList )
        return false;
    return m_HazardousExtsList->contains(nc::utility::PathManip::Extension(_path.native()));
}

- (void)ensurePreviewView
{
    if( m_Preview != nil )
        return;
    m_Preview = [[QLPreviewView alloc] initWithFrame:NSMakeRect(0, 0, self.bounds.size.width, self.bounds.size.height)];
    m_Preview.shouldCloseWithWindow = false;
    m_Preview.translatesAutoresizingMaskIntoConstraints = false;
    [self addFillingSubview:m_Preview];
    if( m_StatusLabel != nil )
        [self addSubview:m_StatusLabel positioned:NSWindowAbove relativeTo:m_Preview];
}

- (void)resetPreviewView
{
    if( m_Preview != nil ) {
        m_Preview.previewItem = nil;
        [m_Preview close];
        [m_Preview removeFromSuperview];
        m_Preview = nil;
    }
    m_CurrentPreviewIsHazardous = false;
}

- (void)closePreviewIfNeeded
{
    if( m_Closed.exchange(true) )
        return;
    m_CurrentPreviewIsHazardous = false;
    m_Preview.previewItem = nil;
    [m_Preview close];
}

- (void)releasePreviewForUnmount
{
    m_Path.clear();
    [self resetPreviewView];
    m_Closed.store(false);
    m_StatusLabel.hidden = true;
}

- (void)showStatusMessage:(NSString *)_message
{
    if( m_Closed )
        return;
    m_Path.clear();
    if( m_CurrentPreviewIsHazardous )
        [self resetPreviewView];
    else
        m_Preview.previewItem = nil;
    m_Preview.hidden = (_message.length > 0);
    m_StatusLabel.stringValue = _message ?: @"";
    m_StatusLabel.hidden = (_message.length == 0);
}

- (void)dealloc
{
    [self closePreviewIfNeeded];
}

- (void)viewDidMoveToSuperview
{
    [super viewDidMoveToSuperview];
    if( self.superview == nil )
        [self closePreviewIfNeeded];
}

- (void)attachToNewFilepath:(std::filesystem::path)_path
{
    if( m_Closed )
        return;
    // Recreate QLPreviewView when leaving a hazardous extension (e.g. pdf) to avoid Apple Quick Look crashes.
    if( m_CurrentPreviewIsHazardous )
        [self resetPreviewView];

    m_Path = std::move(_path);
    m_StatusLabel.hidden = true;
    m_StatusLabel.stringValue = @"";
    if( !m_Path.empty() ) {
        [self ensurePreviewView];
        m_Preview.hidden = false;
        m_Preview.previewItem = nil;
        if( NSString *const ns_path = [NSString stringWithUTF8StdString:m_Path]; ns_path.length > 0 ) {
            m_Preview.previewItem = [NSURL fileURLWithPath:ns_path];
            m_CurrentPreviewIsHazardous = [self isHazardousPath:m_Path];
        }
        else {
            m_CurrentPreviewIsHazardous = false;
        }
    }
    else if( m_Preview != nil ) {
        m_Preview.previewItem = nil;
        m_CurrentPreviewIsHazardous = false;
    }
}

- (void)addFillingSubview:(NSView *)_view
{
    [self addSubview:_view];
    const auto views = NSDictionaryOfVariableBindings(_view);
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"|-(==0)-[_view]-(==0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
    [self addConstraints:[NSLayoutConstraint constraintsWithVisualFormat:@"V:|-(==0)-[_view]-(==0)-|"
                                                                 options:0
                                                                 metrics:nil
                                                                   views:views]];
}

- (void)drawRect:(NSRect)_dirty_rect
{
    const auto context = NSGraphicsContext.currentContext.CGContext;
    CGContextSetFillColorWithColor(context, m_Theme->ViewerBackgroundColor().CGColor);
    CGContextFillRect(context, NSRectToCGRect(self.bounds));
}

- (void)themeHasChanged
{
    [self setNeedsDisplay:true];
}

@end
