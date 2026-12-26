// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/Host.h>

namespace nc::utility {
class NativeFSManager;
class FSEventsFileUpdate;
} // namespace nc::utility

namespace nc::vfs {

class NativeHost : public Host
{
public:
    NativeHost(nc::utility::NativeFSManager &_native_fs_man, nc::utility::FSEventsFileUpdate &_fsevents_file_update);
    ~NativeHost() override;

    static const char *UniqueTag;
    VFSConfiguration Configuration() const override;
    static VFSMeta Meta();

    bool IsWritable() const override;
    bool IsWritableAtPath(std::string_view _dir) const override;
    bool IsCaseSensitiveAtPath(std::string_view _directory) const override;

    std::expected<VFSStatFS, Error> StatFS(std::string_view _path,
                                           const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<VFSStat, Error>
    Stat(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<VFSListingPtr, Error> FetchDirectoryListing(std::string_view _path,
                                                              unsigned long _flags,
                                                              const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<VFSListingPtr, Error> FetchSingleItemListing(std::string_view _path_to_item,
                                                               unsigned long _flags,
                                                               const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error>
    IterateDirectoryListing(std::string_view _path,
                            const std::function<bool(const VFSDirEnt &_dirent)> &_handler) override;

    std::expected<std::shared_ptr<VFSFile>, Error> CreateFile(std::string_view _path,
                                                              const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error>
    CreateDirectory(std::string_view _path, int _mode, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> RemoveDirectory(std::string_view _path,
                                               const VFSCancelChecker &_cancel_checker = {}) override;

    bool IsDirectoryChangeObservationAvailable(std::string_view _path) override;

    HostDirObservationTicket ObserveDirectoryChanges(std::string_view _path, std::function<void()> _handler) override;

    std::expected<void, Error> FetchDirectoryListingIncremental(std::string_view _path,
                                                                unsigned long _flags,
                                                                const VFSCancelChecker &_cancel_checker,
                                                                const DirectoryListingChunkHandler &_on_chunk) override;

    HostDirObservationTicket ObserveDirectoryChangesWithPaths(std::string_view _path,
                                                              DirectoryChangePathsHandler _handler) override;

    void StopDirChangeObserving(unsigned long _ticket) override;

    FileObservationToken ObserveFileChanges(std::string_view _path, std::function<void()> _handler) override;

    void StopObservingFileChanges(unsigned long _token) override;

    std::expected<uint64_t, Error> CalculateDirectorySize(std::string_view _path,
                                                          const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<std::string, Error> ReadSymlink(std::string_view _path,
                                                  const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> CreateSymlink(std::string_view _symlink_path,
                                             std::string_view _symlink_value,
                                             const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> Unlink(std::string_view _path, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, nc::Error> Trash(std::string_view _path, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> Rename(std::string_view _old_path,
                                      std::string_view _new_path,
                                      const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error>
    SetPermissions(std::string_view _path, uint16_t _mode, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> SetFlags(std::string_view _path,
                                        uint32_t _flags,
                                        uint64_t _vfs_options,
                                        const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> SetOwnership(std::string_view _path,
                                            unsigned _uid,
                                            unsigned _gid,
                                            const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> SetTimes(std::string_view _path,
                                        std::optional<time_t> _birth_time,
                                        std::optional<time_t> _mod_time,
                                        std::optional<time_t> _chg_time,
                                        std::optional<time_t> _acc_time,
                                        const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<std::vector<VFSUser>, Error> FetchUsers(const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<std::vector<VFSGroup>, Error> FetchGroups(const VFSCancelChecker &_cancel_checker = {}) override;

    bool ShouldProduceThumbnails() const override;

    std::shared_ptr<const NativeHost> SharedPtr() const;

    std::shared_ptr<NativeHost> SharedPtr();

    bool IsNativeFS() const noexcept override;

    nc::utility::NativeFSManager &NativeFSManager() const noexcept;

    // Caches a complete uniform listing of a large directory so returning to it can skip
    // re-enumeration and catch up incrementally via FSEvents.
    void CacheDirectoryListing(std::string_view _path, unsigned long _flags, VFSListingPtr _listing);
    void SetDirectoryCacheMinEntries(size_t _min_entries) noexcept;
    void ClearDirectoryCache();
    void InvalidateDirectoryCacheFor(std::string_view _directory);
    void NotifyPathMutated(std::string_view _path);

private:
    struct DirectoryCache;
    struct UnmountBridge;

    std::expected<VFSListingPtr, Error>
    FetchDirectoryListingImpl(std::string_view _path,
                              unsigned long _flags,
                              const VFSCancelChecker &_cancel_checker,
                              const DirectoryListingChunkHandler *_on_chunk = nullptr);
    static uint32_t MergeUnixFlags(uint32_t _symlink_flags, uint32_t _target_flags) noexcept;

    // This function only allows fetching tags if it was originally requsted and the path does not lead to a network
    // filesystem.
    bool TagsFetchingAllowed(unsigned long _fetch_flags, std::string_view _path) const;

    nc::utility::NativeFSManager &m_NativeFSManager;
    nc::utility::FSEventsFileUpdate &m_FSEventsFileUpdate;
    std::shared_ptr<DirectoryCache> m_DirectoryCache;
    std::shared_ptr<UnmountBridge> m_UnmountBridge;
    uint64_t m_UnmountObserverTicket = 0;
};

} // namespace nc::vfs

using VFSNativeHost = nc::vfs::NativeHost;
