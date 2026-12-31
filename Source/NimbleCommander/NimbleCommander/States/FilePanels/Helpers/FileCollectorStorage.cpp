// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#include "FileCollectorStorage.h"
#include <Base/UUID.h>
#include <Base/UnorderedUtil.h>
#include <Config/Json.h>
#include <algorithm>
#include <ankerl/unordered_dense.h>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <fcntl.h>
#include <fstream>
#include <limits>
#include <optional>
#include <sstream>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <utility>

namespace nc::panel {

namespace {

constexpr int64_t kCurrentSchemaVersion = 1;
constexpr size_t kPrettyPrintMaxItems = 1000;
constexpr std::string_view kKeyVersion = "version";
constexpr std::string_view kKeyActiveId = "active_id";
constexpr std::string_view kKeyCollections = "collections";
constexpr std::string_view kKeyId = "id";
constexpr std::string_view kKeyTitle = "title";
constexpr std::string_view kKeyItems = "items";
constexpr std::string_view kKeyPath = "path";
constexpr std::string_view kKeyIsDir = "is_dir";
constexpr std::string_view kKeySize = "size";
constexpr std::string_view kKeyAddedAt = "added_at";

using StringSet = ankerl::unordered_dense::set<std::string, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>;
using StringViewSet =
    ankerl::unordered_dense::set<std::string_view, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>;
template <class Value>
using StringViewMap =
    ankerl::unordered_dense::map<std::string_view, Value, nc::UnorderedStringHashEqual, nc::UnorderedStringHashEqual>;

constexpr size_t kInvalidIndex = std::numeric_limits<size_t>::max();

int64_t NowUnixSeconds() noexcept
{
    return std::chrono::duration_cast<std::chrono::seconds>(std::chrono::system_clock::now().time_since_epoch())
        .count();
}

std::string MakeUniqueId()
{
    return nc::base::UUID::Generate().ToString();
}

std::string TrimTitle(std::string _title)
{
    if( _title.find('\0') != std::string::npos )
        return {};
    const auto first = _title.find_first_not_of(" \t\r\n");
    if( first == std::string::npos )
        return {};
    const auto last = _title.find_last_not_of(" \t\r\n");
    return _title.substr(first, last - first + 1);
}

std::string SanitizeDefaultTitle(std::string _title)
{
    std::string trimmed = TrimTitle(std::move(_title));
    return trimmed.empty() ? std::string{"Default"} : trimmed;
}

bool IsMissingStatus(const CollectedItemStatus _status) noexcept
{
    return _status == CollectedItemStatus::Missing || _status == CollectedItemStatus::Unmounted;
}

size_t CountMissingItems(const std::vector<CollectedItem> &_items) noexcept
{
    return static_cast<size_t>(
        std::ranges::count_if(_items, [](const CollectedItem &_item) { return IsMissingStatus(_item.status); }));
}

void RecomputeMissingCount(CollectionTab &_tab) noexcept
{
    _tab.missing_count = CountMissingItems(_tab.items);
}

bool IsMountPointMissingForVolumesPath(std::string_view _path)
{
    constexpr std::string_view kVolumesPrefix = "/Volumes/";
    if( !_path.starts_with(kVolumesPrefix) )
        return false;
    const std::string_view rest = _path.substr(kVolumesPrefix.size());
    const size_t slash = rest.find('/');
    const std::string_view vol_name = (slash == std::string_view::npos) ? rest : rest.substr(0, slash);
    if( vol_name.empty() )
        return false;
    std::string mount_root;
    mount_root.reserve(kVolumesPrefix.size() + vol_name.size());
    mount_root.append(kVolumesPrefix);
    mount_root.append(vol_name);
    struct stat st{};
    if( ::lstat(mount_root.c_str(), &st) != 0 )
        return errno == ENOENT || errno == ENOTDIR;
    return false;
}

bool WriteAll(int _fd, std::string_view _data) noexcept
{
    const char *ptr = _data.data();
    size_t remaining = _data.size();
    while( remaining > 0 ) {
        const ssize_t written = ::write(_fd, ptr, remaining);
        if( written < 0 ) {
            if( errno == EINTR )
                continue;
            return false;
        }
        ptr += written;
        remaining -= static_cast<size_t>(written);
    }
    return true;
}

bool WriteAtomicallyToPath(const std::filesystem::path &_storage_path, const std::string &_json)
{
    if( _storage_path.empty() )
        return true;
    if( _json.empty() )
        return false;

    std::filesystem::path target_path = _storage_path;
    {
        struct stat lst{};
        if( ::lstat(_storage_path.c_str(), &lst) == 0 ) {
            if( S_ISLNK(lst.st_mode) ) {
                std::error_code sym_ec;
                const auto resolved = std::filesystem::canonical(_storage_path, sym_ec);
                if( sym_ec || resolved.empty() )
                    return false;
                struct stat target_st{};
                if( ::stat(resolved.c_str(), &target_st) != 0 || !S_ISREG(target_st.st_mode) )
                    return false;
                target_path = resolved;
            }
            else if( !S_ISREG(lst.st_mode) ) {
                return false;
            }
        }
        else if( errno != ENOENT ) {
            return false;
        }
    }

    std::error_code ec;
    if( const auto parent = target_path.parent_path(); !parent.empty() )
        std::filesystem::create_directories(parent, ec);

    static std::atomic_uint64_t g_TmpSeq{0};
    int fd = -1;
    std::filesystem::path tmp_path;
    for( int attempt = 0; attempt < 8; ++attempt ) {
        const std::string tmp_name =
            target_path.filename().string() + ".tmp." + std::to_string(::getpid()) + "." + std::to_string(++g_TmpSeq);
        tmp_path = target_path.parent_path() / tmp_name;
        fd = ::open(tmp_path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
        if( fd >= 0 || errno != EEXIST )
            break;
    }
    if( fd < 0 )
        return false;

    const bool ok = WriteAll(fd, _json) && (::fsync(fd) == 0);
    const int close_rc = ::close(fd);
    if( !ok || close_rc != 0 ) {
        ::unlink(tmp_path.c_str());
        return false;
    }

    if( ::rename(tmp_path.c_str(), target_path.c_str()) != 0 ) {
        ::unlink(tmp_path.c_str());
        return false;
    }
    return true;
}

std::string SerializeSnapshot(const std::vector<std::shared_ptr<const CollectionTab>> &_collections,
                              const std::string &_active_id)
{
    size_t total_items = 0;
    for( const auto &tab : _collections )
        total_items += tab->items.size();

    nc::config::Value root(nc::config::kObjectType);
    root.AddMember(kKeyVersion, nc::config::Value(kCurrentSchemaVersion));
    root.AddMember(kKeyActiveId, nc::config::Value(_active_id));

    nc::config::Value cols_val(nc::config::kArrayType);
    cols_val.Reserve(_collections.size());
    for( const auto &tab : _collections ) {
        nc::config::Value col_obj(nc::config::kObjectType);
        col_obj.AddMember(kKeyId, nc::config::Value(tab->id));
        col_obj.AddMember(kKeyTitle, nc::config::Value(tab->title));

        nc::config::Value items_val(nc::config::kArrayType);
        items_val.Reserve(tab->items.size());
        for( const auto &item : tab->items ) {
            nc::config::Value item_obj(nc::config::kObjectType);
            item_obj.AddMember(kKeyPath, nc::config::Value(item.path));
            item_obj.AddMember(kKeyIsDir, nc::config::Value(item.is_dir));
            item_obj.AddMember(kKeySize, nc::config::Value(item.size));
            item_obj.AddMember(kKeyAddedAt, nc::config::Value(item.added_at));
            items_val.PushBack(std::move(item_obj));
        }
        col_obj.AddMember(kKeyItems, std::move(items_val));
        cols_val.PushBack(std::move(col_obj));
    }
    root.AddMember(kKeyCollections, std::move(cols_val));
    return nc::config::SerializeJSON(root, total_items <= kPrettyPrintMaxItems);
}

} // namespace

struct FileCollectorStorage::PersistState {
    struct StatusObserver {
        uint64_t id = 0;
        std::function<void(bool)> callback;
    };

    std::filesystem::path storage_path;
    std::mutex lock;
    std::condition_variable cv;
    bool dirty = false;
    bool in_flight = false;
    bool write_failed = false;
    bool shutting_down = false;
    size_t active_workers = 0;
    std::thread::id in_flight_thread_id;
    std::vector<std::thread::id> active_worker_ids;
    std::atomic_bool write_failed_atomic{false};
    uint64_t next_observer_id = 1;
    std::vector<StatusObserver> status_observers;
    CollectionsVec pending_collections;
    std::string pending_active_id;

    bool DrainPersistLoop(std::optional<std::pair<CollectionsVec, std::string>> _initial = std::nullopt)
    {
        struct InFlightGuard {
            PersistState &state;
            bool active = true;
            ~InFlightGuard()
            {
                if( active ) {
                    std::lock_guard persist_lock{state.lock};
                    state.write_failed = true;
                    state.write_failed_atomic.store(true, std::memory_order_release);
                    state.in_flight = false;
                    state.in_flight_thread_id = std::thread::id{};
                    state.cv.notify_all();
                }
            }
        } in_flight_guard{*this};

        bool last_ok = true;
        while( true ) {
            CollectionsVec cols;
            std::string active_id;
            if( _initial ) {
                cols = std::move(_initial->first);
                active_id = std::move(_initial->second);
                _initial.reset();
            }
            else {
                std::lock_guard persist_lock{lock};
                if( !dirty ) {
                    in_flight = false;
                    in_flight_thread_id = std::thread::id{};
                    in_flight_guard.active = false;
                    cv.notify_all();
                    return last_ok;
                }
                cols = std::move(pending_collections);
                active_id = std::move(pending_active_id);
                pending_collections.clear();
                pending_active_id.clear();
                dirty = false;
            }

            const std::string json = SerializeSnapshot(cols, active_id);
            const bool ok = WriteAtomicallyToPath(storage_path, json);
            last_ok = ok;

            const bool now_failed = !ok;
            std::vector<std::function<void(bool)>> callbacks;
            bool notify = false;
            {
                std::lock_guard persist_lock{lock};
                const bool prev_failed = write_failed;
                write_failed = now_failed;
                write_failed_atomic.store(now_failed, std::memory_order_release);
                if( now_failed != prev_failed && !shutting_down ) {
                    notify = true;
                    callbacks.reserve(status_observers.size());
                    for( const auto &obs : status_observers )
                        callbacks.push_back(obs.callback);
                }
            }

            if( notify ) {
                for( const auto &cb : callbacks )
                    cb(now_failed);
            }
        }
    }
};

FileCollectorStorage::PersistenceStatusTicket::PersistenceStatusTicket(std::weak_ptr<PersistState> _state,
                                                                       uint64_t _id) noexcept
    : m_State(std::move(_state)), m_Id(_id)
{
}

FileCollectorStorage::PersistenceStatusTicket::PersistenceStatusTicket(PersistenceStatusTicket &&_rhs) noexcept
    : m_State(std::move(_rhs.m_State)), m_Id(std::exchange(_rhs.m_Id, 0))
{
}

FileCollectorStorage::PersistenceStatusTicket::~PersistenceStatusTicket()
{
    Reset();
}

FileCollectorStorage::PersistenceStatusTicket &
FileCollectorStorage::PersistenceStatusTicket::operator=(PersistenceStatusTicket &&_rhs) noexcept
{
    if( this != &_rhs ) {
        Reset();
        m_State = std::move(_rhs.m_State);
        m_Id = std::exchange(_rhs.m_Id, 0);
    }
    return *this;
}

FileCollectorStorage::PersistenceStatusTicket::operator bool() const noexcept
{
    return m_Id != 0 && !m_State.expired();
}

void FileCollectorStorage::PersistenceStatusTicket::Reset() noexcept
{
    if( m_Id == 0 )
        return;
    std::function<void(bool)> removed_cb;
    if( const auto state = m_State.lock() ) {
        std::lock_guard persist_lock{state->lock};
        const auto it = std::ranges::find_if(
            state->status_observers, [id = m_Id](const PersistState::StatusObserver &_obs) { return _obs.id == id; });
        if( it != state->status_observers.end() ) {
            removed_cb.swap(it->callback);
            state->status_observers.erase(it);
        }
    }
    m_State.reset();
    m_Id = 0;
}

FileCollectorStorage::FileCollectorStorage(std::filesystem::path _storage_path,
                                           std::string _default_title,
                                           bool _async_persistence)
    : m_StoragePath(std::move(_storage_path)), m_DefaultTitle(SanitizeDefaultTitle(std::move(_default_title))),
      m_AsyncPersistence(_async_persistence), m_PersistState(std::make_shared<PersistState>())
{
    m_PersistState->storage_path = m_StoragePath;
    if( !LoadFromDisk() )
        m_LoadFailed.store(true, std::memory_order_release);
    std::lock_guard lock{m_Lock};
    EnsureValidStateLocked();
}

FileCollectorStorage::~FileCollectorStorage()
{
    (void)FlushPersistence();
    std::vector<PersistState::StatusObserver> dropped_observers;
    {
        std::unique_lock persist_lock{m_PersistState->lock};
        m_PersistState->shutting_down = true;
        dropped_observers.swap(m_PersistState->status_observers);
        const auto self_tid = std::this_thread::get_id();
        m_PersistState->cv.wait(persist_lock, [&] {
            if( m_PersistState->active_workers == 0 )
                return true;
            return std::ranges::contains(m_PersistState->active_worker_ids, self_tid);
        });
    }
}

std::string FileCollectorStorage::NormalizePath(std::string_view _path)
{
    if( _path.empty() || _path.front() != '/' || _path.find('\0') != std::string_view::npos )
        return {};

    std::string out;
    out.reserve(_path.size());
    bool prev_slash = false;
    for( const char ch : _path ) {
        if( ch == '/' ) {
            if( !prev_slash ) {
                out.push_back('/');
                prev_slash = true;
            }
        }
        else {
            out.push_back(ch);
            prev_slash = false;
        }
    }
    while( out.size() > 1 && out.back() == '/' )
        out.pop_back();
    return out;
}

std::pair<std::string, std::string> FileCollectorStorage::SplitDirectoryAndFilename(std::string_view _normalized)
{
    if( _normalized.empty() )
        return {{}, {}};
    if( _normalized == "/" )
        return {"/", "/"};
    const size_t slash = _normalized.rfind('/');
    if( slash == std::string_view::npos )
        return {{}, std::string{_normalized}};
    std::string dir{_normalized.substr(0, slash + 1)};
    std::string name{_normalized.substr(slash + 1)};
    return {std::move(dir), std::move(name)};
}

PathProbeResult FileCollectorStorage::ProbePathStatus(std::string_view _path)
{
    PathProbeResult res;
    res.path = NormalizePath(_path);
    if( res.path.empty() ) {
        res.status = CollectedItemStatus::Missing;
        return res;
    }

    struct stat st{};
    if( ::lstat(res.path.c_str(), &st) == 0 ) {
        res.status = CollectedItemStatus::Valid;
        res.is_dir = S_ISDIR(st.st_mode);
        res.size = S_ISREG(st.st_mode) ? static_cast<uint64_t>(st.st_size) : 0;
        return res;
    }

    const int err = errno;
    if( err == EACCES || err == EPERM ) {
        res.status = CollectedItemStatus::Valid;
        return res;
    }
    if( err == ENOENT || err == ENOTDIR ) {
        res.status =
            IsMountPointMissingForVolumesPath(res.path) ? CollectedItemStatus::Unmounted : CollectedItemStatus::Missing;
        return res;
    }
    res.status = CollectedItemStatus::Missing;
    return res;
}

void FileCollectorStorage::EnsureValidStateLocked()
{
    if( m_Collections.empty() ) {
        auto tab = std::make_shared<CollectionTab>();
        tab->id = MakeUniqueId();
        tab->title = m_DefaultTitle;
        m_ActiveId = tab->id;
        m_Collections.push_back(std::move(tab));
        return;
    }
    if( FindCollectionIndexLocked(m_ActiveId) == kInvalidIndex )
        m_ActiveId = m_Collections.front()->id;
}

size_t FileCollectorStorage::FindCollectionIndexLocked(std::string_view _id) const noexcept
{
    for( size_t i = 0; i < m_Collections.size(); ++i ) {
        if( m_Collections[i]->id == _id )
            return i;
    }
    return kInvalidIndex;
}

void FileCollectorStorage::TrimUndoLocked()
{
    while( m_UndoStack.size() > kMaxUndoDepth )
        m_UndoStack.erase(m_UndoStack.begin());

    // Bound memory by counting unique tab snapshots across retained undo entries.
    while( m_UndoStack.size() > 1 ) {
        ankerl::unordered_dense::set<const CollectionTab *> seen;
        size_t total_items = 0;
        for( const auto &snap : m_UndoStack ) {
            for( const auto &tab : snap.collections ) {
                if( seen.insert(tab.get()).second )
                    total_items += tab->items.size();
            }
        }
        if( total_items <= kMaxRetainedUndoItems )
            break;
        m_UndoStack.erase(m_UndoStack.begin());
    }
}

void FileCollectorStorage::PushUndoLocked()
{
    Snapshot snap{.collections = m_Collections, .active_id = m_ActiveId};
    m_UndoStack.push_back(std::move(snap));
    TrimUndoLocked();
    m_RedoStack.clear();
}

std::vector<CollectionTabSummary> FileCollectorStorage::CollectionSummaries() const
{
    std::lock_guard lock{m_Lock};
    std::vector<CollectionTabSummary> out;
    out.reserve(m_Collections.size());
    for( const auto &tab : m_Collections ) {
        out.push_back(CollectionTabSummary{
            .id = tab->id,
            .title = tab->title,
            .item_count = tab->items.size(),
            .missing_count = tab->missing_count,
        });
    }
    return out;
}

std::string FileCollectorStorage::ActiveCollectionId() const
{
    std::lock_guard lock{m_Lock};
    return m_ActiveId;
}

std::shared_ptr<const CollectionTab> FileCollectorStorage::ActiveCollectionSnapshot() const
{
    std::lock_guard lock{m_Lock};
    const size_t idx = FindCollectionIndexLocked(m_ActiveId);
    return idx != kInvalidIndex ? m_Collections[idx] : nullptr;
}

std::shared_ptr<const CollectionTab> FileCollectorStorage::CollectionSnapshotById(std::string_view _id) const
{
    std::lock_guard lock{m_Lock};
    const size_t idx = FindCollectionIndexLocked(_id);
    return idx != kInvalidIndex ? m_Collections[idx] : nullptr;
}

size_t FileCollectorStorage::TotalItemsCount() const
{
    std::lock_guard lock{m_Lock};
    size_t total = 0;
    for( const auto &tab : m_Collections )
        total += tab->items.size();
    return total;
}

size_t FileCollectorStorage::TotalMissingCount() const
{
    std::lock_guard lock{m_Lock};
    size_t total = 0;
    for( const auto &tab : m_Collections )
        total += tab->missing_count;
    return total;
}

std::vector<std::string> FileCollectorStorage::UniqueParentDirectories(std::string_view _collection_id) const
{
    const auto tab = CollectionSnapshotById(_collection_id);
    if( !tab || tab->items.empty() )
        return {};

    StringViewMap<size_t> counts;
    for( const auto &item : tab->items ) {
        if( !item.directory.empty() )
            ++counts[item.directory];
    }

    std::vector<std::pair<std::string_view, size_t>> ordered;
    ordered.reserve(counts.size());
    for( const auto &[dir, cnt] : counts )
        ordered.emplace_back(dir, cnt);

    std::ranges::sort(ordered, [](const auto &_a, const auto &_b) {
        if( _a.second != _b.second )
            return _a.second > _b.second;
        return _a.first < _b.first;
    });

    std::vector<std::string> dirs;
    dirs.reserve(ordered.size());
    for( const auto &[dir, cnt] : ordered )
        dirs.emplace_back(dir);
    return dirs;
}

std::string FileCollectorStorage::CreateCollection(std::string _title)
{
    std::string new_id;
    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        PushUndoLocked();
        auto tab = std::make_shared<CollectionTab>();
        tab->id = MakeUniqueId();
        tab->title = TrimTitle(std::move(_title));
        if( tab->title.empty() )
            tab->title = m_DefaultTitle;
        new_id = tab->id;
        m_Collections.push_back(std::move(tab));
        m_ActiveId = new_id;
        persist_sync = SchedulePersistLocked();
    }
    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(CollectionsChanged | ActiveCollectionChanged);
    return new_id;
}

bool FileCollectorStorage::RenameCollection(std::string_view _id, std::string _new_title)
{
    const std::string trimmed = TrimTitle(std::move(_new_title));
    if( trimmed.empty() )
        return false;
    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        const size_t idx = FindCollectionIndexLocked(_id);
        if( idx == kInvalidIndex || m_Collections[idx]->title == trimmed )
            return false;
        PushUndoLocked();
        auto updated = std::make_shared<CollectionTab>(*m_Collections[idx]);
        updated->title = trimmed;
        m_Collections[idx] = std::move(updated);
        persist_sync = SchedulePersistLocked();
    }
    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(CollectionsChanged);
    return true;
}

bool FileCollectorStorage::DeleteCollection(std::string_view _id)
{
    uint64_t notify = 0;
    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        const size_t idx = FindCollectionIndexLocked(_id);
        if( idx == kInvalidIndex )
            return false;
        PushUndoLocked();
        const bool was_active = (m_Collections[idx]->id == m_ActiveId);
        m_Collections.erase(m_Collections.begin() + static_cast<ptrdiff_t>(idx));
        if( m_Collections.empty() ) {
            EnsureValidStateLocked();
            notify = CollectionsChanged | ActiveCollectionChanged;
        }
        else if( was_active ) {
            const size_t next_idx = std::min(idx, m_Collections.size() - 1);
            m_ActiveId = m_Collections[next_idx]->id;
            notify = CollectionsChanged | ActiveCollectionChanged;
        }
        else {
            notify = CollectionsChanged;
        }
        persist_sync = SchedulePersistLocked();
    }
    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(notify);
    return true;
}

bool FileCollectorStorage::SetActiveCollection(std::string_view _id)
{
    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        if( m_ActiveId == _id || FindCollectionIndexLocked(_id) == kInvalidIndex )
            return false;
        m_ActiveId = std::string{_id};
        persist_sync = SchedulePersistLocked();
    }
    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(ActiveCollectionChanged);
    return true;
}

AddItemsResult FileCollectorStorage::AddItems(std::string_view _collection_id,
                                              std::span<const CollectedItemInput> _items)
{
    AddItemsResult result;
    if( _items.empty() )
        return result;

    struct Candidate {
        std::string path;
        std::string filename;
        std::string directory;
        bool is_dir = false;
        uint64_t size = 0;
        CollectedItemStatus status = CollectedItemStatus::Unknown;
    };

    std::vector<Candidate> candidates;
    candidates.reserve(_items.size());
    StringSet seen_in_batch;
    seen_in_batch.reserve(_items.size());

    for( const auto &raw : _items ) {
        std::string normalized = NormalizePath(raw.path);
        if( normalized.empty() ) {
            ++result.rejected_count;
            continue;
        }
        if( !seen_in_batch.insert(normalized).second ) {
            ++result.duplicate_count;
            continue;
        }
        auto [dir, name] = SplitDirectoryAndFilename(normalized);
        candidates.push_back(Candidate{
            .path = std::move(normalized),
            .filename = std::move(name),
            .directory = std::move(dir),
            .is_dir = raw.is_dir,
            .size = raw.size,
            .status = raw.status,
        });
    }

    bool changed = false;
    bool persist_sync = false;
    const int64_t now = NowUnixSeconds();
    {
        std::lock_guard lock{m_Lock};
        const size_t tab_idx = FindCollectionIndexLocked(_collection_id);
        if( tab_idx == kInvalidIndex ) {
            result.rejected_count += candidates.size();
            return result;
        }

        const auto &cur_tab = m_Collections[tab_idx];
        StringViewMap<size_t> existing_indices;
        existing_indices.reserve(cur_tab->items.size());
        for( size_t i = 0; i < cur_tab->items.size(); ++i )
            existing_indices.emplace(cur_tab->items[i].path, i);

        std::vector<Candidate> to_add;
        to_add.reserve(candidates.size());
        for( auto &cand : candidates ) {
            if( const auto it = existing_indices.find(cand.path); it != existing_indices.end() ) {
                ++result.duplicate_count;
                if( result.duplicate_indices.size() < kMaxDuplicateIndices )
                    result.duplicate_indices.push_back(it->second);
                continue;
            }
            to_add.push_back(std::move(cand));
        }

        if( !to_add.empty() ) {
            PushUndoLocked();
            auto updated = std::make_shared<CollectionTab>(*cur_tab);
            updated->items.reserve(updated->items.size() + to_add.size());
            for( auto &cand : to_add ) {
                if( IsMissingStatus(cand.status) )
                    ++updated->missing_count;
                updated->items.push_back(CollectedItem{
                    .path = std::move(cand.path),
                    .filename = std::move(cand.filename),
                    .directory = std::move(cand.directory),
                    .is_dir = cand.is_dir,
                    .size = cand.size,
                    .added_at = now,
                    .status = cand.status,
                });
            }
            m_Collections[tab_idx] = std::move(updated);
            result.added_count = to_add.size();
            changed = true;
            persist_sync = SchedulePersistLocked();
        }
    }

    if( persist_sync )
        (void)FlushPersistence();
    if( changed )
        FireObservers(CollectionsChanged);
    return result;
}

size_t FileCollectorStorage::RemoveIndices(std::string_view _collection_id, std::span<const size_t> _indices)
{
    if( _indices.empty() )
        return 0;

    size_t removed = 0;
    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        const size_t tab_idx = FindCollectionIndexLocked(_collection_id);
        if( tab_idx == kInvalidIndex || m_Collections[tab_idx]->items.empty() )
            return 0;

        const auto &cur_tab = m_Collections[tab_idx];
        std::vector<bool> drop(cur_tab->items.size(), false);
        for( const size_t idx : _indices ) {
            if( idx < drop.size() && !drop[idx] ) {
                drop[idx] = true;
                ++removed;
            }
        }
        if( removed == 0 )
            return 0;

        PushUndoLocked();
        auto updated = std::make_shared<CollectionTab>();
        updated->id = cur_tab->id;
        updated->title = cur_tab->title;
        updated->items.reserve(cur_tab->items.size() - removed);
        for( size_t i = 0; i < cur_tab->items.size(); ++i ) {
            if( !drop[i] ) {
                if( IsMissingStatus(cur_tab->items[i].status) )
                    ++updated->missing_count;
                updated->items.push_back(cur_tab->items[i]);
            }
        }
        m_Collections[tab_idx] = std::move(updated);
        persist_sync = SchedulePersistLocked();
    }
    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(CollectionsChanged);
    return removed;
}

size_t FileCollectorStorage::RemovePaths(std::string_view _collection_id, std::span<const std::string> _paths)
{
    if( _paths.empty() )
        return 0;

    StringSet targets;
    targets.reserve(_paths.size());
    for( const auto &p : _paths ) {
        if( std::string norm = NormalizePath(p); !norm.empty() )
            targets.insert(std::move(norm));
    }
    if( targets.empty() )
        return 0;

    size_t removed = 0;
    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        const size_t tab_idx = FindCollectionIndexLocked(_collection_id);
        if( tab_idx == kInvalidIndex || m_Collections[tab_idx]->items.empty() )
            return 0;

        const auto &cur_tab = m_Collections[tab_idx];
        for( const auto &item : cur_tab->items ) {
            if( targets.contains(item.path) )
                ++removed;
        }
        if( removed == 0 )
            return 0;

        PushUndoLocked();
        auto updated = std::make_shared<CollectionTab>();
        updated->id = cur_tab->id;
        updated->title = cur_tab->title;
        updated->items.reserve(cur_tab->items.size() - removed);
        for( const auto &item : cur_tab->items ) {
            if( !targets.contains(item.path) ) {
                if( IsMissingStatus(item.status) )
                    ++updated->missing_count;
                updated->items.push_back(item);
            }
        }
        m_Collections[tab_idx] = std::move(updated);
        persist_sync = SchedulePersistLocked();
    }
    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(CollectionsChanged);
    return removed;
}

size_t FileCollectorStorage::RemoveMissingItems(std::string_view _collection_id)
{
    size_t removed = 0;
    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        const size_t tab_idx = FindCollectionIndexLocked(_collection_id);
        if( tab_idx == kInvalidIndex )
            return 0;
        const auto &cur_tab = m_Collections[tab_idx];
        removed = cur_tab->missing_count;
        if( removed == 0 )
            return 0;

        PushUndoLocked();
        auto updated = std::make_shared<CollectionTab>();
        updated->id = cur_tab->id;
        updated->title = cur_tab->title;
        updated->items.reserve(cur_tab->items.size() - removed);
        for( const auto &item : cur_tab->items ) {
            if( !IsMissingStatus(item.status) )
                updated->items.push_back(item);
        }
        updated->missing_count = 0;
        m_Collections[tab_idx] = std::move(updated);
        persist_sync = SchedulePersistLocked();
    }
    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(CollectionsChanged);
    return removed;
}

size_t FileCollectorStorage::ClearCollection(std::string_view _collection_id)
{
    size_t removed = 0;
    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        const size_t tab_idx = FindCollectionIndexLocked(_collection_id);
        if( tab_idx == kInvalidIndex || m_Collections[tab_idx]->items.empty() )
            return 0;
        const auto &cur_tab = m_Collections[tab_idx];
        PushUndoLocked();
        removed = cur_tab->items.size();
        auto updated = std::make_shared<CollectionTab>();
        updated->id = cur_tab->id;
        updated->title = cur_tab->title;
        m_Collections[tab_idx] = std::move(updated);
        persist_sync = SchedulePersistLocked();
    }
    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(CollectionsChanged);
    return removed;
}

bool FileCollectorStorage::ReorderItems(std::string_view _collection_id,
                                        std::span<const size_t> _source_indices,
                                        size_t _target_index)
{
    if( _source_indices.empty() )
        return false;

    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        const size_t tab_idx = FindCollectionIndexLocked(_collection_id);
        if( tab_idx == kInvalidIndex || m_Collections[tab_idx]->items.size() < 2 )
            return false;

        const auto &cur_tab = m_Collections[tab_idx];
        std::vector<bool> moving(cur_tab->items.size(), false);
        size_t moving_count = 0;
        for( const size_t idx : _source_indices ) {
            if( idx < moving.size() && !moving[idx] ) {
                moving[idx] = true;
                ++moving_count;
            }
        }
        if( moving_count == 0 || moving_count == cur_tab->items.size() )
            return false;

        const size_t clamped_target = std::min(_target_index, cur_tab->items.size());
        size_t insert_pos = 0;
        for( size_t i = 0; i < clamped_target; ++i ) {
            if( !moving[i] )
                ++insert_pos;
        }

        std::vector<CollectedItem> moved_items;
        std::vector<CollectedItem> remaining_items;
        moved_items.reserve(moving_count);
        remaining_items.reserve(cur_tab->items.size() - moving_count);
        for( size_t i = 0; i < cur_tab->items.size(); ++i ) {
            if( moving[i] )
                moved_items.push_back(cur_tab->items[i]);
            else
                remaining_items.push_back(cur_tab->items[i]);
        }

        std::vector<CollectedItem> reordered;
        reordered.reserve(cur_tab->items.size());
        reordered.insert(
            reordered.end(), remaining_items.begin(), remaining_items.begin() + static_cast<ptrdiff_t>(insert_pos));
        reordered.insert(reordered.end(), moved_items.begin(), moved_items.end());
        reordered.insert(
            reordered.end(), remaining_items.begin() + static_cast<ptrdiff_t>(insert_pos), remaining_items.end());

        if( reordered == cur_tab->items )
            return false;

        PushUndoLocked();
        auto updated = std::make_shared<CollectionTab>();
        updated->id = cur_tab->id;
        updated->title = cur_tab->title;
        updated->missing_count = cur_tab->missing_count;
        updated->items = std::move(reordered);
        m_Collections[tab_idx] = std::move(updated);
        persist_sync = SchedulePersistLocked();
    }
    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(CollectionsChanged);
    return true;
}

bool FileCollectorStorage::CanUndo() const
{
    std::lock_guard lock{m_Lock};
    return !m_UndoStack.empty();
}

bool FileCollectorStorage::CanRedo() const
{
    std::lock_guard lock{m_Lock};
    return !m_RedoStack.empty();
}

bool FileCollectorStorage::Undo()
{
    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        if( m_UndoStack.empty() )
            return false;
        Snapshot current{.collections = m_Collections, .active_id = m_ActiveId};
        m_RedoStack.push_back(std::move(current));
        Snapshot prev = std::move(m_UndoStack.back());
        m_UndoStack.pop_back();
        m_Collections = std::move(prev.collections);
        m_ActiveId = std::move(prev.active_id);
        EnsureValidStateLocked();
        persist_sync = SchedulePersistLocked();
    }
    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(CollectionsChanged | ActiveCollectionChanged);
    return true;
}

bool FileCollectorStorage::Redo()
{
    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        if( m_RedoStack.empty() )
            return false;
        Snapshot current{.collections = m_Collections, .active_id = m_ActiveId};
        m_UndoStack.push_back(std::move(current));
        Snapshot next = std::move(m_RedoStack.back());
        m_RedoStack.pop_back();
        m_Collections = std::move(next.collections);
        m_ActiveId = std::move(next.active_id);
        EnsureValidStateLocked();
        persist_sync = SchedulePersistLocked();
    }
    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(CollectionsChanged | ActiveCollectionChanged);
    return true;
}

bool FileCollectorStorage::ApplyStatusUpdates(std::string_view _collection_id,
                                              std::span<const PathProbeResult> _updates)
{
    if( _updates.empty() )
        return false;

    // Build hash index BEFORE locking so m_Lock is held only for a fast linear scan.
    StringViewMap<const PathProbeResult *> update_by_path;
    update_by_path.reserve(_updates.size());
    for( const auto &upd : _updates ) {
        if( !upd.path.empty() )
            update_by_path[upd.path] = &upd;
    }
    if( update_by_path.empty() )
        return false;

    bool status_changed = false;
    bool metadata_changed = false;
    bool persist_sync = false;
    {
        std::lock_guard lock{m_Lock};
        const size_t tab_idx = FindCollectionIndexLocked(_collection_id);
        if( tab_idx == kInvalidIndex )
            return false;

        const auto &cur_tab = m_Collections[tab_idx];
        for( const auto &item : cur_tab->items ) {
            const auto it = update_by_path.find(item.path);
            if( it == update_by_path.end() )
                continue;
            const PathProbeResult &upd = *it->second;
            if( item.status != upd.status )
                status_changed = true;
            if( upd.status == CollectedItemStatus::Valid && (item.is_dir != upd.is_dir || item.size != upd.size) )
                metadata_changed = true;
            if( status_changed && metadata_changed )
                break;
        }

        if( !status_changed && !metadata_changed )
            return false;

        auto updated = std::make_shared<CollectionTab>(*cur_tab);
        size_t missing = 0;
        for( auto &item : updated->items ) {
            if( const auto it = update_by_path.find(item.path); it != update_by_path.end() ) {
                const PathProbeResult &upd = *it->second;
                item.status = upd.status;
                if( upd.status == CollectedItemStatus::Valid ) {
                    item.is_dir = upd.is_dir;
                    item.size = upd.size;
                }
            }
            if( IsMissingStatus(item.status) )
                ++missing;
        }
        updated->missing_count = missing;
        m_Collections[tab_idx] = std::move(updated);
        if( metadata_changed )
            persist_sync = SchedulePersistLocked();
    }

    if( persist_sync )
        (void)FlushPersistence();
    FireObservers(ItemsStatusChanged);
    return true;
}

bool FileCollectorStorage::PersistenceIsBlocked() const noexcept
{
    return m_LoadFailed.load(std::memory_order_acquire);
}

bool FileCollectorStorage::HasPersistenceFailure() const noexcept
{
    return m_PersistState->write_failed_atomic.load(std::memory_order_acquire);
}

bool FileCollectorStorage::SchedulePersistLocked()
{
    if( m_StoragePath.empty() )
        return false;
    if( m_LoadFailed.load(std::memory_order_acquire) ) {
        m_MutatedWhileBlocked.store(true, std::memory_order_release);
        return false;
    }

    auto state = m_PersistState;
    {
        std::lock_guard persist_lock{state->lock};
        state->pending_collections = m_Collections;
        state->pending_active_id = m_ActiveId;
        state->dirty = true;
        if( !m_AsyncPersistence )
            return true;
        if( state->in_flight )
            return false;
        state->in_flight = true;
        ++state->active_workers;
    }

    try {
        std::thread([state] {
            const auto tid = std::this_thread::get_id();
            {
                std::lock_guard persist_lock{state->lock};
                state->in_flight_thread_id = tid;
                state->active_worker_ids.push_back(tid);
            }
            struct WorkerGuard {
                std::shared_ptr<PersistState> state;
                std::thread::id tid;
                ~WorkerGuard()
                {
                    std::lock_guard persist_lock{state->lock};
                    std::erase(state->active_worker_ids, tid);
                    --state->active_workers;
                    state->cv.notify_all();
                }
            } guard{state, tid};
            try {
                (void)state->DrainPersistLoop();
            } catch( ... ) {
                // InFlightGuard already marked write_failed and released in_flight on unwind.
            }
        }).detach();
    } catch( ... ) {
        std::lock_guard persist_lock{state->lock};
        state->in_flight = false;
        --state->active_workers;
        state->cv.notify_all();
        return true;
    }
    return false;
}

bool FileCollectorStorage::FlushPersistence()
{
    if( m_StoragePath.empty() )
        return true;
    if( m_LoadFailed.load(std::memory_order_acquire) )
        return !m_MutatedWhileBlocked.load(std::memory_order_acquire);

    CollectionsVec cols;
    std::string active_id;
    const auto self_tid = std::this_thread::get_id();
    while( true ) {
        {
            std::unique_lock persist_lock{m_PersistState->lock};
            if( m_PersistState->in_flight && m_PersistState->in_flight_thread_id == self_tid )
                return !m_PersistState->write_failed && !m_PersistState->dirty;
            m_PersistState->cv.wait(persist_lock, [&] { return !m_PersistState->in_flight; });
        }
        // Respect lock order m_Lock -> m_PersistState->lock so concurrent mutations never race
        // between snapshotting and claiming the flush writer slot.
        std::lock_guard lock{m_Lock};
        std::lock_guard persist_lock{m_PersistState->lock};
        if( m_PersistState->in_flight )
            continue;
        if( !m_PersistState->dirty && !m_PersistState->write_failed )
            return true;
        cols = m_Collections;
        active_id = m_ActiveId;
        m_PersistState->in_flight = true;
        m_PersistState->in_flight_thread_id = self_tid;
        m_PersistState->dirty = false;
        m_PersistState->pending_collections.clear();
        m_PersistState->pending_active_id.clear();
        break;
    }

    return m_PersistState->DrainPersistLoop(std::pair{std::move(cols), std::move(active_id)});
}

bool FileCollectorStorage::LoadFromDisk()
{
    if( m_StoragePath.empty() )
        return true;

    struct stat st{};
    if( ::stat(m_StoragePath.c_str(), &st) != 0 ) {
        if( errno == ENOENT ) {
            struct stat lst{};
            if( ::lstat(m_StoragePath.c_str(), &lst) == 0 && S_ISLNK(lst.st_mode) )
                return false;
            return true;
        }
        return false;
    }
    if( !S_ISREG(st.st_mode) )
        return false;

    std::ifstream ifs(m_StoragePath, std::ios::binary);
    if( !ifs.is_open() )
        return false;

    std::ostringstream oss;
    oss << ifs.rdbuf();
    if( ifs.bad() || oss.fail() )
        return false;

    const auto parsed = nc::config::ParseJSON(oss.str(), false);
    if( !parsed || !parsed.value->IsObject() )
        return false;

    const auto &root = *parsed.value;

    const auto version_it = root.FindMember(kKeyVersion);
    if( version_it == root.MemberEnd() )
        return false;
    if( version_it->value.IsInt() ) {
        if( version_it->value.GetInt() != kCurrentSchemaVersion )
            return false;
    }
    else if( version_it->value.IsUint64() ) {
        if( version_it->value.GetUint64() != static_cast<uint64_t>(kCurrentSchemaVersion) )
            return false;
    }
    else {
        return false;
    }

    const auto cols_it = root.FindMember(kKeyCollections);
    if( cols_it == root.MemberEnd() || !cols_it->value.IsArray() )
        return false;

    CollectionsVec loaded;
    loaded.reserve(cols_it->value.Size());
    StringSet seen_tab_ids;
    seen_tab_ids.reserve(cols_it->value.Size());

    for( const auto &col_val : cols_it->value ) {
        if( !col_val.IsObject() )
            return false;

        const auto id_it = col_val.FindMember(kKeyId);
        if( id_it == col_val.MemberEnd() || !id_it->value.IsString() )
            return false;
        std::string tab_id{id_it->value.StringView()};
        if( tab_id.empty() || tab_id.find('\0') != std::string::npos || !seen_tab_ids.insert(tab_id).second )
            return false;

        const auto title_it = col_val.FindMember(kKeyTitle);
        if( title_it == col_val.MemberEnd() || !title_it->value.IsString() )
            return false;
        std::string tab_title = TrimTitle(std::string{title_it->value.StringView()});
        if( tab_title.empty() || tab_title.find('\0') != std::string::npos )
            return false;

        const auto items_it = col_val.FindMember(kKeyItems);
        if( items_it == col_val.MemberEnd() || !items_it->value.IsArray() )
            return false;

        auto tab = std::make_shared<CollectionTab>();
        tab->id = std::move(tab_id);
        tab->title = std::move(tab_title);
        tab->items.reserve(items_it->value.Size());

        StringSet seen_paths;
        seen_paths.reserve(items_it->value.Size());
        for( const auto &item_val : items_it->value ) {
            if( !item_val.IsObject() )
                return false;

            const auto path_it = item_val.FindMember(kKeyPath);
            if( path_it == item_val.MemberEnd() || !path_it->value.IsString() )
                return false;
            std::string norm = NormalizePath(path_it->value.StringView());
            if( norm.empty() )
                return false;

            auto [dir, name] = SplitDirectoryAndFilename(norm);
            CollectedItem item;
            item.path = std::move(norm);
            item.filename = std::move(name);
            item.directory = std::move(dir);

            if( const auto it = item_val.FindMember(kKeyIsDir); it != item_val.MemberEnd() ) {
                if( !it->value.IsBool() )
                    return false;
                item.is_dir = it->value.GetBool();
            }
            if( const auto it = item_val.FindMember(kKeySize); it != item_val.MemberEnd() ) {
                if( !it->value.IsUint64() )
                    return false;
                item.size = it->value.GetUint64();
            }
            if( const auto it = item_val.FindMember(kKeyAddedAt); it != item_val.MemberEnd() ) {
                if( !it->value.IsInt64() )
                    return false;
                item.added_at = it->value.GetInt64();
            }
            item.status = CollectedItemStatus::Unknown;
            if( !seen_paths.insert(item.path).second )
                continue;
            tab->items.push_back(std::move(item));
        }

        RecomputeMissingCount(*tab);
        loaded.push_back(std::move(tab));
    }

    std::string active_id;
    const auto active_it = root.FindMember(kKeyActiveId);
    if( !loaded.empty() ) {
        if( active_it == root.MemberEnd() || !active_it->value.IsString() )
            return false;
        active_id = std::string{active_it->value.StringView()};
        if( !seen_tab_ids.contains(active_id) )
            return false;
    }
    else if( active_it != root.MemberEnd() ) {
        if( !active_it->value.IsString() )
            return false;
        active_id = std::string{active_it->value.StringView()};
    }

    std::lock_guard lock{m_Lock};
    m_Collections = std::move(loaded);
    m_ActiveId = std::move(active_id);
    return true;
}

FileCollectorStorage::ObservationTicket FileCollectorStorage::ObserveChanges(uint64_t _mask,
                                                                             std::function<void()> _callback)
{
    return AddObserver(std::move(_callback), _mask);
}

FileCollectorStorage::PersistenceStatusTicket
FileCollectorStorage::ObservePersistenceStatus(std::function<void(bool)> _callback)
{
    if( !_callback )
        return {};
    std::lock_guard persist_lock{m_PersistState->lock};
    if( m_PersistState->shutting_down )
        return {};
    const uint64_t id = m_PersistState->next_observer_id++;
    m_PersistState->status_observers.push_back(
        PersistState::StatusObserver{.id = id, .callback = std::move(_callback)});
    return PersistenceStatusTicket{m_PersistState, id};
}

} // namespace nc::panel
