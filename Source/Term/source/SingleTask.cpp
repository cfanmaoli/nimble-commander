// Copyright (C) 2014-2026 Michael Kazakov. Subject to GNU General Public License version 3.
#include <sys/ioctl.h>
#include <sys/sysctl.h>

#include <sys/stat.h>
#include <sys/types.h>

#include <Base/CloseFrom.h>
#include <Base/dispatch_cpp.h>
#include <cerrno>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <grp.h>
#include <iostream>
#include <poll.h>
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

void SingleTask::Launch(const char *_full_binary_path, const char *_params, int _sx, int _sy)
{
    m_TermSX = _sx;
    m_TermSY = _sy;
    m_StopRequested.store(false, std::memory_order_release);

    // user's home dir to set as cwd
    struct passwd const *pw = getpwuid(getuid());

    // find out binary name to put as argv[0]
    const char *img_name = ImgNameFromPath(_full_binary_path);
    m_TaskBinaryName = img_name;

    // remember current locale and stuff
    const auto env = BuildEnv();

    if( pipe(m_WakeupPipe) == 0 ) {
        for( const int pfd : m_WakeupPipe ) {
            if( const int fl = fcntl(pfd, F_GETFL); fl >= 0 )
                fcntl(pfd, F_SETFL, fl | O_NONBLOCK);
            fcntl(pfd, F_SETFD, FD_CLOEXEC);
        }
    }

    m_MasterFD = posix_openpt(O_RDWR);
    assert(m_MasterFD >= 0);
    if( const int fl = fcntl(m_MasterFD, F_GETFL); fl >= 0 )
        fcntl(m_MasterFD, F_SETFL, fl | O_NONBLOCK);
    fcntl(m_MasterFD, F_SETFD, FD_CLOEXEC);

    grantpt(m_MasterFD);
    unlockpt(m_MasterFD);

    const int slave_fd = open(ptsname(m_MasterFD), O_RDWR);

    // Create the child process
    const int rc = fork();
    if( rc ) { // master
        m_TaskPID = rc;
        close(slave_fd);

        // TODO: consider using single shared thread here, not a queue (mind maximum running queues
        // issue)
        m_Reader.Run([this] { ReadChildOutput(); });
    }
    else { // slave/child
        SetupTermios(slave_fd);
        SetTermWindow(slave_fd, static_cast<unsigned short>(_sx), static_cast<unsigned short>(_sy));
        SetupHandlesAndSID(slave_fd);

        // where should CWD be? let it be in home dir
        if( pw )
            chdir(pw->pw_dir);

        // put basic environment stuff
        SetEnv(env);

        // closing any used file descriptors
        nc::base::CloseFrom(3);

        // split _params into an array of argv[1], argv[2] etc
        std::vector<std::string> args = SplitArgs(_params);
        char **argvs = static_cast<char **>(std::malloc(sizeof(char *) * (args.size() + 2)));
        argvs[0] = strdup(img_name);
        for( size_t i = 0; i < args.size(); ++i )
            argvs[i + 1] = strdup(args[i].c_str());
        argvs[args.size() + 1] = nullptr;

        // execution of the program
        execvp(_full_binary_path, argvs);

        // we never get here in normal condition
        exit(1);
    }
}

void SingleTask::WriteChildInput(const void *_d, size_t _sz)
{
    if( _d == nullptr || _sz == 0 )
        return;
    constexpr size_t kMaxPending = 256uz * 1024;
    const std::lock_guard lock(m_MasterLock);
    if( m_MasterFD < 0 || m_TaskPID < 0 )
        return;
    const char *const data = static_cast<const char *>(_d);
    size_t written = 0;
    bool hard_error = false;
    if( m_PendingWrite.empty() ) {
        while( written < _sz ) {
            const ssize_t rc = write(m_MasterFD, data + written, _sz - written);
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
    }
    if( !hard_error && written < _sz ) {
        const size_t space = m_PendingWrite.size() < kMaxPending ? (kMaxPending - m_PendingWrite.size()) : 0;
        const size_t to_queue = std::min(_sz - written, space);
        if( to_queue > 0 ) {
            m_PendingWrite.append(data + written, to_queue);
            WakeReader();
        }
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
