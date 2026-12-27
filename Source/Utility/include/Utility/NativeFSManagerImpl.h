// Copyright (C) 2014-2020 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#ifndef __OBJC__
#error this file must be compiled as ObjC++
#endif

#include "NativeFSManager.h"
#include "NativeFSManagerVolumeLookup.h"
#include "DiskUtility.h"
#include "FirmlinksMappingParser.h"

#include <atomic>
#include <chrono>
#include <mutex>

@class NCUtilityNativeFSManagerNotificationsReceiver;

namespace nc::utility {

class NativeFSManagerImpl : public NativeFSManager
{
public:
    NativeFSManagerImpl();
    NativeFSManagerImpl(const NativeFSManagerImpl &) = delete;
    ~NativeFSManagerImpl() override;
    NativeFSManagerImpl &operator=(const NativeFSManagerImpl &) = delete;

    using NativeFSManager::Info;

    std::vector<Info> Volumes() const override;

    Info VolumeFromFD(int _fd) const noexcept override;

    Info VolumeFromPath(std::string_view _path) const noexcept override;

    Info VolumeFromPathFast(std::string_view _path) const noexcept override;

    Info VolumeFromMountPoint(std::string_view _mount_point) const noexcept override;

    void UpdateSpaceInformation(const Info &_volume) override;

    void EjectVolumeContainingPath(const std::string &_path) override;

    bool IsVolumeContainingPathEjectable(const std::string &_path) override;

    uint64_t AddWillUnmountObserver(UnmountCallback _callback) override;

    void RemoveWillUnmountObserver(uint64_t _ticket) override;

    // Exposed for unit testing and programmatic pre-unmount release.
    void NotifyWillUnmount(const std::string &_on_path);

private:
    struct UnmountObserver {
        uint64_t ticket = 0;
        UnmountCallback callback;
    };
    struct VolumeState {
        mutable std::mutex lock;
        std::vector<std::shared_ptr<NativeFileSystemInfo>> volumes;
        NativeFSManagerVolumeLookup volume_lookup;
        bool alive = true;

        void InsertNewVolume_Unlocked(const std::shared_ptr<NativeFileSystemInfo> &_volume);
        Info VolumeFromMountPoint_Unlocked(std::string_view _mount_point) const noexcept;
        Info VolumeFromBSDName_Unlocked(std::string_view _bsd_name) const noexcept;
    };
    void OnDidMount(const std::string &_on_path);
    void OnWillUnmount(const std::string &_on_path);
    void OnDidUnmount(const std::string &_on_path);
    void OnDidRename(const std::string &_old_path, const std::string &_new_path);
    void PerformUnmounting(const Info &_volume);
    static void PerformGenericUnmounting(const Info &_volume);
    void PerformAPFSUnmounting(const Info &_volume);
    void SubscribeToWorkspaceNotifications();
    void UnsubscribeFromWorkspaceNotifications();
    void InjectRootFirmlinks();

    std::shared_ptr<std::atomic_bool> m_Alive = std::make_shared<std::atomic_bool>(true);
    std::shared_ptr<VolumeState> m_State = std::make_shared<VolumeState>();
    std::vector<FirmlinksMappingParser::Firmlink> m_RootFirmlinks;
    NCUtilityNativeFSManagerNotificationsReceiver *m_NotificationsReceiver;
    mutable std::mutex m_UnmountObserversLock;
    std::vector<UnmountObserver> m_UnmountObservers;
    uint64_t m_NextUnmountObserverTicket = 1;
    std::vector<std::pair<std::string, std::chrono::steady_clock::time_point>> m_RecentWillUnmounts;
};

} // namespace nc::utility
