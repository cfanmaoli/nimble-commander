// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#include "FileCollectorStorage.h"
#include <Base/UUID.h>
#include <Config/Json.h>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <fcntl.h>
#include <fstream>
#include <set>
#include <sstream>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <unordered_set>

namespace nc::panel {

namespace {

constexpr int64_t kCurrentSchemaVersion = 1;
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
    const auto first = _title.find_first_not_of(" \t\r\n");
    if( first == std::string::npos )
        return {};
    const auto last = _title.find_last_not_of(" \t\r\n");
    return _title.substr(first, last - first + 1);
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

    std::error_code ec;
    if( const auto parent = _storage_path.parent_path(); !parent.empty() )
        std::filesystem::create_directories(parent, ec);

    static std::atomic_uint64_t g_TmpSeq{0};
    const std::string tmp_name =
        _storage_path.filename().string() + ".tmp." + std::to_string(::getpid()) + "." + std::to_string(++g_TmpSeq);
    const std::filesystem::path tmp_path = _storage_path.parent_path() / tmp_name;

    const int fd = ::open(tmp_path.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if( fd < 0 )
        return false;

    const bool ok = WriteAll(fd, _json) && (::fsync(fd) == 0);
    const int close_rc = ::close(fd);
    if( !ok || close_rc != 0 ) {
        ::unlink(tmp_path.c_str());
        return false;
    }

    if( ::rename(tmp_path.c_str(), _storage_path.c_str()) != 0 ) {
        ::unlink(tmp_path.c_str());
        return false;
    }
    return true;
}

} // namespace

size_t CollectionTab::MissingCount() const noexcept
{
    return static_cast<size_t>(std::count_if(items.begin(), items.end(), [](const CollectedItem &_item) {
        return _item.status == CollectedItemStatus::Missing || _item.status == CollectedItemStatus::Unmounted;
    }));
}

size_t CollectionTab::ValidCount() const noexcept
{
    return items.size() - MissingCount();
}

FileCollectorStorage::FileCollectorStorage(std::filesystem::path _storage_path,
                                           std::string _default_title,
                                           bool _async_persistence)
    : m_StoragePath(std::move(_storage_path)),
      m_DefaultTitle(_default_title.empty() ? std::string{"Default"} : std::move(_default_title)),
      m_AsyncPersistence(_async_persistence), m_PersistState(std::make_shared<PersistState>())
{
    m_PersistState->storage_path = m_StoragePath;
    LoadFromDisk();
    std::lock_guard lock{m_Lock};
    EnsureValidStateLocked();
}

FileCollectorStorage::~FileCollectorStorage()
{
    FlushPersistence();
}

std::string FileCollectorStorage::NormalizePath(std::string_view _path)
{
    if( _path.empty() || _path.front() != '/' )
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
        CollectionTab tab;
        tab.id = MakeUniqueId();
        tab.title = m_DefaultTitle;
        m_ActiveId = tab.id;
        m_Collections.push_back(std::move(tab));
        return;
    }
    if( FindCollectionLocked(m_ActiveId) == nullptr )
        m_ActiveId = m_Collections.front().id;
}

CollectionTab *FileCollectorStorage::FindCollectionLocked(std::string_view _id)
{
    for( auto &tab : m_Collections )
        if( tab.id == _id )
            return &tab;
    return nullptr;
}

const CollectionTab *FileCollectorStorage::FindCollectionLocked(std::string_view _id) const
{
    for( const auto &tab : m_Collections )
        if( tab.id == _id )
            return &tab;
    return nullptr;
}

void FileCollectorStorage::PushUndoLocked()
{
    Snapshot snap;
    snap.collections = m_Collections;
    snap.active_id = m_ActiveId;
    m_UndoStack.push_back(std::move(snap));
    if( m_UndoStack.size() > kMaxUndoDepth )
        m_UndoStack.erase(m_UndoStack.begin());
    m_RedoStack.clear();
}

std::vector<CollectionTab> FileCollectorStorage::Collections() const
{
    std::lock_guard lock{m_Lock};
    return m_Collections;
}

std::string FileCollectorStorage::ActiveCollectionId() const
{
    std::lock_guard lock{m_Lock};
    return m_ActiveId;
}

std::optional<CollectionTab> FileCollectorStorage::ActiveCollection() const
{
    std::lock_guard lock{m_Lock};
    if( const auto *tab = FindCollectionLocked(m_ActiveId) )
        return *tab;
    return std::nullopt;
}

std::optional<CollectionTab> FileCollectorStorage::CollectionById(std::string_view _id) const
{
    std::lock_guard lock{m_Lock};
    if( const auto *tab = FindCollectionLocked(_id) )
        return *tab;
    return std::nullopt;
}

size_t FileCollectorStorage::TotalItemsCount() const
{
    std::lock_guard lock{m_Lock};
    size_t total = 0;
    for( const auto &tab : m_Collections )
        total += tab.items.size();
    return total;
}

size_t FileCollectorStorage::TotalMissingCount() const
{
    std::lock_guard lock{m_Lock};
    size_t total = 0;
    for( const auto &tab : m_Collections )
        total += tab.MissingCount();
    return total;
}

std::vector<std::string> FileCollectorStorage::UniqueParentDirectories(std::string_view _collection_id) const
{
    std::set<std::string> dirs;
    {
        std::lock_guard lock{m_Lock};
        const auto *tab = FindCollectionLocked(_collection_id);
        if( !tab )
            return {};
        for( const auto &item : tab->items ) {
            if( !item.directory.empty() )
                dirs.insert(item.directory);
        }
    }
    return {dirs.begin(), dirs.end()};
}

std::string FileCollectorStorage::CreateCollection(std::string _title)
{
    std::string new_id;
    {
        std::lock_guard lock{m_Lock};
        PushUndoLocked();
        CollectionTab tab;
        tab.id = MakeUniqueId();
        tab.title = TrimTitle(std::move(_title));
        if( tab.title.empty() )
            tab.title = m_DefaultTitle;
        new_id = tab.id;
        m_Collections.push_back(std::move(tab));
        m_ActiveId = new_id;
        SchedulePersistLocked();
    }
    FireObservers(CollectionsChanged | ActiveCollectionChanged);
    return new_id;
}

bool FileCollectorStorage::RenameCollection(std::string_view _id, std::string _new_title)
{
    const std::string trimmed = TrimTitle(std::move(_new_title));
    if( trimmed.empty() )
        return false;
    {
        std::lock_guard lock{m_Lock};
        auto *tab = FindCollectionLocked(_id);
        if( !tab || tab->title == trimmed )
            return false;
        PushUndoLocked();
        tab->title = trimmed;
        SchedulePersistLocked();
    }
    FireObservers(CollectionsChanged);
    return true;
}

bool FileCollectorStorage::DeleteCollection(std::string_view _id)
{
    uint64_t notify = 0;
    {
        std::lock_guard lock{m_Lock};
        auto it = std::ranges::find_if(m_Collections, [&](const CollectionTab &_t) { return _t.id == _id; });
        if( it == m_Collections.end() )
            return false;
        PushUndoLocked();
        const bool was_active = (it->id == m_ActiveId);
        const size_t idx = static_cast<size_t>(std::distance(m_Collections.begin(), it));
        m_Collections.erase(it);
        if( m_Collections.empty() ) {
            EnsureValidStateLocked();
            notify = CollectionsChanged | ActiveCollectionChanged;
        }
        else if( was_active ) {
            const size_t next_idx = std::min(idx, m_Collections.size() - 1);
            m_ActiveId = m_Collections[next_idx].id;
            notify = CollectionsChanged | ActiveCollectionChanged;
        }
        else {
            notify = CollectionsChanged;
        }
        SchedulePersistLocked();
    }
    FireObservers(notify);
    return true;
}

bool FileCollectorStorage::SetActiveCollection(std::string_view _id)
{
    {
        std::lock_guard lock{m_Lock};
        if( m_ActiveId == _id || FindCollectionLocked(_id) == nullptr )
            return false;
        m_ActiveId = std::string{_id};
        SchedulePersistLocked();
    }
    FireObservers(ActiveCollectionChanged);
    return true;
}

AddItemsResult FileCollectorStorage::AddPaths(std::string_view _collection_id, std::span<const std::string> _paths)
{
    AddItemsResult result;
    if( _paths.empty() )
        return result;

    // Normalize and probe outside m_Lock so disk I/O never blocks UI reads.
    struct Candidate {
        PathProbeResult probe;
        std::string filename;
        std::string directory;
    };
    std::vector<Candidate> candidates;
    candidates.reserve(_paths.size());
    std::unordered_set<std::string> seen_in_batch;
    for( const auto &raw : _paths ) {
        std::string normalized = NormalizePath(raw);
        if( normalized.empty() ) {
            ++result.rejected_count;
            continue;
        }
        if( !seen_in_batch.insert(normalized).second ) {
            ++result.duplicate_count;
            continue;
        }
        auto [dir, name] = SplitDirectoryAndFilename(normalized);
        Candidate cand;
        cand.probe = ProbePathStatus(normalized);
        cand.filename = std::move(name);
        cand.directory = std::move(dir);
        candidates.push_back(std::move(cand));
    }

    bool changed = false;
    const int64_t now = NowUnixSeconds();
    {
        std::lock_guard lock{m_Lock};
        auto *tab = FindCollectionLocked(_collection_id);
        if( !tab ) {
            result.rejected_count += candidates.size();
            return result;
        }

        // Check existing items first before deciding whether to push an undo snapshot.
        std::vector<Candidate> to_add;
        for( auto &cand : candidates ) {
            const auto existing = std::ranges::find_if(
                tab->items, [&](const CollectedItem &_item) { return _item.path == cand.probe.path; });
            if( existing != tab->items.end() ) {
                ++result.duplicate_count;
                result.duplicate_indices.push_back(static_cast<size_t>(std::distance(tab->items.begin(), existing)));
                continue;
            }
            to_add.push_back(std::move(cand));
        }

        if( !to_add.empty() ) {
            PushUndoLocked();
            tab->items.reserve(tab->items.size() + to_add.size());
            for( auto &cand : to_add ) {
                CollectedItem item;
                item.path = std::move(cand.probe.path);
                item.filename = std::move(cand.filename);
                item.directory = std::move(cand.directory);
                item.is_dir = cand.probe.is_dir;
                item.size = cand.probe.size;
                item.added_at = now;
                item.status = cand.probe.status;
                tab->items.push_back(std::move(item));
            }
            result.added_count = to_add.size();
            changed = true;
            SchedulePersistLocked();
        }
    }

    if( changed )
        FireObservers(CollectionsChanged);
    return result;
}

size_t FileCollectorStorage::RemoveIndices(std::string_view _collection_id, std::span<const size_t> _indices)
{
    if( _indices.empty() )
        return 0;

    size_t removed = 0;
    {
        std::lock_guard lock{m_Lock};
        auto *tab = FindCollectionLocked(_collection_id);
        if( !tab || tab->items.empty() )
            return 0;

        std::vector<bool> drop(tab->items.size(), false);
        for( const size_t idx : _indices ) {
            if( idx < drop.size() && !drop[idx] ) {
                drop[idx] = true;
                ++removed;
            }
        }
        if( removed == 0 )
            return 0;

        PushUndoLocked();
        std::vector<CollectedItem> kept;
        kept.reserve(tab->items.size() - removed);
        for( size_t i = 0; i < tab->items.size(); ++i ) {
            if( !drop[i] )
                kept.push_back(std::move(tab->items[i]));
        }
        tab->items = std::move(kept);
        SchedulePersistLocked();
    }
    FireObservers(CollectionsChanged);
    return removed;
}

size_t FileCollectorStorage::RemovePaths(std::string_view _collection_id, std::span<const std::string> _paths)
{
    if( _paths.empty() )
        return 0;

    std::unordered_set<std::string> targets;
    targets.reserve(_paths.size());
    for( const auto &p : _paths ) {
        if( std::string norm = NormalizePath(p); !norm.empty() )
            targets.insert(std::move(norm));
    }
    if( targets.empty() )
        return 0;

    size_t removed = 0;
    {
        std::lock_guard lock{m_Lock};
        auto *tab = FindCollectionLocked(_collection_id);
        if( !tab || tab->items.empty() )
            return 0;

        for( const auto &item : tab->items ) {
            if( targets.contains(item.path) )
                ++removed;
        }
        if( removed == 0 )
            return 0;

        PushUndoLocked();
        std::erase_if(tab->items, [&](const CollectedItem &_item) { return targets.contains(_item.path); });
        SchedulePersistLocked();
    }
    FireObservers(CollectionsChanged);
    return removed;
}

size_t FileCollectorStorage::RemoveMissingItems(std::string_view _collection_id)
{
    size_t removed = 0;
    {
        std::lock_guard lock{m_Lock};
        auto *tab = FindCollectionLocked(_collection_id);
        if( !tab )
            return 0;
        removed = tab->MissingCount();
        if( removed == 0 )
            return 0;

        PushUndoLocked();
        std::erase_if(tab->items, [](const CollectedItem &_item) {
            return _item.status == CollectedItemStatus::Missing || _item.status == CollectedItemStatus::Unmounted;
        });
        SchedulePersistLocked();
    }
    FireObservers(CollectionsChanged);
    return removed;
}

size_t FileCollectorStorage::ClearCollection(std::string_view _collection_id)
{
    size_t removed = 0;
    {
        std::lock_guard lock{m_Lock};
        auto *tab = FindCollectionLocked(_collection_id);
        if( !tab || tab->items.empty() )
            return 0;
        PushUndoLocked();
        removed = tab->items.size();
        tab->items.clear();
        SchedulePersistLocked();
    }
    FireObservers(CollectionsChanged);
    return removed;
}

bool FileCollectorStorage::ReorderItems(std::string_view _collection_id,
                                        std::span<const size_t> _source_indices,
                                        size_t _target_index)
{
    if( _source_indices.empty() )
        return false;

    {
        std::lock_guard lock{m_Lock};
        auto *tab = FindCollectionLocked(_collection_id);
        if( !tab || tab->items.size() < 2 )
            return false;

        std::vector<bool> moving(tab->items.size(), false);
        size_t moving_count = 0;
        for( const size_t idx : _source_indices ) {
            if( idx < moving.size() && !moving[idx] ) {
                moving[idx] = true;
                ++moving_count;
            }
        }
        if( moving_count == 0 || moving_count == tab->items.size() )
            return false;

        const size_t clamped_target = std::min(_target_index, tab->items.size());
        size_t insert_pos = 0;
        for( size_t i = 0; i < clamped_target; ++i ) {
            if( !moving[i] )
                ++insert_pos;
        }

        std::vector<CollectedItem> moved_items;
        std::vector<CollectedItem> remaining_items;
        moved_items.reserve(moving_count);
        remaining_items.reserve(tab->items.size() - moving_count);
        for( size_t i = 0; i < tab->items.size(); ++i ) {
            if( moving[i] )
                moved_items.push_back(tab->items[i]);
            else
                remaining_items.push_back(tab->items[i]);
        }

        std::vector<CollectedItem> reordered;
        reordered.reserve(tab->items.size());
        reordered.insert(
            reordered.end(), remaining_items.begin(), remaining_items.begin() + static_cast<ptrdiff_t>(insert_pos));
        reordered.insert(reordered.end(), moved_items.begin(), moved_items.end());
        reordered.insert(
            reordered.end(), remaining_items.begin() + static_cast<ptrdiff_t>(insert_pos), remaining_items.end());

        if( reordered == tab->items )
            return false;

        PushUndoLocked();
        tab->items = std::move(reordered);
        SchedulePersistLocked();
    }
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
        SchedulePersistLocked();
    }
    FireObservers(CollectionsChanged | ActiveCollectionChanged);
    return true;
}

bool FileCollectorStorage::Redo()
{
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
        SchedulePersistLocked();
    }
    FireObservers(CollectionsChanged | ActiveCollectionChanged);
    return true;
}

bool FileCollectorStorage::ApplyStatusUpdates(std::string_view _collection_id,
                                              std::span<const PathProbeResult> _updates)
{
    if( _updates.empty() )
        return false;

    bool status_changed = false;
    bool metadata_changed = false;
    {
        std::lock_guard lock{m_Lock};
        auto *tab = FindCollectionLocked(_collection_id);
        if( !tab )
            return false;

        for( const auto &upd : _updates ) {
            for( auto &item : tab->items ) {
                if( item.path != upd.path )
                    continue;
                if( item.status != upd.status ) {
                    item.status = upd.status;
                    status_changed = true;
                }
                if( upd.status == CollectedItemStatus::Valid ) {
                    if( item.is_dir != upd.is_dir ) {
                        item.is_dir = upd.is_dir;
                        metadata_changed = true;
                    }
                    if( item.size != upd.size ) {
                        item.size = upd.size;
                        metadata_changed = true;
                    }
                }
            }
        }
        if( metadata_changed )
            SchedulePersistLocked();
    }

    if( status_changed || metadata_changed )
        FireObservers(ItemsStatusChanged);
    return status_changed || metadata_changed;
}

std::string FileCollectorStorage::SerializeLocked() const
{
    nc::config::Value root(nc::config::kObjectType);
    root.AddMember(kKeyVersion, nc::config::Value(kCurrentSchemaVersion));
    root.AddMember(kKeyActiveId, nc::config::Value(m_ActiveId));

    nc::config::Value cols_val(nc::config::kArrayType);
    cols_val.Reserve(m_Collections.size());
    for( const auto &tab : m_Collections ) {
        nc::config::Value col_obj(nc::config::kObjectType);
        col_obj.AddMember(kKeyId, nc::config::Value(tab.id));
        col_obj.AddMember(kKeyTitle, nc::config::Value(tab.title));

        nc::config::Value items_val(nc::config::kArrayType);
        items_val.Reserve(tab.items.size());
        for( const auto &item : tab.items ) {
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
    return nc::config::SerializeJSON(root, true);
}

void FileCollectorStorage::SchedulePersistLocked()
{
    if( m_StoragePath.empty() )
        return;

    std::string json = SerializeLocked();
    if( !m_AsyncPersistence ) {
        WriteAtomicallyToPath(m_StoragePath, json);
        return;
    }

    auto state = m_PersistState;
    {
        std::lock_guard persist_lock{state->lock};
        state->pending_json = std::move(json);
        state->dirty = true;
        if( state->in_flight )
            return;
        state->in_flight = true;
    }

    std::thread([state = std::move(state)] {
        while( true ) {
            std::string to_write;
            {
                std::lock_guard persist_lock{state->lock};
                if( !state->dirty ) {
                    state->in_flight = false;
                    state->cv.notify_all();
                    return;
                }
                to_write = std::move(state->pending_json);
                state->dirty = false;
            }
            WriteAtomicallyToPath(state->storage_path, to_write);
        }
    }).detach();
}

void FileCollectorStorage::FlushPersistence()
{
    if( m_StoragePath.empty() )
        return;

    std::string json;
    {
        std::lock_guard lock{m_Lock};
        json = SerializeLocked();
    }

    {
        std::unique_lock persist_lock{m_PersistState->lock};
        m_PersistState->cv.wait(persist_lock, [&] { return !m_PersistState->in_flight; });
        m_PersistState->dirty = false;
        m_PersistState->pending_json.clear();
    }
    WriteAtomicallyToPath(m_PersistState->storage_path, json);
}

void FileCollectorStorage::LoadFromDisk()
{
    if( m_StoragePath.empty() )
        return;

    std::ifstream ifs(m_StoragePath, std::ios::binary);
    if( !ifs.is_open() )
        return;

    std::ostringstream oss;
    oss << ifs.rdbuf();
    const auto parsed = nc::config::ParseJSON(oss.str());
    if( !parsed || !parsed.value->IsObject() )
        return;

    const auto &root = *parsed.value;
    std::string active_id;
    if( const auto it = root.FindMember(kKeyActiveId); it != root.MemberEnd() && it->value.IsString() )
        active_id = std::string{it->value.StringView()};

    std::vector<CollectionTab> loaded;
    if( const auto cols_it = root.FindMember(kKeyCollections);
        cols_it != root.MemberEnd() && cols_it->value.IsArray() ) {
        for( const auto &col_val : cols_it->value ) {
            if( !col_val.IsObject() )
                continue;
            CollectionTab tab;
            if( const auto it = col_val.FindMember(kKeyId); it != col_val.MemberEnd() && it->value.IsString() )
                tab.id = std::string{it->value.StringView()};
            if( tab.id.empty() )
                tab.id = MakeUniqueId();
            if( const auto it = col_val.FindMember(kKeyTitle); it != col_val.MemberEnd() && it->value.IsString() )
                tab.title = TrimTitle(std::string{it->value.StringView()});
            if( tab.title.empty() )
                tab.title = m_DefaultTitle;

            std::unordered_set<std::string> seen;
            if( const auto items_it = col_val.FindMember(kKeyItems);
                items_it != col_val.MemberEnd() && items_it->value.IsArray() ) {
                for( const auto &item_val : items_it->value ) {
                    if( !item_val.IsObject() )
                        continue;
                    const auto path_it = item_val.FindMember(kKeyPath);
                    if( path_it == item_val.MemberEnd() || !path_it->value.IsString() )
                        continue;
                    std::string norm = NormalizePath(path_it->value.StringView());
                    if( norm.empty() || !seen.insert(norm).second )
                        continue;

                    auto [dir, name] = SplitDirectoryAndFilename(norm);
                    CollectedItem item;
                    item.path = std::move(norm);
                    item.filename = std::move(name);
                    item.directory = std::move(dir);
                    if( const auto it = item_val.FindMember(kKeyIsDir);
                        it != item_val.MemberEnd() && it->value.IsBool() )
                        item.is_dir = it->value.GetBool();
                    if( const auto it = item_val.FindMember(kKeySize);
                        it != item_val.MemberEnd() && it->value.IsNumber() )
                        item.size = it->value.GetUint64();
                    if( const auto it = item_val.FindMember(kKeyAddedAt);
                        it != item_val.MemberEnd() && it->value.IsNumber() )
                        item.added_at = it->value.GetInt64();
                    item.status = CollectedItemStatus::Unknown;
                    tab.items.push_back(std::move(item));
                }
            }
            loaded.push_back(std::move(tab));
        }
    }

    std::lock_guard lock{m_Lock};
    m_Collections = std::move(loaded);
    m_ActiveId = std::move(active_id);
}

FileCollectorStorage::ObservationTicket FileCollectorStorage::ObserveChanges(uint64_t _mask,
                                                                             std::function<void()> _callback)
{
    return AddObserver(std::move(_callback), _mask);
}

} // namespace nc::panel
