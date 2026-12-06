// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "Session.h"
#include <memory>
#include <netinet/in.h>
#include <unordered_map>

using LIBSSH2_SFTP = struct _LIBSSH2_SFTP;
using LIBSSH2_SESSION = struct _LIBSSH2_SESSION;
using LIBSSH2_SFTP_HANDLE = struct _LIBSSH2_SFTP_HANDLE;
using LIBSSH2_USERAUTH_KBDINT_PROMPT = struct _LIBSSH2_USERAUTH_KBDINT_PROMPT;
using LIBSSH2_USERAUTH_KBDINT_RESPONSE = struct _LIBSSH2_USERAUTH_KBDINT_RESPONSE;

namespace nc::vfs::sftp {

// The built-in (legacy) SFTP engine based on libssh2.
// It connects directly to the server and ignores the user's OpenSSH configuration.
class LibSSH2Session final : public Session
{
public:
    struct Params {
        std::string server_url;
        std::string user;
        std::string passwd; // password, or a key passphrase when keypath is set
        std::string keypath;
        long port = 22;
    };

    // Resolves the server address. The result can be reused for subsequent sessions to the same server.
    static std::expected<in_addr_t, Error> Resolve(const std::string &_server_url);

    static std::expected<std::unique_ptr<LibSSH2Session>, Error> Connect(const Params &_params, in_addr_t _address);

    ~LibSSH2Session() override;

    [[nodiscard]] bool Alive() const override;

    // Checks the server banner to find out whether the server has SSH_FXP_SYMLINK arguments reversed.
    [[nodiscard]] bool ServerHasReversedSymlinkParameters() const;

    std::expected<Attributes, Error> Stat(std::string_view _path, bool _follow_symlinks) override;
    std::expected<Handle, Error> OpenDir(std::string_view _path) override;
    std::expected<std::vector<DirEntry>, Error> ReadDir(Handle _handle) override;
    std::expected<Handle, Error> Open(std::string_view _path, uint32_t _open_flags, uint32_t _mode) override;
    std::expected<Attributes, Error> FStat(Handle _handle) override;
    std::expected<size_t, Error> Read(Handle _handle, uint64_t _offset, void *_buf, size_t _size) override;
    std::expected<size_t, Error> Write(Handle _handle, uint64_t _offset, const void *_buf, size_t _size) override;
    std::expected<void, Error> Close(Handle _handle) override;
    std::expected<void, Error> Unlink(std::string_view _path) override;
    std::expected<void, Error> Rename(std::string_view _old_path, std::string_view _new_path) override;
    std::expected<void, Error> MakeDirectory(std::string_view _path, uint32_t _mode) override;
    std::expected<void, Error> RemoveDirectory(std::string_view _path) override;
    std::expected<std::string, Error> ReadLink(std::string_view _path) override;
    std::expected<void, Error> Symlink(std::string_view _link_path, std::string_view _link_value) override;
    std::expected<void, Error> SetStat(std::string_view _path, const Attributes &_attrs) override;
    std::expected<std::string, Error> RealPath(std::string_view _path) override;
    std::expected<FSStat, Error> StatFS(std::string_view _path) override;
    std::expected<std::string, Error> Execute(const std::string &_command) override;

private:
    struct OpenHandle {
        LIBSSH2_SFTP_HANDLE *handle = nullptr;
        uint64_t position = 0;
    };

    LibSSH2Session() = default;
    std::expected<void, Error> DoConnect(const Params &_params, in_addr_t _address);
    [[nodiscard]] Error LastError() const;
    OpenHandle *Find(Handle _handle);
    Handle Insert(LIBSSH2_SFTP_HANDLE *_handle);

    static void KbdCallback(const char *name,
                            int name_len,
                            const char *instruction,
                            int instruction_len,
                            int num_prompts,
                            const LIBSSH2_USERAUTH_KBDINT_PROMPT *prompts,
                            LIBSSH2_USERAUTH_KBDINT_RESPONSE *responses,
                            void **abstract);

    LIBSSH2_SFTP *m_SFTP = nullptr;
    LIBSSH2_SESSION *m_SSH = nullptr;
    int m_Socket = -1;
    std::string m_Password;
    bool m_ReversedSymlinkParameters = false;
    std::unordered_map<Handle, OpenHandle> m_Handles;
    Handle m_LastHandle = 0;
};

} // namespace nc::vfs::sftp
