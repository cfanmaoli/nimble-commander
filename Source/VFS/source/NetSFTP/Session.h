// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <Base/Error.h>
#include <VFS/VFSDeclarations.h>
#include <cstdint>
#include <expected>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <vector>

namespace nc::vfs::sftp {

// File attributes as defined by SFTP protocol version 3 (draft-ietf-secsh-filexfer-02, section 5).
struct Attributes {
    static constexpr uint32_t Size = 0x00000001;
    static constexpr uint32_t UidGid = 0x00000002;
    static constexpr uint32_t Permissions = 0x00000004;
    static constexpr uint32_t AcModTime = 0x00000008;
    static constexpr uint32_t Extended = 0x80000000;

    uint32_t flags = 0;
    uint64_t size = 0;
    uint32_t uid = 0;
    uint32_t gid = 0;
    uint32_t permissions = 0;
    uint32_t atime = 0;
    uint32_t mtime = 0;

    bool operator==(const Attributes &) const noexcept = default;
};

struct DirEntry {
    std::string name;
    Attributes attrs;
};

// Mirrors the reply of the statvfs@openssh.com extension.
struct FSStat {
    uint64_t bsize = 0;
    uint64_t frsize = 0;
    uint64_t blocks = 0;
    uint64_t bfree = 0;
    uint64_t bavail = 0;
    uint64_t files = 0;
    uint64_t ffree = 0;
    uint64_t favail = 0;
    uint64_t fsid = 0;
    uint64_t flag = 0;
    uint64_t namemax = 0;
};

// Open flags as defined by SFTP v3 (SSH_FXF_*).
struct OpenFlags {
    static constexpr uint32_t Read = 0x00000001;
    static constexpr uint32_t Write = 0x00000002;
    static constexpr uint32_t Append = 0x00000004;
    static constexpr uint32_t Create = 0x00000008;
    static constexpr uint32_t Truncate = 0x00000010;
    static constexpr uint32_t Exclusive = 0x00000020;
};

struct SymlinkResolution {
    std::optional<std::string> target;
    std::optional<Attributes> target_attrs;
};

// An opaque token for an open file or directory, valid only within the session that produced it.
using Handle = uint64_t;

// A single SFTP session: one authenticated connection with an SFTP channel on top of it.
// A session is used by one thread at a time; SFTPHost keeps a pool of them for concurrent work.
// Errors are reported in the sftp::ErrorDomain using the codes from Errors.h whenever possible.
class Session
{
public:
    virtual ~Session();

    // Returns false once the underlying transport is known to be unusable.
    // A dead session must not be returned into the pool.
    [[nodiscard]] virtual bool Alive() const = 0;

    // stat() when _follow_symlinks is true, lstat() otherwise.
    virtual std::expected<Attributes, Error> Stat(std::string_view _path, bool _follow_symlinks) = 0;

    virtual std::expected<Handle, Error> OpenDir(std::string_view _path) = 0;

    // Returns the next batch of entries, an empty vector means the end of the listing.
    virtual std::expected<std::vector<DirEntry>, Error> ReadDir(Handle _handle) = 0;

    virtual std::expected<Handle, Error> Open(std::string_view _path, uint32_t _open_flags, uint32_t _mode) = 0;

    virtual std::expected<Attributes, Error> FStat(Handle _handle) = 0;

    // Reads up to _size bytes at _offset. Returns 0 at the end of file.
    virtual std::expected<size_t, Error> Read(Handle _handle, uint64_t _offset, void *_buf, size_t _size) = 0;

    // Writes up to _size bytes at _offset, returns the number of bytes written.
    virtual std::expected<size_t, Error> Write(Handle _handle, uint64_t _offset, const void *_buf, size_t _size) = 0;

    // Closes a file or a directory handle.
    virtual std::expected<void, Error> Close(Handle _handle) = 0;

    virtual std::expected<void, Error> Unlink(std::string_view _path) = 0;

    // Plain SFTP rename. The caller is responsible for the fallbacks if the target exists.
    virtual std::expected<void, Error> Rename(std::string_view _old_path, std::string_view _new_path) = 0;

    // A rename that atomically replaces an existing target, like rename(2) (posix-rename@openssh.com).
    // Fails with Errors::fx_op_unsupported if the server doesn't offer it, the default.
    virtual std::expected<void, Error> RenameReplacing(std::string_view _old_path, std::string_view _new_path);

    virtual std::expected<void, Error> MakeDirectory(std::string_view _path, uint32_t _mode) = 0;

    virtual std::expected<void, Error> RemoveDirectory(std::string_view _path) = 0;

    virtual std::expected<std::string, Error> ReadLink(std::string_view _path) = 0;

    // Resolves symlink targets and target attributes for a batch of paths.
    // Pipelined implementations overlap SSH_FXP_READLINK and SSH_FXP_STAT across the batch.
    virtual std::vector<SymlinkResolution> ResolveSymlinks(std::span<const std::string> _paths);

    // Creates a symlink at _link_path pointing to _link_value.
    // The session takes care of servers which have the order of SSH_FXP_SYMLINK arguments reversed.
    virtual std::expected<void, Error> Symlink(std::string_view _link_path, std::string_view _link_value) = 0;

    // Only the fields marked in _attrs.flags are changed.
    virtual std::expected<void, Error> SetStat(std::string_view _path, const Attributes &_attrs) = 0;

    virtual std::expected<std::string, Error> RealPath(std::string_view _path) = 0;

    virtual std::expected<FSStat, Error> StatFS(std::string_view _path) = 0;

    // Executes a command on the remote side and returns its standard output.
    virtual std::expected<std::string, Error> Execute(const std::string &_command) = 0;

    // The amount of data the session prefers to receive in a single Read()/Write() call, 0 means no preference.
    [[nodiscard]] virtual size_t PreferredIOSize() const noexcept;

    // Installs a cancellation checker that is consulted while waiting for the server.
    // A cancelled operation leaves the session dead.
    void SetCancelChecker(const VFSCancelChecker *_checker) noexcept;

protected:
    [[nodiscard]] bool IsCancelled() const;

private:
    const VFSCancelChecker *m_CancelChecker = nullptr;
};

// RAII helper to install a cancellation checker for the duration of an operation.
class CancelScope
{
public:
    CancelScope(Session &_session, const VFSCancelChecker &_checker) noexcept;
    ~CancelScope();
    CancelScope(const CancelScope &) = delete;
    CancelScope &operator=(const CancelScope &) = delete;

private:
    Session &m_Session;
};

} // namespace nc::vfs::sftp
