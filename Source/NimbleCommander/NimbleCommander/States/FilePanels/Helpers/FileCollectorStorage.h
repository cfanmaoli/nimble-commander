// Copyright (C) 2026 NC Fork contributors. Subject to GNU General Public License version 3.
#pragma once

#include <Base/Observable.h>
#include <atomic>
#include <cstdint>
#include <condition_variable>
#include <filesystem>
#include <functional>
#include <memory>
#include <mutex>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace nc::panel {

enum class CollectedItemStatus : uint8_t {
    Unknown = 0,
    Valid = 1,
    Missing = 2,
    Unmounted = 3,
};

struct CollectedItem {
    std::string path;      // Normalized absolute path (no trailing '/' except "/")
    std::string filename;  // Basename for display and filtering
    std::string directory; // Parent directory (always with trailing '/')
    bool is_dir = false;
    uint64_t size = 0;
    int64_t added_at = 0;
    CollectedItemStatus status = CollectedItemStatus::Unknown;

    bool operator==(const CollectedItem &) const noexcept = default;
};

struct CollectionTab {
    std::string id;
    std::string title;
    std::vector<CollectedItem> items;
    size_t missing_count = 0;

    [[nodiscard]] size_t MissingCount() const noexcept { return missing_count; }
};

struct CollectionTabSummary {
    std::string id;
    std::string title;
    size_t item_count = 0;
    size_t missing_count = 0;

    bool operator==(const CollectionTabSummary &) const noexcept = default;
};

struct CollectedItemInput {
    std::string path;
    bool is_dir = false;
    uint64_t size = 0;
    CollectedItemStatus status = CollectedItemStatus::Unknown;
};

struct AddItemsResult {
    size_t added_count = 0;
    size_t duplicate_count = 0;
    size_t rejected_count = 0;
    std::vector<size_t> duplicate_indices;
};

struct PathProbeResult {
    std::string path;
    CollectedItemStatus status = CollectedItemStatus::Unknown;
    bool is_dir = false;
    uint64_t size = 0;
};

/**
 * Application-wide, persistent virtual file collector storage.
 *
 * Stores bookmark-like references to local/mounted absolute paths grouped into named tabs.
 * Never mutates or deletes files on disk.
 * All public methods are thread-safe; observers are always invoked without holding m_Lock.
 */
class FileCollectorStorage : public nc::base::ObservableBase
{
    struct PersistState;

public:
    enum Notifications : uint8_t {
        CollectionsChanged = 1 << 0,
        ActiveCollectionChanged = 1 << 1,
        ItemsStatusChanged = 1 << 2,
    };

    class PersistenceStatusTicket
    {
    public:
        PersistenceStatusTicket() noexcept = default;
        PersistenceStatusTicket(const PersistenceStatusTicket &) = delete;
        PersistenceStatusTicket(PersistenceStatusTicket &&_rhs) noexcept;
        ~PersistenceStatusTicket();

        PersistenceStatusTicket &operator=(const PersistenceStatusTicket &) = delete;
        PersistenceStatusTicket &operator=(PersistenceStatusTicket &&_rhs) noexcept;

        explicit operator bool() const noexcept;

    private:
        friend class FileCollectorStorage;
        PersistenceStatusTicket(std::weak_ptr<PersistState> _state, uint64_t _id) noexcept;
        void Reset() noexcept;

        std::weak_ptr<PersistState> m_State;
        uint64_t m_Id = 0;
    };

    explicit FileCollectorStorage(std::filesystem::path _storage_path = {},
                                  std::string _default_title = "Default",
                                  bool _async_persistence = true);
    ~FileCollectorStorage();

    FileCollectorStorage(const FileCollectorStorage &) = delete;
    FileCollectorStorage &operator=(const FileCollectorStorage &) = delete;

    // Pure path and filesystem status helpers.
    [[nodiscard]] static std::string NormalizePath(std::string_view _path);
    [[nodiscard]] static std::pair<std::string, std::string> SplitDirectoryAndFilename(std::string_view _normalized);
    [[nodiscard]] static PathProbeResult ProbePathStatus(std::string_view _path);

    // Queries returning O(1) copy-on-write snapshots.
    [[nodiscard]] std::vector<CollectionTabSummary> CollectionSummaries() const;
    [[nodiscard]] std::string ActiveCollectionId() const;
    [[nodiscard]] std::shared_ptr<const CollectionTab> ActiveCollectionSnapshot() const;
    [[nodiscard]] std::shared_ptr<const CollectionTab> CollectionSnapshotById(std::string_view _id) const;
    [[nodiscard]] size_t TotalItemsCount() const;
    [[nodiscard]] size_t TotalMissingCount() const;
    [[nodiscard]] std::vector<std::string> UniqueParentDirectories(std::string_view _collection_id) const;

    // Mutations (record undo snapshot, schedule atomic persistence, fire observers).
    std::string CreateCollection(std::string _title);
    bool RenameCollection(std::string_view _id, std::string _new_title);
    bool DeleteCollection(std::string_view _id);
    bool SetActiveCollection(std::string_view _id);

    AddItemsResult AddItems(std::string_view _collection_id, std::span<const CollectedItemInput> _items);
    size_t RemoveIndices(std::string_view _collection_id, std::span<const size_t> _indices);
    size_t RemovePaths(std::string_view _collection_id, std::span<const std::string> _paths);
    size_t RemoveMissingItems(std::string_view _collection_id);
    size_t ClearCollection(std::string_view _collection_id);
    bool ReorderItems(std::string_view _collection_id, std::span<const size_t> _source_indices, size_t _target_index);

    // Undo / Redo for collection and item mutations.
    [[nodiscard]] bool CanUndo() const;
    [[nodiscard]] bool CanRedo() const;
    bool Undo();
    bool Redo();

    // Non-undoable status refresh from background lstat probes.
    // Returns true if any item's status/is_dir/size changed.
    bool ApplyStatusUpdates(std::string_view _collection_id, std::span<const PathProbeResult> _updates);

    // Persistence health queries.
    [[nodiscard]] bool PersistenceIsBlocked() const noexcept;
    [[nodiscard]] bool HasPersistenceFailure() const noexcept;

    // Ensures all pending persistence writes have hit disk atomically.
    // Returns true if state is safely persisted (or clean/unchanged), false if saving failed
    // or temporary edits were made while persistence is blocked.
    bool FlushPersistence();

    ObservationTicket ObserveChanges(uint64_t _mask, std::function<void()> _callback);
    PersistenceStatusTicket ObservePersistenceStatus(std::function<void(bool)> _callback);

private:
    using TabSnapshot = std::shared_ptr<const CollectionTab>;
    using CollectionsVec = std::vector<TabSnapshot>;

    struct Snapshot {
        CollectionsVec collections;
        std::string active_id;
    };

    static constexpr size_t kMaxUndoDepth = 32;
    static constexpr size_t kMaxRetainedUndoItems = 200'000;
    static constexpr size_t kMaxDuplicateIndices = 256;

    void EnsureValidStateLocked();
    [[nodiscard]] size_t FindCollectionIndexLocked(std::string_view _id) const noexcept;
    void PushUndoLocked();
    void TrimUndoLocked();
    [[nodiscard]] bool SchedulePersistLocked();
    [[nodiscard]] bool LoadFromDisk();

    const std::filesystem::path m_StoragePath;
    const std::string m_DefaultTitle;
    const bool m_AsyncPersistence;

    mutable std::mutex m_Lock;
    CollectionsVec m_Collections;
    std::string m_ActiveId;
    std::vector<Snapshot> m_UndoStack;
    std::vector<Snapshot> m_RedoStack;

    std::atomic_bool m_LoadFailed{false};
    std::atomic_bool m_MutatedWhileBlocked{false};
    std::shared_ptr<PersistState> m_PersistState;
};

} // namespace nc::panel
