// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/IconRepositoryImpl.h>
#include <VFSIcon/Log.h>
#include "RequestTimeoutManager.h"
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <utility>

namespace nc::vfsicon {

static NSImage *BestFromLookupResult(const IconBuilder::LookupResult &_lr);

void IconRepositoryImpl::WorkerContext::ReleaseSlot() noexcept
{
    std::function<void()> fn;
    uint64_t token = 0;
    {
        const std::lock_guard lock{slot_lock};
        if( slot_released )
            return;
        slot_released = true;
        fn = std::move(release_slot);
        token = std::exchange(timeout_token, 0);
    }
    if( token != 0 )
        detail::RequestTimeoutManager::Shared().Unregister(token);
    if( fn )
        fn();
}

IconRepositoryImpl::IconRepositoryImpl(const std::shared_ptr<IconBuilder> &_icon_builder,
                                       std::unique_ptr<LimitedConcurrentQueue> _production_queue,
                                       const std::shared_ptr<Executor> &_client_executor,
                                       int _max_prod_queue_length,
                                       int _capacity)
    : m_State(std::make_shared<SharedState>(_icon_builder, _client_executor)), m_Capacity(_capacity),
      m_MaxQueueLength(_max_prod_queue_length), m_ProductionQueue(std::move(_production_queue))
{
    static_assert(sizeof(Slot) == 40);
    if( _capacity < 0 || _capacity > std::numeric_limits<SlotKey>::max() ) {
        auto msg = "IconRepositoryImpl: invalid capacity";
        throw std::invalid_argument(msg);
    }
    if( _max_prod_queue_length < 0 ) {
        auto msg = "IconRepositoryImpl: invalid max production queue length";
        throw std::invalid_argument(msg);
    }
    m_State->repo = this;
}

IconRepositoryImpl::~IconRepositoryImpl()
{
    std::shared_ptr<Executor> dropped_executor;
    std::vector<PendingCommit> dropped_pending;
    std::vector<base::intrusive_ptr<WorkerContext>> to_release;
    if( m_State ) {
        const std::lock_guard repo_guard{m_State->repo_lock};
        m_State->repo_alive = false;
        m_State->repo = nullptr;
        dropped_executor = std::move(m_State->client_executor);
        dropped_pending.swap(m_State->pending_commits);
        m_State->flush_scheduled = false;
        const std::lock_guard lock{m_State->in_flight_lock};
        m_State->alive.store(false, std::memory_order_release);
        for( const auto &slot : m_Slots ) {
            if( slot.state == SlotState::Production && slot.production != nullptr ) {
                slot.production->must_stop = true;
                to_release.emplace_back(slot.production);
            }
        }
        // Also release slots for workers whose slots were already unregistered (e.g. after navigating away).
        for( auto &ctx : m_State->in_flight_contexts ) {
            ctx->must_stop = true;
            to_release.emplace_back(std::move(ctx));
        }
        m_State->in_flight_contexts.clear();
    }
    if( m_ProductionQueue ) {
        m_ProductionQueue->CancelPending();
    }
    for( const auto &ctx : to_release )
        ctx->ReleaseSlot();
    dropped_pending.clear();
    if( m_ProductionQueue ) {
        // GCDLimitedConcurrentQueue's destructor calls dispatch_group_wait(), which must stay
        // synchronous for direct queue users/tests; offload teardown off the main thread here
        // because all worker-accessed state lives in m_State (shared_ptr).
        if( dynamic_cast<GCDLimitedConcurrentQueue *>(m_ProductionQueue.get()) != nullptr ) {
            dispatch_to_background([q = std::move(m_ProductionQueue)]() mutable { q.reset(); });
        }
        else {
            m_ProductionQueue.reset();
        }
    }
}

bool IconRepositoryImpl::IsValidSlot(SlotKey _key) const
{
    return _key != InvalidKey && ToIndex(_key) < static_cast<int>(m_Slots.size()) && IsSlotUsed(m_Slots[ToIndex(_key)]);
}

NSImage *IconRepositoryImpl::AvailableIconForSlot(SlotKey _key) const
{
    if( !IsValidSlot(_key) )
        return nil;

    const auto slot_index = ToIndex(_key);
    const auto &slot = m_Slots[slot_index];
    return slot.icon;
}

NSImage *IconRepositoryImpl::AvailableIconForListingItem(const VFSListingItem &_item) const
{
    return BestFromLookupResult(
        m_State->icon_builder->LookupExistingIcon(_item, m_State->icon_px_size.load(std::memory_order_acquire)));
}

IconRepositoryImpl::SlotKey IconRepositoryImpl::Register(const VFSListingItem &_item)
{
    if( NumberOfUsedSlots() == m_Capacity )
        return InvalidKey;

    const auto new_slot_ind = AllocateSlot();
    if( new_slot_ind < 0 )
        return InvalidKey;

    const auto lr =
        m_State->icon_builder->LookupExistingIcon(_item, m_State->icon_px_size.load(std::memory_order_acquire));
    auto &slot = m_Slots[new_slot_ind];
    slot.icon = BestFromLookupResult(lr);
    if( lr.is_final ) {
        // Exact final icon is already known (e.g. EF_NO_XATTRS regular file with exact cached
        // extension icon): mark slot up-to-date so ScheduleIconProduction skips background work.
        slot.state = SlotState::Production;
        slot.px_size_gen = m_PxSizeGeneration;
        slot.file_size = _item.Size();
        slot.file_mtime = _item.MTime();
        slot.file_mode = _item.UnixMode();
        slot.file_flags = _item.UnixFlags();
    }
    else {
        slot.state = SlotState::Initial;
    }

    return FromIndex(new_slot_ind);
}

std::vector<IconRepositoryImpl::SlotKey> IconRepositoryImpl::AllSlots() const
{
    std::vector<SlotKey> slot_keys;
    slot_keys.reserve(NumberOfUsedSlots());
    for( size_t i = 0, e = m_Slots.size(); i != e; ++i )
        if( IsSlotUsed(m_Slots[i]) )
            slot_keys.emplace_back(FromIndex(static_cast<int>(i)));
    return slot_keys;
}

void IconRepositoryImpl::Unregister(SlotKey _key)
{
    if( !IsValidSlot(_key) )
        return;
    const auto index = ToIndex(_key);
    auto &slot = m_Slots[index];
    base::intrusive_ptr<WorkerContext> cancelled = std::move(slot.production);
    m_FreeSlotsIndices.push(index);
    slot = Slot{};
    if( cancelled ) {
        cancelled->must_stop = true;
        {
            const std::lock_guard lock{m_State->in_flight_lock};
            std::erase(m_State->in_flight_contexts, cancelled);
        }
        cancelled->ReleaseSlot();
    }
}

void IconRepositoryImpl::ScheduleIconProduction(SlotKey _key, const VFSListingItem &_item)
{
    if( !IsValidSlot(_key) )
        return;

    const auto slot_index = ToIndex(_key);
    auto &slot = m_Slots[slot_index];

    if( slot.production != nullptr ) {
        if( slot.px_size_gen == m_PxSizeGeneration )
            return; // there is already an ongoing production at the current pixel size
        // Pixel size changed while an earlier request was in flight: supersede it cleanly.
        base::intrusive_ptr<WorkerContext> old_prod = std::move(slot.production);
        old_prod->must_stop = true;
        {
            const std::lock_guard lock{m_State->in_flight_lock};
            std::erase(m_State->in_flight_contexts, old_prod);
        }
        old_prod->ReleaseSlot();
    }

    if( slot.state == SlotState::Production && slot.px_size_gen == m_PxSizeGeneration && !HasFileChanged(slot, _item) )
        return; // nothing to do

    const auto context = base::intrusive_ptr{new WorkerContext};
    context->item = _item;

    slot.production = context;
    slot.px_size_gen = m_PxSizeGeneration;
    slot.file_size = _item.Size();
    slot.file_mtime = _item.MTime();
    slot.file_mode = _item.UnixMode();
    slot.file_flags = _item.UnixFlags();
    slot.state = SlotState::Production;

    struct EvictionResetGuard {
        std::shared_ptr<SharedState> state;
        int slot_index = 0;
        base::intrusive_ptr<WorkerContext> context;
        std::atomic_bool started{false};

        ~EvictionResetGuard()
        {
            if( started.load(std::memory_order_acquire) || !state->alive.load(std::memory_order_acquire) )
                return;
            context->must_stop.store(true, std::memory_order_release);
            std::shared_ptr<Executor> executor;
            {
                const std::lock_guard lock{state->repo_lock};
                if( state->repo_alive )
                    executor = state->client_executor;
            }
            if( !executor )
                return;
            // Reset the evicted slot back to Initial on the client executor so scrolling back to it can reschedule.
            executor->Execute([state = this->state, slot_index = this->slot_index, context = this->context] {
                const std::lock_guard lock{state->repo_lock};
                if( !state->repo_alive || state->repo == nullptr )
                    return;
                IconRepositoryImpl *const repo = state->repo;
                if( !repo->IsValidSlot(FromIndex(slot_index)) )
                    return;
                auto &s = repo->m_Slots[slot_index];
                if( s.production.get() == context.get() ) {
                    s.production.reset();
                    s.state = SlotState::Initial;
                }
            });
        }
    };
    auto guard = std::make_shared<EvictionResetGuard>();
    guard->state = m_State;
    guard->slot_index = slot_index;
    guard->context = context;

    auto work_block = [state = m_State, slot_index, context, guard = std::move(guard)](std::function<void()> _on_done) {
        guard->started.store(true, std::memory_order_release);
        if( !state->alive.load(std::memory_order_acquire) || context->must_stop ) {
            if( _on_done )
                _on_done();
            return;
        }

        StartRealIconProduction(state, slot_index, context, std::move(_on_done));
    };
    if( !m_ProductionQueue->ExecuteAsyncBounded(std::move(work_block), m_MaxQueueLength) ) {
        slot.production.reset();
        slot.state = SlotState::Initial;
    }
}

void IconRepositoryImpl::StartRealIconProduction(const std::shared_ptr<SharedState> &_state,
                                                 int _slot_index,
                                                 const base::intrusive_ptr<WorkerContext> &_context,
                                                 std::function<void()> _on_done)
{
    // Attach the async slot-release callback without blocking any GCD worker thread;
    // the concurrency slot stays occupied until BuildRealIconAsync finishes, the slot is
    // unregistered/superseded, the repository is destroyed, or the shared timeout sweep fires.
    {
        bool already_released = false;
        std::function<void()> immediate_release;
        {
            const std::lock_guard slot_guard{_context->slot_lock};
            if( _context->slot_released ) {
                already_released = true;
                immediate_release = std::move(_on_done);
            }
            else {
                _context->release_slot = std::move(_on_done);
            }
        }
        if( already_released ) {
            if( immediate_release )
                immediate_release();
            return;
        }
    }

    {
        bool stopped = false;
        {
            const std::lock_guard lock{_state->in_flight_lock};
            if( !_state->alive.load(std::memory_order_acquire) || _context->must_stop )
                stopped = true;
            else
                _state->in_flight_contexts.emplace_back(_context);
        }
        if( stopped ) {
            _context->ReleaseSlot();
            return;
        }
    }

    {
        const uint64_t timeout_token =
            detail::RequestTimeoutManager::Shared().Register(std::chrono::seconds{20}, [_state, _context] {
                if( _state->alive.load(std::memory_order_acquire) && !_context->must_stop )
                    Log::Error("Icon production timed out for '{}'", _context->item.Path());
                {
                    const std::lock_guard lock{_state->in_flight_lock};
                    std::erase(_state->in_flight_contexts, _context);
                }
                _context->ReleaseSlot();
            });
        bool already_released = false;
        {
            const std::lock_guard slot_guard{_context->slot_lock};
            if( _context->slot_released )
                already_released = true;
            else
                _context->timeout_token = timeout_token;
        }
        if( already_released ) {
            detail::RequestTimeoutManager::Shared().Unregister(timeout_token);
            return;
        }
    }

    {
        const int px_size = _state->icon_px_size.load(std::memory_order_acquire);
        _state->icon_builder->BuildRealIconAsync(
            _context->item,
            px_size,
            [_state, _slot_index, _context](IconBuilder::BuildResult result) {
                {
                    const std::lock_guard lock{_state->in_flight_lock};
                    std::erase(_state->in_flight_contexts, _context);
                }
                if( _state->alive.load(std::memory_order_acquire) && !_context->must_stop ) {
                    _context->result_filetype = result.filetype;
                    _context->result_thumbnail = result.thumbnail;
                    std::shared_ptr<Executor> executor_to_schedule;
                    {
                        const std::lock_guard lock{_state->repo_lock};
                        if( _state->repo_alive && !_context->must_stop && _state->client_executor ) {
                            _state->pending_commits.push_back(PendingCommit{
                                .slot_index = _slot_index,
                                .context = _context,
                            });
                            if( !_state->flush_scheduled ) {
                                _state->flush_scheduled = true;
                                executor_to_schedule = _state->client_executor;
                            }
                        }
                    }
                    if( executor_to_schedule ) {
                        executor_to_schedule->Execute([_state] { FlushPendingCommits(_state); });
                    }
                }
                _context->ReleaseSlot();
            },
            [_state, _context] {
                return !_state->alive.load(std::memory_order_acquire) || _context->must_stop.load();
            });
    }
}

void IconRepositoryImpl::FlushPendingCommits(const std::shared_ptr<SharedState> &_state)
{
    std::vector<PendingCommit> batch;
    {
        const std::lock_guard lock{_state->repo_lock};
        batch.swap(_state->pending_commits);
        _state->flush_scheduled = false;
        if( !_state->repo_alive || _state->repo == nullptr )
            return;
    }

    for( const auto &pending : batch ) {
        CommitNotification notify;
        {
            const std::lock_guard lock{_state->repo_lock};
            if( !_state->repo_alive || _state->repo == nullptr )
                return;
            if( pending.context->must_stop )
                continue;
            if( _state->repo->IsValidSlot(FromIndex(pending.slot_index)) )
                notify = _state->repo->CommitProductionResultLocked(pending.slot_index, *pending.context);
        }
        if( notify.updated && notify.callback && *notify.callback )
            (*notify.callback)(notify.key, notify.icon);
    }
}

IconRepositoryImpl::CommitNotification IconRepositoryImpl::CommitProductionResultLocked(int _slot_index,
                                                                                        WorkerContext &_ctx)
{
    if( _ctx.must_stop )
        return {};

    auto &slot = m_Slots[_slot_index];
    // A timed-out or superseded callback may arrive after a newer production has taken the slot.
    if( slot.production.get() != &_ctx )
        return {};

    slot.production.reset();
    const bool updated = RefreshImages(slot, _ctx);
    if( !updated )
        return {};

    return CommitNotification{
        .updated = true,
        .key = FromIndex(_slot_index),
        .icon = slot.icon,
        .callback = m_IconUpdatedCallback,
    };
}

void IconRepositoryImpl::SetUpdateCallback(std::function<void(SlotKey, NSImage *)> _on_icon_updated)
{
    using F = std::function<void(SlotKey, NSImage *)>;
    m_IconUpdatedCallback = std::make_shared<F>(std::move(_on_icon_updated));
}

void IconRepositoryImpl::SetPxSize(int _px_size)
{
    const int prev = m_State->icon_px_size.exchange(_px_size, std::memory_order_acq_rel);
    if( prev != _px_size ) {
        ++m_PxSizeGeneration;
        if( m_PxSizeGeneration == 0 ) {
            m_PxSizeGeneration = 1;
            for( auto &slot : m_Slots )
                slot.px_size_gen = 0;
        }
    }
}

int IconRepositoryImpl::NumberOfUsedSlots() const
{
    assert(m_FreeSlotsIndices.size() <= m_Slots.size());
    return static_cast<int>(m_Slots.size() - m_FreeSlotsIndices.size());
}

int IconRepositoryImpl::AllocateSlot()
{
    if( !m_FreeSlotsIndices.empty() ) {
        const auto free_slot_index = m_FreeSlotsIndices.top();
        m_FreeSlotsIndices.pop();
        return free_slot_index;
    }
    else if( static_cast<int>(m_Slots.size()) < m_Capacity ) {
        m_Slots.emplace_back();
        return static_cast<int>(m_Slots.size()) - 1;
    }
    else
        return -1;
}

bool IconRepositoryImpl::RefreshImages(Slot &_slot, const WorkerContext &_ctx)
{
    if( _ctx.result_thumbnail != nil ) {
        if( _ctx.result_thumbnail != _slot.icon ) {
            _slot.icon = _ctx.result_thumbnail;
            return true;
        }
    }

    if( _ctx.result_filetype != nil ) {
        if( _ctx.result_filetype != _slot.icon ) {
            _slot.icon = _ctx.result_filetype;
            return true;
        }
    }

    return false;
}

bool IconRepositoryImpl::IsSlotUsed(const Slot &_slot)
{
    return _slot.state != SlotState::Empty;
}

IconRepository::SlotKey IconRepositoryImpl::FromIndex(int _index)
{
    assert(_index < std::numeric_limits<SlotKey>::max());
    return SlotKey(_index + 1);
}

int IconRepositoryImpl::ToIndex(SlotKey _key)
{
    return _key - 1;
}

bool IconRepositoryImpl::HasFileChanged(const Slot &_slot, const VFSListingItem &_item)
{
    return _slot.file_size != _item.Size() || _slot.file_mtime != _item.MTime() ||
           _slot.file_mode != _item.UnixMode() || _slot.file_flags != _item.UnixFlags();
}

static NSImage *BestFromLookupResult(const IconBuilder::LookupResult &_lr)
{
    if( _lr.thumbnail != nil )
        return _lr.thumbnail;
    if( _lr.filetype != nil )
        return _lr.filetype;
    return _lr.generic;
}

} // namespace nc::vfsicon
