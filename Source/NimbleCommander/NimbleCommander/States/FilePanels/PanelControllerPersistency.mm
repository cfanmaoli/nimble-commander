// Copyright (C) 2018-2025 Michael Kazakov. Subject to GNU General Public License version 3.
#include "PanelControllerPersistency.h"
#include "PanelController.h"
#include <Panel/PanelData.h>
#include "PanelDataOptionsPersistence.h"
#include "PanelDataPersistency.h"
#include <VFS/Native.h>
#include <Base/CommonPaths.h>
#include <Config/Json.h>
#include <Base/dispatch_cpp.h>
#include <Utility/PathManip.h>
#include <NimbleCommander/Bootstrap/AppDelegate.h>
#include <NimbleCommander/Bootstrap/NativeVFSHostInstance.h>

namespace nc::panel {

static const auto g_RestorationDataKey = "data";
static const auto g_RestorationSortingKey = "sorting";
static const auto g_RestorationLayoutKey = "layout";

ControllerStateJSONEncoder::ControllerStateJSONEncoder(PanelController *_panel, PanelDataPersistency &_persistency)
    : m_Panel(_panel), m_Persistency(_persistency)
{
}

config::Value ControllerStateJSONEncoder::Encode(ControllerStateEncoding::Options _options)
{
    assert(dispatch_is_main_queue());
    config::Value json(config::kObjectType);

    if( _options & ControllerStateEncoding::EncodeContentState ) {
        config::Value path{config::kNullType};
        if( !m_Panel.data.IsLoaded() && m_Panel.pendingInitialLocation ) {
            path = m_Persistency.LocationToJSON(*m_Panel.pendingInitialLocation);
        }
        else if( m_Panel.isFlatView ) {
            // The flat view is a temporary listing; the panel should come back as the directory it
            // was flattened from, rather than losing its contents entirely.
            const VFSHostPtr &host = m_Panel.flatViewHost;
            if( host != nullptr )
                path = m_Persistency.EncodeVFSPath(*host, m_Panel.flatViewRoot);
        }
        else {
            path = m_Persistency.EncodeVFSPath(m_Panel.data.Listing());
        }

        if( path.GetType() != config::kNullType )
            json.AddMember(g_RestorationDataKey, std::move(path));
        else
            return config::Value{config::kNullType};
    }

    if( _options & ControllerStateEncoding::EncodeDataOptions ) {
        json.AddMember(g_RestorationSortingKey, data::OptionsExporter{m_Panel.data}.Export());
    }

    if( _options & ControllerStateEncoding::EncodeViewOptions ) {
        json.AddMember(g_RestorationLayoutKey, config::Value(m_Panel.layoutIndex));
    }

    return json;
}

ControllerStateJSONDecoder::ControllerStateJSONDecoder(const utility::NativeFSManager &_fs_manager,
                                                       nc::core::VFSInstanceManager &_vfs_instance_manager,
                                                       PanelDataPersistency &_persistency)
    : m_NativeFSManager(_fs_manager), m_VFSInstanceManager(_vfs_instance_manager), m_Persistency(_persistency)
{
}

static void LoadHomeDirectory(PanelController *_panel)
{
    const auto context = std::make_shared<DirectoryChangeRequest>();
    if( NCAppDelegate.me != nil )
        context->VFS = nc::bootstrap::NativeVFSHostInstance().SharedPtr();
    context->PerformAsynchronous = true;
    context->RequestedDirectory = base::CommonPaths::Home();
    [_panel GoToDirWithContext:context];
}

static void EnsureNonEmptyStateAsync(PanelController *_panel)
{
    if( !_panel.data.IsLoaded() ) {
        // the VFS was not recovered.
        // we should not leave panel in empty/dummy state,
        // lets go to home directory as a fallback path
        dispatch_or_run_in_main_queue([=] { LoadHomeDirectory(_panel); });
    }
}

static void RecoverSavedPathAtVFSAsync(const VFSHostPtr &_host, const std::string &_path, PanelController *_panel)
{
    const auto shared_request = std::make_shared<DirectoryChangeRequest>();
    const auto req_epoch = std::make_shared<uint64_t>(0);
    auto &ctx = *shared_request;
    ctx.VFS = _host;
    ctx.PerformAsynchronous = true;
    ctx.RequestedDirectory = _path;
    ctx.LoadingResultEpoch = req_epoch;
    __weak PanelController *const weak_panel = _panel;
    ctx.LoadingResultCallback = [_host, _path, weak_panel, req_epoch](const std::expected<void, Error> &_result) {
        PanelController *const panel = weak_panel;
        if( panel == nil || [panel navigationEpoch] != *req_epoch )
            return;
        if( !_result && !nc::IsCancellation(_result.error()) && !panel.data.IsLoaded() ) {
            // failed to load a listing on this VFS on specified path
            // will try upper directories on this VFS up to the root,
            // in case if everyone fails we will fallback to Home Directory on native
            // VFS.
            const auto fs_path = std::filesystem::path{EnsureNoTrailingSlash(_path)};
            if( fs_path.has_parent_path() && fs_path.parent_path() != fs_path ) {
                const auto upper_dir = fs_path.parent_path().native();
                dispatch_to_main_queue([_host, upper_dir, weak_panel, req_epoch] {
                    PanelController *const pc = weak_panel;
                    if( pc == nil || [pc navigationEpoch] != *req_epoch )
                        return;
                    RecoverSavedPathAtVFSAsync(_host, upper_dir, pc);
                });
            }
            else {
                dispatch_to_main_queue([weak_panel, req_epoch] {
                    PanelController *const pc = weak_panel;
                    if( pc == nil || [pc navigationEpoch] != *req_epoch )
                        return;
                    LoadHomeDirectory(pc);
                });
            }
        }
    };
    [_panel GoToDirWithContext:shared_request];
}

/**
 * This is a pessimistic procedure which task is to allow synchronous panel loading only when
 * following is true:
 *   - the FS is Native
 *   - Native FS description can be retrieved
 *   - the volume is attached directly and isn't removable
 */
bool ControllerStateJSONDecoder::AllowSyncRecovery(const PersistentLocation &_location) const
{
    if( !_location.is_native() )
        return false;

    const auto &path = _location.path;
    const auto fs_info = m_NativeFSManager.VolumeFromPath(path);
    if( fs_info == nullptr )
        return false;

    const auto mount_flags = fs_info->mount_flags;
    return !mount_flags.ejectable && !mount_flags.removable && mount_flags.local && mount_flags.internal;
}

void ControllerStateJSONDecoder::RecoverSavedContentSync(const PersistentLocation &_location, PanelController *_panel)
{
    const std::expected<VFSHostPtr, Error> exp_host =
        m_Persistency.CreateVFSFromLocation(_location, m_VFSInstanceManager);
    if( !exp_host ) {
        EnsureNonEmptyStateAsync(_panel);
        return;
    }
    const VFSHostPtr &host = *exp_host;

    auto &path = _location.path;
    const auto request = std::make_shared<DirectoryChangeRequest>();
    request->VFS = host;
    request->PerformAsynchronous = false;
    request->RequestedDirectory = _location.path;
    request->LoadingResultCallback = [host, path, _panel](const std::expected<void, Error> &_result) {
        if( !_result && !nc::IsCancellation(_result.error()) && !_panel.data.IsLoaded() ) {
            // failed to load a listing on this VFS on specified path
            // will try upper directories on this VFS up to the root,
            // in case if everyone fails we will fallback to Home Directory on native VFS.
            const auto fs_path = std::filesystem::path{EnsureNoTrailingSlash(path)};

            if( fs_path.has_parent_path() && fs_path.parent_path() != fs_path ) {
                const auto upper_dir = fs_path.parent_path().native();
                dispatch_or_run_in_main_queue([=] { RecoverSavedPathAtVFSAsync(host, upper_dir, _panel); });
            }
            else {
                dispatch_or_run_in_main_queue([=] { LoadHomeDirectory(_panel); });
            }
        }
    };
    [_panel GoToDirWithContext:request];
}

static void CommitSavedContentRecoveryAsync(PersistentLocation _location,
                                            PanelController *_panel,
                                            PanelDataPersistency &_persistency,
                                            nc::core::VFSInstanceManager &_vfs_mgr)
{
    assert(dispatch_is_main_queue());
    const uint64_t expected_epoch = [_panel navigationEpoch];
    __weak PanelController *const weak_panel = _panel;
    auto *const persistency = &_persistency;
    auto *const vfs_mgr = &_vfs_mgr;
    auto workload = [weak_panel, persistency, vfs_mgr, expected_epoch, location = std::move(_location)](
                        const std::function<bool()> &_cancel_checker) {
        if( _cancel_checker && _cancel_checker() )
            return;
        const std::expected<VFSHostPtr, Error> exp_host = persistency->CreateVFSFromLocation(location, *vfs_mgr);
        if( _cancel_checker && _cancel_checker() )
            return;
        if( exp_host && *exp_host != nullptr ) {
            // the VFS was recovered, lets go inside it.
            const VFSHostPtr &host = *exp_host;
            const auto path = location.path;
            dispatch_to_main_queue([weak_panel, host, path, expected_epoch] {
                PanelController *const panel = weak_panel;
                if( panel == nil || [panel navigationEpoch] != expected_epoch )
                    return;
                RecoverSavedPathAtVFSAsync(host, path, panel);
            });
        }
        else {
            dispatch_to_main_queue([weak_panel, expected_epoch] {
                PanelController *const panel = weak_panel;
                if( panel == nil || [panel navigationEpoch] != expected_epoch )
                    return;
                EnsureNonEmptyStateAsync(panel);
            });
        }
    };
    [_panel commitCancelableLoadingTask:std::move(workload)];
}

void ControllerStateJSONDecoder::RecoverSavedContentAsync(PersistentLocation _location, PanelController *_panel)
{
    CommitSavedContentRecoveryAsync(std::move(_location), _panel, m_Persistency, m_VFSInstanceManager);
}

void ControllerStateJSONDecoder::RecoverSavedContent(const config::Value &_saved_state,
                                                     PanelController *_panel,
                                                     bool _allow_sync)
{
    auto location = m_Persistency.JSONToLocation(_saved_state);
    if( location == std::nullopt )
        return;

    if( !_allow_sync ) {
        // Inactive restored tab: defer all VFS/filesystem I/O until the user activates this tab.
        // Capture member references (not `this`) so the deferred closure never dangles if a
        // short-lived ControllerStateJSONDecoder instance is destroyed before tab activation.
        __weak PanelController *const weak_panel = _panel;
        PersistentLocation loc_copy = *location;
        auto *const vfs_mgr = &m_VFSInstanceManager;
        auto *const persistency = &m_Persistency;
        [_panel setDeferredInitialLoad:[weak_panel, vfs_mgr, persistency, loc = std::move(*location)]() mutable {
            PanelController *const pc = weak_panel;
            if( pc == nil )
                return;
            CommitSavedContentRecoveryAsync(std::move(loc), pc, *persistency, *vfs_mgr);
        }
                              location:loc_copy];
        return;
    }

    // Active tab: preserve pending location for state encoding & tab title while loading asynchronously.
    [_panel setPendingInitialLocation:*location];
    if( AllowSyncRecovery(*location) ) {
        const std::expected<VFSHostPtr, Error> exp_host =
            m_Persistency.CreateVFSFromLocation(*location, m_VFSInstanceManager);
        if( exp_host && *exp_host != nullptr ) {
            RecoverSavedPathAtVFSAsync(*exp_host, location->path, _panel);
            return;
        }
    }
    RecoverSavedContentAsync(std::move(*location), _panel);
}

void ControllerStateJSONDecoder::Decode(const config::Value &_state, PanelController *_panel, bool _allow_sync)
{
    assert(dispatch_is_main_queue());

    if( !_state.IsObject() )
        return;

    if( _state.HasMember(g_RestorationSortingKey) )
        [_panel changeDataOptions:[&](data::Model &_data) {
            data::OptionsImporter{_data}.Import(_state[g_RestorationSortingKey]);
        }];

    if( auto layout_index = config::GetOptionalIntFromObject(_state, g_RestorationLayoutKey) )
        _panel.layoutIndex = *layout_index;

    if( const auto it = _state.FindMember(g_RestorationDataKey); it != _state.MemberEnd() ) {
        RecoverSavedContent(it->value, _panel, _allow_sync);
    }
}

} // namespace nc::panel
