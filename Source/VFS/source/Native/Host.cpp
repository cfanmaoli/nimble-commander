// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Host.h"
#include <sys/attr.h>
#include <sys/errno.h>
#include <sys/vnode.h>
#include <sys/stat.h>
#include <Base/algo.h>
#include <Utility/PathManip.h>
#include <Utility/FSEventsDirUpdate.h>
#include <Utility/FSEventsFileUpdate.h>
#include <Utility/NativeFSManager.h>
#include <RoutedIO/RoutedIO.h>
#include "DisplayNamesCache.h"
#include "File.h"
#include <VFS/Log.h>
#include "../ListingInput.h"
#include "Fetching.h"
#include "OpenDirectory.h"
#include <Base/DispatchGroup.h>
#include <Base/StackAllocator.h>
#include <Utility/ObjCpp.h>
#include <Utility/Tags.h>
#include <sys/mount.h>
#include <pstld/pstld.h>
#include <ankerl/unordered_dense.h>
#include <fmt/ranges.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <algorithm>
#include <deque>
#include <list>
#include <mutex>
#include <optional>
#include <thread>
#include <vector>

namespace nc::vfs {

struct NativeHost::UnmountBridge {
    std::mutex mutex;
    bool alive = true;
    nc::utility::FSEventsFileUpdate *file_update = nullptr;
};

struct NativeHost::DirectoryCache : std::enable_shared_from_this<NativeHost::DirectoryCache> {
    static constexpr size_t kDefaultMinEntries = 10'000;
    static constexpr size_t kMaxEntries = 8;
    static constexpr size_t kMaxTotalBytes = size_t{256} * 1024 * 1024;
    static constexpr size_t kWarnTrimBytes = size_t{64} * 1024 * 1024;
    static constexpr size_t kMaxDirtyNames = 256;
    static constexpr auto kTTL = std::chrono::minutes{30};

    struct Entry {
        std::string directory;
        unsigned long flags = 0;
        VFSListingPtr listing;
        uint64_t watch_ticket = nc::utility::FSEventsDirUpdate::no_ticket;
        std::chrono::steady_clock::time_point last_used;
        std::vector<std::string> dirty_names;
        bool invalidated = false;
        bool patching = false;
    };

    std::atomic<size_t> min_entries{kDefaultMinEntries};
    std::mutex mutex;
    std::list<Entry> entries; // MRU at front
    uint64_t invalidation_epoch = 0;
    dispatch_source_t memory_pressure_source = nullptr;
    dispatch_source_t expiry_timer_source = nullptr;

    struct PressureCtx {
        std::weak_ptr<DirectoryCache> cache;
        dispatch_source_t source = nullptr;
    };

    void StartMonitors()
    {
        const std::lock_guard<std::mutex> lock(mutex);
        if( memory_pressure_source == nullptr ) {
            memory_pressure_source =
                dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE,
                                       0,
                                       DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
                                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
            if( memory_pressure_source != nullptr ) {
                auto *ctx = new PressureCtx{.cache = shared_from_this(), .source = memory_pressure_source};
                dispatch_set_context(memory_pressure_source, ctx);
                dispatch_source_set_event_handler_f(memory_pressure_source, [](void *_p) {
                    auto *const ctx = static_cast<PressureCtx *>(_p);
                    if( auto self = ctx->cache.lock() ) {
                        const unsigned long flags = dispatch_source_get_data(ctx->source);
                        if( (flags & DISPATCH_MEMORYPRESSURE_CRITICAL) != 0 )
                            self->Clear();
                        else
                            self->TrimForWarning();
                    }
                });
                dispatch_source_set_cancel_handler_f(memory_pressure_source,
                                                     [](void *_p) { delete static_cast<PressureCtx *>(_p); });
                dispatch_resume(memory_pressure_source);
            }
        }
        if( expiry_timer_source == nullptr ) {
            auto *ctx = new std::weak_ptr<DirectoryCache>(shared_from_this());
            expiry_timer_source = dispatch_source_create(
                DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
            if( expiry_timer_source == nullptr ) {
                delete ctx;
            }
            else {
                constexpr uint64_t kIntervalNs = uint64_t{300} * NSEC_PER_SEC; // 5 min sweep
                constexpr uint64_t kLeewayNs = uint64_t{60} * NSEC_PER_SEC;
                dispatch_source_set_timer(
                    expiry_timer_source, dispatch_time(DISPATCH_TIME_NOW, kIntervalNs), kIntervalNs, kLeewayNs);
                dispatch_set_context(expiry_timer_source, ctx);
                dispatch_source_set_event_handler_f(expiry_timer_source, [](void *_p) {
                    if( auto self = static_cast<std::weak_ptr<DirectoryCache> *>(_p)->lock() )
                        self->EvictExpired();
                });
                dispatch_source_set_cancel_handler_f(
                    expiry_timer_source, [](void *_p) { delete static_cast<std::weak_ptr<DirectoryCache> *>(_p); });
                dispatch_resume(expiry_timer_source);
            }
        }
    }

    void StopMonitors()
    {
        dispatch_source_t pressure = nullptr;
        dispatch_source_t timer = nullptr;
        {
            const std::lock_guard<std::mutex> lock(mutex);
            pressure = memory_pressure_source;
            memory_pressure_source = nullptr;
            timer = expiry_timer_source;
            expiry_timer_source = nullptr;
        }
        if( pressure != nullptr ) {
            dispatch_source_cancel(pressure);
#if !OS_OBJECT_USE_OBJC
            dispatch_release(pressure);
#endif
        }
        if( timer != nullptr ) {
            dispatch_source_cancel(timer);
#if !OS_OBJECT_USE_OBJC
            dispatch_release(timer);
#endif
        }
    }

    uint64_t CurrentEpoch()
    {
        const std::lock_guard<std::mutex> lock(mutex);
        return invalidation_epoch;
    }

    void TrimForWarning()
    {
        std::vector<uint64_t> tickets;
        {
            const std::lock_guard<std::mutex> lock(mutex);
            size_t kept_bytes = 0;
            for( auto it = entries.begin(); it != entries.end(); ) {
                const size_t entry_bytes = it->listing ? it->listing->ApproximateMemoryFootprint() : 0;
                const bool keep =
                    !it->invalidated && it->listing != nullptr && (kept_bytes + entry_bytes <= kWarnTrimBytes);
                if( keep ) {
                    kept_bytes += entry_bytes;
                    ++it;
                }
                else if( it->patching ) {
                    ++it;
                }
                else {
                    if( it->watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                        tickets.push_back(it->watch_ticket);
                    it = entries.erase(it);
                }
            }
        }
        UnregisterTickets(tickets);
    }

    void EvictExpired()
    {
        const auto now = std::chrono::steady_clock::now();
        std::vector<uint64_t> tickets;
        {
            const std::lock_guard<std::mutex> lock(mutex);
            for( auto it = entries.begin(); it != entries.end(); ) {
                if( it->invalidated || !it->listing || (!it->patching && (now - it->last_used) > kTTL) ) {
                    if( it->watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                        tickets.push_back(it->watch_ticket);
                    it = entries.erase(it);
                }
                else {
                    ++it;
                }
            }
        }
        UnregisterTickets(tickets);
    }

    static unsigned long NormalizeFlags(const unsigned long _flags) noexcept
    {
        return _flags & ~static_cast<unsigned long>(VFSFlags::F_ForceRefresh);
    }

    static void UnregisterTickets(const std::vector<uint64_t> &_tickets) noexcept
    {
        auto &fs_events = nc::utility::FSEventsDirUpdate::Instance();
        for( const uint64_t ticket : _tickets )
            if( ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                fs_events.RemoveWatchPathWithTicket(ticket);
    }

    void Clear()
    {
        std::vector<uint64_t> tickets;
        {
            const std::lock_guard<std::mutex> lock(mutex);
            ++invalidation_epoch;
            tickets.reserve(entries.size());
            for( const auto &e : entries )
                if( e.watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                    tickets.push_back(e.watch_ticket);
            entries.clear();
        }
        UnregisterTickets(tickets);
    }

    void InvalidateDirectory(const std::string_view _directory)
    {
        const std::string dir = EnsureTrailingSlash(std::string(_directory));
        std::vector<uint64_t> tickets;
        {
            const std::lock_guard<std::mutex> lock(mutex);
            ++invalidation_epoch;
            for( auto it = entries.begin(); it != entries.end(); ) {
                if( it->directory == dir ) {
                    if( it->watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                        tickets.push_back(it->watch_ticket);
                    it = entries.erase(it);
                }
                else {
                    ++it;
                }
            }
        }
        UnregisterTickets(tickets);
    }

    void InvalidateVolume(const std::string_view _mount_path)
    {
        if( _mount_path.empty() )
            return;
        const std::string prefix = EnsureTrailingSlash(std::string(_mount_path));
        std::vector<uint64_t> tickets;
        {
            const std::lock_guard<std::mutex> lock(mutex);
            ++invalidation_epoch;
            for( auto it = entries.begin(); it != entries.end(); ) {
                if( it->directory.starts_with(prefix) ) {
                    if( it->watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                        tickets.push_back(it->watch_ticket);
                    it = entries.erase(it);
                }
                else {
                    ++it;
                }
            }
        }
        UnregisterTickets(tickets);
    }

    void NotifyPathMutated(const std::string_view _path)
    {
        std::string_view trimmed = _path;
        while( trimmed.size() > 1 && trimmed.back() == '/' )
            trimmed.remove_suffix(1);
        const size_t slash = trimmed.rfind('/');
        if( slash == std::string_view::npos )
            return;
        const std::string_view parent = trimmed.substr(0, slash + 1);
        const std::string_view name = trimmed.substr(slash + 1);
        if( name.empty() )
            return;
        std::vector<uint64_t> tickets;
        {
            const std::lock_guard<std::mutex> lock(mutex);
            ++invalidation_epoch;
            for( auto it = entries.begin(); it != entries.end(); ) {
                if( it->directory == parent && !it->invalidated ) {
                    it->dirty_names.emplace_back(name);
                    if( it->dirty_names.size() > kMaxDirtyNames ) {
                        if( it->watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                            tickets.push_back(it->watch_ticket);
                        it = entries.erase(it);
                        continue;
                    }
                }
                ++it;
            }
        }
        UnregisterTickets(tickets);
    }

    void Store(const std::string &_directory,
               const unsigned long _flags,
               VFSListingPtr _listing,
               const std::optional<uint64_t> _captured_epoch = std::nullopt)
    {
        if( !_listing || !_listing->IsUniform() || !_listing->HasCommonHost() || !_listing->HasCommonDirectory() )
            return;
        if( _listing->Count() < min_entries.load(std::memory_order_relaxed) )
            return;
        const size_t bytes = _listing->ApproximateMemoryFootprint();
        if( bytes > kMaxTotalBytes )
            return;

        const unsigned long norm_flags = NormalizeFlags(_flags);
        uint64_t start_epoch = 0;
        {
            const std::lock_guard<std::mutex> lock(mutex);
            if( _captured_epoch && invalidation_epoch != *_captured_epoch )
                return; // Mutation/invalidation occurred while enumerating this directory.
            start_epoch = _captured_epoch.value_or(invalidation_epoch);
            for( auto it = entries.begin(); it != entries.end(); ++it ) {
                if( it->directory == _directory && it->flags == norm_flags && !it->invalidated && !it->patching &&
                    it->listing == _listing ) {
                    it->last_used = std::chrono::steady_clock::now();
                    entries.splice(entries.begin(), entries, it);
                    return;
                }
            }
        }
        std::weak_ptr<DirectoryCache> weak_self = shared_from_this();
        const uint64_t ticket = nc::utility::FSEventsDirUpdate::Instance().AddWatchPath(
            _directory, [weak_self, dir = _directory, norm_flags](std::span<const std::string> _changed_names) {
                const auto self = weak_self.lock();
                if( !self )
                    return;
                std::vector<uint64_t> drop_tickets;
                {
                    const std::lock_guard<std::mutex> lock(self->mutex);
                    for( auto it = self->entries.begin(); it != self->entries.end(); ) {
                        if( it->directory != dir || it->flags != norm_flags || it->invalidated ) {
                            ++it;
                            continue;
                        }
                        if( _changed_names.empty() ) {
                            if( it->watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                                drop_tickets.push_back(it->watch_ticket);
                            it = self->entries.erase(it);
                            continue;
                        }
                        for( const auto &name : _changed_names )
                            it->dirty_names.push_back(name);
                        if( it->dirty_names.size() > kMaxDirtyNames ) {
                            if( it->watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                                drop_tickets.push_back(it->watch_ticket);
                            it = self->entries.erase(it);
                            continue;
                        }
                        ++it;
                    }
                }
                UnregisterTickets(drop_tickets);
            });
        if( ticket == nc::utility::FSEventsDirUpdate::no_ticket )
            return;

        std::vector<uint64_t> old_tickets;
        {
            const std::lock_guard<std::mutex> lock(mutex);
            if( invalidation_epoch != start_epoch ) {
                // Volume unmount or Clear() happened while AddWatchPath was running; drop this entry.
                old_tickets.push_back(ticket);
            }
            else {
                for( auto it = entries.begin(); it != entries.end(); ) {
                    if( (it->directory == _directory && it->flags == norm_flags) || it->invalidated ) {
                        if( it->watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                            old_tickets.push_back(it->watch_ticket);
                        it = entries.erase(it);
                    }
                    else {
                        ++it;
                    }
                }
                entries.push_front(Entry{
                    .directory = _directory,
                    .flags = norm_flags,
                    .listing = std::move(_listing),
                    .watch_ticket = ticket,
                    .last_used = std::chrono::steady_clock::now(),
                    .dirty_names = {},
                    .invalidated = false,
                    .patching = false,
                });

                auto total_bytes = [&] {
                    size_t sum = 0;
                    for( const auto &e : entries )
                        if( e.listing )
                            sum += e.listing->ApproximateMemoryFootprint();
                    return sum;
                };
                while( entries.size() > 1 && (entries.size() > kMaxEntries || total_bytes() > kMaxTotalBytes) ) {
                    if( entries.back().watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                        old_tickets.push_back(entries.back().watch_ticket);
                    entries.pop_back();
                }
            }
        }
        UnregisterTickets(old_tickets);
    }

    static bool TryFoldAsciiLower(const std::string_view _s, std::string &_out)
    {
        _out.clear();
        _out.reserve(_s.size());
        for( const char ch : _s ) {
            const auto c = static_cast<unsigned char>(ch);
            if( c >= 0x80 )
                return false;
            _out.push_back(static_cast<char>(c >= 'A' && c <= 'Z' ? (c - 'A' + 'a') : c));
        }
        return true;
    }

    static std::optional<std::string> ReadCanonicalEntryName(const std::string &_full_path)
    {
        struct attrlist al{};
        al.bitmapcount = ATTR_BIT_MAP_COUNT;
        al.commonattr = ATTR_CMN_NAME;
        alignas(4) char buf[sizeof(uint32_t) + sizeof(attrreference_t) + NAME_MAX + 1];
        if( ::getattrlist(_full_path.c_str(), &al, buf, sizeof(buf), FSOPT_NOFOLLOW) != 0 )
            return std::nullopt;
        uint32_t total_len = 0;
        std::memcpy(&total_len, buf, sizeof(total_len));
        if( total_len < sizeof(uint32_t) + sizeof(attrreference_t) || total_len > sizeof(buf) )
            return std::nullopt;
        attrreference_t ref{};
        std::memcpy(&ref, buf + sizeof(uint32_t), sizeof(ref));
        if( ref.attr_dataoffset < 0 || ref.attr_length == 0 )
            return std::nullopt;
        const size_t name_offset = sizeof(uint32_t) + static_cast<size_t>(ref.attr_dataoffset);
        if( name_offset >= total_len || name_offset + ref.attr_length > total_len )
            return std::nullopt;
        const char *const name_ptr = buf + name_offset;
        size_t len = ref.attr_length;
        if( name_ptr[len - 1] == '\0' )
            --len;
        if( len == 0 )
            return std::nullopt;
        return std::string(name_ptr, len);
    }

    VFSListingPtr TryGet(NativeHost &_host,
                         const std::string &_directory,
                         const unsigned long _flags,
                         const VFSCancelChecker &_cancel_checker)
    {
        const unsigned long norm_flags = NormalizeFlags(_flags);
        const auto now = std::chrono::steady_clock::now();
        std::vector<uint64_t> expired_tickets;
        VFSListingPtr base;
        std::vector<std::string> dirty;
        bool started_patching = false;
        {
            const std::lock_guard<std::mutex> lock(mutex);
            for( auto it = entries.begin(); it != entries.end(); ) {
                if( it->invalidated || !it->listing || (!it->patching && (now - it->last_used) > kTTL) ) {
                    if( it->watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                        expired_tickets.push_back(it->watch_ticket);
                    it = entries.erase(it);
                }
                else {
                    ++it;
                }
            }
            for( auto it = entries.begin(); it != entries.end(); ++it ) {
                if( it->directory == _directory && it->flags == norm_flags ) {
                    // Another thread is currently patching dirty names onto this entry: bypass the
                    // cache rather than returning the unpatched base listing.
                    if( it->patching )
                        break;
                    base = it->listing;
                    if( !it->dirty_names.empty() ) {
                        dirty.swap(it->dirty_names);
                        it->patching = true;
                        started_patching = true;
                    }
                    it->last_used = now;
                    entries.splice(entries.begin(), entries, it);
                    break;
                }
            }
        }
        UnregisterTickets(expired_tickets);

        bool patch_resolved = false;
        const auto finish_patching = at_scope_end([&] {
            if( !started_patching )
                return;
            std::vector<uint64_t> drop_tickets;
            {
                const std::lock_guard<std::mutex> lock(mutex);
                for( auto it = entries.begin(); it != entries.end(); ++it ) {
                    if( it->directory == _directory && it->flags == norm_flags && it->listing == base ) {
                        it->patching = false;
                        if( !patch_resolved ) {
                            if( it->watch_ticket != nc::utility::FSEventsDirUpdate::no_ticket )
                                drop_tickets.push_back(it->watch_ticket);
                            entries.erase(it);
                        }
                        break;
                    }
                }
            }
            UnregisterTickets(drop_tickets);
        });

        if( !base )
            return {};
        if( access(_directory.c_str(), R_OK | X_OK) != 0 ) {
            InvalidateDirectory(_directory);
            return {};
        }
        if( dirty.empty() )
            return base;

        std::ranges::sort(dirty);
        dirty.erase(std::ranges::unique(dirty).begin(), dirty.end());
        ankerl::unordered_dense::set<std::string_view> dirty_set;
        dirty_set.reserve(dirty.size());
        for( const auto &name : dirty )
            if( !name.empty() && name != "." && name != ".." )
                dirty_set.insert(name);
        if( dirty_set.empty() ) {
            patch_resolved = true;
            return base;
        }

        const bool case_sensitive = ::pathconf(_directory.c_str(), _PC_CASE_SENSITIVE) != 0;
        ankerl::unordered_dense::set<std::string> targets_to_fetch;
        targets_to_fetch.reserve(dirty_set.size());
        ankerl::unordered_dense::set<std::string> folded_ascii_targets;
        if( !case_sensitive )
            folded_ascii_targets.reserve(dirty_set.size());
        std::string tmp_lower;
        std::string full_path;
        for( const std::string_view name : dirty_set ) {
            if( !case_sensitive ) {
                if( TryFoldAsciiLower(name, tmp_lower) )
                    folded_ascii_targets.insert(tmp_lower);
                full_path.assign(_directory);
                full_path.append(name);
                if( auto canonical = ReadCanonicalEntryName(full_path) ) {
                    if( TryFoldAsciiLower(*canonical, tmp_lower) )
                        folded_ascii_targets.insert(tmp_lower);
                    targets_to_fetch.insert(std::move(*canonical));
                    continue;
                }
            }
            targets_to_fetch.emplace(name);
        }

        std::vector<VFSListingPtr> appended;
        appended.reserve(targets_to_fetch.size());
        ankerl::unordered_dense::map<uint64_t, std::vector<std::string>> fetched_by_inode;
        for( const std::string &target : targets_to_fetch ) {
            if( _cancel_checker && _cancel_checker() ) {
                InvalidateDirectory(_directory);
                return {};
            }
            full_path.assign(_directory);
            full_path.append(target);
            const auto fetched = _host.FetchSingleItemListing(full_path, norm_flags, _cancel_checker);
            if( fetched ) {
                if( !case_sensitive && (*fetched)->HasInode(0) )
                    fetched_by_inode[(*fetched)->Inode(0)].emplace_back((*fetched)->Filename(0));
                appended.emplace_back(*fetched);
            }
            else if( fetched.error().Domain() == Error::POSIX && fetched.error().Code() == ENOENT ) {
                // Entry no longer exists on disk; any matching entry in 'base' will be dropped below.
            }
            else {
                InvalidateDirectory(_directory);
                return {};
            }
        }

        std::vector<unsigned> removed;
        removed.reserve(dirty_set.size());
        for( unsigned i = 0, e = base->Count(); i != e; ++i ) {
            const std::string_view fn = base->Filename(i);
            bool match = dirty_set.contains(fn);
            if( !match && !case_sensitive ) {
                if( TryFoldAsciiLower(fn, tmp_lower) ) {
                    match = folded_ascii_targets.contains(tmp_lower);
                }
                else if( base->HasInode(i) ) {
                    if( const auto it = fetched_by_inode.find(base->Inode(i)); it != fetched_by_inode.end() ) {
                        const CFStringRef base_cf = base->FilenameCF(i);
                        for( const std::string &cand : it->second ) {
                            if( const base::CFString cand_cf(cand);
                                base_cf != nullptr && cand_cf &&
                                CFStringCompare(base_cf, *cand_cf, kCFCompareCaseInsensitive | kCFCompareNonliteral) ==
                                    kCFCompareEqualTo ) {
                                match = true;
                                break;
                            }
                        }
                    }
                }
            }
            if( match )
                removed.push_back(i);
        }

        if( removed.empty() && appended.empty() ) {
            patch_resolved = true;
            return base;
        }

        VFSListingPtr patched = VFSListing::ProducePatchedListing(*base, removed, appended);
        if( !patched ) {
            InvalidateDirectory(_directory);
            return {};
        }

        {
            const std::lock_guard<std::mutex> lock(mutex);
            for( auto &e : entries ) {
                if( e.directory == _directory && e.flags == norm_flags && !e.invalidated && e.listing == base ) {
                    e.listing = patched;
                    e.last_used = std::chrono::steady_clock::now();
                    e.patching = false;
                    break;
                }
            }
        }
        patch_resolved = true;
        return patched;
    }
};

const char *NativeHost::UniqueTag = "native";

class VFSNativeHostConfiguration
{
public:
    [[nodiscard]] static const char *Tag() { return VFSNativeHost::UniqueTag; }

    [[nodiscard]] static const char *Junction() { return ""; }

    bool operator==(const VFSNativeHostConfiguration & /*unused*/) const { return true; }
};

VFSMeta NativeHost::Meta()
{
    VFSMeta m;
    m.Tag = UniqueTag;
    m.SpawnWithConfig = []([[maybe_unused]] const VFSHostPtr &_parent,
                           [[maybe_unused]] const VFSConfiguration &_config,
                           [[maybe_unused]] VFSCancelChecker _cancel_checker) {
        assert(0); // unimplementable without external knoweledge
        return nullptr;
    };
    return m;
}

NativeHost::NativeHost(nc::utility::NativeFSManager &_native_fs_man,
                       nc::utility::FSEventsFileUpdate &_fsevents_file_update)
    : Host("", nullptr, UniqueTag), m_NativeFSManager(_native_fs_man), m_FSEventsFileUpdate(_fsevents_file_update),
      m_DirectoryCache(std::make_shared<DirectoryCache>()), m_UnmountBridge(std::make_shared<UnmountBridge>())
{
    AddFeatures(HostFeatures::FetchUsers | HostFeatures::FetchGroups | HostFeatures::SetOwnership |
                HostFeatures::SetFlags | HostFeatures::SetPermissions | HostFeatures::SetTimes);
    m_UnmountBridge->file_update = &_fsevents_file_update;
    m_DirectoryCache->StartMonitors();
    std::weak_ptr<DirectoryCache> weak_cache = m_DirectoryCache;
    std::shared_ptr<UnmountBridge> bridge = m_UnmountBridge;
    m_UnmountObserverTicket =
        m_NativeFSManager.AddWillUnmountObserver([weak_cache, bridge](const std::string &_mount_path) {
            if( auto cache = weak_cache.lock() )
                cache->InvalidateVolume(_mount_path);
            auto notify_file_update = [bridge, _mount_path] {
                const std::lock_guard<std::mutex> lock(bridge->mutex);
                if( bridge->alive && bridge->file_update != nullptr )
                    bridge->file_update->OnVolumeWillUnmount(_mount_path);
            };
            // OnVolumeWillUnmount requires the main queue; never hold bridge->mutex across a
            // cross-thread dispatch_sync(main) to avoid AB-BA deadlock with main-thread ~NativeHost().
            if( dispatch_is_main_queue() )
                notify_file_update();
            else
                dispatch_to_main_queue(std::move(notify_file_update));
        });
}

NativeHost::~NativeHost()
{
    if( m_UnmountBridge ) {
        const std::lock_guard<std::mutex> lock(m_UnmountBridge->mutex);
        m_UnmountBridge->alive = false;
        m_UnmountBridge->file_update = nullptr;
    }
    if( m_UnmountObserverTicket != 0 )
        m_NativeFSManager.RemoveWillUnmountObserver(m_UnmountObserverTicket);
    if( m_DirectoryCache ) {
        m_DirectoryCache->StopMonitors();
        m_DirectoryCache->Clear();
    }
}

void NativeHost::CacheDirectoryListing(std::string_view _path, const unsigned long _flags, VFSListingPtr _listing)
{
    if( !m_DirectoryCache || !_path.starts_with('/') )
        return;
    const std::string directory_path = EnsureTrailingSlash(std::string(_path));
    if( access(directory_path.c_str(), R_OK | X_OK) != 0 )
        return;
    m_DirectoryCache->Store(directory_path, _flags, std::move(_listing));
}

void NativeHost::SetDirectoryCacheMinEntries(const size_t _min_entries) noexcept
{
    if( m_DirectoryCache )
        m_DirectoryCache->min_entries.store(_min_entries, std::memory_order_relaxed);
}

void NativeHost::ClearDirectoryCache()
{
    if( m_DirectoryCache )
        m_DirectoryCache->Clear();
}

void NativeHost::InvalidateDirectoryCacheFor(const std::string_view _directory)
{
    if( m_DirectoryCache && !_directory.empty() )
        m_DirectoryCache->InvalidateVolume(_directory);
}

void NativeHost::NotifyPathMutated(const std::string_view _path)
{
    if( m_DirectoryCache )
        m_DirectoryCache->NotifyPathMutated(_path);
}

bool NativeHost::ShouldProduceThumbnails() const
{
    return true;
}

std::expected<VFSListingPtr, Error> NativeHost::FetchDirectoryListing(std::string_view _path,
                                                                      const unsigned long _flags,
                                                                      const VFSCancelChecker &_cancel_checker)
{
    return FetchDirectoryListingImpl(_path, _flags, _cancel_checker);
}

std::expected<void, Error> NativeHost::FetchDirectoryListingIncremental(std::string_view _path,
                                                                        const unsigned long _flags,
                                                                        const VFSCancelChecker &_cancel_checker,
                                                                        const DirectoryListingChunkHandler &_on_chunk)
{
    if( !_on_chunk )
        return std::unexpected(Error{Error::POSIX, EINVAL});
    const std::expected<VFSListingPtr, Error> result =
        FetchDirectoryListingImpl(_path, _flags, _cancel_checker, &_on_chunk);
    if( !result )
        return std::unexpected(result.error());
    return {};
}

std::expected<VFSListingPtr, Error> NativeHost::FetchDirectoryListingImpl(std::string_view _path,
                                                                          const unsigned long _flags,
                                                                          const VFSCancelChecker &_cancel_checker,
                                                                          const DirectoryListingChunkHandler *_on_chunk)
{
    Log::Trace("NativeHost::FetchDirectoryListingImpl() called with path='{}',_flags: {}", _path, _flags);
    const auto perf_begin = std::chrono::steady_clock::now();

    using namespace native;
    if( !_path.starts_with('/') )
        return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});

    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);
    const std::string directory_path = EnsureTrailingSlash(std::string(_path));

    if( (_flags & VFSFlags::F_ForceRefresh) != 0 ) {
        if( m_DirectoryCache )
            m_DirectoryCache->InvalidateDirectory(directory_path);
    }
    else if( m_DirectoryCache ) {
        if( VFSListingPtr cached = m_DirectoryCache->TryGet(*this, directory_path, _flags, _cancel_checker) ) {
            if( _cancel_checker && _cancel_checker() )
                return std::unexpected(Error{Error::POSIX, ECANCELED});
            if( std::getenv("NC_PERF_LOG") != nullptr ) {
                using namespace std::chrono;
                const auto ms =
                    static_cast<double>(duration_cast<microseconds>(steady_clock::now() - perf_begin).count()) / 1000.0;
                try {
                    const std::string line =
                        fmt::format("[perf] fetch.cache-hit n={} total={:.1f}ms dir={}", cached->Count(), ms, path);
                    std::fwrite(line.data(), 1, line.size(), stderr);
                    std::fputc('\n', stderr);
                } catch( ... ) {
                }
            }
            if( _on_chunk != nullptr ) {
                if( !(*_on_chunk)(std::move(cached)) )
                    return std::unexpected(Error{Error::POSIX, ECANCELED});
                return VFSListing::EmptyListing();
            }
            return cached;
        }
        if( _cancel_checker && _cancel_checker() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});
    }

    const uint64_t fetch_epoch = m_DirectoryCache ? m_DirectoryCache->CurrentEpoch() : 0;
    const auto need_to_add_dot_dot = !(_flags & VFSFlags::F_NoDotDot) && _path != "/";
    auto &io = routedio::RoutedIO::InterfaceForAccess(path.c_str(), R_OK);
    int fd = routedio::RoutedIO::Direct.open(path.c_str(), O_RDONLY | O_NONBLOCK | O_DIRECTORY | O_CLOEXEC);
    bool opened_via_helper = false;
    if( fd < 0 && (errno == EACCES || errno == EPERM) && io.isrouted() ) {
        fd = io.open(path.c_str(), O_RDONLY | O_NONBLOCK | O_DIRECTORY | O_CLOEXEC);
        if( fd >= 0 )
            opened_via_helper = true;
    }
    if( fd < 0 )
        return std::unexpected(Error{Error::POSIX, errno});
    const auto close_fd = at_scope_end([fd] { close(fd); });

    using nc::base::variable_container;
    const VFSHostPtr host_ptr = shared_from_this();
    const auto init_listing_source = [&](ListingInput &_src) {
        _src = ListingInput{};
        _src.hosts[0] = host_ptr;
        _src.directories[0] = directory_path;
        _src.inodes.reset(variable_container<>::type::dense);
        _src.atimes.reset(variable_container<>::type::dense);
        _src.mtimes.reset(variable_container<>::type::dense);
        _src.ctimes.reset(variable_container<>::type::dense);
        _src.btimes.reset(variable_container<>::type::dense);
        _src.add_times.reset(variable_container<>::type::sparse);
        _src.unix_flags.reset(variable_container<>::type::dense);
        _src.uids.reset(variable_container<>::type::dense);
        _src.gids.reset(variable_container<>::type::dense);
        _src.sizes.reset(variable_container<>::type::dense);
        _src.symlinks.reset(variable_container<>::type::sparse);
        _src.display_filenames.reset(variable_container<>::type::sparse);
        _src.filename_offsets.push_back(0);
    };
    ListingInput listing_source;
    init_listing_source(listing_source);

    // Both of these are only needed by the optional passes below - a million entries would
    // otherwise cost 8MB each just to be thrown away.
    const bool want_display_names = (_flags & VFSFlags::F_LoadDisplayNames) != 0;
    const bool want_ext_flags = want_display_names || ((_flags & VFSFlags::F_LoadTags) != 0);
    std::vector<uint64_t> ext_flags; // store EF_xxx here
    std::vector<dev_t> devs;         // store st_dev here, used by the display names pass
    constexpr size_t initial_prealloc_size = 64;
    size_t allocated_size = 0;
    size_t total_emitted_entries = 0;
    auto resize_dense = [&](size_t _sz) {
        if( _sz + 1 > listing_source.filename_offsets.capacity() )
            listing_source.filename_offsets.reserve(_sz + 1);
        if( _sz * 24 > listing_source.filename_arena.capacity() )
            listing_source.filename_arena.reserve(_sz * 24);
        listing_source.inodes.resize(_sz);
        listing_source.unix_types.resize(_sz);
        listing_source.atimes.resize(_sz);
        listing_source.mtimes.resize(_sz);
        listing_source.ctimes.resize(_sz);
        listing_source.btimes.resize(_sz);
        listing_source.unix_modes.resize(_sz);
        listing_source.unix_flags.resize(_sz);
        listing_source.uids.resize(_sz);
        listing_source.gids.resize(_sz);
        listing_source.sizes.resize(_sz);
        if( want_ext_flags )
            ext_flags.resize(_sz);
        if( want_display_names )
            devs.resize(_sz);
        allocated_size = _sz;
    };

    // Localized display names are expensive (~60us per entry: stat + LaunchServices + a Unicode
    // normalisation), so they are only worth it for small/medium listings. With the incremental
    // delivery the pass runs per chunk, which keeps the single-chunk (that is, small directory)
    // case identical to what it used to be.
    const auto apply_display_names = [&](const size_t _begin, const size_t _end) {
        if( (_flags & VFSFlags::F_LoadDisplayNames) == 0 || _begin == _end )
            return;
        static constexpr size_t max_items_for_display_names = 20'000;
        if( total_emitted_entries + _end > max_items_for_display_names ) {
            Log::Debug("Skipping the localized display names for '{}' - too many entries ({})",
                       directory_path,
                       total_emitted_entries + _end);
            return;
        }
        auto &dnc = DisplayNamesCache::Instance();
        std::string full_path;
        for( size_t n = _begin; n != _end; ++n ) {
            if( !S_ISDIR(listing_source.unix_modes[n]) )
                continue;
            const std::string_view filename = listing_source.FilenameAt(n);
            if( filename.empty() || filename == ".." )
                continue;
            full_path.assign(directory_path);
            full_path.append(filename);
            if( auto display_name = dnc.DisplayName(listing_source.inodes[n], devs[n], full_path) )
                listing_source.display_filenames.insert(n, std::string(*display_name));
        }
    };

    // A second pass over the enumerated entries: it resolves symlinks (readlink + stat of the
    // target) and reads the Finder tags. With the incremental delivery it runs per chunk, so that
    // every delivered listing carries complete per-item data.
    // Finder tags require openat() + fgetxattr() + close() for every entry carrying any extended
    // attribute (e.g. com.apple.quarantine / provenance, or every entry on volumes without
    // EF_NO_XATTRS), so cap bulk tag prefetching at 20,000 entries just like display names.
    const bool tags_reading_enabled = TagsFetchingAllowed(_flags, _path);
    static constexpr size_t max_items_for_tags = 20'000;
    std::mutex listing_source_tags_mut;     // guard access to 'listing_source.tags'
    std::mutex listing_source_symlinks_mut; // guard access to 'listing_source.symlinks'
    const auto run_epilogue = [&](const size_t _begin, const size_t _end) {
        if( _begin == _end )
            return;
        const bool chunk_tags_enabled = tags_reading_enabled && (total_emitted_entries + _end <= max_items_for_tags);
        if( tags_reading_enabled && !chunk_tags_enabled ) {
            Log::Debug(
                "Skipping Finder tags for '{}' - too many entries ({})", directory_path, total_emitted_entries + _end);
        }
        if( !chunk_tags_enabled ) {
            const auto types_begin = listing_source.unix_types.begin() + static_cast<ptrdiff_t>(_begin);
            const auto types_end = listing_source.unix_types.begin() + static_cast<ptrdiff_t>(_end);
            if( std::find(types_begin, types_end, static_cast<uint8_t>(DT_LNK)) == types_end )
                return;
        }

        const auto epilogue_pass = [&](const uint8_t &_unix_type) {
            // index of the item in the listing
            const size_t n = &_unix_type - listing_source.unix_types.data();
            const char *const filename_c = listing_source.FilenameCAt(n);
            const std::string_view filename = listing_source.FilenameAt(n);

            // If this entry is symbolic link - read the target path, stat it and put the target info into the listing.
            if( _unix_type == DT_LNK ) {
                const auto make_full_path = [&] {
                    std::string full;
                    full.reserve(directory_path.size() + filename.size());
                    full.append(directory_path);
                    full.append(filename);
                    return full;
                };
                // read an actual link path
                char linkpath[MAXPATHLEN];
                ssize_t sz = opened_via_helper ? io.readlink(make_full_path().c_str(), linkpath, sizeof(linkpath) - 1)
                                               : readlinkat(fd, filename_c, linkpath, sizeof(linkpath) - 1);
                if( !opened_via_helper && sz < 0 && (errno == EACCES || errno == EPERM) && io.isrouted() ) {
                    sz = io.readlink(make_full_path().c_str(), linkpath, sizeof(linkpath) - 1);
                }
                if( sz >= 0 ) {
                    linkpath[sz] = 0;
                    {
                        const std::lock_guard<std::mutex> lock(listing_source_symlinks_mut);
                        listing_source.symlinks.insert(n, linkpath);
                    }

                    // stat the target file
                    struct ::stat stat_buffer;
                    int stat_ret = opened_via_helper ? io.stat(make_full_path().c_str(), &stat_buffer)
                                                     : fstatat(fd, filename_c, &stat_buffer, 0);
                    if( !opened_via_helper && stat_ret != 0 && (errno == EACCES || errno == EPERM) && io.isrouted() ) {
                        stat_ret = io.stat(make_full_path().c_str(), &stat_buffer);
                    }
                    if( stat_ret == 0 ) {
                        listing_source.unix_modes[n] = stat_buffer.st_mode;
                        listing_source.unix_flags[n] =
                            MergeUnixFlags(listing_source.unix_flags[n], stat_buffer.st_flags);
                        listing_source.uids[n] = stat_buffer.st_uid;
                        listing_source.gids[n] = stat_buffer.st_gid;
                        listing_source.sizes[n] = S_ISDIR(stat_buffer.st_mode) ? -1 : stat_buffer.st_size;
                    }
                }
            }

            // Fetch FinderTags if they were requested AND
            // if an entry doesn't have an EF_NO_XATTRS flag (to do less unnecessary syscalls).
            if( chunk_tags_enabled && (ext_flags.empty() || !(ext_flags[n] & EF_NO_XATTRS)) ) {
                std::string full;
                full.reserve(directory_path.size() + filename.size());
                full.append(directory_path);
                full.append(filename);
                if( auto tags = utility::Tags::ReadTags(std::filesystem::path{full}); !tags.empty() ) {
                    Log::Debug("Extracted the tags of the file '{}': {}", filename, fmt::join(tags, ", "));

                    const std::lock_guard<std::mutex> lock(listing_source_tags_mut);
                    listing_source.tags.emplace(n, std::move(tags));
                }
            }
        };

        pstld::for_each_n(
            listing_source.unix_types.begin() + _begin, _end - _begin, [&epilogue_pass](const uint8_t &_unix_type) {
                try {
                    epilogue_pass(_unix_type);
                } catch( ... ) {
                    // PSTL gets very upset when the functor throws an exception, so
                    // swallow it silently instead of terminating.
                }
            });
    };

    // The incremental delivery: the first chunk is small enough to fill a screen, the following
    // ones are big - each one costs a listing build plus a patch on the panel side.
    // Each chunk moves out and resets 'listing_source' in place instead of accumulating the entire
    // directory in 'listing_source' alongside the panel's own listing.
    const bool streaming = _on_chunk != nullptr;
    constexpr size_t streaming_first_chunk = 4096;
    constexpr size_t streaming_chunk = size_t{64} * 1024;
    size_t chunk_size = streaming_first_chunk;
    size_t next_entry_index = 0;
    bool stream_cancelled = false;
    const auto flush_chunk = [&] {
        // An empty directory has no entries to trigger a regular chunk. Deliver an explicit empty
        // listing so the panel can leave the previous directory; for non-empty directories the
        // final empty tail is still skipped.
        if( !streaming || (next_entry_index == 0 && total_emitted_entries != 0) )
            return;
        const size_t chunk_count = next_entry_index;
        const size_t remaining_prealloc = allocated_size > chunk_count ? (allocated_size - chunk_count) : 0;
        if( chunk_count < allocated_size )
            resize_dense(chunk_count);
        apply_display_names(0, chunk_count);
        run_epilogue(0, chunk_count);
        total_emitted_entries += chunk_count;
        VFSListingPtr chunk = VFSListing::Build(std::move(listing_source));
        init_listing_source(listing_source);
        allocated_size = 0;
        next_entry_index = 0;
        chunk_size = streaming_chunk;
        if( !(*_on_chunk)(std::move(chunk)) )
            stream_cancelled = true;
        else if( remaining_prealloc > 0 )
            resize_dense(remaining_prealloc);
    };

    // allocate space for up to 64 items upfront
    resize_dense(initial_prealloc_size);

    auto fill = [&](size_t _n, const Fetching::CallbackParams &_params) {
        assert(_n < allocated_size);
        assert(_n == listing_source.ItemCount());
        listing_source.AppendArenaFilename(_params.filename);
        listing_source.inodes[_n] = _params.inode;
        listing_source.unix_types[_n] = IFTODT(_params.mode);
        listing_source.atimes[_n] = _params.acc_time;
        listing_source.mtimes[_n] = _params.mod_time;
        listing_source.ctimes[_n] = _params.chg_time;
        listing_source.btimes[_n] = _params.crt_time;
        if( _params.add_time >= 0 )
            listing_source.add_times.insert(_n, _params.add_time);
        listing_source.unix_modes[_n] = _params.mode;
        listing_source.unix_flags[_n] = _params.flags;
        listing_source.uids[_n] = _params.uid;
        listing_source.gids[_n] = _params.gid;
        listing_source.sizes[_n] = _params.size;

        if( want_ext_flags )
            ext_flags[_n] = _params.ext_flags;
        if( want_display_names )
            devs[_n] = _params.dev;
    };

    const auto cb_param = [&](const Fetching::CallbackParams &_params) {
        if( stream_cancelled )
            return;
        fill(next_entry_index++, _params);
        // Deliver what has been read so far once the chunk is big enough - this is what puts the
        // first screenful on the screen while the rest of the directory is still being enumerated.
        if( streaming && next_entry_index >= chunk_size )
            flush_chunk();
    };

    if( need_to_add_dot_dot ) {
        Fetching::ReadSingleEntryAttributesByPath(io, path, [&](const Fetching::CallbackParams &_params) {
            Fetching::CallbackParams dotdot = _params;
            dotdot.filename = "..";
            cb_param(dotdot);
        });
    }

    const auto cb_fetch = [&](size_t _fetched_now) {
        // Stop as soon as the navigation is superseded. Cancellation is checked between
        // getattrlistbulk batches (and between stat() calls in Admin Mode), so a million-entry
        // directory stops within one batch instead of enumerating to the end.
        if( stream_cancelled || (_cancel_checker && _cancel_checker()) )
            return false;
        // check if final entries count is more than previous approximate
        if( next_entry_index + _fetched_now > allocated_size )
            resize_dense(next_entry_index + _fetched_now);
        return true;
    };

    // Use fast getattrlistbulk() everywhere: directly when the directory is accessible, or via
    // batched helper RPC when opened through the privileged helper / lacking direct search access.
    // Fall back to streaming parallel ReadDirAttributesStat() if getattrlistbulk() is unsupported
    // on the volume or by an older helper.
    const size_t entries_before_enum = next_entry_index;
    const bool prefer_helper_bulk = opened_via_helper || (io.isrouted() && access(path.c_str(), R_OK | X_OK) != 0);
    int ret = Fetching::ReadDirAttributesBulk(io, fd, cb_fetch, cb_param, 0, prefer_helper_bulk);
    const bool fallback_eligible = ret == ENOTSUP || ret == EOPNOTSUPP || ret == ENOSYS ||
                                   (prefer_helper_bulk && ret == EINVAL) ||
                                   ((ret == EACCES || ret == EPERM) && io.isrouted());
    if( fallback_eligible && total_emitted_entries == 0 && next_entry_index == entries_before_enum ) {
        lseek(fd, 0, SEEK_SET);
        ret = Fetching::ReadDirAttributesStat(fd, directory_path.c_str(), cb_fetch, cb_param, _cancel_checker);
    }
    if( ret != 0 )
        return std::unexpected(Error{Error::POSIX, ret});

    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});

    // check if final entries count is less than approximate
    if( next_entry_index < allocated_size )
        resize_dense(next_entry_index);

    const auto perf_enumerated = std::chrono::steady_clock::now();

    if( stream_cancelled )
        return std::unexpected(Error{Error::POSIX, ECANCELED});
    if( streaming ) {
        // Every chunk has already been completed and delivered - only the tail is left.
        flush_chunk();
        if( stream_cancelled )
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        // Everything has been delivered chunk by chunk - there is nothing left to build.
        return VFSListing::EmptyListing();
    }

    // No chunking: run the optional passes exactly once over the whole range.
    apply_display_names(0, next_entry_index);
    run_epilogue(0, next_entry_index);
    const auto perf_epilogue = std::chrono::steady_clock::now();

    // And, finally, compose the listing source into a compact immutable listing object.
    VFSListingPtr listing = VFSListing::Build(std::move(listing_source));
    if( !opened_via_helper && m_DirectoryCache )
        m_DirectoryCache->Store(directory_path, _flags, listing, fetch_epoch);

    if( std::getenv("NC_PERF_LOG") != nullptr ) {
        using namespace std::chrono;
        const auto perf_end = steady_clock::now();
        const auto ms = [](auto _from, auto _to) {
            return static_cast<double>(duration_cast<microseconds>(_to - _from).count()) / 1000.0;
        };
        try {
            const std::string line =
                fmt::format("[perf] fetch n={} enum={:.1f}ms epilogue={:.1f}ms build={:.1f}ms total={:.1f}ms dir={}",
                            next_entry_index,
                            ms(perf_begin, perf_enumerated),
                            ms(perf_enumerated, perf_epilogue),
                            ms(perf_epilogue, perf_end),
                            ms(perf_begin, perf_end),
                            path);
            std::fwrite(line.data(), 1, line.size(), stderr);
            std::fputc('\n', stderr);
        } catch( ... ) {
        }
    }
    return listing;
}

std::expected<VFSListingPtr, Error> NativeHost::FetchSingleItemListing(std::string_view _path,
                                                                       unsigned long _flags,
                                                                       const VFSCancelChecker &_cancel_checker)
{
    Log::Trace("NativeHost::FetchSingleItemListing() called with path='{}',_flags: {}", _path, _flags);

    using namespace native;
    if( !_path.starts_with('/') )
        return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});

    std::array<char, 512> mem_buffer;
    std::pmr::monotonic_buffer_resource mem_resource(mem_buffer.data(), mem_buffer.size());
    const std::pmr::string path(utility::PathManip::WithoutTrailingSlashes(_path), &mem_resource);
    if( path.empty() )
        return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});

    const std::string_view directory = utility::PathManip::Parent(path);
    if( directory.empty() )
        return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});

    const std::string_view filename = utility::PathManip::Filename(path);
    if( filename.empty() )
        return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});

    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});

    auto &io = routedio::RoutedIO::InterfaceForAccess(path.c_str(), R_OK);

    using nc::base::variable_container;
    uint64_t ext_flags = 0;
    ListingInput listing_source;
    listing_source.hosts[0] = shared_from_this();
    listing_source.directories[0] = directory;
    listing_source.inodes.reset(variable_container<>::type::common);
    listing_source.atimes.reset(variable_container<>::type::common);
    listing_source.mtimes.reset(variable_container<>::type::common);
    listing_source.ctimes.reset(variable_container<>::type::common);
    listing_source.btimes.reset(variable_container<>::type::common);
    listing_source.add_times.reset(variable_container<>::type::sparse);
    listing_source.unix_flags.reset(variable_container<>::type::common);
    listing_source.uids.reset(variable_container<>::type::common);
    listing_source.gids.reset(variable_container<>::type::common);
    listing_source.sizes.reset(variable_container<>::type::common);
    listing_source.symlinks.reset(variable_container<>::type::sparse);
    listing_source.display_filenames.reset(variable_container<>::type::sparse);

    listing_source.unix_modes.resize(1);
    listing_source.unix_types.resize(1);
    listing_source.filenames.emplace_back(filename);

    const auto cb_param = [&](const Fetching::CallbackParams &_params) {
        listing_source.inodes[0] = _params.inode;
        listing_source.unix_types[0] = IFTODT(_params.mode);
        listing_source.atimes[0] = _params.acc_time;
        listing_source.mtimes[0] = _params.mod_time;
        listing_source.ctimes[0] = _params.chg_time;
        listing_source.btimes[0] = _params.crt_time;
        listing_source.unix_modes[0] = _params.mode;
        listing_source.unix_flags[0] = _params.flags;
        listing_source.uids[0] = _params.uid;
        listing_source.gids[0] = _params.gid;
        listing_source.sizes[0] = _params.size;
        if( _params.add_time >= 0 )
            listing_source.add_times.insert(0, _params.add_time);

        if( _flags & VFSFlags::F_LoadDisplayNames )
            if( S_ISDIR(listing_source.unix_modes[0]) && !listing_source.filenames[0].empty() &&
                listing_source.filenames[0] != ".." ) {
                static auto &dnc = DisplayNamesCache::Instance();
                if( std::optional<std::string_view> display_name = dnc.DisplayName(_params.inode, _params.dev, path) )
                    listing_source.display_filenames.insert(0, std::string(*display_name));
            }

        ext_flags = _params.ext_flags;
    };

    const int ret = Fetching::ReadSingleEntryAttributesByPath(io, _path, cb_param);
    if( ret != 0 )
        return std::unexpected(Error{Error::POSIX, ret});

    // a little more work with symlink, if any
    if( listing_source.unix_types[0] == DT_LNK ) {
        // read an actual link path
        char linkpath[MAXPATHLEN];
        const ssize_t sz = io.readlink(path.c_str(), linkpath, sizeof(linkpath) - 1);
        if( sz != -1 ) {
            linkpath[sz] = 0;
            listing_source.symlinks.insert(0, linkpath);
        }

        // stat the target file
        struct stat stat_buffer;
        const auto stat_ret = io.stat(path.c_str(), &stat_buffer);
        if( stat_ret == 0 ) {
            listing_source.unix_modes[0] = stat_buffer.st_mode;
            listing_source.unix_flags[0] = MergeUnixFlags(listing_source.unix_flags[0], stat_buffer.st_flags);
            listing_source.uids[0] = stat_buffer.st_uid;
            listing_source.gids[0] = stat_buffer.st_gid;
            listing_source.sizes[0] = stat_buffer.st_size;
        }
    }

    // Fetch FinderTags if they were requested AND if an entry doesn't have an EF_NO_XATTRS flag (to do less unnecessary
    // syscalls).
    const bool tags_reading_enabled = TagsFetchingAllowed(_flags, _path);
    if( tags_reading_enabled && !(ext_flags & EF_NO_XATTRS) ) {
        // TODO: is it worth routing the I/O here? guess not atm
        if( auto tags = utility::Tags::ReadTags(std::filesystem::path{path.c_str()}); !tags.empty() )
            listing_source.tags.emplace(0, std::move(tags));
    }

    return VFSListing::Build(std::move(listing_source));
}

std::expected<std::shared_ptr<VFSFile>, Error> NativeHost::CreateFile(std::string_view _path,
                                                                      const VFSCancelChecker &_cancel_checker)
{
    auto file = std::make_shared<native::File>(_path, SharedPtr());
    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});
    return file;
}

static std::expected<void, Error> CalculateDirectoriesSizesHelper(std::string &_path,
                                                                  std::atomic_bool &_iscancelling,
                                                                  const VFSCancelChecker &_checker,
                                                                  dispatch_queue &_stat_queue,
                                                                  std::atomic_uint64_t &_size_stock)
{
    if( _checker && _checker() ) {
        _iscancelling = true;
        return std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});
    }

    auto &io = routedio::RoutedIO::InterfaceForAccess(_path.c_str(), R_OK);

    const auto dirp = io.opendir(_path.c_str());
    if( dirp == nullptr )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});
    const size_t base_len = _path.size();
    const auto cleanup_dir = at_scope_end([&] {
        io.closedir(dirp);
        _path.resize(base_len);
    });

    if( _path.empty() || _path.back() != '/' )
        _path.push_back('/');
    const size_t prefix_len = _path.size();

    dirent *entp = nullptr;
    while( (entp = io.readdir(dirp)) != nullptr ) {
        if( _checker && _checker() ) {
            _iscancelling = true;
            return {};
        }

        if( entp->d_ino == 0 )
            continue;
        if( entp->d_namlen == 1 && entp->d_name[0] == '.' )
            continue;
        if( entp->d_namlen == 2 && entp->d_name[0] == '.' && entp->d_name[1] == '.' )
            continue;

        _path.resize(prefix_len);
        _path.append(entp->d_name, entp->d_namlen);
        if( entp->d_type == DT_DIR ) {
            std::ignore = CalculateDirectoriesSizesHelper(_path, _iscancelling, _checker, _stat_queue, _size_stock);
            if( _iscancelling )
                return {};
        }
        else if( entp->d_type == DT_REG || entp->d_type == DT_LNK ) {
            std::string full_path = _path;
            _stat_queue.async([&, full_path = std::move(full_path)] {
                if( _iscancelling )
                    return;

                struct stat st{};
                if( io.lstat(full_path.c_str(), &st) == 0 )
                    _size_stock += static_cast<uint64_t>(std::max<off_t>(st.st_size, 0));
            });
        }
        else if( entp->d_type == DT_UNKNOWN ) {
            struct stat st{};
            if( io.lstat(_path.c_str(), &st) == 0 ) {
                if( S_ISDIR(st.st_mode) ) {
                    std::ignore =
                        CalculateDirectoriesSizesHelper(_path, _iscancelling, _checker, _stat_queue, _size_stock);
                    if( _iscancelling )
                        return {};
                }
                else if( S_ISREG(st.st_mode) || S_ISLNK(st.st_mode) ) {
                    _size_stock += static_cast<uint64_t>(std::max<off_t>(st.st_size, 0));
                }
            }
        }
    }

    return {};
}

static int OpenDirectoryLongPath(std::string_view _path) noexcept
{
    std::string path_str(_path);
    int fd = ::open(path_str.c_str(), O_RDONLY | O_NONBLOCK | O_DIRECTORY | O_CLOEXEC);
    if( fd >= 0 || errno != ENAMETOOLONG || _path.empty() || _path[0] != '/' )
        return fd;

    // Walk components with openat() so paths longer than PATH_MAX still open cleanly.
    int cur = ::open("/", O_RDONLY | O_NONBLOCK | O_DIRECTORY | O_CLOEXEC);
    if( cur < 0 )
        return -1;
    size_t pos = 1;
    while( pos < _path.size() ) {
        while( pos < _path.size() && _path[pos] == '/' )
            ++pos;
        if( pos >= _path.size() )
            break;
        size_t next_slash = _path.find('/', pos);
        if( next_slash == std::string_view::npos )
            next_slash = _path.size();
        const std::string comp(_path.substr(pos, next_slash - pos));
        const int next_fd = ::openat(cur, comp.c_str(), O_RDONLY | O_NONBLOCK | O_DIRECTORY | O_CLOEXEC);
        const int saved_errno = (next_fd < 0) ? errno : 0;
        ::close(cur);
        if( next_fd < 0 ) {
            errno = saved_errno;
            return -1;
        }
        cur = next_fd;
        pos = next_slash + 1;
    }
    return cur;
}

static std::optional<std::expected<uint64_t, Error>>
TryCalculateDirectorySizeBulkParallel(std::string_view _path, const VFSCancelChecker &_cancel_checker)
{
    std::string root_dir(_path);
    const int root_fd = OpenDirectoryLongPath(root_dir);
    if( root_fd < 0 ) {
        if( (errno == EACCES || errno == EPERM) && routedio::RoutedIO::Instance().Enabled() )
            return std::nullopt;
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});
    }

    attrlist al{};
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_ERROR | ATTR_CMN_OBJTYPE | ATTR_CMN_FILEID;
    al.fileattr = ATTR_FILE_LINKCOUNT | ATTR_FILE_DATALENGTH;
    constexpr uint64_t bulk_opts = FSOPT_NOFOLLOW;
    constexpr size_t kBulkBufSize = size_t{256} * 1024;

    std::atomic_bool cancelled{false};
    std::atomic_uint64_t total_size{0};

    // Deduplicate hardlinks (nlink > 1) within the same traversal using (st_dev, file_id).
    struct HardlinkKey {
        dev_t dev = 0;
        uint64_t file_id = 0;
        bool operator==(const HardlinkKey &) const noexcept = default;
    };
    struct HardlinkHash {
        using is_avalanching = void;
        size_t operator()(const HardlinkKey &_k) const noexcept
        {
            const uint64_t h1 = ankerl::unordered_dense::hash<uint64_t>{}(static_cast<uint64_t>(_k.dev));
            const uint64_t h2 = ankerl::unordered_dense::hash<uint64_t>{}(_k.file_id);
            return static_cast<size_t>(h1 ^ (h2 * 0x9e3779b97f4a7c15ULL));
        }
    };
    std::mutex hardlink_mutex;
    ankerl::unordered_dense::set<HardlinkKey, HardlinkHash> seen_hardlinks;
    auto should_count_hardlink = [&](dev_t _dev, uint64_t _file_id) -> bool {
        if( _file_id == 0 )
            return true;
        const std::lock_guard lock{hardlink_mutex};
        return seen_hardlinks.emplace(HardlinkKey{.dev = _dev, .file_id = _file_id}).second;
    };

    auto is_bulk_fallback_errno = [](int _err) noexcept {
        return _err == ENOTSUP || _err == EOPNOTSUPP || _err == ENOSYS || _err == EINVAL || _err == EACCES ||
               _err == EPERM;
    };

    auto scan_opened_dir = [&](int _dir_fd,
                               const std::string &_dir_path,
                               std::vector<char> &_buf,
                               std::vector<std::string> &_subdirs) -> int {
        struct stat dir_st{};
        const dev_t dir_dev = (::fstat(_dir_fd, &dir_st) == 0) ? dir_st.st_dev : 0;

        std::string prefix = _dir_path;
        if( prefix.empty() || prefix.back() != '/' )
            prefix.push_back('/');

        uint64_t local_size = 0;
        bool first_batch = true;
        const char *const buf_end = _buf.data() + _buf.size();
        while( true ) {
            if( cancelled.load(std::memory_order_relaxed) || (_cancel_checker && _cancel_checker()) ) {
                cancelled.store(true, std::memory_order_relaxed);
                break;
            }
            const int count = ::getattrlistbulk(_dir_fd, &al, _buf.data(), _buf.size(), bulk_opts);
            if( count < 0 ) {
                const int err = errno;
                if( err == EINTR )
                    continue;
                if( first_batch && is_bulk_fallback_errno(err) )
                    return err;
                break;
            }
            first_batch = false;
            if( count == 0 )
                break;

            const char *entry_start = _buf.data();
            for( int i = 0; i < count; ++i ) {
                if( entry_start + sizeof(uint32_t) > buf_end )
                    break;
                uint32_t length = 0;
                std::memcpy(&length, entry_start, sizeof(length));
                if( length < sizeof(uint32_t) + sizeof(attribute_set_t) || entry_start + length > buf_end )
                    break;
                const char *const entry_end = entry_start + length;
                const char *field = entry_start + sizeof(length);
                entry_start = entry_end;

                attribute_set_t returned{};
                std::memcpy(&returned, field, sizeof(returned));
                field += sizeof(returned);

                if( (returned.commonattr & ATTR_CMN_ERROR) != 0 )
                    continue;

                const char *name = nullptr;
                if( (returned.commonattr & ATTR_CMN_NAME) != 0 ) {
                    if( field + sizeof(attrreference_t) > entry_end )
                        continue;
                    attrreference_t ref{};
                    std::memcpy(&ref, field, sizeof(ref));
                    const char *const cand = field + ref.attr_dataoffset;
                    if( ref.attr_dataoffset < 0 || ref.attr_length == 0 || cand < field ||
                        cand + ref.attr_length > entry_end || cand[ref.attr_length - 1] != '\0' )
                        continue;
                    name = cand;
                    field += sizeof(ref);
                }
                else {
                    continue;
                }

                if( name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0')) )
                    continue;

                fsobj_type_t obj_type = VNON;
                if( (returned.commonattr & ATTR_CMN_OBJTYPE) != 0 ) {
                    if( field + sizeof(obj_type) > entry_end )
                        continue;
                    std::memcpy(&obj_type, field, sizeof(obj_type));
                    field += sizeof(obj_type);
                }

                uint64_t file_id = 0;
                if( (returned.commonattr & ATTR_CMN_FILEID) != 0 ) {
                    if( field + sizeof(file_id) > entry_end )
                        continue;
                    std::memcpy(&file_id, field, sizeof(file_id));
                    field += sizeof(file_id);
                }

                uint32_t link_count = 1;
                if( (returned.fileattr & ATTR_FILE_LINKCOUNT) != 0 ) {
                    if( field + sizeof(link_count) > entry_end )
                        continue;
                    std::memcpy(&link_count, field, sizeof(link_count));
                    field += sizeof(link_count);
                }

                off_t data_len = -1;
                bool has_data_len = false;
                if( (returned.fileattr & ATTR_FILE_DATALENGTH) != 0 ) {
                    if( field + sizeof(data_len) > entry_end )
                        continue;
                    std::memcpy(&data_len, field, sizeof(data_len));
                    field += sizeof(data_len);
                    has_data_len = true;
                }

                if( obj_type == VDIR ) {
                    std::string sub = prefix;
                    sub.append(name);
                    _subdirs.emplace_back(std::move(sub));
                }
                else if( obj_type == VREG || obj_type == VLNK ) {
                    if( has_data_len && data_len >= 0 ) {
                        if( obj_type == VREG && link_count > 1 && !should_count_hardlink(dir_dev, file_id) )
                            continue;
                        local_size += static_cast<uint64_t>(data_len);
                    }
                    else {
                        struct stat st{};
                        if( ::fstatat(_dir_fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 ) {
                            if( S_ISREG(st.st_mode) && st.st_nlink > 1 && !should_count_hardlink(st.st_dev, st.st_ino) )
                                continue;
                            local_size += static_cast<uint64_t>(std::max<off_t>(st.st_size, 0));
                        }
                    }
                }
                else if( obj_type == VNON ) {
                    struct stat st{};
                    if( ::fstatat(_dir_fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 ) {
                        if( S_ISDIR(st.st_mode) ) {
                            std::string sub = prefix;
                            sub.append(name);
                            _subdirs.emplace_back(std::move(sub));
                        }
                        else if( S_ISREG(st.st_mode) || S_ISLNK(st.st_mode) ) {
                            if( S_ISREG(st.st_mode) && st.st_nlink > 1 && !should_count_hardlink(st.st_dev, st.st_ino) )
                                continue;
                            local_size += static_cast<uint64_t>(std::max<off_t>(st.st_size, 0));
                        }
                    }
                }
            }
        }
        if( local_size > 0 )
            total_size.fetch_add(local_size, std::memory_order_relaxed);
        return 0;
    };

    std::vector<char> root_buf(kBulkBufSize);
    std::vector<std::string> initial_subdirs;
    const int probe_err = scan_opened_dir(root_fd, root_dir, root_buf, initial_subdirs);
    ::close(root_fd);
    if( probe_err != 0 )
        return std::nullopt; // Fall back to RoutedIO / opendir+lstat helper
    if( cancelled.load(std::memory_order_relaxed) || (_cancel_checker && _cancel_checker()) )
        return std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});
    if( initial_subdirs.empty() )
        return total_size.load(std::memory_order_relaxed);

    auto fallback_scan_subtree = [&](std::string _sub_path) {
        dispatch_queue stat_queue("VFSNativeHost.CalculateDirectoriesSizes.SubFallback");
        std::atomic_uint64_t sub_size{0};
        std::ignore = CalculateDirectoriesSizesHelper(_sub_path, cancelled, _cancel_checker, stat_queue, sub_size);
        stat_queue.sync([] {});
        if( const uint64_t sz = sub_size.load(std::memory_order_relaxed); sz > 0 )
            total_size.fetch_add(sz, std::memory_order_relaxed);
    };

    std::mutex queue_mutex;
    std::condition_variable queue_cv;
    std::deque<std::string> dir_queue(std::make_move_iterator(initial_subdirs.begin()),
                                      std::make_move_iterator(initial_subdirs.end()));
    size_t active_workers = 0;

    const unsigned worker_count = std::min<unsigned>(8u, std::max(1u, std::thread::hardware_concurrency()));

    auto worker_fn = [&] {
        std::vector<char> buf(kBulkBufSize);
        std::vector<std::string> subdirs;
        while( true ) {
            std::string next_dir;
            {
                std::unique_lock lock{queue_mutex};
                queue_cv.wait(lock, [&] {
                    return cancelled.load(std::memory_order_relaxed) || !dir_queue.empty() || active_workers == 0;
                });
                if( cancelled.load(std::memory_order_relaxed) || dir_queue.empty() ) {
                    lock.unlock();
                    queue_cv.notify_all();
                    return;
                }
                // LIFO pop keeps traversal depth-first so dir_queue memory stays O(depth * fanout)
                next_dir = std::move(dir_queue.back());
                dir_queue.pop_back();
                ++active_workers;
            }

            subdirs.clear();
            int fd = -1;
            int open_err = 0;
            do {
                fd = OpenDirectoryLongPath(next_dir);
                open_err = (fd < 0) ? errno : 0;
            } while( fd < 0 && open_err == EINTR );
            if( fd >= 0 ) {
                const int sub_err = scan_opened_dir(fd, next_dir, buf, subdirs);
                ::close(fd);
                if( sub_err != 0 && !cancelled.load(std::memory_order_relaxed) )
                    fallback_scan_subtree(next_dir);
            }
            else if( open_err == EMFILE || open_err == ENFILE ||
                     ((open_err == EACCES || open_err == EPERM) && routedio::RoutedIO::Instance().Enabled()) ) {
                fallback_scan_subtree(next_dir);
            }

            {
                const std::lock_guard lock{queue_mutex};
                if( !cancelled.load(std::memory_order_relaxed) && !subdirs.empty() ) {
                    for( auto &sub : subdirs )
                        dir_queue.emplace_back(std::move(sub));
                }
                --active_workers;
            }
            if( cancelled.load(std::memory_order_relaxed) || subdirs.size() > 1 )
                queue_cv.notify_all();
            else if( subdirs.size() == 1 )
                queue_cv.notify_one();
            else {
                const std::lock_guard lock{queue_mutex};
                if( dir_queue.empty() && active_workers == 0 )
                    queue_cv.notify_all();
            }
        }
    };

    std::vector<std::thread> threads;
    if( worker_count > 1 ) {
        threads.reserve(worker_count - 1);
        for( unsigned i = 1; i < worker_count; ++i )
            threads.emplace_back(worker_fn);
    }
    worker_fn();
    for( auto &t : threads )
        t.join();

    if( cancelled.load(std::memory_order_relaxed) || (_cancel_checker && _cancel_checker()) )
        return std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});
    return total_size.load(std::memory_order_relaxed);
}

std::expected<uint64_t, Error> NativeHost::CalculateDirectorySize(std::string_view _path,
                                                                  const VFSCancelChecker &_cancel_checker)
{
    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});

    if( !_path.starts_with('/') )
        return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});

    if( auto fast_res = TryCalculateDirectorySizeBulkParallel(_path, _cancel_checker) )
        return *fast_res;

    std::atomic_bool iscancelling{false};
    std::string path(_path);
    path.reserve(_path.size() + 256);

    dispatch_queue stat_queue("VFSNativeHost.CalculateDirectoriesSizes");

    std::atomic_uint64_t size{0};
    const std::expected<void, Error> result =
        CalculateDirectoriesSizesHelper(path, iscancelling, _cancel_checker, stat_queue, size);
    stat_queue.sync([] {});
    if( !result )
        return std::unexpected(result.error());
    if( iscancelling || (_cancel_checker && _cancel_checker()) )
        return std::unexpected(nc::Error{nc::Error::POSIX, ECANCELED});

    return size.load();
}

bool NativeHost::IsDirectoryChangeObservationAvailable(std::string_view _path)
{
    if( _path.empty() )
        return false;

    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);
    return access(path.c_str(), R_OK) == 0; // should use _not_ routed I/O here!
}

HostDirObservationTicket NativeHost::ObserveDirectoryChanges(std::string_view _path, std::function<void()> _handler)
{
    auto &inst = nc::utility::FSEventsDirUpdate::Instance();
    const uint64_t t = inst.AddWatchPath(_path, std::move(_handler));
    return t ? HostDirObservationTicket(t, shared_from_this()) : HostDirObservationTicket();
}

HostDirObservationTicket NativeHost::ObserveDirectoryChangesWithPaths(std::string_view _path,
                                                                      DirectoryChangePathsHandler _handler)
{
    auto &inst = nc::utility::FSEventsDirUpdate::Instance();
    const uint64_t t = inst.AddWatchPath(_path, std::move(_handler));
    return t ? HostDirObservationTicket(t, shared_from_this()) : HostDirObservationTicket();
}

void NativeHost::StopDirChangeObserving(unsigned long _ticket)
{
    auto &inst = nc::utility::FSEventsDirUpdate::Instance();
    inst.RemoveWatchPathWithTicket(_ticket);
}

FileObservationToken NativeHost::ObserveFileChanges(const std::string_view _path, std::function<void()> _handler)
{
    const auto token = m_FSEventsFileUpdate.AddWatchPath(_path, std::move(_handler));
    return {token, SharedPtr()};
}

void NativeHost::StopObservingFileChanges(unsigned long _token)
{
    assert(_token != utility::FSEventsFileUpdate::empty_token);
    m_FSEventsFileUpdate.RemoveWatchPathWithToken(_token);
}

std::expected<VFSStat, Error>
NativeHost::Stat(std::string_view _path, unsigned long _flags, [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);

    auto &io = routedio::RoutedIO::InterfaceForAccess(path.c_str(), R_OK);

    struct stat st;
    const int ret = (_flags & VFSFlags::F_NoFollow) ? io.lstat(path.c_str(), &st) : io.stat(path.c_str(), &st);
    if( ret != 0 ) {
        return std::unexpected(Error{Error::POSIX, errno});
    }

    VFSStat vfs_stat;
    VFSStat::FromSysStat(st, vfs_stat);
    return vfs_stat;
}

std::expected<void, Error>
NativeHost::IterateDirectoryListing(std::string_view _path,
                                    const std::function<bool(const VFSDirEnt &_dirent)> &_handler)
{
    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);

    auto &io = routedio::RoutedIO::InterfaceForAccess(path.c_str(), R_OK);

    DIR *dirp = io.opendir(path.c_str());
    if( dirp == nullptr )
        return std::unexpected(Error{Error::POSIX, errno});
    const auto close_dirp = at_scope_end([&] { io.closedir(dirp); });

    dirent *entp = nullptr;
    while( (entp = io.readdir(dirp)) != nullptr ) {
        if( (entp->d_namlen == 1 && entp->d_name[0] == '.') ||
            (entp->d_namlen == 2 && entp->d_name[0] == '.' && entp->d_name[1] == '.') )
            continue;

        VFSDirEnt vfs_dirent;
        vfs_dirent.type = static_cast<VFSDirEnt::Type>(entp->d_type);
        vfs_dirent.name = std::string_view{entp->d_name, entp->d_namlen};

        if( !_handler(vfs_dirent) )
            break;
    }

    return {};
}

std::expected<VFSStatFS, Error> NativeHost::StatFS(std::string_view _path,
                                                   [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);

    struct statfs info;
    if( statfs(path.c_str(), &info) < 0 )
        return std::unexpected(Error{Error::POSIX, errno});

    const auto volume = m_NativeFSManager.VolumeFromMountPoint(info.f_mntonname);
    if( !volume )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    m_NativeFSManager.UpdateSpaceInformation(volume);

    VFSStatFS stat;
    stat.volume_name = volume->verbose.name;
    stat.total_bytes = volume->basic.total_bytes;
    stat.free_bytes = volume->basic.free_bytes;
    stat.avail_bytes = volume->basic.available_bytes;
    return stat;
}

std::expected<void, Error> NativeHost::Unlink(std::string_view _path,
                                              [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);
    auto &io = routedio::RoutedIO::Default;

    if( io.unlink(path.c_str()) != 0 )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});

    if( m_DirectoryCache )
        m_DirectoryCache->NotifyPathMutated(_path);
    return {};
}

bool NativeHost::IsWritable() const
{
    return true; // dummy now
}

std::expected<void, Error>
NativeHost::CreateDirectory(std::string_view _path, int _mode, [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);
    auto &io = routedio::RoutedIO::Default;
    const int ret = io.mkdir(path.c_str(), mode_t(_mode));
    if( ret == 0 ) {
        if( m_DirectoryCache )
            m_DirectoryCache->NotifyPathMutated(_path);
        return {};
    }

    return std::unexpected(nc::Error{nc::Error::POSIX, errno});
}

std::expected<void, Error> NativeHost::RemoveDirectory(std::string_view _path,
                                                       [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);
    auto &io = routedio::RoutedIO::Default;
    const int ret = io.rmdir(path.c_str());
    if( ret == 0 ) {
        if( m_DirectoryCache ) {
            m_DirectoryCache->InvalidateDirectory(_path);
            m_DirectoryCache->NotifyPathMutated(_path);
        }
        return {};
    }

    return std::unexpected(nc::Error{nc::Error::POSIX, errno});
}

std::expected<std::string, Error> NativeHost::ReadSymlink(std::string_view _path,
                                                          [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);

    auto &io = routedio::RoutedIO::Default;
    char buffer[8192];
    const ssize_t sz = io.readlink(path.c_str(), buffer, sizeof(buffer));
    if( sz < 0 )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});

    if( sz >= static_cast<long>(sizeof(buffer)) )
        return std::unexpected(nc::Error{nc::Error::POSIX, ENOMEM});

    return std::string(buffer, sz);
}

std::expected<void, Error> NativeHost::CreateSymlink(std::string_view _symlink_path,
                                                     std::string_view _symlink_value,
                                                     [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    StackAllocator alloc;
    const std::pmr::string symlink_path(_symlink_path, &alloc);
    const std::pmr::string symlink_value(_symlink_value, &alloc);

    auto &io = routedio::RoutedIO::Default;
    const int result = io.symlink(symlink_value.c_str(), symlink_path.c_str());
    if( result != 0 )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});

    if( m_DirectoryCache )
        m_DirectoryCache->NotifyPathMutated(_symlink_path);
    return {};
}

std::expected<void, Error> NativeHost::SetTimes(const std::string_view _path,
                                                const std::optional<time_t> _birth_time,
                                                const std::optional<time_t> _mod_time,
                                                const std::optional<time_t> _chg_time,
                                                const std::optional<time_t> _acc_time,
                                                [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    if( _path.empty() )
        return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});

    if( !_birth_time && !_mod_time && !_chg_time && !_acc_time )
        return {};

    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);

    auto &io = routedio::RoutedIO::Default;
    if( _birth_time && io.chbtime(path.c_str(), *_birth_time) != 0 )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});
    if( _mod_time && io.chmtime(path.c_str(), *_mod_time) != 0 )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});
    if( _chg_time && io.chctime(path.c_str(), *_chg_time) != 0 )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});
    if( _acc_time && io.chatime(path.c_str(), *_acc_time) != 0 )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});

    if( m_DirectoryCache )
        m_DirectoryCache->NotifyPathMutated(_path);
    return {};
}

std::expected<void, Error> NativeHost::Rename(std::string_view _old_path,
                                              std::string_view _new_path,
                                              [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    StackAllocator alloc;
    const std::pmr::string old_path(_old_path, &alloc);
    const std::pmr::string new_path(_new_path, &alloc);

    auto &io = routedio::RoutedIO::Default;
    const int ret = io.rename(old_path.c_str(), new_path.c_str());
    if( ret == 0 ) {
        if( m_DirectoryCache ) {
            m_DirectoryCache->InvalidateDirectory(_old_path);
            m_DirectoryCache->NotifyPathMutated(_old_path);
            m_DirectoryCache->NotifyPathMutated(_new_path);
        }
        return {};
    }

    return std::unexpected(nc::Error{nc::Error::POSIX, errno});
}

bool NativeHost::IsNativeFS() const noexcept
{
    return true;
}

VFSConfiguration NativeHost::Configuration() const
{
    static const auto aa = VFSNativeHostConfiguration();
    return aa;
}

std::expected<void, nc::Error> NativeHost::Trash(std::string_view _path,
                                                 [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    if( _path.empty() )
        return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});

    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);

    auto &io = routedio::RoutedIO::Default;
    const auto ret = io.trash(path.c_str());
    if( ret != 0 )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});

    if( m_DirectoryCache ) {
        m_DirectoryCache->InvalidateDirectory(_path);
        m_DirectoryCache->NotifyPathMutated(_path);
    }
    return {};
}

std::expected<void, Error> NativeHost::SetPermissions(std::string_view _path,
                                                      uint16_t _mode,
                                                      [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    if( _path.empty() )
        return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});

    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);

    auto &io = routedio::RoutedIO::Default;
    const auto ret = io.lchmod(path.c_str(), _mode);
    if( ret != 0 )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});

    if( m_DirectoryCache )
        m_DirectoryCache->NotifyPathMutated(_path);
    return {};
}

std::expected<void, Error> NativeHost::SetFlags(std::string_view _path,
                                                uint32_t _flags,
                                                uint64_t _vfs_options,
                                                [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    if( _path.empty() )
        return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});

    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);

    auto &io = routedio::RoutedIO::Default;
    const bool no_follow = _vfs_options & Flags::F_NoFollow;
    const auto ret = no_follow ? io.lchflags(path.c_str(), _flags) : io.chflags(path.c_str(), _flags);
    if( ret != 0 )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});

    if( m_DirectoryCache )
        m_DirectoryCache->NotifyPathMutated(_path);
    return {};
}

std::expected<void, Error> NativeHost::SetOwnership(std::string_view _path,
                                                    unsigned _uid,
                                                    unsigned _gid,
                                                    [[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    if( _path.empty() )
        return std::unexpected(nc::Error{nc::Error::POSIX, EINVAL});

    StackAllocator alloc;
    const std::pmr::string path(_path, &alloc);

    auto &io = routedio::RoutedIO::Default;
    const auto ret = io.lchown(path.c_str(), _uid, _gid);
    if( ret != 0 )
        return std::unexpected(nc::Error{nc::Error::POSIX, errno});

    if( m_DirectoryCache )
        m_DirectoryCache->NotifyPathMutated(_path);
    return {};
}

std::expected<std::vector<VFSUser>, Error>
NativeHost::FetchUsers([[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    return native::FetchUsers();
}

std::expected<std::vector<VFSGroup>, Error>
NativeHost::FetchGroups([[maybe_unused]] const VFSCancelChecker &_cancel_checker)
{
    return native::FetchGroups();
}

bool NativeHost::IsCaseSensitiveAtPath(std::string_view _dir) const
{
    if( _dir.empty() || _dir[0] != '/' )
        return true;
    if( const auto fs_info = m_NativeFSManager.VolumeFromPath(_dir) )
        return fs_info->format.case_sensitive;
    return true;
}

nc::utility::NativeFSManager &NativeHost::NativeFSManager() const noexcept
{
    return m_NativeFSManager;
}

uint32_t NativeHost::MergeUnixFlags(uint32_t _symlink_flags, uint32_t _target_flags) noexcept
{
    const uint32_t hidden_flag = _symlink_flags & UF_HIDDEN;
    return _target_flags | hidden_flag;
}

bool NativeHost::TagsFetchingAllowed(unsigned long _fetch_flags, std::string_view _path) const
{
    if( !(_fetch_flags & Flags::F_LoadTags) )
        return false; // was not originally requested - nothing to think about.

    // Disallow fetching tags on remote volumes - use a fast No-I/O approximation to check that.
    const std::shared_ptr<const utility::NativeFileSystemInfo> fast_fs_info =
        m_NativeFSManager.VolumeFromPathFast(_path);
    if( !fast_fs_info )
        return false; // Something is truly fishy going on with the path - let's be on the safe side.

    // If the FS is local => it is not network => allow it.
    return fast_fs_info->mount_flags.local;
}

std::shared_ptr<const NativeHost> NativeHost::SharedPtr() const
{
    return std::static_pointer_cast<const NativeHost>(Host::SharedPtr());
}

std::shared_ptr<NativeHost> NativeHost::SharedPtr()
{
    return std::static_pointer_cast<NativeHost>(Host::SharedPtr());
}

} // namespace nc::vfs
