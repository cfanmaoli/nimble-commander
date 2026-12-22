// Copyright (C) 2014-2026 Michael Kazakov and Nimble Commander-Fork contributors. Subject to GNU General Public License
// version 3.
#include <Utility/Process.h>
#include <cstring>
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
    if( posix_spawnattr_init(&attr) != 0 )
        return -1;
    const int flags_rc = posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_t file_actions;
    const bool have_fa = (posix_spawn_file_actions_init(&file_actions) == 0);
    if( have_fa ) {
        // Explicitly inherit stdin/stdout/stderr so POSIX_SPAWN_CLOEXEC_DEFAULT only closes higher FDs.
        posix_spawn_file_actions_addinherit_np(&file_actions, STDIN_FILENO);
        posix_spawn_file_actions_addinherit_np(&file_actions, STDOUT_FILENO);
        posix_spawn_file_actions_addinherit_np(&file_actions, STDERR_FILENO);
    }

    pid_t pid = -1;
    const int spawn_rc = (flags_rc == 0 && have_fa)
                             ? posix_spawn(&pid, _process_path.c_str(), &file_actions, &attr, argv.data(), environ)
                             : -1;
    if( have_fa )
        posix_spawn_file_actions_destroy(&file_actions);
    posix_spawnattr_destroy(&attr);
    return spawn_rc == 0 ? static_cast<int>(pid) : -1;
}

} // namespace nc::utility
