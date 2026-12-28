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

    // Checks whether a resolved DiskArbitration disk matches the originally captured volume identity.
    // When _expected_bsd has a value (local BSD disk), _actual_bsd must be non-empty and match.
    // When _expected_bsd is std::nullopt (non-BSD/network mount), _actual_bsd must be empty.
    // When _require_uuid is true, both expected and actual UUIDs must be non-empty and match.
    [[nodiscard]] static bool MatchesDiskIdentity(std::optional<std::string_view> _expected_bsd,
                                                  std::string_view _actual_bsd,
                                                  std::optional<std::string_view> _expected_uuid,
                                                  std::optional<std::string_view> _actual_uuid,
                                                  bool _require_uuid = false) noexcept;

private:
    struct UnmountObserver {
        uint64_t ticket = 0;
        UnmountCallback callback;
    };
    struct UnmountState {
        mutable std::mutex lock;
        std::vector<UnmountObserver> observers;
        uint64_t next_ticket = 1;
        std::vector<std::pair<std::string, std::chrono::steady_clock::time_point>> recent_will_unmounts;
        bool alive = true;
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
    static Info VolumeFromPathInState(const std::shared_ptr<VolumeState> &_state, std::string_view _path) noexcept;
    static void NotifyWillUnmountImpl(const std::shared_ptr<UnmountState> &_unmount_state, const std::string &_on_path);
    static void PerformUnmounting(const Info &_volume,
                                  const std::shared_ptr<std::atomic_bool> &_alive,
                                  const std::shared_ptr<UnmountState> &_unmount_state);
    static void PerformGenericUnmounting(const Info &_volume, const std::shared_ptr<UnmountState> &_unmount_state);
    static void PerformAPFSUnmounting(const Info &_volume,
                                      const std::shared_ptr<std::atomic_bool> &_alive,
                                      const std::shared_ptr<UnmountState> &_unmount_state);
    void OnDidMount(const std::string &_on_path);
    void OnWillUnmount(const std::string &_on_path);
    void OnDidUnmount(const std::string &_on_path);
    void OnDidRename(const std::string &_old_path, const std::string &_new_path);
    void SubscribeToWorkspaceNotifications();
    void UnsubscribeFromWorkspaceNotifications();
    void InjectRootFirmlinks();

    std::shared_ptr<std::atomic_bool> m_Alive = std::make_shared<std::atomic_bool>(true);
    std::shared_ptr<VolumeState> m_State = std::make_shared<VolumeState>();
    std::shared_ptr<UnmountState> m_UnmountState = std::make_shared<UnmountState>();
    std::vector<FirmlinksMappingParser::Firmlink> m_RootFirmlinks;
    NCUtilityNativeFSManagerNotificationsReceiver *m_NotificationsReceiver;
};

} // namespace nc::utility
