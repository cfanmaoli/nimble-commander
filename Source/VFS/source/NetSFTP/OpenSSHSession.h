// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#pragma once

#include "Session.h"
#include "Protocol.h"
#include <chrono>
#include <functional>
#include <memory>
#include <optional>
#include <sys/types.h>
#include <unordered_map>

namespace nc::vfs::sftp {

// Everything a spawned ssh process needs to route its password prompts back to the application.
struct AskpassSetup {
    std::vector<std::string> environment;       // "NAME=value" entries added to the environment of ssh
    std::shared_ptr<void> keepalive;            // kept alive for as long as the ssh process runs
    std::function<bool()> prompt_active;        // true while a prompt is waiting for the user
    std::function<void(pid_t)> process_started; // told the process ID of ssh once it runs
};

// The SFTP engine that runs over the system OpenSSH client.
// It spawns "ssh -s <destination> sftp" and speaks SFTP version 3 over the pipes of that process, so the
// user's ssh configuration (aliases, ProxyJump, agent, known_hosts, certificates...) is fully in effect.
class OpenSSHSession final : public Session
{
public:
    struct Params {
        std::string ssh_path = "/usr/bin/ssh";
        std::string destination;                     // a host name, an address or an alias from the ssh config
        std::string user;                            // optional, "-l user"
        long port = 0;                               // optional, "-p port"; 0 lets the ssh config decide
        std::string keypath;                         // optional, "-i keypath"
        std::vector<std::string> extra_arguments;    // inserted before the destination, used by the tests
        std::vector<std::string> ignored_extensions; // server extensions treated as absent, used by the tests
        std::chrono::milliseconds timeout = std::chrono::seconds{60}; // inactivity timeout
        // Called before every spawn of an ssh process. When not set, ssh can't ask for anything.
        std::function<std::expected<AskpassSetup, Error>()> askpass;
    };

    // Spawns ssh, performs the SFTP handshake and returns a ready session.
    static std::expected<std::unique_ptr<OpenSSHSession>, Error> Connect(const Params &_params,
                                                                         const VFSCancelChecker &_cancel_checker = {});

    // Runs "ssh <destination> <command>" as a separate process and returns its standard output.
    static std::expected<std::string, Error>
    RunCommand(const Params &_params, const std::string &_command, const VFSCancelChecker &_cancel_checker = {});

    // Composes the argument list for ssh, without the executable itself.
    // Without a command the SFTP subsystem is requested.
    static std::expected<std::vector<std::string>, Error> BuildArguments(const Params &_params,
                                                                         const std::string *_command);

    // The sizes of single READ and WRITE requests for the limits announced via limits@openssh.com: each request
    // and each reply, headers included, must fit into the server's maximum packet length.
    struct ChunkSizes {
        size_t read = DefaultChunkSize;
        size_t write = DefaultChunkSize;
    };
    static ChunkSizes ChunkSizesForLimits(const proto::Limits &_limits) noexcept;

    // Maps the diagnostics printed by ssh to an error code of sftp::ErrorDomain.
    static long ErrorCodeForDiagnostics(std::string_view _stderr, long _default_code) noexcept;

    ~OpenSSHSession() override;

    [[nodiscard]] bool Alive() const override;

    // True when the server follows OpenSSH's reversed order of SSH_FXP_SYMLINK arguments.
    // Detected by the OpenSSH protocol extensions announced by the server.
    [[nodiscard]] bool ServerHasReversedSymlinkParameters() const noexcept;

    [[nodiscard]] const proto::VersionInfo &ServerVersion() const noexcept;

    [[nodiscard]] pid_t ProcessID() const noexcept;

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
    std::expected<void, Error> RenameReplacing(std::string_view _old_path, std::string_view _new_path) override;
    std::expected<void, Error> MakeDirectory(std::string_view _path, uint32_t _mode) override;
    std::expected<void, Error> RemoveDirectory(std::string_view _path) override;
    std::expected<std::string, Error> ReadLink(std::string_view _path) override;
    std::vector<SymlinkResolution> ResolveSymlinks(std::span<const std::string> _paths) override;
    std::expected<void, Error> Symlink(std::string_view _link_path, std::string_view _link_value) override;
    std::expected<void, Error> SetStat(std::string_view _path, const Attributes &_attrs) override;
    std::expected<std::string, Error> RealPath(std::string_view _path) override;
    std::expected<FSStat, Error> StatFS(std::string_view _path) override;
    std::expected<std::string, Error> Execute(const std::string &_command) override;
    [[nodiscard]] size_t PreferredIOSize() const noexcept override;

    // Pipelining parameters, exposed for the tests.
    static constexpr size_t MaxRequestsInFlight = 64;
    static constexpr size_t MaxBytesInFlight = 8uz * 1024 * 1024;
    static constexpr size_t DefaultChunkSize = 32768;
    static constexpr size_t MaxChunkSize = 255uz * 1024;
    // Room for the headers of a READ reply or a WRITE request (length, type, id, a handle of up to 256 bytes,
    // offset and data length) within the maximum packet length.
    static constexpr size_t PacketOverhead = 512;
    // The I/O size offered to callers. The copying operation reads this much into its 2 MB buffers without
    // clamping it, so it must never exceed 2 MB.
    static constexpr size_t PreferredIOSizeBytes = 2uz * 1024 * 1024;

private:
    struct Process;

    OpenSSHSession(Params _params);
    static std::expected<std::unique_ptr<Process>, Error> SpawnSSH(const Params &_params, const std::string *_command);
    std::expected<void, Error> Handshake();

    // Runs the I/O loop until _done returns true, the transport fails or the operation is cancelled.
    std::expected<void, Error> Pump(const std::function<bool()> &_done);
    void FlushOutput();
    void ReadInput(int &_fd, std::string *_stderr_sink);
    void ParseIncoming();
    void Fail(Error _error);
    void ReleaseAskpass(); // no more questions from ssh will be answered
    [[nodiscard]] Error ErrorFromStderr(long _default_code) const;

    uint32_t Send(const std::function<std::vector<uint8_t>(uint32_t _id)> &_encoder);
    std::expected<proto::Packet, Error> Await(uint32_t _id);
    std::expected<proto::Packet, Error> Transact(const std::function<std::vector<uint8_t>(uint32_t _id)> &_encoder);
    std::expected<void, Error> ExpectStatusOk(const proto::Packet &_packet);
    std::expected<std::string, Error> ExpectHandle(const proto::Packet &_packet);
    std::expected<Attributes, Error> ExpectAttrs(const proto::Packet &_packet);
    std::expected<std::string, Error> ExpectSingleName(const proto::Packet &_packet);
    Error ReplyError(const proto::Packet &_packet); // a status error or a protocol desync
    [[nodiscard]] const std::string *FindHandle(Handle _handle) const;

    Params m_Params;
    std::unique_ptr<Process> m_Process;
    std::vector<uint8_t> m_Output;
    size_t m_OutputPos = 0;
    std::vector<uint8_t> m_Input;
    size_t m_InputPos = 0;
    std::string m_Stderr;
    std::optional<Error> m_Failure;
    std::unordered_map<uint32_t, proto::Packet> m_Replies;
    std::optional<proto::Packet> m_VersionPacket;
    proto::VersionInfo m_Version;
    uint32_t m_NextID = 1;
    size_t m_MaxReadChunk = DefaultChunkSize;
    size_t m_MaxWriteChunk = DefaultChunkSize;
    bool m_ReversedSymlink = false;
    std::unordered_map<Handle, std::string> m_Handles;
    Handle m_LastHandle = 0;
};

} // namespace nc::vfs::sftp
