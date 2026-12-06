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

SingleTask::SingleTask() = default;

SingleTask::~SingleTask()
{
    Terminate();
}

void SingleTask::Terminate()
{
    SetOnChildOutput({});
    SetOnChildDied({});
    CleanUp();
    m_Reader.Wait();
}

void SingleTask::Launch(const char *_full_binary_path, const char *_params, int _sx, int _sy)
{
    m_TermSX = _sx;
    m_TermSY = _sy;

    // user's home dir to set as cwd
    struct passwd const *pw = getpwuid(getuid());

    // find out binary name to put as argv[0]
    const char *img_name = ImgNameFromPath(_full_binary_path);
    m_TaskBinaryName = img_name;

    // remember current locale and stuff
    const auto env = BuildEnv();

    m_MasterFD = posix_openpt(O_RDWR);
    assert(m_MasterFD >= 0);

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
    const std::lock_guard lock(m_MasterLock);
    if( m_MasterFD < 0 || m_TaskPID < 0 || _sz == 0 )
        return;
    write(m_MasterFD, _d, _sz);
}

void SingleTask::ReadChildOutput()
{
    constexpr size_t input_sz = 65536;
    const auto input = std::make_unique<char[]>(input_sz);

    while( true ) {
        int fd = -1;
        {
            const std::lock_guard lock(m_MasterLock);
            if( m_MasterFD < 0 || m_TaskPID < 0 )
                break;
            fd = m_MasterFD;
        }

        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(fd, &readable);
        // Closing a descriptor on another thread need not wake select immediately.
        struct timeval timeout = {.tv_sec = 0, .tv_usec = 250'000};
        const int ready = select(fd + 1, &readable, nullptr, nullptr, &timeout);
        if( ready == 0 || (ready < 0 && errno == EINTR) )
            continue;
        if( ready < 0 )
            break;

        ssize_t size = 0;
        {
            const std::lock_guard lock(m_MasterLock);
            if( m_MasterFD != fd || m_TaskPID < 0 )
                break;
            size = read(fd, input.get(), input_sz);
        }
        if( size <= 0 )
            break;
        DoCalloutOnChildOutput(input.get(), static_cast<size_t>(size));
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
    const std::lock_guard<std::mutex> lock(m_MasterLock);

    if( m_TaskPID > 0 ) {
        const int pid = m_TaskPID;
        m_TaskPID = -1;
        kill(pid, SIGKILL);

        // possible and very bad workaround for sometimes appearing ZOMBIE BASHes
        struct timespec tm;
        struct timespec tm2;
        tm.tv_sec = 0;
        tm.tv_nsec = 10000000L; // 10 ms
        nanosleep(&tm, &tm2);

        int status;
        waitpid(pid, &status, 0);
    }

    if( m_MasterFD >= 0 ) {
        close(m_MasterFD);
        m_MasterFD = -1;
    }
}

} // namespace nc::term
