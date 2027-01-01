// Copyright (C) 2013-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "../../include/VFS/Host.h"
#include "../../include/VFS/VFSFile.h"
#include <cstdint>
#include <filesystem>
#include <memory>
#include <optional>
#include <string>
#include <variant>

struct archive;

namespace nc::vfs {

namespace arc {
struct Mediator;
struct Dir;
struct DirEntry;
struct State;
} // namespace arc

class ArchiveHost final : public Host
{
public:
    // Creates an archive host out of raw input
    ArchiveHost(std::string_view _path,
                const VFSHostPtr &_parent,
                std::optional<std::string> _password = std::nullopt,
                VFSCancelChecker _cancel_checker = nullptr); // flags will be added later

    // Creates an archive host out of a configuration of a previously existed host
    ArchiveHost(const VFSHostPtr &_parent, const VFSConfiguration &_config, VFSCancelChecker _cancel_checker = {});

    // Destructor
    ~ArchiveHost() override;

    // The fixed tag identifying this VFS class
    static const char *const UniqueTag;

    // Type-erased configuration that contains data to restore this VFS
    VFSConfiguration Configuration() const override;

    static VFSMeta Meta();

    bool IsWritable() const override;
    bool IsImmutableFS() const noexcept override;

    bool
    IsDirectory(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<VFSStatFS, Error> StatFS(std::string_view _path,
                                           const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<VFSStat, Error>
    Stat(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<std::shared_ptr<VFSFile>, Error> CreateFile(std::string_view _path,
                                                              const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error>
    CreateDirectory(std::string_view _path, int _mode, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> CreateSymlink(std::string_view _symlink_path,
                                             std::string_view _symlink_value,
                                             const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> Unlink(std::string_view _path, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> RemoveDirectory(std::string_view _path,
                                               const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> Rename(std::string_view _old_path,
                                      std::string_view _new_path,
                                      const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> SetTimes(std::string_view _path,
                                        std::optional<time_t> _birth_time,
                                        std::optional<time_t> _mod_time,
                                        std::optional<time_t> _chg_time,
                                        std::optional<time_t> _acc_time,
                                        const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error>
    SetPermissions(std::string_view _path, uint16_t _mode, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> BeginWriteBatch() override;
    std::expected<void, Error> CommitWriteBatch(const VFSCancelChecker &_cancel_checker = {}) override;
    void AbortWriteBatch() override;

    bool IsDirectoryChangeObservationAvailable(std::string_view _path) override;
    HostDirObservationTicket ObserveDirectoryChanges(std::string_view _path, std::function<void()> _handler) override;

    std::expected<VFSListingPtr, Error> FetchDirectoryListing(std::string_view _path,
                                                              unsigned long _flags,
                                                              const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error>
    IterateDirectoryListing(std::string_view _path,
                            const std::function<bool(const VFSDirEnt &_dirent)> &_handler) override;

    std::expected<std::string, Error> ReadSymlink(std::string_view _symlink_path,
                                                  const VFSCancelChecker &_cancel_checker = {}) override;

    bool ShouldProduceThumbnails() const override;

    uint32_t StatTotalFiles() const;
    uint32_t StatTotalDirs() const;
    uint32_t StatTotalRegs() const;

    // Global policy switch allowing upper layers (e.g. app preferences) to disable archive editing.
    static void SetEditingEnabled(bool _enabled) noexcept;
    static bool IsEditingEnabled() noexcept;

    // Caching section - to reduce seeking overhead:

    // return zero on not found
    uint32_t ItemUID(const char *_filename);

    std::unique_ptr<arc::State> ClosestState(uint32_t _requested_item);
    void CommitState(std::unique_ptr<arc::State> _state);

    // use SeekCache or open a new file and seeks to requested item
    std::expected<std::unique_ptr<arc::State>, Error> ArchiveStateForItem(const char *_filename,
                                                                          const VFSCancelChecker &_cancel_checker = {});
    std::expected<std::unique_ptr<arc::State>, Error> ArchiveStateForUID(uint32_t _requested_item,
                                                                         const VFSCancelChecker &_cancel_checker = {});

    // Internal hooks used by arc::File for staged, direct O(1), and libarchive reads/writes.
    struct StagedReadResult {
        std::string temp_path;
        uint64_t size = 0;
    };
    struct DirectZipReadResult {
        VFSFilePtr backing_file;
        uint64_t local_header_offset = 0;
        uint64_t cd_offset = 0;
        uint64_t comp_size = 0;
        uint64_t uncomp_size = 0;
        uint32_t crc32 = 0;
        uint16_t method = 0;
        uint16_t gp_flags = 0;
    };
    struct DirectTarReadResult {
        VFSFilePtr backing_file;
        uint64_t data_offset = 0;
        uint64_t size = 0;
    };
    using OpenReadTarget =
        std::variant<std::unique_ptr<arc::State>, StagedReadResult, DirectZipReadResult, DirectTarReadResult>;
    std::expected<OpenReadTarget, Error> OpenItemForReading(std::string_view _path, unsigned long _open_flags);

    struct WriteTarget {
        std::string staging_path;
        uint16_t mode = 0644;
        bool allow_overwrite = true;
        bool copy_existing_for_append = false;
    };
    std::expected<WriteTarget, Error> PrepareWriteFile(std::string_view _path, unsigned long _open_flags);
    std::expected<void, Error> CommitStagedFile(std::string_view _path,
                                                std::string _staging_path,
                                                uint64_t _size,
                                                uint16_t _mode,
                                                bool _overwrite,
                                                const VFSCancelChecker &_cancel_checker = {});

    std::shared_ptr<const ArchiveHost> SharedPtr() const;

    std::shared_ptr<ArchiveHost> SharedPtr();

    /** return VFSError, not uids returned */
    std::expected<void, Error>
    ResolvePathIfNeeded(std::string_view _path, std::pmr::string &_resolved_path, unsigned long _flags);

    enum class SymlinkState : uint8_t {
        /// symlink is ok to use
        Resolved,
        /// default value - never tried to resolve
        Unresolved,
        /// in-flight state used during the symlink resolution process
        CurrentlyResolving,
        /// can't resolve symlink since it point to non-existant file or if some error occured while resolving
        Invalid,
        /// symlink resolving resulted in loop, thus symlink can't be used
        Loop
    };

    struct Symlink {
        std::filesystem::path value;       // the value stored in the symlink
        std::filesystem::path target_path; // meaningful only if state == SymlinkState::Resolved
        uint32_t uid = 0;                  // uid of symlink entry itself
        uint32_t target_uid = 0;           // meaningful only if state == SymlinkState::Resolved
        SymlinkState state = SymlinkState::Unresolved;
    };

    /** searches for entry in archive without any path resolving */
    const arc::DirEntry *FindEntry(std::string_view _path) noexcept;

    /** searches for entry in archive by id */
    const arc::DirEntry *FindEntry(uint32_t _uid) noexcept;

    /** find symlink and resolves it if not already. returns nullptr on error. */
    const Symlink *ResolvedSymlink(uint32_t _uid);

protected:
    void StopDirChangeObserving(unsigned long _ticket) override;

private:
    struct Impl;

    std::expected<void, Error> DoInit(const VFSCancelChecker &_cancel_checker);
    const class VFSArchiveHostConfiguration &Config() const;

    std::expected<void, Error> ReadArchiveListing(const VFSCancelChecker &_cancel_checker = {});
    void BuildZipFastReadIndex();
    uint64_t UpdateDirectorySize(arc::Dir &_directory, const std::string &_path, bool _path_free_of_symlinks);
    arc::Dir *FindOrBuildDir(std::string_view _path_with_tr_sl);

    void InsertDummyDirInto(arc::Dir *_parent, std::string_view _dir_name);
    struct ::archive *SpawnLibarchive();

    void EnsureOverlayUnlocked();
    std::expected<void, Error> CommitOverlayLocked(const VFSCancelChecker &_cancel_checker);
    void NotifyAllDirectoryObservers();

    std::expected<void, Error> ResolvePath(std::string_view _path, std::pmr::string &_resolved_path);
    std::expected<void, Error>
    ResolvePathIfNeededUnlocked(std::string_view _path, std::pmr::string &_resolved_path, unsigned long _flags);
    const arc::DirEntry *FindEntryUnlocked(std::string_view _path) noexcept;
    const arc::DirEntry *FindEntryUnlocked(uint32_t _uid) noexcept;
    uint32_t ItemUIDUnlocked(const char *_filename);
    const Symlink *ResolvedSymlinkUnlocked(uint32_t _uid);

    void ResolveSymlink(uint32_t _uid);

    static void
    AppendDecodedStringToUTF8(std::span<const std::byte> _bytes, CFStringEncoding _encoding, std::pmr::string &_to);

    std::unique_ptr<Impl> I;
    VFSConfiguration m_Configuration; // TODO: move into I
};

} // namespace nc::vfs
