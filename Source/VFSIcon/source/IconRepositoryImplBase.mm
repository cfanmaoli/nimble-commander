// Copyright (C) 2018-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <VFSIcon/IconRepositoryImpl.h>
#include <VFSIcon/Log.h>
#include <Base/dispatch_cpp.h>

namespace nc::vfsicon::detail {

using Base = IconRepositoryImplBase;

[[clang::no_destroy]] const std::shared_ptr<Base::Executor> Base::MainQueueExecutor::instance{
    std::make_shared<Base::MainQueueExecutor>()};

void Base::MainQueueExecutor::Execute(std::function<void()> _block)
{
    dispatch_to_main_queue(std::move(_block));
}

Base::GCDLimitedConcurrentQueue::State::State(short _concurrency)
    : concurrency(_concurrency), group(dispatch_group_create()), queue(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0))
{
}

Base::GCDLimitedConcurrentQueue::GCDLimitedConcurrentQueue(short _concurrency_limit)
{
    if( _concurrency_limit < 1 ) {
        auto msg = "GCDLimitedConcurrentQueue: _concurrency_limit can't be less than 1";
        throw std::logic_error(msg);
    }
    m_State = std::make_shared<State>(_concurrency_limit);
}

Base::GCDLimitedConcurrentQueue::~GCDLimitedConcurrentQueue()
{
    std::deque<AsyncWork> dropped;
    {
        const auto lock = std::lock_guard{m_State->awaiting_lock};
        m_State->alive = false;
        dropped.swap(m_State->awaiting);
    }
    // Destroy dropped blocks outside awaiting_lock before waiting for in-flight workers.
    dropped.clear();
    dispatch_group_wait(m_State->group, DISPATCH_TIME_FOREVER);
}

void Base::GCDLimitedConcurrentQueue::CancelPending()
{
    std::deque<AsyncWork> dropped;
    {
        const auto lock = std::lock_guard{m_State->awaiting_lock};
        dropped.swap(m_State->awaiting);
    }
    // Destroy dropped blocks outside awaiting_lock so any RAII teardown hooks cannot deadlock.
    dropped.clear();
}

void Base::GCDLimitedConcurrentQueue::Execute(std::function<void()> _block)
{
    if( _block == nullptr )
        return;

    AsyncWork work = [client_block = std::move(_block)](std::function<void()> _on_done) {
        try {
            client_block();
        } catch( std::exception &ex ) {
            Log::Error("RunBlock(): exception caught: '{}'({})", ex.what(), typeid(ex).name());
        } catch( ... ) {
            Log::Error("RunBlock(): unknown exception caught");
        }
        if( _on_done )
            _on_done();
    };

    const auto lock = std::lock_guard{m_State->awaiting_lock};

    if( m_State->scheduled < m_State->concurrency ) {
        m_State->scheduled++;
        DispatchForAsyncExecution(m_State, std::move(work));
    }
    else {
        m_State->awaiting.emplace_back(std::move(work));
    }
}

int Base::GCDLimitedConcurrentQueue::QueueLength() const
{
    const auto lock = std::lock_guard{m_State->awaiting_lock};
    return static_cast<int>(m_State->awaiting.size());
}

bool Base::GCDLimitedConcurrentQueue::EvictOldest()
{
    AsyncWork victim;
    {
        const auto lock = std::lock_guard{m_State->awaiting_lock};
        if( m_State->awaiting.empty() )
            return false;
        victim = std::move(m_State->awaiting.front());
        m_State->awaiting.pop_front();
    }
    // Destroy victim outside awaiting_lock so any RAII eviction hook cannot deadlock.
    return true;
}

bool Base::GCDLimitedConcurrentQueue::ExecuteBounded(std::function<void()> _block, int _max_queue_length)
{
    if( _block == nullptr )
        return true;

    AsyncWork work = [client_block = std::move(_block)](std::function<void()> _on_done) {
        try {
            client_block();
        } catch( std::exception &ex ) {
            Log::Error("RunBlock(): exception caught: '{}'({})", ex.what(), typeid(ex).name());
        } catch( ... ) {
            Log::Error("RunBlock(): unknown exception caught");
        }
        if( _on_done )
            _on_done();
    };
    return ExecuteAsyncBounded(std::move(work), _max_queue_length);
}

bool Base::GCDLimitedConcurrentQueue::ExecuteAsyncBounded(AsyncWork _block, int _max_queue_length)
{
    if( _block == nullptr )
        return true;

    std::vector<AsyncWork> victims;
    {
        const auto lock = std::lock_guard{m_State->awaiting_lock};
        if( m_State->scheduled < m_State->concurrency ) {
            m_State->scheduled++;
            DispatchForAsyncExecution(m_State, std::move(_block));
            return true;
        }
        if( _max_queue_length <= 0 )
            return false;
        while( static_cast<int>(m_State->awaiting.size()) >= _max_queue_length ) {
            victims.emplace_back(std::move(m_State->awaiting.front()));
            m_State->awaiting.pop_front();
        }
        m_State->awaiting.emplace_back(std::move(_block));
    }
    // Destroy any evicted victims outside awaiting_lock so RAII eviction hooks cannot deadlock.
    return true;
}

void Base::GCDLimitedConcurrentQueue::OnSlotReleased(const std::shared_ptr<State> &_state)
{
    const auto lock = std::lock_guard{_state->awaiting_lock};
    if( _state->alive && !_state->awaiting.empty() ) {
        // LIFO scheduling prioritizes the most recently scrolled-into-view items.
        auto next_work = std::move(_state->awaiting.back());
        _state->awaiting.pop_back();
        DispatchForAsyncExecution(_state, std::move(next_work));
    }
    else {
        _state->scheduled--;
    }
}

void Base::GCDLimitedConcurrentQueue::RunWork(const std::shared_ptr<State> &_state, AsyncWork _work)
{
    auto released = std::make_shared<std::atomic_bool>(false);
    auto on_done = [_state, released]() mutable {
        if( !released->exchange(true, std::memory_order_acq_rel) )
            OnSlotReleased(_state);
    };
    try {
        _work(std::move(on_done));
    } catch( std::exception &ex ) {
        Log::Error("RunWork(): exception caught: '{}'({})", ex.what(), typeid(ex).name());
        if( !released->exchange(true, std::memory_order_acq_rel) )
            OnSlotReleased(_state);
    } catch( ... ) {
        Log::Error("RunWork(): unknown exception caught");
        if( !released->exchange(true, std::memory_order_acq_rel) )
            OnSlotReleased(_state);
    }
}

void Base::GCDLimitedConcurrentQueue::DispatchForAsyncExecution(const std::shared_ptr<State> &_state, AsyncWork _work)
{
    auto block = [state = _state, work = std::move(_work)]() mutable { RunWork(state, std::move(work)); };
    dispatch_group_async(_state->group, _state->queue, std::move(block));
}

} // namespace nc::vfsicon::detail
