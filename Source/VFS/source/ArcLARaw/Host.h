// Copyright (C) 2022-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "../../include/VFS/Host.h"
#include "../../include/VFS/VFSFile.h"
#include <cstddef>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <string>
#include <vector>

namespace nc::vfs {

class ArchiveRawHost final : public Host
{
public:
    static const char *const UniqueTag;

    ArchiveRawHost(std::string_view _path, const VFSHostPtr &_parent, VFSCancelChecker _cancel_checker = {});
    ArchiveRawHost(const VFSHostPtr &_parent, const VFSConfiguration &_config, VFSCancelChecker _cancel_checker = {});

    static VFSMeta Meta();

    bool IsWritable() const override;
    bool IsImmutableFS() const noexcept override;

    std::expected<std::shared_ptr<VFSFile>, Error> CreateFile(std::string_view _path,
                                                              const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<VFSStat, Error>
    Stat(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error>
    IterateDirectoryListing(std::string_view _path,
                            const std::function<bool(const VFSDirEnt &_dirent)> &_handler) override;

    std::expected<VFSListingPtr, Error> FetchDirectoryListing(std::string_view _path,
                                                              unsigned long _flags,
                                                              const VFSCancelChecker &_cancel_checker = {}) override;

    bool IsDirectoryChangeObservationAvailable(std::string_view _path) override;
    HostDirObservationTicket ObserveDirectoryChanges(std::string_view _path, std::function<void()> _handler) override;

    VFSConfiguration Configuration() const override;

    // Tries to extract an original filename from a filename of a compressed file, e.g. "foo.txt"
    // from "foo.txt.bz2". Performs case-insensitive comparisons under the hood. Returns an empty
    // string in case of failure.
    static std::string_view DeduceFilename(std::string_view _path) noexcept;

    // Checks if '_path' has a filename with a supported extension.
    static bool HasSupportedExtension(std::string_view _path) noexcept;

    // Internal hooks for the raw file handle.
    std::shared_ptr<const std::vector<std::byte>> SnapshotData() const;
    std::expected<void, Error> CommitNewData(std::vector<std::byte> _new_data,
                                             const VFSCancelChecker &_cancel_checker = {});

protected:
    void StopDirChangeObserving(unsigned long _ticket) override;

private:
    struct Extracted;
    struct DirObserver {
        unsigned long ticket = 0;
        std::function<void()> handler;
    };

    void Init(const VFSCancelChecker &_cancel_checker);
    void NotifyObservers();

    static Extracted read_stream(uint64_t _max_bytes,
                                 const std::string &_path,
                                 VFSHost &_parent,
                                 const VFSCancelChecker &_cancel_checker);

    mutable std::shared_mutex m_DataLock;
    std::mutex m_CommitMutex;
    std::shared_ptr<const std::vector<std::byte>> m_Data;
    std::string m_Filename;
    timespec m_MTime{};
    VFSStat m_SrcStat;
    int m_FilterCode = 0;
    bool m_Editable = false;
    VFSConfiguration m_Configuration;

    std::mutex m_ObserversLock;
    std::vector<DirObserver> m_Observers;
    unsigned long m_NextObserverTicket = 1;
};

} // namespace nc::vfs
