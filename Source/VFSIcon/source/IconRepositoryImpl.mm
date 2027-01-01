// Copyright (C) 2018-2021 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/IconRepositoryImpl.h>
#include <VFSIcon/Log.h>
#include <Base/algo.h>
#include <Base/dispatch_cpp.h>

namespace nc::vfsicon {

static NSImage *BestFromLookupResult(const IconBuilder::LookupResult &_lr);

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
    if( m_State ) {
        const std::lock_guard repo_guard{m_State->repo_lock};
        m_State->repo_alive = false;
        m_State->repo = nullptr;
        dropped_executor = std::move(m_State->client_executor);
        const std::lock_guard lock{m_State->in_flight_lock};
        m_State->alive.store(false, std::memory_order_release);
        for( const auto &slot : m_Slots ) {
            if( slot.state == SlotState::Production && slot.production != nullptr ) {
                slot.production->must_stop = true;
                slot.production->ReleaseWait();
            }
        }
        // Also wake workers whose slots were already unregistered (e.g. after navigating away),
        // otherwise draining the queue could stall until the 20s timeout.
        for( const auto &ctx : m_State->in_flight_contexts ) {
            ctx->must_stop = true;
            ctx->ReleaseWait();
        }
    }
    if( m_ProductionQueue ) {
        m_ProductionQueue->CancelPending();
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

    auto &slot = m_Slots[new_slot_ind];
    slot.state = SlotState::Initial;
    slot.icon = BestFromLookupResult(
        m_State->icon_builder->LookupExistingIcon(_item, m_State->icon_px_size.load(std::memory_order_acquire)));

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
    if( slot.production ) {
        slot.production->must_stop = true;
        slot.production->ReleaseWait();
    }
    m_FreeSlotsIndices.push(index);
    slot = Slot{};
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
        slot.production->must_stop = true;
        slot.production->ReleaseWait();
        slot.production.reset();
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

    auto work_block = [state = m_State, slot_index, context, guard = std::move(guard)] {
        guard->started.store(true, std::memory_order_release);
        if( !state->alive.load(std::memory_order_acquire) || context->must_stop )
            return;

        StartRealIconProduction(state, slot_index, context);
    };
    if( !m_ProductionQueue->ExecuteBounded(std::move(work_block), m_MaxQueueLength) ) {
        slot.production.reset();
        slot.state = SlotState::Initial;
    }
}

void IconRepositoryImpl::StartRealIconProduction(const std::shared_ptr<SharedState> &_state,
                                                 int _slot_index,
                                                 const base::intrusive_ptr<WorkerContext> &_context)
{
    // Keep the production queue's concurrency slot occupied until the async builder completes,
    // while allowing teardown/unregister to wake in-flight waiters immediately so closing a panel
    // never stalls on slow or stalled QuickLook requests.
    {
        const std::lock_guard lock{_state->in_flight_lock};
        if( !_state->alive.load(std::memory_order_acquire) || _context->must_stop )
            return;
        _state->in_flight_contexts.emplace_back(_context);
    }
    const auto unregister_inflight = at_scope_end([_state, _context] {
        const std::lock_guard lock{_state->in_flight_lock};
        std::erase(_state->in_flight_contexts, _context);
    });

    const int px_size = _state->icon_px_size.load(std::memory_order_acquire);
    _state->icon_builder->BuildRealIconAsync(
        _context->item,
        px_size,
        [_state, _slot_index, _context](IconBuilder::BuildResult result) {
            if( _state->alive.load(std::memory_order_acquire) && !_context->must_stop ) {
                _context->result_filetype = result.filetype;
                _context->result_thumbnail = result.thumbnail;
                std::shared_ptr<Executor> executor;
                {
                    const std::lock_guard lock{_state->repo_lock};
                    if( _state->repo_alive && !_context->must_stop )
                        executor = _state->client_executor;
                }
                if( executor ) {
                    executor->Execute([_state, _slot_index, _context] {
                        CommitNotification notify;
                        {
                            const std::lock_guard lock{_state->repo_lock};
                            if( !_state->repo_alive || _state->repo == nullptr || _context->must_stop )
                                return;
                            if( _state->repo->IsValidSlot(FromIndex(_slot_index)) )
                                notify = _state->repo->CommitProductionResultLocked(_slot_index, *_context);
                        }
                        if( notify.updated && notify.callback && *notify.callback )
                            (*notify.callback)(notify.key, notify.icon);
                    });
                }
            }
            _context->ReleaseWait();
        },
        [_state, _context] { return !_state->alive.load(std::memory_order_acquire) || _context->must_stop.load(); });
    const auto wait_result =
        dispatch_semaphore_wait(_context->wait_semaphore, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
    if( wait_result != 0 && _state->alive.load(std::memory_order_acquire) && !_context->must_stop )
        Log::Error("Icon production timed out for '{}'", _context->item.Path());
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
