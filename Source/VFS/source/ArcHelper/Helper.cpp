// Copyright (C) 2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include "Helper.h"
#include "Protocol.h"
#include <Base/CommonPaths.h>
#include <Base/algo.h>
#include <Security/Security.h>
#include <VFS/Host.h>
#include <VFS/VFSFile.h>
#include <Base/CFPtr.h>
#include <algorithm>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstring>
#include <memory>
#include <mutex>
#include <poll.h>
#include <tuple>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

namespace nc::vfs::rar {

bool HasValidCodeSignature(const std::string &_path) noexcept
{
    const nc::base::CFPtr<CFURLRef> url = nc::base::CFPtr<CFURLRef>::adopt(CFURLCreateFromFileSystemRepresentation(
        nullptr, reinterpret_cast<const UInt8 *>(_path.c_str()), static_cast<CFIndex>(_path.size()), false));
    if( !url )
        return false;
    SecStaticCodeRef code = nullptr;
    if( SecStaticCodeCreateWithPath(url.get(), kSecCSDefaultFlags, &code) != noErr )
        return false;
    const nc::base::CFPtr<SecStaticCodeRef> code_ref(code);
    // No requirement beyond a valid signature: the helper is ad-hoc signed, and requiring an
    // identity here would reject the documented installation.
    return SecStaticCodeCheckValidity(code_ref.get(), kSecCSCheckAllArchitectures, nullptr) == noErr;
}

namespace {

bool IsExecutable(const std::string &_path) noexcept
{
    return !_path.empty() && ::access(_path.c_str(), X_OK) == 0;
}

// A listing of a million entries is well under a hundred megabytes - anything past this is a sign
// of a broken helper rather than of a real archive.
constexpr size_t kMaxHelperOutputSize = size_t{512} * 1024 * 1024;

// The helper is a separate component and may be older or newer than the app: ask it which protocol
// it speaks and only use it when this build understands the answer.
bool HelperProtocolIsSupported(const std::string &_helper_path) noexcept
{
    std::expected<ChildProcess, Error> process = ChildProcess::Spawn(_helper_path, {"version"}, std::nullopt);
    if( !process )
        return false;
    const auto terminate_process = at_scope_end([&] { process->Terminate(); });

    // The helper answers "version" immediately; don't give a broken one the full operation budget.
    const std::expected<std::string, Error> output = ReadChildOutput(*process, {}, kHelperProbeTimeout);
    if( !output )
        return false;
    const std::expected<std::optional<int>, Error> exit_code = process->WaitFor(kHelperExitTimeout);
    if( !exit_code || !exit_code->has_value() || **exit_code != 0 )
        return false;

    const std::optional<HelperVersion> version = ParseVersionResponse(*output);
    return version && version->protocol == kSupportedProtocolVersion;
}

std::optional<std::string> FindHelperUncached()
{
    // The component is distributed as an application bundle that the user drags into Applications.
    for( const std::string &candidate :
         {nc::base::CommonPaths::Home() + "Applications/ncrar-helper.app/Contents/MacOS/ncrar-helper",
          std::string{"/Applications/ncrar-helper.app/Contents/MacOS/ncrar-helper"}} )
        if( IsExecutable(candidate) && HasValidCodeSignature(candidate) && HelperProtocolIsSupported(candidate) )
            return candidate;

    return std::nullopt;
}

// The component is enabled by default, so that callers which never configure it (e.g. the VFS
// unit tests) keep the historical behaviour.
[[clang::no_destroy]] std::mutex g_HelperMutex;
bool g_HelperEnabled = true;
bool g_HelperLookupDone = false;
[[clang::no_destroy]] std::optional<std::string> g_HelperPath;

} // namespace

void SetHelperEnabled(const bool _enabled) noexcept
{
    const std::lock_guard lock(g_HelperMutex);
    if( g_HelperEnabled == _enabled )
        return;
    g_HelperEnabled = _enabled;
    g_HelperLookupDone = false;
    g_HelperPath.reset();
}

bool IsHelperEnabled() noexcept
{
    const std::lock_guard lock(g_HelperMutex);
    return g_HelperEnabled;
}

std::optional<std::string> HelperPath()
{
    return FindHelper();
}

std::optional<std::string> FindHelper()
{
    {
        const std::lock_guard lock(g_HelperMutex);
        if( !g_HelperEnabled )
            return std::nullopt;
        if( g_HelperLookupDone )
            return g_HelperPath;
    }

    // The lookup spawns the helper and waits for its answer - that must not happen under the lock,
    // or a slow component would block every other caller (the preferences window includes calls
    // from the main thread).
    std::optional<std::string> found = FindHelperUncached();

    const std::lock_guard lock(g_HelperMutex);
    if( g_HelperLookupDone )
        return g_HelperPath; // another thread has finished first - its answer stands
    if( !g_HelperEnabled )
        return std::nullopt; // disabled while probing; the next enable will look again
    g_HelperPath = std::move(found);
    g_HelperLookupDone = true;
    return g_HelperPath;
}

bool LooksLikeRarArchive(Host &_parent, const std::string_view _path, const VFSCancelChecker &_cancel_checker)
{
    const std::expected<std::shared_ptr<VFSFile>, Error> file = _parent.CreateFile(_path, _cancel_checker);
    if( !file )
        return false;
    if( const std::expected<void, Error> rc = (*file)->Open(VFSFlags::OF_Read, _cancel_checker); !rc )
        return false;
    const auto close = at_scope_end([&] { std::ignore = (*file)->Close(); });

    unsigned char magic[8] = {};
    const std::expected<size_t, Error> read = (*file)->Read(magic, sizeof(magic));
    if( !read || *read < 7 )
        return false;

    // Both RAR4 ("Rar!\x1a\x07\x00") and RAR5 ("Rar!\x1a\x07\x01\x00") carry this prefix.
    static constexpr unsigned char signature[] = {'R', 'a', 'r', '!', 0x1A, 0x07};
    return std::memcmp(magic, signature, sizeof(signature)) == 0;
}

Error ErrorForHelperExitCode(const int _exit_code)
{
    switch( _exit_code ) {
        case 2: // usage error
            return Error{Error::POSIX, EINVAL};
        case 3: // the archive cannot be opened
            return Error{Error::POSIX, EFTYPE};
        case 4: // the archive/entry cannot be read
            return Error{Error::POSIX, EIO};
        case 5: // a password is required or wrong
            return Error{Error::POSIX, ENEEDAUTH};
        default:
            return Error{Error::POSIX, EIO};
    }
}

ChildProcess::ChildProcess(ChildProcess &&_rhs) noexcept : m_Pid(_rhs.m_Pid), m_Fd(_rhs.m_Fd)
{
    _rhs.m_Pid = -1;
    _rhs.m_Fd = -1;
}

ChildProcess &ChildProcess::operator=(ChildProcess &&_rhs) noexcept
{
    if( this != &_rhs ) {
        Reset();
        m_Pid = _rhs.m_Pid;
        m_Fd = _rhs.m_Fd;
        _rhs.m_Pid = -1;
        _rhs.m_Fd = -1;
    }
    return *this;
}

ChildProcess::~ChildProcess()
{
    Terminate();
}

std::expected<ChildProcess, Error> ChildProcess::Spawn(const std::string &_helper_path,
                                                       const std::vector<std::string> &_args,
                                                       const std::optional<std::string> &_password)
{
    if( _helper_path.empty() )
        return std::unexpected(Error{Error::POSIX, ENOENT});

    // Everything the child needs is prepared before the fork - only async-signal-safe calls are
    // allowed between fork() and execve().
    std::vector<char *> argv;
    argv.reserve(_args.size() + 2);
    argv.push_back(const_cast<char *>(_helper_path.c_str()));
    for( const std::string &arg : _args )
        argv.push_back(const_cast<char *>(arg.c_str()));
    argv.push_back(nullptr);

    std::vector<std::string> env_storage;
    std::vector<char *> envp;
    if( _password ) {
        for( char **entry = ::environ; *entry != nullptr; ++entry )
            if( std::strncmp(*entry, "NCRAR_PASSWORD=", 15) != 0 )
                env_storage.emplace_back(*entry);
        env_storage.emplace_back("NCRAR_PASSWORD=" + *_password);
        envp.reserve(env_storage.size() + 1);
        for( std::string &entry : env_storage )
            envp.push_back(entry.data());
        envp.push_back(nullptr);
    }

    // getdtablesize() is not async-signal-safe and the child may only use such calls between fork()
    // and execve(), so it is evaluated here and passed down as a plain number. macOS has neither
    // closefrom() nor F_CLOSEM to do this with one call - the loop below is bounded by the soft
    // RLIMIT_NOFILE, which this process never raises.
    const int max_fds = ::getdtablesize();

    int fds[2] = {-1, -1};
    if( ::pipe(fds) != 0 )
        return std::unexpected(Error{Error::POSIX, errno});
    // Another helper spawned concurrently would otherwise inherit this pipe through fork+exec and
    // keep its read end open forever - our Read() would then never see EOF.
    ::fcntl(fds[0], F_SETFD, FD_CLOEXEC);
    ::fcntl(fds[1], F_SETFD, FD_CLOEXEC);

    const pid_t pid = ::fork();
    if( pid < 0 ) {
        const int error = errno;
        ::close(fds[0]);
        ::close(fds[1]);
        return std::unexpected(Error{Error::POSIX, error});
    }

    if( pid == 0 ) {
        // Child.
        ::close(fds[0]);
        if( ::dup2(fds[1], STDOUT_FILENO) < 0 )
            ::_exit(126);
        if( fds[1] != STDOUT_FILENO )
            ::close(fds[1]);
        // Close everything else inherited from the application: the helper has no business seeing
        // its archives, sockets or database handles. Only async-signal-safe calls are allowed here,
        // which is why max_fds was computed before the fork.
        for( int fd = STDERR_FILENO + 1; fd < max_fds; ++fd )
            ::close(fd);
        ::execve(_helper_path.c_str(), argv.data(), envp.empty() ? ::environ : envp.data());
        ::_exit(127);
    }

    ::close(fds[1]);

    ChildProcess process;
    process.m_Pid = pid;
    process.m_Fd = fds[0];
    return process;
}

bool ChildProcess::IsValid() const noexcept
{
    return m_Pid > 0 || m_Fd >= 0;
}

int ChildProcess::StdoutFD() const noexcept
{
    return m_Fd;
}

std::expected<size_t, Error>
ChildProcess::Read(void *_buf, const size_t _size, std::chrono::milliseconds _stall_timeout)
{
    if( m_Fd < 0 )
        return std::unexpected(Error{Error::POSIX, EBADF});

    // Wait for data with a timeout: a helper that stops writing without exiting would otherwise
    // block the reader (and the VFS worker thread behind it) forever.
    while( true ) {
        pollfd pfd{};
        pfd.fd = m_Fd;
        pfd.events = POLLIN;
        const int poll_rc = ::poll(&pfd, 1, static_cast<int>(_stall_timeout.count()));
        if( poll_rc < 0 ) {
            if( errno == EINTR )
                continue;
            return std::unexpected(Error{Error::POSIX, errno});
        }
        if( poll_rc == 0 )
            return std::unexpected(Error{Error::POSIX, ETIMEDOUT});
        break;
    }

    while( true ) {
        const ssize_t read = ::read(m_Fd, _buf, _size);
        if( read < 0 ) {
            if( errno == EINTR )
                continue;
            return std::unexpected(Error{Error::POSIX, errno});
        }
        return static_cast<size_t>(read);
    }
}

std::expected<int, Error> ChildProcess::Wait()
{
    if( m_Pid <= 0 )
        return std::unexpected(Error{Error::POSIX, ECHILD});

    int status = 0;
    while( ::waitpid(m_Pid, &status, 0) < 0 )
        if( errno != EINTR )
            return std::unexpected(Error{Error::POSIX, errno});

    m_Pid = -1;
    if( WIFEXITED(status) )
        return WEXITSTATUS(status);
    return std::unexpected(Error{Error::POSIX, ECHILD}); // terminated by a signal
}

std::expected<std::optional<int>, Error> ChildProcess::WaitFor(const std::chrono::milliseconds _timeout)
{
    if( m_Pid <= 0 )
        return std::unexpected(Error{Error::POSIX, ECHILD});

    const auto deadline = std::chrono::steady_clock::now() + _timeout;
    for( ;; ) {
        int status = 0;
        const pid_t result = ::waitpid(m_Pid, &status, WNOHANG);
        if( result == m_Pid ) {
            m_Pid = -1;
            if( WIFEXITED(status) )
                return WEXITSTATUS(status);
            return std::unexpected(Error{Error::POSIX, ECHILD}); // terminated by a signal
        }
        if( result < 0 ) {
            if( errno == EINTR )
                continue;
            return std::unexpected(Error{Error::POSIX, errno});
        }
        if( std::chrono::steady_clock::now() >= deadline )
            return std::optional<int>{};
        ::usleep(1000);
    }
}

void ChildProcess::CloseStdout() noexcept
{
    if( m_Fd >= 0 ) {
        ::close(m_Fd);
        m_Fd = -1;
    }
}

void ChildProcess::Terminate() noexcept
{
    Reset();
}

void ChildProcess::Reset() noexcept
{
    if( m_Fd >= 0 ) {
        ::close(m_Fd);
        m_Fd = -1;
    }

    if( m_Pid > 0 ) {
        ::kill(m_Pid, SIGTERM);
        // Give the helper a chance to shut down gracefully, then insist.
        int status = 0;
        bool reaped = false;
        for( int attempt = 0; attempt != 100; ++attempt ) {
            const pid_t result = ::waitpid(m_Pid, &status, WNOHANG);
            if( result == m_Pid ) {
                reaped = true;
                break;
            }
            if( result < 0 && errno != EINTR )
                break;
            ::usleep(10000);
        }
        if( !reaped ) {
            ::kill(m_Pid, SIGKILL);
            while( ::waitpid(m_Pid, &status, 0) < 0 && errno == EINTR ) {
            }
        }
        m_Pid = -1;
    }
}

std::expected<std::string, Error> ReadChildOutput(ChildProcess &_process,
                                                  const VFSCancelChecker &_cancel_checker,
                                                  const std::chrono::milliseconds _timeout)
{
    std::string output;
    const std::unique_ptr<char[]> buffer = std::make_unique<char[]>(size_t{64} * 1024);
    const auto deadline = std::chrono::steady_clock::now() + _timeout;
    while( true ) {
        if( _cancel_checker && _cancel_checker() )
            return std::unexpected(Error{Error::POSIX, ECANCELED});
        const auto now = std::chrono::steady_clock::now();
        if( now >= deadline ) {
            _process.Terminate();
            return std::unexpected(Error{Error::POSIX, ETIMEDOUT});
        }
        // The whole conversation is bounded by the deadline, so a single wait for the next chunk
        // must not outlive it - otherwise a helper that stalls near the end would stretch the
        // advertised 120 seconds by another 60.
        const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now);

        pollfd pfd{};
        pfd.fd = _process.StdoutFD();
        pfd.events = POLLIN;
        const int poll_rc = ::poll(&pfd, 1, static_cast<int>(std::min<int64_t>(remaining.count(), 100)));
        if( poll_rc < 0 ) {
            if( errno == EINTR )
                continue;
            return std::unexpected(Error{Error::POSIX, errno});
        }
        if( poll_rc == 0 )
            continue; // the timeout expired, check for cancellation and the deadline again

        const std::expected<size_t, Error> read = _process.Read(buffer.get(), size_t{64} * 1024, remaining);
        if( !read )
            return std::unexpected(read.error());
        if( *read == 0 )
            break;
        if( output.size() + *read > kMaxHelperOutputSize )
            return std::unexpected(Error{Error::POSIX, EFBIG});
        output.append(buffer.get(), *read);
    }
    return output;
}

ReadLinesStatus ReadChildLines(ChildProcess &_process,
                               const VFSCancelChecker &_cancel_checker,
                               const size_t _max_line_bytes,
                               const size_t _max_total_bytes,
                               const std::chrono::milliseconds _timeout,
                               const std::function<bool(std::string_view)> &_on_line)
{
    constexpr size_t kChunkSize = 16384;
    const auto chunk = std::make_unique<char[]>(kChunkSize);
    std::string line_buf;
    size_t total_bytes = 0;
    const auto deadline = std::chrono::steady_clock::now() + _timeout;

    while( true ) {
        if( _cancel_checker && _cancel_checker() )
            return ReadLinesStatus::Cancelled;
        const auto now = std::chrono::steady_clock::now();
        if( now >= deadline ) {
            _process.Terminate();
            return ReadLinesStatus::TimedOut;
        }
        const auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now);

        pollfd pfd{};
        pfd.fd = _process.StdoutFD();
        pfd.events = POLLIN;
        const int poll_rc = ::poll(&pfd, 1, static_cast<int>(std::min<int64_t>(remaining.count(), 100)));
        if( poll_rc < 0 ) {
            if( errno == EINTR )
                continue;
            return ReadLinesStatus::Error;
        }
        if( poll_rc == 0 )
            continue;

        const std::expected<size_t, Error> got = _process.Read(chunk.get(), kChunkSize, remaining);
        if( !got ) {
            if( got.error() == nc::Error{nc::Error::POSIX, ETIMEDOUT} ) {
                _process.Terminate();
                return ReadLinesStatus::TimedOut;
            }
            return ReadLinesStatus::Error;
        }
        if( *got == 0 )
            break;

        if( _max_total_bytes > 0 && (*got > _max_total_bytes || total_bytes > (_max_total_bytes - *got)) )
            return ReadLinesStatus::OutputTooLarge;
        total_bytes += *got;

        const std::string_view incoming{chunk.get(), *got};
        size_t pos = 0;
        while( pos < incoming.size() ) {
            const size_t nl = incoming.find('\n', pos);
            const size_t seg_end = (nl == std::string_view::npos) ? incoming.size() : nl;
            const size_t seg_len = seg_end - pos;

            if( _max_line_bytes > 0 && (seg_len > _max_line_bytes || line_buf.size() > (_max_line_bytes - seg_len)) )
                return ReadLinesStatus::LineTooLong;
            line_buf.append(incoming.data() + pos, seg_len);

            if( nl != std::string_view::npos ) {
                if( !line_buf.empty() && line_buf.back() == '\r' )
                    line_buf.pop_back();
                if( _on_line && !_on_line(line_buf) )
                    return ReadLinesStatus::StoppedByCallback;
                line_buf.clear();
                pos = nl + 1;
            }
            else {
                pos = incoming.size();
            }
        }
    }

    if( !line_buf.empty() ) {
        if( line_buf.back() == '\r' )
            line_buf.pop_back();
        if( _on_line && !_on_line(line_buf) )
            return ReadLinesStatus::StoppedByCallback;
    }

    return ReadLinesStatus::Completed;
}

} // namespace nc::vfs::rar
