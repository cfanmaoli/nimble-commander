// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <sys/ioctl.h>
#include <sys/sysctl.h>

#include <sys/stat.h>
#include <sys/types.h>

#include <Base/algo.h>
#include <Base/dispatch_cpp.h>
#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <grp.h>
#include <iostream>
#include <libproc.h>
#include <poll.h>
#include <sys/proc_info.h>
#include <sys/wait.h>
#include <syslog.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>

#include "SingleTask.h"

namespace nc::term {

static std::vector<std::string> SplitArgs(const char *_args)
{
    std::vector<std::string> vec;

    const size_t initial_len = std::string_view{_args}.length();
    char *args = strdup(_args);
    int sz = static_cast<int>(initial_len);
    int lp = 0;
    for( int i = 0; i < sz; ++i ) {
        if( args[i] == '\\' ) {
            std::memmove(args + i, args + i + 1, sz - i + 1);
            sz--;
        }
        else if( args[i] == ' ' ) {
            if( i - lp > 0 )
                vec.emplace_back(args + lp, i - lp);
            lp = i + 1;
        }
    }

    if( sz - lp > 0 )
        vec.emplace_back(args + lp, sz - lp);

    std::free(args);

    return vec;
}

static const char *ImgNameFromPath(const char *_path)
{
    const char *img_name = strrchr(_path, '/');
    if( img_name )
        img_name++;
    else
        img_name = _path;
    return img_name;
}

static bool TryReap(int _pid) noexcept
{
    int status = 0;
    while( true ) {
        const pid_t rc = waitpid(_pid, &status, WNOHANG);
        if( rc < 0 && errno == EINTR )
            continue;
        return rc != 0;
    }
}

static void KillAndReapAsync(int _pid)
{
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), [_pid] {
        kill(_pid, SIGKILL);
        if( TryReap(_pid) )
            return;

        // Reap asynchronously via kqueue PROC_EXIT so slow-exiting children never leak zombies.
        const dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
        const dispatch_source_t src =
            dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, static_cast<uintptr_t>(_pid), DISPATCH_PROC_EXIT, q);
        if( src == nullptr )
            return;
        dispatch_source_set_event_handler(src, ^{
          std::ignore = TryReap(_pid);
          dispatch_source_cancel(src);
        });
        dispatch_source_set_cancel_handler(src, ^{
          dispatch_release(src);
        });
        dispatch_retain(src);
        dispatch_activate(src);
        if( TryReap(_pid) )
            dispatch_source_cancel(src);
        dispatch_release(src);
    });
}

SingleTask::SingleTask() = default;

SingleTask::~SingleTask()
{
    Terminate();
}

void SingleTask::WakeReader() noexcept
{
    if( m_WakeupPipe[1] >= 0 ) {
        const char byte = 1;
        [[maybe_unused]] const ssize_t rc = write(m_WakeupPipe[1], &byte, 1);
    }
}

void SingleTask::Terminate()
{
    SetOnChildOutput({});
    SetOnChildDied({});
    int pid_to_kill = -1;
    {
        const std::lock_guard lock{m_MasterLock};
        m_StopRequested.store(true, std::memory_order_release);
        if( m_TaskPID > 0 ) {
            pid_to_kill = m_TaskPID;
            m_TaskPID = -1;
        }
        WakeReader();
    }
    if( pid_to_kill > 0 )
        KillAndReapAsync(pid_to_kill);
    // Wait for the reader thread to exit before closing m_MasterFD and m_WakeupPipe so it can
    // never race select()/read() against a closed or reused descriptor.
    m_Reader.Wait();
    CleanUp();
    const std::lock_guard lock{m_MasterLock};
    if( m_WakeupPipe[0] >= 0 ) {
        close(m_WakeupPipe[0]);
        m_WakeupPipe[0] = -1;
    }
    if( m_WakeupPipe[1] >= 0 ) {
        close(m_WakeupPipe[1]);
        m_WakeupPipe[1] = -1;
    }
    m_PendingWrite.clear();
}

bool SingleTask::Launch(const char *_full_binary_path, const char *_params, int _sx, int _sy)
{
    if( _full_binary_path == nullptr || _full_binary_path[0] == '\0' ) {
        std::cerr << "SingleTask::Launch called with an empty binary path\n";
        return false;
    }

    m_TermSX = _sx;
    m_TermSY = _sy;
    m_StopRequested.store(false, std::memory_order_release);

    // user's home dir to set as cwd
    std::string work_dir;
    if( const struct passwd *pw = getpwuid(getuid()); pw != nullptr && pw->pw_dir != nullptr )
        work_dir = pw->pw_dir;

    // find out binary name to put as argv[0]
    const char *img_name = ImgNameFromPath(_full_binary_path);
    m_TaskBinaryName = img_name;

    // Pre-build argv, /bin/sh ENOEXEC fallback argv, envp, and FD-list buffer before fork() so the child
    // performs only async-signal-safe calls.
    const auto env = BuildEnv();
    auto child_env_entries = BuildChildEnvEntries(env, {}, false);
    std::vector<char *> child_envp;
    child_envp.reserve(child_env_entries.size() + 1);
    for( auto &entry : child_env_entries )
        child_envp.push_back(entry.data());
    child_envp.push_back(nullptr);

    std::vector<std::string> args = SplitArgs(_params != nullptr ? _params : "");
    std::string argv0{img_name};
    std::vector<char *> argvs;
    argvs.reserve(args.size() + 2);
    argvs.push_back(argv0.data());
    for( auto &arg : args )
        argvs.push_back(arg.data());
    argvs.push_back(nullptr);

    std::string sh_argv0{"/bin/sh"};
    std::string sh_script_path{_full_binary_path};
    std::vector<char *> sh_argvs;
    sh_argvs.reserve(args.size() + 3);
    sh_argvs.push_back(sh_argv0.data());
    sh_argvs.push_back(sh_script_path.data());
    for( auto &arg : args )
        sh_argvs.push_back(arg.data());
    sh_argvs.push_back(nullptr);

    const long raw_max_fd = sysconf(_SC_OPEN_MAX);
    const long fallback_max_fd = raw_max_fd > 0 ? raw_max_fd : 1024;
    const int fd_list_bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nullptr, 0);
    const size_t fd_buf_count =
        fd_list_bytes > 0 ? (static_cast<size_t>(fd_list_bytes) / sizeof(proc_fdinfo)) + 64 : 256;
    std::vector<proc_fdinfo> child_fd_buf(fd_buf_count);

    int wakeup_pipe[2] = {-1, -1};
    int master_fd = -1;
    int slave_fd = -1;
    bool committed = false;
    const auto close_fd = [](int &_fd) noexcept {
        if( _fd >= 0 ) {
            close(_fd);
            _fd = -1;
        }
    };
    const auto cleanup_locals = at_scope_end([&] {
        if( committed )
            return;
        close_fd(slave_fd);
        close_fd(master_fd);
        close_fd(wakeup_pipe[0]);
        close_fd(wakeup_pipe[1]);
    });

    if( pipe(wakeup_pipe) == 0 ) {
        for( const int pfd : wakeup_pipe ) {
            if( const int fl = fcntl(pfd, F_GETFL); fl >= 0 )
                fcntl(pfd, F_SETFL, fl | O_NONBLOCK);
            fcntl(pfd, F_SETFD, FD_CLOEXEC);
        }
    }

    master_fd = posix_openpt(O_RDWR);
    if( master_fd < 0 )
        return false;
    if( const int fl = fcntl(master_fd, F_GETFL); fl >= 0 )
        fcntl(master_fd, F_SETFL, fl | O_NONBLOCK);
    fcntl(master_fd, F_SETFD, FD_CLOEXEC);

    if( grantpt(master_fd) != 0 || unlockpt(master_fd) != 0 )
        return false;
    const char *const slave_path = ptsname(master_fd);
    if( slave_path == nullptr )
        return false;
    slave_fd = open(slave_path, O_RDWR);
    if( slave_fd < 0 )
        return false;

    const bool has_work_dir = !work_dir.empty();
    const char *const work_dir_cstr = work_dir.c_str();
    const auto child_term_sx = static_cast<unsigned short>(_sx);
    const auto child_term_sy = static_cast<unsigned short>(_sy);

    // Create the child process
    const pid_t rc = fork();
    if( rc < 0 ) {
        std::cerr << "SingleTask fork() failed with errno " << errno << '\n';
        return false;
    }
    if( rc > 0 ) { // master
        committed = true;
        {
            const std::lock_guard lock{m_MasterLock};
            m_WakeupPipe[0] = wakeup_pipe[0];
            m_WakeupPipe[1] = wakeup_pipe[1];
            m_MasterFD = master_fd;
            m_TaskPID = rc;
        }
        close_fd(slave_fd);

        // TODO: consider using single shared thread here, not a queue (mind maximum running queues
        // issue)
        m_Reader.Run([this] { ReadChildOutput(); });
        return true;
    }
    else { // slave/child - async-signal-safe calls only (no allocations, libc locks, or exit()).
        SetupTermios(slave_fd);
        SetTermWindow(slave_fd, child_term_sx, child_term_sy);
        SetupHandlesAndSID(slave_fd);

        // where should CWD be? let it be in home dir
        if( has_work_dir )
            chdir(work_dir_cstr);

        // close all file descriptors except [0], [1], [2]
        const int buf_bytes = static_cast<int>(child_fd_buf.size() * sizeof(proc_fdinfo));
        const int list_rc = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, child_fd_buf.data(), buf_bytes);
        if( list_rc > 0 && list_rc < buf_bytes && (static_cast<size_t>(list_rc) % sizeof(proc_fdinfo)) == 0 ) {
            const size_t count = static_cast<size_t>(list_rc) / sizeof(proc_fdinfo);
            for( size_t i = 0; i < count; ++i ) {
                const int fd = child_fd_buf[i].proc_fd;
                if( fd >= 3 )
                    close(fd);
            }
        }
        else {
            for( long fd = 3; fd < fallback_max_fd; ++fd )
                close(static_cast<int>(fd));
        }

        // execution of the program (with POSIX execvp-compatible /bin/sh fallback on ENOEXEC)
        execve(_full_binary_path, argvs.data(), child_envp.data());
        if( errno == ENOEXEC )
            execve(sh_argv0.c_str(), sh_argvs.data(), child_envp.data());

        // we never get here in normal condition
        _exit(1);
    }
}

void SingleTask::WriteChildInput(const void *_d, size_t _sz)
{
    if( _d == nullptr || _sz == 0 )
        return;
    constexpr size_t kMaxPending = 16uz * 1024 * 1024;
    const std::string_view data{static_cast<const char *>(_d), _sz};
    WriteQueueResult res;
    size_t pending_size = 0;
    {
        const std::lock_guard lock(m_MasterLock);
        if( m_MasterFD < 0 || m_TaskPID < 0 )
            return;
        res = WriteOrQueueAll(m_MasterFD, m_PendingWrite, data, kMaxPending);
        pending_size = m_PendingWrite.size();
        if( res.accepted && !m_PendingWrite.empty() )
            WakeReader();
    }
    if( !res.accepted && !res.hard_error ) {
        std::cerr << "SingleTask rejecting oversized PTY input write of " << _sz << " bytes (pending: " << pending_size
                  << ", cap: " << kMaxPending << ")\n";
    }
}

void SingleTask::ReadChildOutput()
{
    constexpr size_t input_sz = 65536;
    const auto input = std::make_unique<char[]>(input_sz);

    while( !m_StopRequested.load(std::memory_order_acquire) ) {
        int fd = -1;
        int wake_fd = -1;
        bool has_pending_write = false;
        {
            const std::lock_guard lock(m_MasterLock);
            if( m_MasterFD < 0 || m_TaskPID < 0 )
                break;
            fd = m_MasterFD;
            wake_fd = m_WakeupPipe[0];
            has_pending_write = !m_PendingWrite.empty();
        }

        // Use poll() instead of select()/FD_SET to avoid stack overflow when fd >= FD_SETSIZE (1024).
        struct pollfd fds[2]{};
        fds[0].fd = fd;
        fds[0].events = static_cast<short>(POLLIN | (has_pending_write ? POLLOUT : 0));
        nfds_t nfds = 1;
        if( wake_fd >= 0 ) {
            fds[1].fd = wake_fd;
            fds[1].events = POLLIN;
            nfds = 2;
        }

        const int ready = poll(fds, nfds, 1000);
        if( m_StopRequested.load(std::memory_order_acquire) )
            break;
        if( ready == 0 || (ready < 0 && errno == EINTR) )
            continue;
        if( ready < 0 )
            break;

        if( nfds == 2 && (fds[1].revents & POLLIN) != 0 ) {
            char drain[64];
            while( read(wake_fd, drain, sizeof(drain)) > 0 ) {
            }
            if( m_StopRequested.load(std::memory_order_acquire) )
                break;
        }

        if( (fds[0].revents & POLLNVAL) != 0 )
            break;

        if( has_pending_write && (fds[0].revents & (POLLOUT | POLLERR | POLLHUP)) != 0 ) {
            const std::lock_guard lock(m_MasterLock);
            if( m_MasterFD == fd && !m_PendingWrite.empty() ) {
                size_t written = 0;
                bool hard_error = false;
                while( written < m_PendingWrite.size() ) {
                    const ssize_t rc = write(fd, m_PendingWrite.data() + written, m_PendingWrite.size() - written);
                    if( rc > 0 ) {
                        written += static_cast<size_t>(rc);
                    }
                    else if( rc < 0 && errno == EINTR ) {
                        continue;
                    }
                    else {
                        if( rc < 0 && errno != EAGAIN && errno != EWOULDBLOCK )
                            hard_error = true;
                        break;
                    }
                }
                if( hard_error || written >= m_PendingWrite.size() )
                    m_PendingWrite.clear();
                else if( written > 0 )
                    m_PendingWrite.erase(0, written);
            }
        }

        if( (fds[0].revents & POLLIN) != 0 ) {
            const ssize_t size = read(fd, input.get(), input_sz);
            if( size > 0 ) {
                DoCalloutOnChildOutput(input.get(), static_cast<size_t>(size));
            }
            else if( size == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) ) {
                break;
            }
        }
        else if( (fds[0].revents & (POLLERR | POLLHUP)) != 0 ) {
            break;
        }
    }

    std::function<void()> on_child_died;
    {
        const std::lock_guard lock(m_MasterLock);
        on_child_died = m_OnChildDied;
    }
    CleanUp();
    if( on_child_died != nullptr )
        on_child_died();
}

void SingleTask::ResizeWindow(int _sx, int _sy)
{
    const std::lock_guard lock(m_MasterLock);
    if( m_MasterFD < 0 || m_TaskPID < 0 || (m_TermSX == _sx && m_TermSY == _sy) )
        return;

    m_TermSX = _sx;
    m_TermSY = _sy;

    SetTermWindow(m_MasterFD, static_cast<unsigned short>(_sx), static_cast<unsigned short>(_sy));
}

void SingleTask::CleanUp()
{
    int pid_to_kill = -1;
    int fd_to_close = -1;
    {
        const std::lock_guard<std::mutex> lock(m_MasterLock);
        if( m_TaskPID > 0 ) {
            pid_to_kill = m_TaskPID;
            m_TaskPID = -1;
        }
        if( m_MasterFD >= 0 ) {
            fd_to_close = m_MasterFD;
            m_MasterFD = -1;
        }
        m_PendingWrite.clear();
    }

    if( pid_to_kill > 0 )
        KillAndReapAsync(pid_to_kill);
    if( fd_to_close >= 0 )
        close(fd_to_close);
}

} // namespace nc::term
