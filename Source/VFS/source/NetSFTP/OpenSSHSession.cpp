// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "OpenSSHSession.h"
#include "Errors.h"
#include <Base/algo.h>
#include <algorithm>
#include <cerrno>
#include <csignal>
#include <cstring>
#include <deque>
#include <limits>
#include <fcntl.h>
#include <poll.h>
#include <spawn.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>

extern char **environ; // NOLINT

namespace nc::vfs::sftp {

using namespace std::chrono_literals;
using proto::Packet;
using proto::Type;
using Clock = std::chrono::steady_clock;

// Environment variables which must not leak from the application's environment into ssh.
static constexpr std::string_view g_DroppedEnvironment[] = {"SSH_ASKPASS=",
                                                            "SSH_ASKPASS_REQUIRE=",
                                                            "SSH_ASKPASS_PROMPT=",
                                                            "DISPLAY=",
                                                            "NC_SFTP_ASKPASS_SOCKET=",
                                                            "NC_SFTP_ASKPASS_TOKEN="};

static constexpr size_t g_MaxStderr = 16uz * 1024;
static constexpr size_t g_MaxCommandOutput = 64uz * 1024 * 1024;
static constexpr size_t g_IOBlock = 64uz * 1024;

static Error MakeError(long _code, std::string_view _details = {})
{
    Error error{ErrorDomain, _code};
    if( !_details.empty() ) {
        const std::string description = ErrorDescriptionProvider{}.Description(_code);
        error.LocalizedFailureReason(description + "\n" + std::string(_details));
    }
    return error;
}

static std::string TrimmedStderr(std::string_view _stderr)
{
    // the last lines are the most relevant ones
    std::string_view s = _stderr;
    while( !s.empty() && (s.back() == '\n' || s.back() == '\r' || s.back() == ' ') )
        s.remove_suffix(1);
    constexpr size_t max_len = 1024;
    if( s.size() > max_len ) {
        s = s.substr(s.size() - max_len);
        if( const auto nl = s.find('\n'); nl != std::string_view::npos )
            s = s.substr(nl + 1);
    }
    std::string result(s);
    std::ranges::replace(result, '\r', ' ');
    return result;
}

long OpenSSHSession::ErrorCodeForDiagnostics(std::string_view _stderr, long _default_code) noexcept
{
    const auto has = [&](std::string_view _what) { return _stderr.contains(_what); };
    if( has("Host key verification failed") || has("REMOTE HOST IDENTIFICATION HAS CHANGED") )
        return Errors::host_key_verification_failed;
    if( has("Permission denied") || has("Too many authentication failures") )
        return Errors::authentication_failed;
    if( has("Could not resolve hostname") || has("nodename nor servname") )
        return Errors::couldnt_resolve;
    if( has("Connection refused") || has("Operation timed out") || has("Connection timed out") ||
        has("No route to host") || has("Network is unreachable") || has("Connection closed by") ||
        has("Connection reset") )
        return Errors::connect_failed;
    if( has("subsystem request failed") )
        return Errors::fx_init_failure;
    return _default_code;
}

static void SetNonBlockingCloexec(int _fd)
{
    fcntl(_fd, F_SETFD, fcntl(_fd, F_GETFD) | FD_CLOEXEC);
    fcntl(_fd, F_SETFL, fcntl(_fd, F_GETFL) | O_NONBLOCK);
}

static bool WaitForExit(pid_t _pid, std::chrono::milliseconds _timeout)
{
    const auto deadline = Clock::now() + _timeout;
    while( true ) {
        int status = 0;
        const pid_t rc = waitpid(_pid, &status, WNOHANG);
        if( rc == _pid || (rc < 0 && errno != EINTR) )
            return true;
        if( Clock::now() >= deadline )
            return false;
        std::this_thread::sleep_for(10ms);
    }
}

// Reaps an ssh process without blocking the caller: ssh normally exits on its own once its stdin is closed,
// otherwise it is terminated and eventually killed.
static void ReapInBackground(pid_t _pid, bool _graceful)
{
    std::thread([_pid, _graceful] {
        if( _graceful && WaitForExit(_pid, 2000ms) )
            return;
        kill(_pid, SIGTERM);
        if( WaitForExit(_pid, 1000ms) )
            return;
        kill(-_pid, SIGKILL); // the whole session, e.g. a ProxyCommand
        kill(_pid, SIGKILL);
        while( waitpid(_pid, nullptr, 0) < 0 && errno == EINTR )
            ;
    }).detach();
}

struct OpenSSHSession::Process {
    pid_t pid = -1;
    int in = -1;  // ssh's stdin, written by us
    int out = -1; // ssh's stdout
    int err = -1; // ssh's stderr
    bool terminated = false;
    std::shared_ptr<void> askpass_keepalive;
    std::function<bool()> prompt_active;

    Process() = default;
    Process(const Process &) = delete;
    Process &operator=(const Process &) = delete;

    ~Process()
    {
        CloseInput();
        CloseFD(out);
        CloseFD(err);
        if( pid > 0 )
            ReapInBackground(pid, !terminated);
    }

    void CloseInput() { CloseFD(in); }

    void Terminate()
    {
        if( pid > 0 && !terminated ) {
            kill(pid, SIGTERM);
            terminated = true;
        }
    }

    static void CloseFD(int &_fd)
    {
        if( _fd >= 0 ) {
            close(_fd);
            _fd = -1;
        }
    }

    static std::expected<std::unique_ptr<Process>, Error>
    Spawn(const std::string &_path, const std::vector<std::string> &_args, const std::vector<std::string> &_env)
    {
        int in_pipe[2] = {-1, -1};
        int out_pipe[2] = {-1, -1};
        int err_pipe[2] = {-1, -1};
        const auto close_all = [&] {
            for( int fd : {in_pipe[0], in_pipe[1], out_pipe[0], out_pipe[1], err_pipe[0], err_pipe[1]} )
                if( fd >= 0 )
                    close(fd);
        };
        if( pipe(in_pipe) != 0 || pipe(out_pipe) != 0 || pipe(err_pipe) != 0 ) {
            const int err = errno;
            close_all();
            return std::unexpected(Error{Error::POSIX, err});
        }
        // All descriptors are moved above the standard ones: if the caller runs with e.g. a closed stdin, pipe()
        // can return 0, and dup2(0, 0) in the child would keep its close-on-exec flag.
        for( int *fd : {&in_pipe[0], &in_pipe[1], &out_pipe[0], &out_pipe[1], &err_pipe[0], &err_pipe[1]} ) {
            if( *fd <= STDERR_FILENO ) {
                const int moved = fcntl(*fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
                if( moved < 0 ) {
                    const int err = errno;
                    close_all();
                    return std::unexpected(Error{Error::POSIX, err});
                }
                close(*fd);
                *fd = moved;
            }
            fcntl(*fd, F_SETFD, fcntl(*fd, F_GETFD) | FD_CLOEXEC);
        }
        SetNonBlockingCloexec(in_pipe[1]);
        SetNonBlockingCloexec(out_pipe[0]);
        SetNonBlockingCloexec(err_pipe[0]);
        fcntl(in_pipe[1], F_SETNOSIGPIPE, 1); // writing into a dead ssh must not raise SIGPIPE

        posix_spawn_file_actions_t actions;
        posix_spawn_file_actions_init(&actions);
        posix_spawn_file_actions_adddup2(&actions, in_pipe[0], STDIN_FILENO);
        posix_spawn_file_actions_adddup2(&actions, out_pipe[1], STDOUT_FILENO);
        posix_spawn_file_actions_adddup2(&actions, err_pipe[1], STDERR_FILENO);

        posix_spawnattr_t attr;
        posix_spawnattr_init(&attr);
        short flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK;
#ifdef POSIX_SPAWN_SETSID
        flags |= POSIX_SPAWN_SETSID; // no controlling terminal: ssh can only ask via SSH_ASKPASS
#endif
        posix_spawnattr_setflags(&attr, flags);
        sigset_t all_signals;
        sigfillset(&all_signals);
        posix_spawnattr_setsigdefault(&attr, &all_signals);
        sigset_t no_signals;
        sigemptyset(&no_signals);
        posix_spawnattr_setsigmask(&attr, &no_signals);

        std::vector<char *> argv;
        argv.push_back(const_cast<char *>(_path.c_str()));
        for( const auto &arg : _args )
            argv.push_back(const_cast<char *>(arg.c_str()));
        argv.push_back(nullptr);

        std::vector<std::string> env_storage;
        for( char **e = environ; e && *e; ++e ) {
            const std::string_view entry{*e};
            if( std::ranges::none_of(g_DroppedEnvironment, [&](auto _p) { return entry.starts_with(_p); }) )
                env_storage.emplace_back(entry);
        }
        env_storage.insert(env_storage.end(), _env.begin(), _env.end());
        std::vector<char *> envp;
        envp.reserve(env_storage.size() + 1);
        for( auto &entry : env_storage )
            envp.push_back(entry.data());
        envp.push_back(nullptr);

        pid_t pid = -1;
        const int rc = posix_spawn(&pid, _path.c_str(), &actions, &attr, argv.data(), envp.data());
        posix_spawn_file_actions_destroy(&actions);
        posix_spawnattr_destroy(&attr);

        close(in_pipe[0]);
        close(out_pipe[1]);
        close(err_pipe[1]);
        if( rc != 0 ) {
            close(in_pipe[1]);
            close(out_pipe[0]);
            close(err_pipe[0]);
            return std::unexpected(MakeError(Errors::ssh_spawn_failed, strerror(rc)));
        }

        auto process = std::make_unique<Process>();
        process->pid = pid;
        process->in = in_pipe[1];
        process->out = out_pipe[0];
        process->err = err_pipe[0];
        return process;
    }
};

static bool HasSpaceOrControl(std::string_view _s) noexcept
{
    return std::ranges::any_of(_s, [](char _c) { return static_cast<unsigned char>(_c) <= ' ' || _c == '\x7F'; });
}

static bool IsValidDestination(std::string_view _destination) noexcept
{
    return !_destination.empty() && _destination.front() != '-' && !HasSpaceOrControl(_destination);
}

static bool IsValidUser(std::string_view _user) noexcept
{
    return _user.empty() || (_user.front() != '-' && !HasSpaceOrControl(_user));
}

std::expected<std::vector<std::string>, Error> OpenSSHSession::BuildArguments(const Params &_params,
                                                                              const std::string *_command)
{
    if( !IsValidDestination(_params.destination) )
        return std::unexpected(Error{ErrorDomain, Errors::couldnt_resolve});
    if( !IsValidUser(_params.user) || _params.port < 0 || _params.port > 65535 )
        return std::unexpected(Error{ErrorDomain, Errors::inval});

    std::vector<std::string> args;
    // Options that would break a subsystem or command session, or would be repeated by every pooled process
    // (forwardings, X11, agent forwarding, local commands), as OpenSSH's own sftp client passes them, plus
    // RemoteCommand and RequestTTY. ControlMaster=no still uses a master connection that is already running,
    // but never makes one of these processes a master: they get terminated on cancellation or a timeout, which
    // would take down every session multiplexed over them. Everything else comes from the ssh configuration.
    for( const char *option : {"BatchMode=no",
                               "ForwardX11=no",
                               "ForwardAgent=no",
                               "PermitLocalCommand=no",
                               "ClearAllForwardings=yes",
                               "ControlMaster=no",
                               "RemoteCommand=none",
                               "RequestTTY=no"} ) {
        args.emplace_back("-o");
        args.emplace_back(option);
    }
    if( !_params.user.empty() ) {
        args.emplace_back("-l");
        args.emplace_back(_params.user);
    }
    if( _params.port > 0 ) {
        args.emplace_back("-p");
        args.emplace_back(std::to_string(_params.port));
    }
    if( !_params.keypath.empty() ) {
        // only this key, not the agent's or the config's others first: a server may close the connection after
        // too many attempts
        args.emplace_back("-o");
        args.emplace_back("IdentitiesOnly=yes");
        args.emplace_back("-i");
        args.emplace_back(_params.keypath);
    }
    args.insert(args.end(), _params.extra_arguments.begin(), _params.extra_arguments.end());
    if( _command == nullptr ) {
        args.emplace_back("-s");
        args.emplace_back("--");
        args.emplace_back(_params.destination);
        args.emplace_back("sftp");
    }
    else {
        args.emplace_back("-T");
        args.emplace_back("--");
        args.emplace_back(_params.destination);
        args.emplace_back(*_command);
    }
    return args;
}

std::expected<std::unique_ptr<OpenSSHSession::Process>, Error> OpenSSHSession::SpawnSSH(const Params &_params,
                                                                                        const std::string *_command)
{
    const std::expected<std::vector<std::string>, Error> args = OpenSSHSession::BuildArguments(_params, _command);
    if( !args )
        return std::unexpected(args.error());

    AskpassSetup askpass;
    if( _params.askpass ) {
        std::expected<AskpassSetup, Error> setup = _params.askpass();
        if( !setup )
            return std::unexpected(setup.error());
        askpass = std::move(*setup);
    }
    else {
        // Without an askpass channel ssh must fail instead of waiting for an answer nobody will give.
        askpass.environment.emplace_back("SSH_ASKPASS_REQUIRE=never");
    }

    std::expected<std::unique_ptr<Process>, Error> process =
        Process::Spawn(_params.ssh_path, *args, askpass.environment);
    if( !process )
        return std::unexpected(process.error());
    if( askpass.process_started )
        askpass.process_started((*process)->pid);
    (*process)->askpass_keepalive = std::move(askpass.keepalive);
    (*process)->prompt_active = std::move(askpass.prompt_active);
    return process;
}

OpenSSHSession::OpenSSHSession(Params _params) : m_Params(std::move(_params))
{
}

OpenSSHSession::~OpenSSHSession() = default;

std::expected<std::unique_ptr<OpenSSHSession>, Error> OpenSSHSession::Connect(const Params &_params,
                                                                              const VFSCancelChecker &_cancel_checker)
{
    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});
    std::unique_ptr<OpenSSHSession> session{new OpenSSHSession(_params)};
    std::expected<std::unique_ptr<Process>, Error> process = SpawnSSH(_params, nullptr);
    if( !process )
        return std::unexpected(process.error());
    session->m_Process = std::move(*process);

    const CancelScope cancel_scope(*session, _cancel_checker);
    if( std::expected<void, Error> rc = session->Handshake(); !rc )
        return std::unexpected(rc.error());
    // Authenticated: ssh won't ask anything else, and nobody may answer in its name any longer.
    session->ReleaseAskpass();
    return std::move(session);
}

std::expected<void, Error> OpenSSHSession::Handshake()
{
    const std::vector<uint8_t> init = proto::EncodeInit(proto::Version);
    m_Output.insert(m_Output.end(), init.begin(), init.end());
    if( auto rc = Pump([&] { return m_VersionPacket.has_value(); }); !rc )
        return rc;

    std::optional<proto::VersionInfo> version = proto::DecodeVersion(*m_VersionPacket);
    if( !version ) {
        Fail(Error{ErrorDomain, Errors::fx_bad_message});
        return std::unexpected(*m_Failure);
    }
    if( version->version < proto::Version ) {
        Fail(Error{ErrorDomain, Errors::unsupported_version});
        return std::unexpected(*m_Failure);
    }
    m_Version = std::move(*version);
    std::erase_if(m_Version.extensions,
                  [&](const auto &_ext) { return std::ranges::contains(m_Params.ignored_extensions, _ext.first); });

    // Servers announcing OpenSSH's extensions (OpenSSH itself, ProFTPD's mod_sftp) also follow OpenSSH's
    // reversed order of the SSH_FXP_SYMLINK arguments.
    m_ReversedSymlink = std::ranges::any_of(m_Version.extensions,
                                            [](const auto &_ext) { return _ext.first.ends_with("@openssh.com"); });

    if( m_Version.HasExtension("limits@openssh.com") ) {
        const auto reply = Transact([](uint32_t _id) { return proto::EncodeExtended(_id, "limits@openssh.com", {}); });
        if( !reply )
            return std::unexpected(reply.error());
        if( reply->type == Type::ExtendedReply )
            if( const std::optional<proto::Limits> limits = proto::DecodeLimits(reply->body) ) {
                const ChunkSizes sizes = ChunkSizesForLimits(*limits);
                m_MaxReadChunk = sizes.read;
                m_MaxWriteChunk = sizes.write;
            }
    }
    return {};
}

OpenSSHSession::ChunkSizes OpenSSHSession::ChunkSizesForLimits(const proto::Limits &_limits) noexcept
{
    constexpr uint64_t min_chunk = 1024;
    ChunkSizes sizes;
    if( _limits.max_read_length >= min_chunk )
        sizes.read = static_cast<size_t>(std::min<uint64_t>(_limits.max_read_length, MaxChunkSize));
    if( _limits.max_write_length >= min_chunk )
        sizes.write = static_cast<size_t>(std::min<uint64_t>(_limits.max_write_length, MaxChunkSize));
    // 0 means "no limit"; an absurdly small value is ignored like the lengths above
    if( _limits.max_packet_length >= PacketOverhead + min_chunk ) {
        const size_t fitting = static_cast<size_t>(
            std::min<uint64_t>(_limits.max_packet_length - PacketOverhead, std::numeric_limits<size_t>::max()));
        sizes.read = std::min(sizes.read, fitting);
        sizes.write = std::min(sizes.write, fitting);
    }
    return sizes;
}

bool OpenSSHSession::Alive() const
{
    if( m_Failure || !m_Process || m_Process->out < 0 )
        return false;
    // An idle session can die without anybody noticing, e.g. when the server drops the connection or the
    // Mac sleeps: ssh then exits and its end of the pipe closes.
    pollfd pfd{.fd = m_Process->out, .events = POLLIN, .revents = 0};
    return poll(&pfd, 1, 0) <= 0 || (pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) == 0;
}

bool OpenSSHSession::ServerHasReversedSymlinkParameters() const noexcept
{
    return m_ReversedSymlink;
}

const proto::VersionInfo &OpenSSHSession::ServerVersion() const noexcept
{
    return m_Version;
}

pid_t OpenSSHSession::ProcessID() const noexcept
{
    return m_Process ? m_Process->pid : -1;
}

size_t OpenSSHSession::PreferredIOSize() const noexcept
{
    // Big enough to keep many requests in flight within a single Read() or Write() call.
    return PreferredIOSizeBytes;
}

void OpenSSHSession::Fail(Error _error)
{
    if( m_Failure )
        return;
    m_Failure = std::move(_error);
    if( m_Process ) {
        m_Process->Terminate();
        m_Process->CloseInput();
    }
    ReleaseAskpass(); // a question still waiting for the user is abandoned
}

void OpenSSHSession::ReleaseAskpass()
{
    if( m_Process ) {
        m_Process->askpass_keepalive.reset();
        m_Process->prompt_active = nullptr;
    }
}

Error OpenSSHSession::ErrorFromStderr(long _default_code) const
{
    const std::string details = TrimmedStderr(m_Stderr);
    return MakeError(ErrorCodeForDiagnostics(details, _default_code), details);
}

void OpenSSHSession::FlushOutput()
{
    while( m_Process->in >= 0 && m_OutputPos < m_Output.size() ) {
        const ssize_t rc = write(m_Process->in, m_Output.data() + m_OutputPos, m_Output.size() - m_OutputPos);
        if( rc > 0 ) {
            m_OutputPos += static_cast<size_t>(rc);
            continue;
        }
        if( rc < 0 && errno == EINTR )
            continue;
        if( rc < 0 && errno == EAGAIN )
            break;
        // EPIPE or another failure - the reader has gone, the reason will come from stdout/stderr
        m_Process->CloseInput();
        break;
    }
    if( m_OutputPos == m_Output.size() ) {
        m_Output.clear();
        m_OutputPos = 0;
    }
    else if( m_OutputPos > g_IOBlock && m_OutputPos * 2 > m_Output.size() ) {
        m_Output.erase(m_Output.begin(), m_Output.begin() + static_cast<ptrdiff_t>(m_OutputPos));
        m_OutputPos = 0;
    }
}

void OpenSSHSession::ReadInput(int &_fd, std::string *_stderr_sink)
{
    while( _fd >= 0 ) {
        // the data is read straight into the tail of the destination buffer
        ssize_t rc = 0;
        if( _stderr_sink ) {
            const size_t old_size = _stderr_sink->size();
            _stderr_sink->resize(old_size + 4096);
            rc = read(_fd, _stderr_sink->data() + old_size, 4096);
            _stderr_sink->resize(old_size + static_cast<size_t>(std::max<ssize_t>(rc, 0)));
            if( _stderr_sink->size() > g_MaxStderr )
                _stderr_sink->erase(0, _stderr_sink->size() - g_MaxStderr);
        }
        else {
            const size_t old_size = m_Input.size();
            m_Input.resize(old_size + g_IOBlock);
            rc = read(_fd, m_Input.data() + old_size, g_IOBlock);
            m_Input.resize(old_size + static_cast<size_t>(std::max<ssize_t>(rc, 0)));
        }
        if( rc > 0 )
            continue;
        if( rc < 0 && errno == EINTR )
            continue;
        if( rc < 0 && errno == EAGAIN )
            break;
        Process::CloseFD(_fd); // EOF or an error
    }
}

void OpenSSHSession::ParseIncoming()
{
    while( !m_Failure ) {
        Packet packet;
        size_t consumed = 0;
        const auto rc = proto::ExtractPacket(std::span(m_Input).subspan(m_InputPos), packet, consumed);
        if( rc == proto::FrameResult::NeedMore )
            break;
        if( rc == proto::FrameResult::TooLarge ) {
            Fail(MakeError(Errors::message_too_long, TrimmedStderr(m_Stderr)));
            return;
        }
        if( rc == proto::FrameResult::Malformed ) {
            Fail(Error{ErrorDomain, Errors::fx_bad_message});
            return;
        }
        m_InputPos += consumed;
        if( packet.type == Type::Version )
            m_VersionPacket = std::move(packet);
        else
            m_Replies.insert_or_assign(packet.id, std::move(packet));
    }
    if( m_InputPos == m_Input.size() ) {
        m_Input.clear();
        m_InputPos = 0;
    }
    else if( m_InputPos > g_IOBlock && m_InputPos * 2 > m_Input.size() ) {
        m_Input.erase(m_Input.begin(), m_Input.begin() + static_cast<ptrdiff_t>(m_InputPos));
        m_InputPos = 0;
    }
}

std::expected<void, Error> OpenSSHSession::Pump(const std::function<bool()> &_done)
{
    auto last_activity = Clock::now();
    while( true ) {
        if( _done() )
            return {};
        if( m_Failure )
            return std::unexpected(*m_Failure);
        if( !m_Process ) {
            Fail(Error{ErrorDomain, Errors::ssh_exited});
            continue;
        }
        if( IsCancelled() ) {
            Fail(Error{Error::POSIX, ECANCELED});
            continue;
        }
        if( m_Process->out < 0 ) {
            // ssh has closed its output - collect the rest of its complaints and report them
            const auto deadline = Clock::now() + 500ms;
            while( m_Process->err >= 0 && Clock::now() < deadline ) {
                pollfd pfd{.fd = m_Process->err, .events = POLLIN, .revents = 0};
                if( poll(&pfd, 1, 50) > 0 )
                    ReadInput(m_Process->err, &m_Stderr);
            }
            Fail(ErrorFromStderr(Errors::ssh_exited));
            continue;
        }

        pollfd fds[3];
        nfds_t nfds = 0;
        const bool want_write = m_Process->in >= 0 && m_OutputPos < m_Output.size();
        fds[nfds++] = pollfd{.fd = m_Process->out, .events = POLLIN, .revents = 0};
        if( m_Process->err >= 0 )
            fds[nfds++] = pollfd{.fd = m_Process->err, .events = POLLIN, .revents = 0};
        if( want_write )
            fds[nfds++] = pollfd{.fd = m_Process->in, .events = POLLOUT, .revents = 0};

        const int rc = poll(fds, nfds, 100);
        if( rc < 0 ) {
            if( errno != EINTR )
                Fail(Error{Error::POSIX, errno});
            continue;
        }

        const size_t before_in = m_Input.size() - m_InputPos;
        const size_t before_out = m_Output.size() - m_OutputPos;
        const size_t before_err = m_Stderr.size();
        for( nfds_t i = 0; i < nfds; ++i ) {
            if( fds[i].revents == 0 )
                continue;
            if( fds[i].fd == m_Process->out )
                ReadInput(m_Process->out, nullptr);
            else if( fds[i].fd == m_Process->err )
                ReadInput(m_Process->err, &m_Stderr);
            else if( fds[i].fd == m_Process->in )
                FlushOutput();
        }
        const bool progress = m_Input.size() - m_InputPos != before_in || m_Output.size() - m_OutputPos != before_out ||
                              m_Stderr.size() != before_err;
        ParseIncoming();

        const auto now = Clock::now();
        if( progress || (m_Process->prompt_active && m_Process->prompt_active()) )
            last_activity = now;
        else if( now - last_activity > m_Params.timeout )
            Fail(MakeError(Errors::ssh_timeout, TrimmedStderr(m_Stderr)));
    }
}

uint32_t OpenSSHSession::Send(const std::function<std::vector<uint8_t>(uint32_t _id)> &_encoder)
{
    const uint32_t id = m_NextID++;
    const std::vector<uint8_t> packet = _encoder(id);
    m_Output.insert(m_Output.end(), packet.begin(), packet.end());
    if( m_Process )
        FlushOutput();
    return id;
}

std::expected<Packet, Error> OpenSSHSession::Await(uint32_t _id)
{
    if( auto rc = Pump([&] { return m_Replies.contains(_id); }); !rc )
        return std::unexpected(rc.error());
    auto node = m_Replies.extract(_id);
    return std::move(node.mapped());
}

std::expected<Packet, Error> OpenSSHSession::Transact(const std::function<std::vector<uint8_t>(uint32_t _id)> &_encoder)
{
    if( m_Failure )
        return std::unexpected(*m_Failure);
    return Await(Send(_encoder));
}

Error OpenSSHSession::ReplyError(const Packet &_packet)
{
    if( _packet.type == Type::Status )
        if( const auto status = proto::DecodeStatus(_packet.body) ) {
            if( status->code == 0 ) // an OK status where data was expected
                return Error{ErrorDomain, Errors::fx_bad_message};
            return Error{ErrorDomain, static_cast<int64_t>(status->code)};
        }
    // An unexpected reply means that the client and the server disagree about the stream.
    Fail(Error{ErrorDomain, Errors::fx_bad_message});
    return *m_Failure;
}

std::expected<void, Error> OpenSSHSession::ExpectStatusOk(const Packet &_packet)
{
    if( _packet.type == Type::Status )
        if( const auto status = proto::DecodeStatus(_packet.body); status && status->code == 0 )
            return {};
    return std::unexpected(ReplyError(_packet));
}

std::expected<std::string, Error> OpenSSHSession::ExpectHandle(const Packet &_packet)
{
    if( _packet.type == Type::Handle )
        if( auto handle = proto::DecodeHandle(_packet.body) )
            return std::move(*handle);
    return std::unexpected(ReplyError(_packet));
}

std::expected<Attributes, Error> OpenSSHSession::ExpectAttrs(const Packet &_packet)
{
    if( _packet.type == Type::Attrs )
        if( const auto attrs = proto::DecodeAttrs(_packet.body) )
            return *attrs;
    return std::unexpected(ReplyError(_packet));
}

std::expected<std::string, Error> OpenSSHSession::ExpectSingleName(const Packet &_packet)
{
    if( _packet.type == Type::Name )
        if( auto names = proto::DecodeName(_packet.body); names && names->size() == 1 )
            return std::move(names->front().filename);
    return std::unexpected(ReplyError(_packet));
}

const std::string *OpenSSHSession::FindHandle(Handle _handle) const
{
    const auto it = m_Handles.find(_handle);
    return it == m_Handles.end() ? nullptr : &it->second;
}

std::expected<Attributes, Error> OpenSSHSession::Stat(std::string_view _path, bool _follow_symlinks)
{
    const Type type = _follow_symlinks ? Type::Stat : Type::LStat;
    const auto reply = Transact([&](uint32_t _id) { return proto::EncodePathRequest(type, _id, _path); });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectAttrs(*reply);
}

std::expected<Handle, Error> OpenSSHSession::OpenDir(std::string_view _path)
{
    const auto reply = Transact([&](uint32_t _id) { return proto::EncodePathRequest(Type::OpenDir, _id, _path); });
    if( !reply )
        return std::unexpected(reply.error());
    std::expected<std::string, Error> handle = ExpectHandle(*reply);
    if( !handle )
        return std::unexpected(handle.error());
    m_Handles.emplace(++m_LastHandle, std::move(*handle));
    return m_LastHandle;
}

std::expected<std::vector<DirEntry>, Error> OpenSSHSession::ReadDir(Handle _handle)
{
    const std::string *handle = FindHandle(_handle);
    if( handle == nullptr )
        return std::unexpected(Error{ErrorDomain, Errors::fx_invalid_handle});
    const auto reply = Transact([&](uint32_t _id) { return proto::EncodeHandleRequest(Type::ReadDir, _id, *handle); });
    if( !reply )
        return std::unexpected(reply.error());
    if( reply->type == Type::Name ) {
        std::optional<std::vector<proto::NameEntry>> names = proto::DecodeName(reply->body);
        if( !names )
            return std::unexpected(ReplyError(Packet{}));
        std::vector<DirEntry> entries;
        entries.reserve(names->size());
        for( auto &name : *names )
            entries.push_back(DirEntry{.name = std::move(name.filename), .attrs = name.attrs});
        return entries;
    }
    if( reply->type == Type::Status )
        if( const auto status = proto::DecodeStatus(reply->body);
            status && status->code == static_cast<uint32_t>(proto::StatusCode::Eof) )
            return std::vector<DirEntry>{};
    return std::unexpected(ReplyError(*reply));
}

std::expected<Handle, Error> OpenSSHSession::Open(std::string_view _path, uint32_t _open_flags, uint32_t _mode)
{
    Attributes attrs;
    if( _open_flags & OpenFlags::Create ) {
        attrs.flags = Attributes::Permissions;
        attrs.permissions = _mode;
    }
    const auto reply = Transact([&](uint32_t _id) { return proto::EncodeOpen(_id, _path, _open_flags, attrs); });
    if( !reply )
        return std::unexpected(reply.error());
    std::expected<std::string, Error> handle = ExpectHandle(*reply);
    if( !handle )
        return std::unexpected(handle.error());
    m_Handles.emplace(++m_LastHandle, std::move(*handle));
    return m_LastHandle;
}

std::expected<Attributes, Error> OpenSSHSession::FStat(Handle _handle)
{
    const std::string *handle = FindHandle(_handle);
    if( handle == nullptr )
        return std::unexpected(Error{ErrorDomain, Errors::fx_invalid_handle});
    const auto reply = Transact([&](uint32_t _id) { return proto::EncodeHandleRequest(Type::FStat, _id, *handle); });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectAttrs(*reply);
}

std::expected<size_t, Error> OpenSSHSession::Read(Handle _handle, uint64_t _offset, void *_buf, size_t _size)
{
    const std::string *handle = FindHandle(_handle);
    if( handle == nullptr )
        return std::unexpected(Error{ErrorDomain, Errors::fx_invalid_handle});
    if( m_Failure )
        return std::unexpected(*m_Failure);
    if( _size == 0 )
        return 0;

    // Several READ requests are kept in flight; the replies are consumed in the order of the requests and the
    // result is the contiguous prefix that was read. Everything after a short read or an EOF is discarded.
    struct Request {
        uint32_t id;
        size_t buf_offset;
        size_t length;
    };
    std::deque<Request> in_flight;
    auto *const buf = static_cast<uint8_t *>(_buf);
    size_t next_offset = 0; // within _buf
    size_t done = 0;        // contiguous bytes received
    bool stop = false;
    std::optional<Error> error;

    const auto issue = [&] {
        while( !stop && next_offset < _size && in_flight.size() < MaxRequestsInFlight &&
               in_flight.size() * m_MaxReadChunk < MaxBytesInFlight ) {
            const size_t length = std::min(m_MaxReadChunk, _size - next_offset);
            const uint64_t offset = _offset + next_offset;
            const uint32_t id = Send(
                [&](uint32_t _id) { return proto::EncodeRead(_id, *handle, offset, static_cast<uint32_t>(length)); });
            in_flight.push_back(Request{.id = id, .buf_offset = next_offset, .length = length});
            next_offset += length;
        }
    };

    issue();
    while( !in_flight.empty() ) {
        const Request request = in_flight.front();
        in_flight.pop_front();
        const std::expected<Packet, Error> reply = Await(request.id);
        if( !reply )
            return std::unexpected(reply.error()); // the transport is dead, nothing to drain
        if( stop )
            continue; // draining
        if( reply->type == Type::Data ) {
            const std::optional<std::string_view> data = proto::DecodeData(reply->body);
            if( !data )
                return std::unexpected(ReplyError(Packet{})); // a garbled stream, the session is dead now
            const size_t n = std::min(data->size(), request.length);
            std::memcpy(buf + request.buf_offset, data->data(), n);
            done += n;
            if( n < request.length )
                stop = true; // a short read, the following data would leave a gap
        }
        else if( const std::optional<proto::StatusInfo> status =
                     reply->type == Type::Status ? proto::DecodeStatus(reply->body) : std::nullopt;
                 status && status->code == static_cast<uint32_t>(proto::StatusCode::Eof) ) {
            stop = true;
        }
        else {
            const Error e = ReplyError(*reply);
            if( m_Failure )
                return std::unexpected(e);
            error = e;
            stop = true;
        }
        issue();
    }

    // A protocol failure while draining the remaining replies makes the whole read fail: the data received
    // so far can't be trusted to be what was asked for.
    if( m_Failure )
        return std::unexpected(*m_Failure);
    if( done == 0 && error )
        return std::unexpected(*error);
    return done;
}

std::expected<size_t, Error> OpenSSHSession::Write(Handle _handle, uint64_t _offset, const void *_buf, size_t _size)
{
    const std::string *handle = FindHandle(_handle);
    if( handle == nullptr )
        return std::unexpected(Error{ErrorDomain, Errors::fx_invalid_handle});
    if( m_Failure )
        return std::unexpected(*m_Failure);

    // All chunks are sent with a bounded number of requests in flight, then every status is collected.
    // The data is reported as written only when the server has acknowledged all of it.
    const auto *const buf = static_cast<const uint8_t *>(_buf);
    std::deque<uint32_t> in_flight;
    size_t next_offset = 0;
    std::optional<Error> error;

    const auto issue = [&] {
        while( !error && next_offset < _size && in_flight.size() < MaxRequestsInFlight &&
               in_flight.size() * m_MaxWriteChunk < MaxBytesInFlight ) {
            const size_t length = std::min(m_MaxWriteChunk, _size - next_offset);
            const uint64_t offset = _offset + next_offset;
            const std::span<const uint8_t> data(buf + next_offset, length);
            in_flight.push_back(Send([&](uint32_t _id) { return proto::EncodeWrite(_id, *handle, offset, data); }));
            next_offset += length;
        }
    };

    issue();
    while( !in_flight.empty() ) {
        const uint32_t id = in_flight.front();
        in_flight.pop_front();
        const std::expected<Packet, Error> reply = Await(id);
        if( !reply )
            return std::unexpected(reply.error());
        if( const auto rc = ExpectStatusOk(*reply); !rc && !error ) {
            if( m_Failure )
                return std::unexpected(rc.error());
            error = rc.error();
        }
        issue();
    }

    if( m_Failure )
        return std::unexpected(*m_Failure);
    if( error )
        return std::unexpected(*error);
    return _size;
}

std::expected<void, Error> OpenSSHSession::Close(Handle _handle)
{
    const auto it = m_Handles.find(_handle);
    if( it == m_Handles.end() )
        return std::unexpected(Error{ErrorDomain, Errors::fx_invalid_handle});
    const std::string handle = std::move(it->second);
    m_Handles.erase(it);
    const auto reply = Transact([&](uint32_t _id) { return proto::EncodeHandleRequest(Type::Close, _id, handle); });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectStatusOk(*reply);
}

std::expected<void, Error> OpenSSHSession::Unlink(std::string_view _path)
{
    const auto reply = Transact([&](uint32_t _id) { return proto::EncodePathRequest(Type::Remove, _id, _path); });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectStatusOk(*reply);
}

std::expected<void, Error> OpenSSHSession::Rename(std::string_view _old_path, std::string_view _new_path)
{
    // Plain SSH_FXP_RENAME, like the libssh2 engine: it fails if the target exists, and the host falls back
    // to "rm + mv" then.
    const auto reply =
        Transact([&](uint32_t _id) { return proto::EncodeTwoPathsRequest(Type::Rename, _id, _old_path, _new_path); });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectStatusOk(*reply);
}

std::expected<void, Error> OpenSSHSession::RenameReplacing(std::string_view _old_path, std::string_view _new_path)
{
    if( !m_Version.HasExtension("posix-rename@openssh.com") )
        return std::unexpected(Error{ErrorDomain, Errors::fx_op_unsupported});
    const auto reply = Transact([&](uint32_t _id) {
        const std::string_view args[] = {_old_path, _new_path};
        return proto::EncodeExtended(_id, "posix-rename@openssh.com", args);
    });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectStatusOk(*reply);
}

std::expected<void, Error> OpenSSHSession::MakeDirectory(std::string_view _path, uint32_t _mode)
{
    Attributes attrs;
    attrs.flags = Attributes::Permissions;
    attrs.permissions = _mode;
    const auto reply =
        Transact([&](uint32_t _id) { return proto::EncodePathAttrsRequest(Type::MkDir, _id, _path, attrs); });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectStatusOk(*reply);
}

std::expected<void, Error> OpenSSHSession::RemoveDirectory(std::string_view _path)
{
    const auto reply = Transact([&](uint32_t _id) { return proto::EncodePathRequest(Type::RmDir, _id, _path); });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectStatusOk(*reply);
}

std::expected<std::string, Error> OpenSSHSession::ReadLink(std::string_view _path)
{
    const auto reply = Transact([&](uint32_t _id) { return proto::EncodePathRequest(Type::ReadLink, _id, _path); });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectSingleName(*reply);
}

std::vector<SymlinkResolution> OpenSSHSession::ResolveSymlinks(std::span<const std::string> _paths)
{
    std::vector<SymlinkResolution> results(_paths.size());
    if( _paths.empty() || m_Failure )
        return results;

    // Each symlink uses 2 requests (READLINK + STAT), so cap each batch at MaxRequestsInFlight / 2.
    constexpr size_t kBatchSize = std::max<size_t>(1, MaxRequestsInFlight / 2);
    struct PendingPair {
        size_t index = 0;
        uint32_t readlink_id = 0;
        uint32_t stat_id = 0;
    };
    std::vector<PendingPair> pending;
    pending.reserve(kBatchSize);

    for( size_t offset = 0; offset < _paths.size(); offset += kBatchSize ) {
        if( IsCancelled() || !Alive() || m_Failure )
            break;
        const size_t count = std::min(kBatchSize, _paths.size() - offset);
        pending.clear();
        for( size_t i = 0; i < count; ++i ) {
            const size_t idx = offset + i;
            const uint32_t rl_id =
                Send([&](uint32_t _id) { return proto::EncodePathRequest(Type::ReadLink, _id, _paths[idx]); });
            const uint32_t st_id =
                Send([&](uint32_t _id) { return proto::EncodePathRequest(Type::Stat, _id, _paths[idx]); });
            pending.push_back(PendingPair{.index = idx, .readlink_id = rl_id, .stat_id = st_id});
        }
        FlushOutput();

        for( const PendingPair &p : pending ) {
            const auto rl_reply = Await(p.readlink_id);
            if( !rl_reply )
                break;
            if( auto target = ExpectSingleName(*rl_reply) )
                results[p.index].target = std::move(*target);

            const auto st_reply = Await(p.stat_id);
            if( !st_reply )
                break;
            if( auto attrs = ExpectAttrs(*st_reply) )
                results[p.index].target_attrs = *attrs;
        }
    }
    return results;
}

std::expected<void, Error> OpenSSHSession::Symlink(std::string_view _link_path, std::string_view _link_value)
{
    const auto reply = Transact([&](uint32_t _id) {
        return m_ReversedSymlink ? proto::EncodeTwoPathsRequest(Type::Symlink, _id, _link_value, _link_path)
                                 : proto::EncodeTwoPathsRequest(Type::Symlink, _id, _link_path, _link_value);
    });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectStatusOk(*reply);
}

std::expected<void, Error> OpenSSHSession::SetStat(std::string_view _path, const Attributes &_attrs)
{
    const auto reply =
        Transact([&](uint32_t _id) { return proto::EncodePathAttrsRequest(Type::SetStat, _id, _path, _attrs); });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectStatusOk(*reply);
}

std::expected<std::string, Error> OpenSSHSession::RealPath(std::string_view _path)
{
    const auto reply = Transact([&](uint32_t _id) { return proto::EncodePathRequest(Type::RealPath, _id, _path); });
    if( !reply )
        return std::unexpected(reply.error());
    return ExpectSingleName(*reply);
}

std::expected<FSStat, Error> OpenSSHSession::StatFS(std::string_view _path)
{
    if( !m_Version.HasExtension("statvfs@openssh.com") )
        return std::unexpected(Error{ErrorDomain, Errors::fx_op_unsupported});
    const auto reply = Transact([&](uint32_t _id) {
        const std::string_view args[] = {_path};
        return proto::EncodeExtended(_id, "statvfs@openssh.com", args);
    });
    if( !reply )
        return std::unexpected(reply.error());
    if( reply->type == Type::ExtendedReply )
        if( const auto st = proto::DecodeStatVFS(reply->body) )
            return *st;
    return std::unexpected(ReplyError(*reply));
}

std::expected<std::string, Error> OpenSSHSession::Execute(const std::string &_command)
{
    VFSCancelChecker checker = [this] { return IsCancelled(); };
    return RunCommand(m_Params, _command, checker);
}

std::expected<std::string, Error>
OpenSSHSession::RunCommand(const Params &_params, const std::string &_command, const VFSCancelChecker &_cancel_checker)
{
    if( _cancel_checker && _cancel_checker() )
        return std::unexpected(Error{Error::POSIX, ECANCELED});
    std::expected<std::unique_ptr<Process>, Error> exp_process = SpawnSSH(_params, &_command);
    if( !exp_process )
        return std::unexpected(exp_process.error());
    Process &process = **exp_process;
    process.CloseInput(); // the command gets an empty stdin

    std::string output;
    std::string errors;
    auto last_activity = Clock::now();
    const auto read_into = [](int &_fd, std::string &_sink, size_t _cap) {
        char buffer[4096];
        while( _fd >= 0 ) {
            const ssize_t rc = read(_fd, buffer, sizeof(buffer));
            if( rc > 0 ) {
                if( _sink.size() < _cap )
                    _sink.append(buffer, std::min(static_cast<size_t>(rc), _cap - _sink.size()));
                continue;
            }
            if( rc < 0 && (errno == EINTR) )
                continue;
            if( rc < 0 && errno == EAGAIN )
                break;
            Process::CloseFD(_fd);
        }
    };

    while( process.out >= 0 || process.err >= 0 ) {
        if( _cancel_checker && _cancel_checker() ) {
            process.Terminate();
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        }
        pollfd fds[2];
        nfds_t nfds = 0;
        if( process.out >= 0 )
            fds[nfds++] = pollfd{.fd = process.out, .events = POLLIN, .revents = 0};
        if( process.err >= 0 )
            fds[nfds++] = pollfd{.fd = process.err, .events = POLLIN, .revents = 0};
        const int rc = poll(fds, nfds, 100);
        if( rc < 0 && errno != EINTR )
            break;
        const size_t before = output.size() + errors.size();
        for( nfds_t i = 0; i < nfds; ++i ) {
            if( fds[i].revents == 0 )
                continue;
            if( fds[i].fd == process.out )
                read_into(process.out, output, g_MaxCommandOutput);
            else
                read_into(process.err, errors, g_MaxStderr);
        }
        const auto now = Clock::now();
        if( output.size() + errors.size() != before || (process.prompt_active && process.prompt_active()) )
            last_activity = now;
        else if( now - last_activity > _params.timeout ) {
            process.Terminate();
            return std::unexpected(MakeError(Errors::ssh_timeout, TrimmedStderr(errors)));
        }
    }

    // Both pipes are closed, so ssh is exiting. Its status tells apart a failed connection from the remote
    // command's own failure.
    int status = 0;
    pid_t rc = -1;
    const auto deadline = Clock::now() + 2s;
    while( true ) {
        rc = waitpid(process.pid, &status, WNOHANG);
        if( rc < 0 && errno == EINTR )
            continue;
        if( rc != 0 || Clock::now() >= deadline )
            break;
        std::this_thread::sleep_for(5ms);
    }
    if( rc == process.pid )
        process.pid = -1; // reaped
    if( rc == -1 || rc == 0 )
        return std::unexpected(MakeError(Errors::ssh_exited, TrimmedStderr(errors)));

    // 255 is ssh's own failure; killed by a signal, its output may be cut short
    if( !WIFEXITED(status) || WEXITSTATUS(status) == 255 ) {
        const std::string details = TrimmedStderr(errors);
        return std::unexpected(MakeError(ErrorCodeForDiagnostics(details, Errors::ssh_exited), details));
    }
    return output;
}

} // namespace nc::vfs::sftp
