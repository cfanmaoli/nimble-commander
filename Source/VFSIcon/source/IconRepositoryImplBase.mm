// Copyright (C) 2018-2022 Michael Kazakov. Subject to GNU General Public License version 3.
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

Base::GCDLimitedConcurrentQueue::GCDLimitedConcurrentQueue(short _concurrency_limit) : m_Concurrency(_concurrency_limit)
{
    if( _concurrency_limit < 1 ) {
        auto msg = "GCDLimitedConcurrentQueue: _concurrency_limit can't be less than 1";
        throw std::logic_error(msg);
    }
    m_Group = dispatch_group_create();
    m_Queue = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
}

Base::GCDLimitedConcurrentQueue::~GCDLimitedConcurrentQueue()
{
    dispatch_group_wait(m_Group, DISPATCH_TIME_FOREVER);
}

void Base::GCDLimitedConcurrentQueue::CancelPending()
{
    std::deque<std::function<void()>> dropped;
    {
        const auto lock = std::lock_guard{m_AwaitingLock};
        dropped.swap(m_Awaiting);
    }
    // Destroy dropped blocks outside m_AwaitingLock so any RAII teardown hooks cannot deadlock.
    dropped.clear();
}

void Base::GCDLimitedConcurrentQueue::Execute(std::function<void()> _block)
{
    if( _block == nullptr )
        return;

    const auto lock = std::lock_guard{m_AwaitingLock};

    if( m_Scheduled < m_Concurrency ) {
        m_Scheduled++;
        DispatchForAsynExecution(std::move(_block));
    }
    else {
        m_Awaiting.emplace_back(std::move(_block));
    }
}

int Base::GCDLimitedConcurrentQueue::QueueLength() const
{
    const auto lock = std::lock_guard{m_AwaitingLock};
    return static_cast<int>(m_Awaiting.size());
}

bool Base::GCDLimitedConcurrentQueue::EvictOldest()
{
    std::function<void()> victim;
    {
        const auto lock = std::lock_guard{m_AwaitingLock};
        if( m_Awaiting.empty() )
            return false;
        victim = std::move(m_Awaiting.front());
        m_Awaiting.pop_front();
    }
    // Destroy victim outside m_AwaitingLock so any RAII eviction hook cannot deadlock.
    return true;
}

bool Base::GCDLimitedConcurrentQueue::ExecuteBounded(std::function<void()> _block, int _max_queue_length)
{
    if( _block == nullptr )
        return true;

    std::vector<std::function<void()>> victims;
    {
        const auto lock = std::lock_guard{m_AwaitingLock};
        if( m_Scheduled < m_Concurrency ) {
            m_Scheduled++;
            DispatchForAsynExecution(std::move(_block));
            return true;
        }
        if( _max_queue_length <= 0 )
            return false;
        while( static_cast<int>(m_Awaiting.size()) >= _max_queue_length ) {
            victims.emplace_back(std::move(m_Awaiting.front()));
            m_Awaiting.pop_front();
        }
        m_Awaiting.emplace_back(std::move(_block));
    }
    // Destroy any evicted victims outside m_AwaitingLock so RAII eviction hooks cannot deadlock.
    return true;
}

void Base::GCDLimitedConcurrentQueue::RunBlock(const std::function<void()> &_client_block)
{
    try {
        _client_block();
    } catch( std::exception &ex ) {
        Log::Error("RunBlock(): exception caught: '{}'({})", ex.what(), typeid(ex).name());
    } catch( ... ) {
        Log::Error("RunBlock(): unknown exception caught");
    }

    const auto lock = std::lock_guard{m_AwaitingLock};

    if( !m_Awaiting.empty() ) {
        // LIFO scheduling prioritizes the most recently scrolled-into-view items.
        auto new_client_block = std::move(m_Awaiting.back());
        m_Awaiting.pop_back();
        DispatchForAsynExecution(std::move(new_client_block));
    }
    else {
        m_Scheduled--;
    }
}

void Base::GCDLimitedConcurrentQueue::DispatchForAsynExecution(std::function<void()> _client_block)
{
    auto block = [this, client_block = std::move(_client_block)] { RunBlock(client_block); };
    dispatch_group_async(m_Group, m_Queue, std::move(block));
}

} // namespace nc::vfsicon::detail
