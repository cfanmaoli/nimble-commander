// Copyright (C) 2018-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Helpers.h"
#include "../PanelController.h"
#include <NimbleCommander/Core/VFSInstancePromise.h>
#include <Panel/PanelData.h>
#include <Utility/PathManip.h>
#include <Base/dispatch_cpp.h>
#include <cerrno>

namespace nc::panel::actions {

AsyncVFSPromiseRestorer::AsyncVFSPromiseRestorer(PanelController *_panel, nc::core::VFSInstanceManager &_instance_mgr)
    : m_Panel(_panel), m_InstanceManager(_instance_mgr)
{
}

void AsyncVFSPromiseRestorer::Restore(const nc::core::VFSInstanceManager::Promise &_promise,
                                      SuccessHandler _success_handler,
                                      FailureHandler _failure_handler)
{
    auto task = [&manager = m_InstanceManager,
                 promise = _promise,
                 success = std::move(_success_handler),
                 failure = std::move(_failure_handler)](const std::function<bool()> &_is_cancelled) {
        if( _is_cancelled && _is_cancelled() )
            return;
        VFSHostPtr host;
        try {

            host = manager.RetrieveVFS(promise, _is_cancelled);

        } catch( ErrorException &ex ) {
            if( failure != nullptr && !(_is_cancelled && _is_cancelled()) )
                failure(ex.error());
            return;
        }

        if( _is_cancelled && _is_cancelled() )
            return;
        if( !host ) {
            if( failure != nullptr )
                failure(Error{Error::POSIX, EIO});
            return;
        }
        if( success != nullptr )
            success(host);
    };

    [m_Panel commitCancelableLoadingTask:std::move(task)];
}

AsyncPersistentLocationRestorer::AsyncPersistentLocationRestorer(PanelController *_panel,
                                                                 nc::core::VFSInstanceManager &_instance_mgr,
                                                                 nc::panel::NetworkConnectionsManager &_net_mgr)
    : m_Panel(_panel), m_InstanceManager(_instance_mgr), m_NetConnManager(_net_mgr)
{
}

void AsyncPersistentLocationRestorer::Restore(const nc::panel::PersistentLocation &_location,
                                              SuccessHandler _success_handler,
                                              FailureHandler _failure_handler)
{
    auto task = [&manager = m_InstanceManager,
                 &netmgr = m_NetConnManager,
                 location = _location,
                 success = std::move(_success_handler),
                 failure = std::move(_failure_handler)](const std::function<bool()> &_is_cancelled) {
        if( _is_cancelled && _is_cancelled() )
            return;
        PanelDataPersistency persistency(netmgr);
        const std::expected<VFSHostPtr, Error> exp_host = persistency.CreateVFSFromLocation(location, manager);

        // Restoration itself may not be interruptible; don't deliver its result after cancellation.
        if( _is_cancelled && _is_cancelled() )
            return;
        if( !exp_host ) {
            if( failure != nullptr )
                failure(exp_host.error());
            return;
        }

        if( !*exp_host ) {
            if( failure != nullptr )
                failure(Error{Error::POSIX, EIO});
            return;
        }
        if( success != nullptr )
            success(*exp_host);
    };

    [m_Panel commitCancelableLoadingTask:std::move(task)];
}

DeselectorViaOpNotification::DeselectorViaOpNotification(PanelController *_pc)
    : m_Cancelled(false), m_Panel(_pc), m_Generation(_pc.dataGeneration)
{
    auto &listing = _pc.data.Listing();
    if( listing.IsUniform() )
        m_ExpectedUniformDirectory = listing.Directory();
}

void DeselectorViaOpNotification::Handle(nc::ops::ItemStateReport _report) const
{
    dispatch_assert_background_queue();
    if( _report.status == nc::ops::ItemStatus::Skipped )
        return;
    if( m_Cancelled.load(std::memory_order_relaxed) )
        return;
    if( !m_ExpectedUniformDirectory.empty() ) {
        // the original listing was uniform so we can check the directory and quickly exit
        // without comming a task on the main thread. this helps to ignore enclosed items located
        // deeper in a file hierarchy.
        const std::string_view parent = utility::PathManip::Parent(_report.path);
        if( m_ExpectedUniformDirectory != parent )
            return;
    }

    bool should_schedule = false;
    {
        const std::lock_guard lock{m_BatchLock};
        if( m_Cancelled.load(std::memory_order_relaxed) )
            return;
        m_Pending.push_back(PendingItem{.host = &_report.host, .path = std::string(_report.path)});
        if( !m_FlushScheduled ) {
            m_FlushScheduled = true;
            should_schedule = true;
        }
    }

    if( should_schedule ) {
        auto me = shared_from_this();
        dispatch_to_main_queue_after(std::chrono::milliseconds{33}, [me = std::move(me)] { me->FlushPending(); });
    }
}

// Coalesces all items processed between main-thread turns into a single selection mutation + redraw.
// fun fact: PendingItem::host can be a dangling pointer and is used only as a key.
void DeselectorViaOpNotification::FlushPending() const
{
    dispatch_assert_main_queue();
    std::vector<PendingItem> batch;
    {
        const std::lock_guard lock{m_BatchLock};
        batch.swap(m_Pending);
        m_FlushScheduled = false;
    }
    if( batch.empty() )
        return;

    PanelController *const panel = m_Panel;
    if( panel == nil || panel.dataGeneration != m_Generation ) {
        m_Cancelled.store(true, std::memory_order_relaxed);
        const std::lock_guard lock{m_BatchLock};
        m_Pending.clear();
        return;
    }

    const auto &data = panel.data;
    const auto &listing = data.Listing();
    std::vector<int> indices_to_deselect;
    indices_to_deselect.reserve(batch.size());

    if( listing.IsUniform() ) {
        for( const auto &item : batch ) {
            assert(utility::PathManip::Parent(item.path) == listing.Directory());
            const std::string_view filename = utility::PathManip::Filename(item.path);
            const int indx = data.SortedIndexForName(filename);
            if( indx >= 0 )
                indices_to_deselect.push_back(indx);
        }
    }
    else {
        for( const auto &item : batch ) {
            const std::string_view filename = utility::PathManip::Filename(item.path);
            const std::string_view parent = utility::PathManip::Parent(item.path);
            const std::span<const unsigned> raw_indices = data.RawIndicesForName(filename);
            for( const unsigned raw_indx : raw_indices ) {
                if( listing.Directory(raw_indx) != parent )
                    continue;
                if( listing.Host(raw_indx).get() != item.host )
                    continue;

                const int indx = data.SortedIndexForRawIndex(static_cast<int>(raw_indx));
                if( indx >= 0 )
                    indices_to_deselect.push_back(indx);
                break;
            }
        }
    }

    if( !indices_to_deselect.empty() )
        [panel deselectItemsAtSortedIndices:indices_to_deselect];
}

} // namespace nc::panel::actions
