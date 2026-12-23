// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <Utility/Process.h>
#include <array>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <spawn.h>
#include <unistd.h>
#include <vector>

extern char **environ;

namespace nc::utility {

namespace {

const char *GetImgNameFromPath(const char *_path) noexcept
{
    const char *img_name = std::strrchr(_path, '/');
    return img_name != nullptr ? img_name + 1 : _path;
}

} // namespace

int RunDetachedProcess(const std::string &_process_path, const std::vector<std::string> &_args)
{
    if( access(_process_path.c_str(), F_OK | X_OK) < 0 )
        return -1;

    // Use posix_spawn with POSIX_SPAWN_CLOEXEC_DEFAULT instead of fork()+malloc()+CloseFrom()+execvp()
    // so launching from a multithreaded Cocoa process never deadlocks on libmalloc locks post-fork.
    std::vector<char *> argv;
    argv.reserve(_args.size() + 2);
    argv.push_back(const_cast<char *>(GetImgNameFromPath(_process_path.c_str())));
    for( const auto &arg : _args )
        argv.push_back(const_cast<char *>(arg.c_str()));
    argv.push_back(nullptr);

    posix_spawnattr_t attr;
    if( const int init_rc = posix_spawnattr_init(&attr); init_rc != 0 ) {
        errno = init_rc;
        return -1;
    }
    int err = posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_t file_actions;
    bool have_fa = false;
    if( err == 0 ) {
        const int fa_rc = posix_spawn_file_actions_init(&file_actions);
        if( fa_rc != 0 ) {
            err = fa_rc;
        }
        else {
            have_fa = true;
            // Explicitly inherit open stdin/stdout/stderr so POSIX_SPAWN_CLOEXEC_DEFAULT only closes higher FDs.
            for( const int fd : std::array<int, 3>{STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO} ) {
                if( fcntl(fd, F_GETFD) != -1 ) {
                    if( const int inh_rc = posix_spawn_file_actions_addinherit_np(&file_actions, fd); inh_rc != 0 ) {
                        err = inh_rc;
                        break;
                    }
                }
            }
        }
    }

    pid_t pid = -1;
    if( err == 0 )
        err = posix_spawn(&pid, _process_path.c_str(), &file_actions, &attr, argv.data(), environ);
    if( have_fa )
        posix_spawn_file_actions_destroy(&file_actions);
    posix_spawnattr_destroy(&attr);
    if( err != 0 ) {
        errno = err;
        return -1;
    }
    return static_cast<int>(pid);
}

} // namespace nc::utility
