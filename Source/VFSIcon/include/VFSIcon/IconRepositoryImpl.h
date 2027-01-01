// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "IconRepository.h"
#include "IconBuilder.h"
#include <atomic>
#include <deque>
#include <mutex>
#include <vector>
#include <stack>
#include <Base/intrusive_ptr.h>

namespace nc::vfsicon {

namespace detail {

struct IconRepositoryImplBase {
    struct Executor {
        virtual ~Executor() = default;
        virtual void Execute(std::function<void()> _block) = 0;
    };
    struct MainQueueExecutor final : Executor {
        void Execute(std::function<void()> _block) override;
        static const std::shared_ptr<Executor> instance;
    };
    struct LimitedConcurrentQueue {
        using AsyncWork = std::function<void(std::function<void()> _on_done)>;

        virtual ~LimitedConcurrentQueue() = default;
        virtual void Execute(std::function<void()> _block) = 0;
        [[nodiscard]] virtual int QueueLength() const = 0;
        // Evicts the oldest awaiting (not-yet-started) block to make room for newer viewport requests.
        // Returns true if a block was evicted, false if unsupported or empty.
        virtual bool EvictOldest() { return false; }
        // Discards all awaiting (not-yet-started) blocks without blocking on running blocks.
        virtual void CancelPending() {}
        // Atomically enqueues `_block`, evicting the oldest awaiting block if the awaiting queue is
        // at or above `_max_queue_length`. Returns false only when full and eviction is unsupported.
        virtual bool ExecuteBounded(std::function<void()> _block, int _max_queue_length)
        {
            if( QueueLength() >= _max_queue_length && !EvictOldest() )
                return false;
            Execute(std::move(_block));
            return true;
        }
        // Executes an asynchronous work block that invokes `_on_done()` when its concurrency slot can
        // be released without blocking a worker thread while waiting on async I/O or XPC.
        virtual bool ExecuteAsyncBounded(AsyncWork _block, int _max_queue_length)
        {
            if( !_block )
                return true;
            return ExecuteBounded([block = std::move(_block)] { block([] {}); }, _max_queue_length);
        }
    };
    class GCDLimitedConcurrentQueue final : public LimitedConcurrentQueue
    {
    public:
        GCDLimitedConcurrentQueue(short _concurrency_limit);
        ~GCDLimitedConcurrentQueue() override;
        void Execute(std::function<void()> _block) override;
        int QueueLength() const override;
        bool EvictOldest() override;
        void CancelPending() override;
        bool ExecuteBounded(std::function<void()> _block, int _max_queue_length) override;
        bool ExecuteAsyncBounded(AsyncWork _block, int _max_queue_length) override;

    private:
        struct State {
            explicit State(short _concurrency);
            mutable std::mutex awaiting_lock;
            int scheduled = 0;
            const short concurrency;
            bool alive = true;
            dispatch_group_t group = nullptr;
            dispatch_queue_t queue = nullptr;
            std::deque<AsyncWork> awaiting;
        };

        static void RunWork(const std::shared_ptr<State> &_state, AsyncWork _work);
        static void OnSlotReleased(const std::shared_ptr<State> &_state);
        static void DispatchForAsyncExecution(const std::shared_ptr<State> &_state, AsyncWork _work);

        std::shared_ptr<State> m_State;
    };
};

} // namespace detail

class IconRepositoryImpl final : public IconRepository, private detail::IconRepositoryImplBase
{
public:
    IconRepositoryImpl(const std::shared_ptr<IconBuilder> &_icon_builder,
                       std::unique_ptr<LimitedConcurrentQueue> _production_queue,
                       const std::shared_ptr<Executor> &_client_executor = MainQueueExecutor::instance,
                       int _max_prod_queue_length = 2048,
                       int _capacity = std::numeric_limits<SlotKey>::max());
    ~IconRepositoryImpl() override;

    [[nodiscard]] bool IsValidSlot(SlotKey _key) const override;
    [[nodiscard]] NSImage *AvailableIconForSlot(SlotKey _key) const override;
    [[nodiscard]] NSImage *AvailableIconForListingItem(const VFSListingItem &_item) const override;

    SlotKey Register(const VFSListingItem &_item) override;
    [[nodiscard]] std::vector<SlotKey> AllSlots() const override;
    void Unregister(SlotKey _key) override;

    void ScheduleIconProduction(SlotKey _key, const VFSListingItem &_item) override;

    void SetUpdateCallback(std::function<void(SlotKey, NSImage *)> _on_icon_updated) override;
    void SetPxSize(int _px_size) override;

private:
    struct WorkerContext : base::intrusive_ref_counter<WorkerContext> {
        VFSListingItem item;
        std::atomic_bool must_stop{false};
        std::mutex slot_lock;
        std::function<void()> release_slot;
        uint64_t timeout_token = 0;
        bool slot_released = false;
        NSImage *result_filetype = nil;
        NSImage *result_thumbnail = nil;

        void ReleaseSlot() noexcept;
    };

    enum class SlotState : uint8_t {
        Empty = 0,
        Initial = 1,
        Production = 2
    };

    // SlotKeys are slot indices offseted by 1: [0]->1, [1]->2 etc.
    struct Slot {
        SlotState state = SlotState::Empty;
        uint8_t px_size_gen = 0;
        mode_t file_mode = 0;
        uint32_t file_flags = 0;
        uint64_t file_size = 0;
        time_t file_mtime = 0;
        NSImage *icon = nil;
        base::intrusive_ptr<WorkerContext> production;
    };

    struct PendingCommit {
        int slot_index = 0;
        base::intrusive_ptr<WorkerContext> context;
    };

    struct SharedState {
        SharedState(std::shared_ptr<IconBuilder> _builder, std::shared_ptr<Executor> _executor)
            : icon_builder(std::move(_builder)), client_executor(std::move(_executor))
        {
        }
        std::atomic_bool alive{true};
        std::atomic_int icon_px_size{32};
        // Protects repo_alive, repo pointer, client_executor, and coalesced pending_commits so overlapping
        // callbacks cannot dereference a destroyed IconRepositoryImpl or pin client_executor past teardown.
        // Lock order: repo_lock -> in_flight_lock.
        std::mutex repo_lock;
        bool repo_alive = true;
        IconRepositoryImpl *repo = nullptr;
        std::vector<PendingCommit> pending_commits;
        bool flush_scheduled = false;
        std::mutex in_flight_lock;
        std::vector<base::intrusive_ptr<WorkerContext>> in_flight_contexts;
        std::shared_ptr<IconBuilder> icon_builder;
        std::shared_ptr<Executor> client_executor; // guarded by repo_lock; cleared in ~IconRepositoryImpl
    };

    struct CommitNotification {
        bool updated = false;
        SlotKey key = InvalidKey;
        NSImage *icon = nil;
        std::shared_ptr<std::function<void(SlotKey, NSImage *)>> callback;
    };

    [[nodiscard]] int NumberOfUsedSlots() const;
    int AllocateSlot();
    static void StartRealIconProduction(const std::shared_ptr<SharedState> &_state,
                                        int _slot_index,
                                        const base::intrusive_ptr<WorkerContext> &_context,
                                        std::function<void()> _on_done);
    static void FlushPendingCommits(const std::shared_ptr<SharedState> &_state);
    CommitNotification CommitProductionResultLocked(int _slot_index, WorkerContext &_ctx);
    static bool RefreshImages(Slot &_slot, const WorkerContext &_ctx);
    static bool HasFileChanged(const Slot &_slot, const VFSListingItem &_item);
    static NSImage *BestImageFromSlot(const Slot &_slot);
    static bool IsSlotUsed(const Slot &_slot);
    static SlotKey FromIndex(int _index);
    static int ToIndex(SlotKey _key);

    std::vector<Slot> m_Slots;
    std::shared_ptr<SharedState> m_State;
    std::stack<int> m_FreeSlotsIndices;
    const int m_Capacity;
    const int m_MaxQueueLength;
    uint8_t m_PxSizeGeneration = 1;
    std::unique_ptr<LimitedConcurrentQueue> m_ProductionQueue;
    std::shared_ptr<std::function<void(SlotKey, NSImage *)>> m_IconUpdatedCallback;
};

} // namespace nc::vfsicon
