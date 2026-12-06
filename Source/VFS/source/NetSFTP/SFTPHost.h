// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include <VFS/Host.h>
#include <mutex>
#include <netinet/in.h>

#include "OSType.h"
#include "Session.h"
#include "OpenSSHSession.h"
#include "Askpass.h"

namespace nc::vfs {

// The implementation of the SSH transport underneath SFTP.
enum class SFTPEngine : uint8_t {
    OpenSSH = 0, // the system's /usr/bin/ssh with the user's configuration, the default
    LibSSH2 = 1  // the built-in libssh2 client (legacy), to be removed
};

struct SFTPHostOptions {
    std::string server;  // a host name, an address or (with OpenSSH) an alias from the ssh config
    std::string user;    // optional with OpenSSH
    std::string passwd;  // a password, or a key passphrase when keypath is set
    std::string keypath; // optional, full path to a private key
    long port = 0;       // 0 means the default: 22 for libssh2, the ssh config for OpenSSH
    std::string home;    // optional initial directory, mandatory for sftp-only servers with libssh2
    SFTPEngine engine = SFTPEngine::OpenSSH;
    // false: ssh may use the stored password or passphrase only, the user is never asked (OpenSSH)
    bool interactive = true;
    std::vector<std::string> ssh_arguments;      // extra arguments for ssh, used by the tests only, never persisted
    std::vector<std::string> ignored_extensions; // server extensions treated as absent, used by the tests only
};

class SFTPHost final : public Host
{
public:
    // vfs identity
    static const char *UniqueTag;

    VFSConfiguration Configuration() const override;

    static VFSMeta Meta();

    // construction
    SFTPHost(const std::string &_serv_url,
             const std::string &_user,
             const std::string &_passwd,  // when keypath is empty passwd is password for auth, otherwise it's a
                                          // keyphrase for decrypting private key
             const std::string &_keypath, // full path to private key
             long _port = 0,
             const std::string &_home = "",
             SFTPEngine _engine = SFTPEngine::OpenSSH);

    // _cancel_checker can stop the connection while it's being set up.
    explicit SFTPHost(const SFTPHostOptions &_options, const VFSCancelChecker &_cancel_checker = {});

    // should be of type VFSNetSFTPHostConfiguration
    SFTPHost(const VFSConfiguration &_config, const VFSCancelChecker &_cancel_checker = {});

    const std::string &HomeDir() const; // no guarantees about trailing slash

    const std::string &ServerUrl() const noexcept;

    const std::string &User() const noexcept;

    const std::string &Keypath() const noexcept;

    long Port() const noexcept;

    SFTPEngine Engine() const noexcept;

    // The engine actually in use: OpenSSH unless the legacy one was chosen or the process is sandboxed.
    bool UsesOpenSSH() const noexcept;

    // core VFSHost methods
    bool IsWritable() const override;

    std::expected<VFSStat, Error>
    Stat(std::string_view _path, unsigned long _flags, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<VFSStatFS, Error> StatFS(std::string_view _path,
                                           const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<VFSListingPtr, Error> FetchDirectoryListing(std::string_view _path,
                                                              unsigned long _flags,
                                                              const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error>
    IterateDirectoryListing(std::string_view _path,
                            const std::function<bool(const VFSDirEnt &_dirent)> &_handler) override;

    std::expected<std::shared_ptr<VFSFile>, Error> CreateFile(std::string_view _path,
                                                              const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> Unlink(std::string_view _path, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> Rename(std::string_view _old_path,
                                      std::string_view _new_path,
                                      const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error>
    CreateDirectory(std::string_view _path, int _mode, const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> RemoveDirectory(std::string_view _path,
                                               const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<std::string, Error> ReadSymlink(std::string_view _symlink_path,
                                                  const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error> CreateSymlink(std::string_view _symlink_path,
                                             std::string_view _symlink_value,
                                             const VFSCancelChecker &_cancel_checker = {}) override;

    std::expected<void, Error>
    SetPermissions(std::string_view _path, uint16_t _mode, const VFSCancelChecker &_cancel_checker = {}) override;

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

    // internal stuff
    // Takes a session from the pool or spawns a new one; spawning can be cancelled.
    std::expected<std::unique_ptr<sftp::Session>, Error> GetConnection(const VFSCancelChecker &_cancel_checker = {});

    // Returns a session into the pool, dead sessions are discarded.
    void ReturnConnection(std::unique_ptr<sftp::Session> _t);

    std::shared_ptr<const SFTPHost> SharedPtr() const
    {
        return std::static_pointer_cast<const SFTPHost>(Host::SharedPtr());
    }

    std::shared_ptr<SFTPHost> SharedPtr() { return std::static_pointer_cast<SFTPHost>(Host::SharedPtr()); }

private:
    struct AutoConnectionReturn;

    std::expected<void, Error> DoInit(const VFSCancelChecker &_cancel_checker);
    std::expected<std::unique_ptr<sftp::Session>, Error> SpawnSession(const VFSCancelChecker &_cancel_checker = {});

    const class SFTPHostConfiguration &Config() const;
    sftp::OpenSSHSession::Params OpenSSHParams() const;
    // A failed detection, e.g. a cancelled one, isn't remembered.
    std::expected<sftp::OSType, Error> DetectedOSType(sftp::Session &_session);

    std::vector<std::unique_ptr<sftp::Session>> m_Connections;
    std::mutex m_ConnectionsLock;
    VFSConfiguration m_Config;
    std::string m_HomeDir;
    in_addr_t m_HostAddr = 0;
    std::shared_ptr<sftp::AskpassResponder> m_Askpass;
    std::mutex m_OSTypeLock;
    sftp::OSType m_OSType = sftp::OSType::Unknown;
    bool m_OSTypeDetected = false;
    std::optional<std::vector<VFSUser>> m_CachedUsers;   // OpenSSH only, guarded by m_OSTypeLock
    std::optional<std::vector<VFSGroup>> m_CachedGroups; // OpenSSH only, guarded by m_OSTypeLock
};

} // namespace nc::vfs
